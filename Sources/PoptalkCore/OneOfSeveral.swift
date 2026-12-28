import Foundation

/// "Change the third red to blue": one of the places a repeated word is in the selection, by its number. The edit model
/// counts badly, so code finds the place, and the edit then runs over that word alone.
struct OneOfSeveral: Equatable {
    /// Where the word is in the selection, and the same change without the number ("change red to blue").
    var range: NSRange, utterance: String

    enum Found: Equatable {
        case one(OneOfSeveral)
        /// The selection has the word fewer times than the number said.
        case tooFew(Int)
    }

    private static let ordinals = ["first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth", "tenth"]

    /// A position before a word: "the third", "the 3rd", "the last", "the second to last" or "the second last", then
    /// "occurrence of", "instance of" or "word" maybe. With "occurrence of" the "the" may be missing.
    private static let position: NSRegularExpression = {
        let number = "(" + ordinals.joined(separator: "|") + #"|\d+(?:st|nd|rd|th))"#
        let of = #"(?:occurrences?|instances?|mentions?)\s+of\s+(?:the\s+word\s+)?"#
        return try! NSRegularExpression(
            pattern: #"^(?:the\s+(?=\S)|(?=\S+(?:\s+\S+){0,2}\s+(?:occurrence|instance|mention)))(?:"# + number + #"(\s+(?:to\s+|from\s+)?(?:the\s+)?last)?|last)\s+(?:"#
                + of + #"|word\s+)?(\S.*)$"#, options: .caseInsensitive)
    }()

    /// "the second to last": its "to" isn't the one of "change X to Y".
    private static let toLast = try! NSRegularExpression(
        pattern: "\\b(" + ordinals.joined(separator: "|") + #"|\d+(?:st|nd|rd|th))\s+to\s+(?:the\s+)?last\b"#, options: .caseInsensitive)

    /// A Y that goes on to another place ("blue and the third red to green"): two changes, not one.
    private static let another = try! NSRegularExpression(
        pattern: #"\band\s+(?:change\s+)?the\s+(?:"# + ordinals.joined(separator: "|") + #"|\d+(?:st|nd|rd|th)|last)\b.*\sto\s"#, options: .caseInsensitive)

    /// The place `utterance` names; nil when it isn't a change that numbers a word, when it makes two changes, when the
    /// selection has the words as said ("change the second week to …" over "the second week"), or lacks the word.
    static func find(_ utterance: String, in selection: String) -> Found? {
        let utterance = toLast.stringByReplacingMatches(in: utterance, range: NSRange(utterance.startIndex..., in: utterance), withTemplate: "$1 last")
        guard let (x, y) = Pipeline.changeParts(utterance), !y.isEmpty,
              another.firstMatch(in: y, range: NSRange(y.startIndex..., in: y)) == nil else { return nil }
        let (nx, ns) = (x as NSString, selection as NSString)
        guard let m = position.firstMatch(in: x, range: NSRange(location: 0, length: nx.length)),
              Pipeline.occurrences(of: Pipeline.droppingPointer(x), in: selection) == 0 else { return nil }
        let word = nx.substring(with: m.range(at: 3))
        let places = Pipeline.wholeWord(word).matches(in: selection, range: NSRange(location: 0, length: ns.length)).map(\.range)
        guard !places.isEmpty else { return nil }
        var n = 1, fromEnd = true
        if m.range(at: 1).location != NSNotFound {
            let said = nx.substring(with: m.range(at: 1)).lowercased()
            n = ordinals.firstIndex(of: said).map { $0 + 1 } ?? Int(said.prefix(while: \.isNumber)) ?? 0
            fromEnd = m.range(at: 2).location != NSNotFound
        }
        guard n > 0 else { return nil }
        guard n <= places.count else { return .tooFew(places.count) }
        var range = places[fromEnd ? places.count - n : n - 1]
        // "the third report" to "the summary" over "the report", or "the third red" to "blue bowl" over "red bowl": Y
        // brings the word next to it, which would double.
        let words = SpeechMetrics.words(y)
        if words.count > 1 {
            let before = ns.range(of: #"[\p{L}\p{N}'’]+[ \t]+$"#, options: .regularExpression, range: NSRange(location: 0, length: range.location))
            let end = NSMaxRange(range)
            let after = ns.range(of: #"^[ \t]+[\p{L}\p{N}'’]+"#, options: .regularExpression, range: NSRange(location: end, length: ns.length - end))
            if before.location != NSNotFound, SpeechMetrics.words(ns.substring(with: before)) == [words.first!] { range = NSUnionRange(before, range) }
            if after.location != NSNotFound, SpeechMetrics.words(ns.substring(with: after)) == [words.last!] { range = NSUnionRange(range, after) }
        }
        return .one(OneOfSeveral(range: range, utterance: "change \(ns.substring(with: range)) to \(y)"))
    }
}

extension Pipeline {
    /// The overlay's message when an edit names, say, the fifth of three.
    static func tooFew(_ count: Int) -> String {
        count == 1 ? "That word is there only once" : "That word is there only \(count) times"
    }

    /// `r` when it numbers a repeated word: the change run over that word alone and put back in its place. Nil otherwise.
    func runOneOfSeveral(_ r: Request) async -> PipelineResult? {
        guard let selection = r.selection, let found = OneOfSeveral.find(Self.stripHesitations(r.transcript), in: selection) else { return nil }
        let record = StageRecord("oneOfSeveral", fired: true)
        guard case .one(let one) = found else {
            guard case .tooFew(let count) = found else { return nil }
            var res = PipelineResult(outcome: .error(Self.tooFew(count)))
            res.trace = [record]
            return res
        }
        let ns = selection as NSString
        var inner = r
        (inner.transcript, inner.selection) = (one.utterance, ns.substring(with: one.range))
        var res = await run(inner)
        let whole = { (text: String) in ns.replacingCharacters(in: one.range, with: text) }
        switch res.outcome {
        case .replaceSelection(let text, let label): res.outcome = .replaceSelection(whole(text), label: label)
        case .insertBefore(let text): res.outcome = .replaceSelection(whole(text + ns.substring(with: one.range)), label: "Edited")
        case .insertAfter(let text): res.outcome = .replaceSelection(whole(ns.substring(with: one.range) + text), label: "Edited")
        case .nothing, .insert, .error: break
        }
        if let near = res.nearest { res.nearest = NearestChange(from: near.from, to: near.to, text: whole(near.text)) }
        res.trace.insert(record, at: 0)
        return res
    }
}
