import Foundation

// The edit-steps pass: which words a spoken edit means ("change the third red to blue", "drop the last very"), read by
// the cleanup model with its own LoRA adapter (`ModelSettings.stepsFineTune`). It replies with steps; code finds the
// place, as the edit model counts badly. Understanding the wording is the model's job alone.

/// One line of the reply: "change | 3 | red | blue" or "remove | -1 | very".
struct EditStep: Equatable {
    enum Which: Equatable {
        /// "?": not said.
        case unsaid
        case all
        /// 1 the first, -1 the last.
        case places([Int])
        /// All but these.
        case not([Int])
    }

    var which: Which, old: String
    /// Nil: remove.
    var new: String?

    /// The reply's steps; empty for NONE, nil when a line isn't one.
    static func parse(_ reply: String) -> [EditStep]? {
        let lines = reply.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if lines == ["NONE"] { return [] }
        let steps = lines.compactMap { line -> EditStep? in
            let parts = line.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == ["change": 4, "remove": 3][parts[0]], !parts.contains(""), let which = Which(parts[1]) else { return nil }
            return EditStep(which: which, old: parts[2], new: parts.count == 4 ? parts[3] : nil)
        }
        return steps.count == lines.count && !steps.isEmpty ? steps : nil
    }

    /// The places of `old` this step means, in a text that has it at `places`; nil when it numbers one that isn't there.
    func picked(_ places: [NSRange]) -> [NSRange]? {
        func at(_ numbers: [Int]) -> [NSRange]? {
            numbers.contains { $0 == 0 || abs($0) > places.count } ? nil : numbers.map { places[$0 > 0 ? $0 - 1 : places.count + $0] }
        }
        switch which {
        case .unsaid, .all: return places
        case .places(let numbers): return at(numbers)
        case .not(let numbers): return at(numbers).map { but in places.filter { !but.contains($0) } }
        }
    }
}

extension EditStep.Which {
    init?(_ s: String) {
        func numbers(_ s: some StringProtocol) -> [Int]? {
            let parts = s.split(separator: ",").map { Int($0.trimmingCharacters(in: .whitespaces)) }
            return parts.isEmpty || parts.contains(nil) ? nil : parts.compactMap { $0 }
        }
        if s == "?" { self = .unsaid }
        else if s == "all" { self = .all }
        else if s.hasPrefix("not "), let n = numbers(s.dropFirst(4)) { self = .not(n) }
        else if let n = numbers(s) { self = .places(n) }
        else { return nil }
    }
}

extension Pipeline {
    /// The adapter's whole prompt, byte for byte `PROMPT` in training/ops_data.py; a change needs a retrain.
    static let stepsPrompt = "Turn this spoken edit of the text into steps, one per line: \"change | which | words in the text | new words\" or "
        + "\"remove | which | words in the text\". Which is 1 for the first, -1 for the last, 1,2 for several, not 1 for all but the "
        + "first, all, or ? when it isn't said. Reply NONE when it isn't about changing or removing particular words."

    /// Texts longer than this (UTF-16) go straight to the edit model: the adapter saw up to about 200 words.
    static let stepsMaxText = 3000

    /// What the steps model replies to an edit, and its time; nil when it wasn't asked or failed.
    private func readSteps(_ transcript: String, selection: String) async -> (reply: String?, seconds: Double)? {
        guard let stepsComplete, (selection as NSString).length <= Self.stepsMaxText else { return nil }
        let start = Date(), words = (transcript + " " + selection).split(whereSeparator: \.isWhitespace).count
        let messages = [ChatMessage(role: "system", content: Self.stepsPrompt), ChatMessage(role: "user", content: "Text: \(selection)\nSaid: \(transcript)")]
        let reply = try? await Self.$replyLimit.withValue(transcript.count * 3 + 80) { try await stepsComplete(cleanupModel, messages, false, 1 + 0.01 * Double(words)) }
        return (reply, Date().timeIntervalSince(start))
    }

