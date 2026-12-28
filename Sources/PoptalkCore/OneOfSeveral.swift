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

    /// A Y that may be more than the words to put in: a second change ("blue and the third red to green", "blue and
    /// replace the last with green") or a remark ("blue please", "blue not red"). Those go to the model.
    private static let more = try! NSRegularExpression(pattern: #"\b(?:to|with|into|please|not)\b"#, options: .caseInsensitive)

    /// The place `utterance` names; nil when it isn't a change that numbers a word, when it may say more than one
    /// change, when the selection has the words as said ("change the second week to …" over "the second week"), or lacks the word.
    static func find(_ utterance: String, in selection: String) -> Found? {
        let utterance = toLast.stringByReplacingMatches(in: utterance, range: NSRange(utterance.startIndex..., in: utterance), withTemplate: "$1 last")
        guard let (x, y) = Pipeline.changeParts(utterance), !y.isEmpty,
              more.firstMatch(in: y, range: NSRange(y.startIndex..., in: y)) == nil else { return nil }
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
        // "the third red" to "a blue" over "the red": one article for the other.
        let articles = ["the", "a", "an"], before = ns.range(of: #"(?<![\p{L}\p{N}'’])(?:the|an?)[ \t]+$"#, options: [.regularExpression, .caseInsensitive],
                                                             range: NSRange(location: 0, length: range.location))
        let yw = SpeechMetrics.words(y)
        if before.location != NSNotFound, yw.count > 1, articles.contains(yw[0]), !Pipeline.saysLetters(y),
           SpeechMetrics.words(ns.substring(with: before)) != [yw[0]] { range = NSUnionRange(before, range) }
        return .one(OneOfSeveral(range: range, utterance: "change \(ns.substring(with: range)) to \(alone(y, at: range, in: ns))"))
    }

    /// Y without the words it shares with the text around the place, which would double: "the summary" is "summary"
    /// after "the", "blue bowl in the box" is "blue" before "bowl in the box". At least one word stays, and a spelling
    /// ("A B C" after "a") stays whole.
    private static func alone(_ y: String, at range: NSRange, in ns: NSString) -> String {
        guard !Pipeline.saysLetters(y) else { return y }
        func words(_ s: NSString, _ ranges: [NSRange]) -> [String] { ranges.map { s.substring(with: $0).lowercased().replacingOccurrences(of: "’", with: "'") } }
        let ny = y as NSString, end = NSMaxRange(range)
        let said = word.matches(in: y, range: NSRange(location: 0, length: ny.length)).map(\.range)
        let before = words(ns, neighbours(#"(?:[\p{L}\p{N}'’]+[ \t]+)+$"#, NSRange(location: 0, length: range.location), in: ns))
        let after = words(ns, neighbours(#"^(?:[ \t]+[\p{L}\p{N}'’]+)+"#, NSRange(location: end, length: ns.length - end), in: ns))
        let yw = words(ny, said)
        guard yw.count > 1 else { return y }
        let p = (0..<yw.count).last { $0 <= before.count && before.suffix($0).elementsEqual(yw.prefix($0)) } ?? 0
        let q = (0..<(yw.count - p)).last { $0 <= after.count && after.prefix($0).elementsEqual(yw.suffix($0)) } ?? 0
        guard p + q > 0 else { return y }
        return ny.substring(with: NSUnionRange(said[p], said[yw.count - q - 1]))
    }

    /// The words in the run `pattern` matches at one end of `range`: those with only spaces between them and it.
    private static func neighbours(_ pattern: String, _ range: NSRange, in ns: NSString) -> [NSRange] {
        let run = ns.range(of: pattern, options: .regularExpression, range: range)
        return run.location == NSNotFound ? [] : word.matches(in: ns as String, range: run).map(\.range)
    }

    private static let word = try! NSRegularExpression(pattern: #"[\p{L}\p{N}'’]+"#)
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