    /// "Drop the really": an edit no rule settled whose only step removes words that are there once. Code takes them out;
    /// the edit model often leaves them. Nil for any other edit. `read`: the steps, when they were asked for before.
    func removeByStep(_ transcript: String, selection: String, read: [EditStep]?, mark: (Bool, Double?, String?) -> Void) async -> PipelineResult? {
        var steps = read, seconds: Double?
        if steps == nil {
            // New text shares no word with the selection, so there is nothing to ask.
            let there = Set(SpeechMetrics.words(selection))
            guard SpeechMetrics.words(transcript).contains(where: there.contains), let asked = await readSteps(transcript, selection: selection) else { return nil }
            (steps, seconds) = (asked.reply.flatMap(EditStep.parse), asked.seconds)
        }
        // As long as the selection, it is new text for it that only opens like a removal.
        guard SpeechMetrics.words(transcript).count < SpeechMetrics.words(selection).count,
              let step = steps?.first, steps?.count == 1, step.new == nil, step.which == .unsaid || step.which == .all,
              // Words that were said, not a part the model took "the bit about him" to mean.
              Self.occurrences(of: step.old, in: transcript) > 0, Self.occurrences(of: step.old, in: selection) == 1, case .text(let text)? = Self.applySteps([step], to: selection), !Self.isBlank(text)
        else { mark(false, seconds, nil); return nil }
        mark(true, seconds, nil)
        return PipelineResult(outcome: .replaceSelection(text, label: "Edited"))
    }

    /// The result of an edit whose steps say which of several places is meant, or change more than one thing; nil, for
    /// the rest of `run`, for any other edit and when the reply doesn't fit the text. A plain "change X to Y" keeps its own path.
    /// `read` gets the steps, for `removeByStep`.
    func editBySteps(_ transcript: String, selection: String, read: inout [EditStep]?, carryOut: (String) async -> String, mark: (Bool, Double?, String?) -> Void) async -> PipelineResult? {
        // Nothing to ask, so no wait: "replace this with …", X there once with a Y spelled out, or with one too short to
        // hold a second change.
        guard Self.mayNeedSteps(transcript, selection: selection) else { return nil }
        let all = NSRange(location: 0, length: (transcript as NSString).length)
        if Self.replaceWith.firstMatch(in: transcript, range: all) != nil || Self.changeAsSpelled(transcript, selection: selection) != nil { return nil }
        if Self.changeAsSaid(transcript, selection: selection) != nil, let y = Self.changeParts(transcript)?.y, SpeechMetrics.words(y).count <= 3 { return nil }
        guard let (answer, seconds) = await readSteps(transcript, selection: selection) else { return nil }
        guard let reply = answer else { mark(false, seconds, "failed"); return nil }
        guard var steps = EditStep.parse(reply) else { mark(false, seconds, "void"); return nil }
        read = steps
        guard !steps.isEmpty else { mark(false, seconds, "none"); return nil }
        // "all" of a word there once says no more than "?" does.
        let once = Self.wholeWord(steps[0].old).numberOfMatches(in: selection, range: NSRange(location: 0, length: (selection as NSString).length)) == 1
        guard steps.count > 1 || !(steps[0].which == .unsaid || steps[0].which == .all && once) else { mark(false, seconds, "plain"); return nil }
        // As the rest of `run` reads a Y: spelled letters as the word, spoken symbols as symbols.
        for i in steps.indices {
            guard let new = steps[i].new else { continue }
            if let word = Self.writtenAs(new, x: steps[i].old) ?? Self.bareSpelling(new) { steps[i].new = word }
            else { steps[i].new = await carryOut(new) }
        }
        switch Self.applySteps(steps, to: selection) {
        case .text(let text):
            mark(true, seconds, nil)
            return PipelineResult(outcome: .replaceSelection(text, label: steps.contains { $0.new != nil } ? "Corrected" : "Edited"))
        case .tooFew(let count):
            mark(true, seconds, "few")
            return PipelineResult(outcome: .error(Self.tooFew(count)))
        case .homophone(let change):
            mark(true, seconds, "homophone")
            var res = PipelineResult(outcome: .error(Self.notFound))
            res.nearest = change
            return res
        case nil:
            mark(false, seconds, "void")
            return nil
        }
    }

    /// Whether there can be a "which one", or more than one change: a word that was said is in the text twice (also as its
    /// plural, "the three reallys"), or what was said has words from two places in the text.
    static func mayNeedSteps(_ transcript: String, selection: String) -> Bool {
        let said = SpeechMetrics.words(transcript), text = SpeechMetrics.words(selection)
        let there = Dictionary(text.map { ($0, 1) }, uniquingKeysWith: +)
        if said.contains(where: { word in
            ["", "s", "es", "'s"].contains { word.hasSuffix($0) && there[String(word.dropLast($0.count)), default: 0] > 1 }
        }) { return true }
        // Runs of words that are side by side in both; one of only short words ("to the") says nothing.
        var runs: Set<[String]> = [], i = 0
        while i < said.count {
            var length = 0
            for start in text.indices where text[start] == said[i] {
                length = max(length, zip(text[start...], said[i...]).prefix { $0 == $1 }.count)
            }
            let run = Array(said[i..<(i + length)])
            if run.contains(where: { $0.count > 3 }) { runs.insert(run) }
            i += max(length, 1)
        }
        return runs.count > 1
    }

    /// The overlay's message when an edit names, say, the fifth of three.
    static func tooFew(_ count: Int) -> String {
        count == 1 ? "That word is there only once" : "That word is there only \(count) times"
    }

    enum Stepped: Equatable {
        case text(String)
        /// A step numbers a place beyond the last one.
        case tooFew(Int)
        /// "Change the second right to right": the other spelling is wanted, as in `homophoneChange`.
        case homophone(NearestChange)
    }

    /// `selection` with every step done, each read against the text as it was; nil when one doesn't fit it or two meet.
    static func applySteps(_ steps: [EditStep], to selection: String) -> Stepped? {
        let ns = selection as NSString
        var swaps: [(range: NSRange, new: String)] = []
        for step in steps {
            var old = step.old
            let places = wholeWord(old).matches(in: selection, range: NSRange(location: 0, length: ns.length)).map(\.range)
            guard !places.isEmpty else { return nil }
            guard var picked = step.picked(places) else { return .tooFew(places.count) }
            // "the red" to "blue": the article only pointed, and stays.
            if let new = step.new, let space = old.firstIndex(of: " "), stepArticles.contains(old[..<space].lowercased()),
               !stepArticles.contains(SpeechMetrics.words(new).first ?? "") {
                let n = old[...space].utf16.count
                old = String(old[old.index(after: space)...])
                picked = picked.map { NSRange(location: $0.location + n, length: $0.length - n) }
            }
            if let new = step.new, SpeechMetrics.words(new) == SpeechMetrics.words(old), let other = Homophones.of(old).first {
                guard steps.count == 1, picked.count == 1 else { return nil }
                let there = ns.substring(with: picked[0])
                return .homophone(NearestChange(from: there, to: other, text: ns.replacingCharacters(in: picked[0], with: cased(other, at: picked[0], in: ns))))
            }
            swaps += picked.map { place in step.new.map { changed($0, at: place, in: ns) } ?? removed(place, in: ns) }
        }
        swaps.sort { $0.range.location < $1.range.location }
        guard !swaps.isEmpty, zip(swaps, swaps.dropFirst()).allSatisfy({ NSMaxRange($0.range) <= $1.range.location }) else { return nil }
        return .text(swaps.reversed().reduce(ns) { $0.replacingCharacters(in: $1.range, with: $1.new) as NSString } as String)
    }

    private static let stepArticles = ["the", "a", "an"]

    /// `new` for the words at `range`, cased as `replacingWord(followCase:)` cases it there.
    private static func cased(_ new: String, at range: NSRange, in ns: NSString) -> String {
        // The text up to the end of the words, so that they are its last match; the change is what follows the rest.
        let head = ns.substring(to: NSMaxRange(range)), there = ns.substring(with: range)
        let marked = replacingWord(there, with: new, in: head, followCase: true, lastOnly: true) ?? head
        return (marked as NSString).substring(from: range.location)
    }

    private static func changed(_ new: String, at place: NSRange, in ns: NSString) -> (range: NSRange, new: String) {
        var range = place
        let yw = SpeechMetrics.words(new)
        // "red" to "a blue" over "the red": one article for the other.
        let before = ns.range(of: #"(?<![\p{L}\p{N}'’])(?:the|an?)[ \t]+$"#, options: [.regularExpression, .caseInsensitive],
                              range: NSRange(location: 0, length: place.location))
        if before.location != NSNotFound, yw.count > 1, stepArticles.contains(yw[0]), SpeechMetrics.words(ns.substring(with: before)) != [yw[0]] {
            range = NSUnionRange(before, place)
        }
        return (range, cased(alone(new, at: range, in: ns), at: range, in: ns))
    }

    /// The place with one space next to it, and with a mark that would be left next to another one ("at six, rain or
    /// shine, and", "It rained. Bring a coat."); a word that opened a sentence hands its capital on.
    private static func removed(_ place: NSRange, in ns: NSString) -> (range: NSRange, new: String) {
        var range = place
        func at(_ i: Int) -> String { i >= 0 && i < ns.length ? ns.substring(with: NSRange(location: i, length: 1)) : "" }
        let ends = [".", "!", "?"], mark = at(NSMaxRange(place))
        var head = place.location
        while at(head - 1) == " " { head -= 1 }
        if (ends + [",", ";", ":"]).contains(mark) {
            let before = at(head - 1)
            if before == "," || before == ";" {
                return (NSRange(location: head - 1, length: NSMaxRange(place) - head + 1), "")
            } else if ends.contains(before) || head == 0 || before == "\n" {
                // A whole sentence, or what opened one.
                range.length += 1
            }
        }
        if at(NSMaxRange(range)) == " " {
            range.length += 1
            let head = ns.substring(to: place.location).trimmingCharacters(in: .whitespacesAndNewlines).last
            if head.map({ ".!?".contains($0) }) ?? true, ns.substring(with: place).first?.isUppercase == true, NSMaxRange(range) < ns.length {
                let first = ns.rangeOfComposedCharacterSequence(at: NSMaxRange(range))
                return (NSUnionRange(range, first), ns.substring(with: first).uppercased())
            }
        } else if at(place.location - 1) == " " {
            range = NSRange(location: place.location - 1, length: range.length + 1)
        }
        return (range, "")
    }

    /// Y without the words it shares with the text around the place, which would double: "the summary" is "summary"
    /// after "the", "blue bowl in the box" is "blue" before "bowl in the box". At least one word stays.
    private static func alone(_ y: String, at range: NSRange, in ns: NSString) -> String {
        func words(_ s: NSString, _ ranges: [NSRange]) -> [String] { ranges.map { s.substring(with: $0).lowercased().replacingOccurrences(of: "’", with: "'") } }
        let ny = y as NSString, end = NSMaxRange(range)
        let said = stepWord.matches(in: y, range: NSRange(location: 0, length: ny.length)).map(\.range)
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
        return run.location == NSNotFound ? [] : stepWord.matches(in: ns as String, range: run).map(\.range)
    }

    private static let stepWord = try! NSRegularExpression(pattern: #"[\p{L}\p{N}'’]+"#)
}
