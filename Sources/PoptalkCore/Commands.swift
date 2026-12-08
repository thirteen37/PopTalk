import Foundation

/// The spoken commands and cues PopTalk knows (#182): one table, read by the prepass that executes them, by the
/// guards that allow for them, and by the replay's counts.
public struct Command: Equatable, Sendable {
    public enum Kind: String, Sendable, CaseIterable {
        /// Line and paragraph breaks, quotes, brackets, end marks.
        case layout
        /// Takes back what was just said.
        case cancel
        /// Replaces part of what was just said with what follows.
        case correction
    }
    public enum Act: String, Sendable { case line, paragraph, quoteOpen, quoteClose, parenOpen, parenClose, question, exclamation, period, cancel, correction }

    /// Lowercase words, single spaces.
    public var phrase: String
    public var kind: Kind
    public var act: Act
    /// The prepass executes it in code, where it reads as a command; otherwise the cleanup model is left to.
    public var executed: Bool
    /// A correction cue the v7 training data's prepass knew (`Pipeline.correctionCues`, #106, #150).
    public var trained = false
    /// Also an everyday noun that ends sentences ("in third period"): `spokenMarks` wants a pause before it.
    public var needsPause = false

    init(_ phrase: String, _ kind: Kind, _ act: Act, executed: Bool = false, trained: Bool = false, needsPause: Bool = false) {
        (self.phrase, self.kind, self.act, self.executed, self.trained, self.needsPause) = (phrase, kind, act, executed, trained, needsPause)
    }
}

public enum Commands {
    public static let table: [Command] = [
        Command("new line", .layout, .line, executed: true),
        Command("new paragraph", .layout, .paragraph, executed: true),
        Command("quote", .layout, .quoteOpen, executed: true),
        Command("unquote", .layout, .quoteClose, executed: true),
        Command("end quote", .layout, .quoteClose, executed: true),
        Command("open paren", .layout, .parenOpen, executed: true),
        Command("open parenthesis", .layout, .parenOpen, executed: true),
        Command("close paren", .layout, .parenClose, executed: true),
        Command("close parenthesis", .layout, .parenClose, executed: true),
        Command("question mark", .layout, .question, executed: true),
        Command("exclamation mark", .layout, .exclamation, executed: true),
        Command("exclamation point", .layout, .exclamation, executed: true),
        Command("period", .layout, .period, executed: true, needsPause: true),
        Command("full stop", .layout, .period, executed: true, needsPause: true),
        Command("scratch that", .cancel, .cancel, executed: true),
        Command("delete that", .cancel, .cancel, executed: true),
        Command("never mind", .cancel, .cancel),
        Command("nevermind", .cancel, .cancel),
        Command("forget that", .cancel, .cancel),
        Command("forget it", .cancel, .cancel),
        Command("forget the", .cancel, .cancel),
        Command("actually", .correction, .correction, trained: true),
        Command("no", .correction, .correction, trained: true),
        Command("wait", .correction, .correction, trained: true),
        Command("sorry", .correction, .correction, trained: true),
        Command("i mean", .correction, .correction, trained: true),
        Command("make that", .correction, .correction, trained: true),
        Command("make it", .correction, .correction, trained: true),
        Command("i meant", .correction, .correction),
        Command("or rather", .correction, .correction),
        Command("rather", .correction, .correction),
        Command("correction", .correction, .correction),
    ]

    /// The table's phrases matching `filter`, as one regex alternation: longest first, spaces as `space`.
    static func alternation(space: String = " ", _ filter: (Command) -> Bool) -> String {
        table.filter(filter).map(\.phrase).sorted { $0.count > $1.count }
            .map { NSRegularExpression.escapedPattern(for: $0).replacingOccurrences(of: " ", with: space) }.joined(separator: "|")
    }

    nonisolated(unsafe) private static let anyPhrase = try! Regex<(Substring, Substring)>(
        #"(?i)\b("# + alternation(space: #"\s+"#) { _ in true } + #")\b"#)

    /// Every table phrase said in `text`, as whole words in any case, left to right, the longest at each place
    /// ("or rather", not "rather"). Said, not necessarily meant: "draw a new line" counts.
    public static func said(in text: String) -> [Command] { found(in: text).map(\.command) }

    static func found(in text: String) -> [(range: Range<String.Index>, command: Command)] {
        text.matches(of: anyPhrase).compactMap { m in
            let phrase = m.1.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return table.first { $0.phrase == phrase }.map { (m.1.startIndex..<m.1.endIndex, $0) }
        }
    }

    /// Counts over dictation transcripts (#182 step 0), for the replay; counts only, never text. Per kind: how many
    /// transcripts say one of its phrases, and how many of those today's prepass executes one in (`executed`: the
    /// step that executes that kind changed the transcript). Per phrase: how many transcripts say it.
    public struct Census: Equatable, Sendable {
        public var dictations = 0
        public var withPhrase: [Command.Kind: Int] = [:]
        public var executed: [Command.Kind: Int] = [:]
        public var perPhrase: [String: Int] = [:]
    }

    public static func census(_ transcripts: some Sequence<String>) -> Census {
        var c = Census()
        for t in transcripts {
            c.dictations += 1
            let heard = Pipeline.stripHesitations(t)
            let found = said(in: heard)
            var steps: Set<String> = []
            _ = Pipeline.dictationPrepass(heard) { name, changed in if changed { steps.insert(name) } }
            for kind in Set(found.map(\.kind)) {
                c.withPhrase[kind, default: 0] += 1
                let by = kind == .layout ? ["spokenFormatting", "spokenMarks"] : kind == .cancel ? ["spokenCancel"] : ["correctedSmall", "correctedUnit"]
                if !steps.isDisjoint(with: by) { c.executed[kind, default: 0] += 1 }
            }
            for phrase in Set(found.map(\.phrase)) { c.perPhrase[phrase, default: 0] += 1 }
        }
        return c
    }
}

/// A command or cue in the transcript the cleanup model is sent (#182 step 1).
public struct Tag: Equatable, Sendable {
    /// Where it is in `Heard.text`: the mark an executed layout command left, or a phrase still there as words.
    /// nil for an executed cancel or correction: what it took back is gone.
    public var range: Range<String.Index>?
    public var kind: Command.Kind
    public var act: Command.Act
    /// The prepass executed it. Otherwise it is a candidate: said, not necessarily meant ("draw a new line").
    public var executed: Bool
}

/// What was said, what the cleanup model is sent, and the commands and cues in it.
public struct Heard: Equatable, Sendable {
    public var said: String
    public var text: String
    public var tags: [Tag]
}

extension Pipeline {
    /// The prepass with its commands tagged. `text` is `dictationPrepass`'s output: the adapter's input contract
    /// (`PoptalkDatagen render`) doesn't move.
    /// ponytail: the executors (`spokenFormatting`, `spokenCancel`, `correctSmallNumbers`) keep their own regexes and
    /// executed layout tags are read off the marks in the text, so a "(" the recognizer wrote is tagged too. Step 3
    /// moves execution onto the table; until then CommandsTests pins the table to what the executors do.
    public static func understand(_ said: String, off: Set<String> = [], cleanup: CleanupLevel = .clean,
                                  ran: (String, Bool) -> Void = { _, _ in }) -> Heard {
        var changed: Set<String> = []
        let text = dictationPrepass(said, off: off, cleanup: cleanup) { name, did in
            if did { changed.insert(name) }
            ran(name, did)
        }
        var tags: [Tag] = []
        if changed.contains("spokenCancel") { tags.append(Tag(range: nil, kind: .cancel, act: .cancel, executed: true)) }
        if changed.contains("correctedSmall") || changed.contains("correctedUnit") { tags.append(Tag(range: nil, kind: .correction, act: .correction, executed: true)) }
        let marks: [Character: Command.Act] = ["“": .quoteOpen, "”": .quoteClose, "(": .parenOpen, ")": .parenClose]
        var placed: [Tag] = Commands.found(in: text).map { Tag(range: $0.range, kind: $0.command.kind, act: $0.command.act, executed: false) }
        var i = text.startIndex
        while i < text.endIndex {
            var j = text.index(after: i)
            if text[i] == "\n" {
                while j < text.endIndex, text[j] == "\n" { j = text.index(after: j) }
                placed.append(Tag(range: i..<j, kind: .layout, act: text.distance(from: i, to: j) > 1 ? .paragraph : .line, executed: true))
            } else if let act = marks[text[i]] {
                placed.append(Tag(range: i..<j, kind: .layout, act: act, executed: true))
            }
            i = j
        }
        tags += placed.sorted { $0.range!.lowerBound < $1.range!.lowerBound }
        return Heard(said: said, text: text, tags: tags)
    }
}

// #182 step 3: is a candidate phrase a command or dictation? A yes/no score on base E2B, per candidate.
// Measured and not used: AUC 0.53 on the fit pairs (0.81 for the best of three other wordings, no recall at no false
// yes), against `Commands.cue`'s. Only `PoptalkBench --span-pairs --score` calls it.
extension Pipeline {
    /// At or above this, a candidate is a command.
    /// ponytail: not fitted. `PoptalkBench --span-pairs training/span_pairs.jsonl --score MODEL` prints the threshold
    /// with no false yes on the invented pairs; set it from that before step 3b acts on a score.
    public static let spanScoreThreshold = 0.0
    /// ponytail: at most this many candidates are scored per dictation, to bound the added time.
    static let maxSpanCandidates = 4

    /// The tags the score is asked about: layout and cancel phrases the prepass left as words.
    static func spanCandidates(_ heard: Heard) -> [Tag] {
        Array(heard.tags.filter { !$0.executed && $0.range != nil && $0.kind != .correction }.prefix(maxSpanCandidates))
    }

    /// The question about the phrase at `span` of `text`, shown between « and ».
    public static func spanCheck(text: String, span: Range<String.Index>) -> [ChatMessage] {
        [ChatMessage(role: "system", content: "You check a dictation. A speaker can say a command to the dictation tool in the "
            + "middle of the text, such as \"new line\", \"question mark\", \"quote\" or \"scratch that\", or can say the same "
            + "words as part of the text itself. Answer yes or no."),
         ChatMessage(role: "user", content: "<said>\(text[..<span.lowerBound])«\(text[span])»\(text[span.upperBound...])</said>\n"
            + "Is the phrase between « and » a command to the dictation tool?")]
    }
}

// #182 step 3: command or mention, from the words around the phrase. No model.
extension Commands {
    public enum Cue: String, Sendable { case mention, command, unclear }

    private static let determiners: Set<String> = ["a", "an", "the", "this", "that", "these", "those", "my", "your", "his", "her", "its", "our",
                                                  "their", "every", "each", "any", "some", "another", "one", "no"]
    /// Words a verb follows: "to", auxiliaries, negations, frequency adverbs and subject pronouns ("to close paren",
    /// "don't delete that", "I always forget the").
    private static let governors: Set<String> = ["to", "can", "can't", "could", "will", "won't", "would", "should", "shouldn't", "must", "may",
                                                "might", "do", "don't", "does", "doesn't", "did", "didn't", "never", "always", "often",
                                                "sometimes", "usually", "please", "i", "you", "we", "they", "he", "she"]

    /// Whether the phrase at `range` of `text` reads as a command to the dictation tool or as part of the sentence,
    /// from cues that hold for every phrase of the table:
    /// - mention: it opens the dictation; a `governors` word is right before it; or a determiner is right before it, or
    ///   one word further back for a layout phrase ("a big question mark"). A cancel takes one after a noun ("the
    ///   dessert, delete that"), so only the word right before counts there.
    /// - command: otherwise, when it ends the dictation, has a pause (. , ; : ! ?) on either side, or a capitalized
    ///   word other than "I" follows.
    /// - unclear: neither.
    /// ponytail: no part-of-speech tagging, so "the address question mark" reads as a mention like "a big question
    /// mark" does: a command missed, never one invented.
    public static func cue(in text: String, at range: Range<String.Index>, kind: Command.Kind) -> Cue {
        let before = text[..<range.lowerBound].split(whereSeparator: \.isWhitespace).suffix(2).map(String.init)
        let after = text[range.upperBound...]
        func pause(_ s: some StringProtocol) -> Bool { s.last.map { ".,;:!?\n".contains($0) } == true }
        func word(_ s: String) -> String { s.lowercased().replacingOccurrences(of: "’", with: "'").trimmingCharacters(in: .punctuationCharacters) }
        guard let prev = before.last else { return .mention }
        let pausedBefore = pause(prev) || text[..<range.lowerBound].last == "\n"
        if !pausedBefore {
            if governors.contains(word(prev)) || determiners.contains(word(prev)) { return .mention }
            if kind == .layout, before.count == 2, !pause(before[0]), determiners.contains(word(before[0])) { return .mention }
        }
        let next = after.split(whereSeparator: \.isWhitespace).first.map(String.init)
        let rest = after.drop(while: \.isWhitespace)
        if pausedBefore || rest.first.map({ ".,;:!?".contains($0) }) == true || after.contains(where: { $0.isLetter || $0.isNumber }) == false { return .command }
        if let next, next.first?.isUppercase == true, !["i", "i'll", "i'm", "i've", "i'd"].contains(word(next)) { return .command }
        return .unclear
    }
}

// #182 step 3: other wordings of the span question, for `PoptalkBench --span-pairs --wording`. Bench only.
extension Command.Act {
    /// What the command does, as the questions say it.
    var effect: String {
        switch self {
        case .line: "start a new line"
        case .paragraph: "start a new paragraph"
        case .quoteOpen: "open a quotation"
        case .quoteClose: "close a quotation"
        case .parenOpen: "open a bracket"
        case .parenClose: "close a bracket"
        case .question: "put a \"?\""
        case .exclamation: "put a \"!\""
        case .period: "put a \".\""
        case .cancel: "take back what they just said"
        case .correction: "correct what they just said"
        }
    }
    var mark: String {
        switch self {
        case .line: "\n"
        case .paragraph: "\n\n"
        case .quoteOpen: " “"
        case .quoteClose: "” "
        case .parenOpen: " ("
        case .parenClose: ") "
        case .question: "? "
        case .exclamation: "! "
        case .period: ". "
        case .cancel, .correction: ""
        }
    }
}

extension Pipeline {
    public static let spanWordings = ["purpose", "effect", "render"]

    /// The span question in one of `spanWordings`, with the reply that means "command" and the one that means "dictation".
    public static func spanQuestion(_ wording: String, text: String, span: Range<String.Index>, act: Command.Act)
        -> (messages: [ChatMessage], yes: String, no: String) {
        let phrase = text[span], before = text[..<span.lowerBound], after = text[span.upperBound...]
        switch wording {
        case "purpose":
            return ([ChatMessage(role: "user", content: "<said>\(text)</said>\nIn this dictation, did the speaker say \"\(phrase)\" "
                + "to \(act.effect), or as part of the sentence? Answer A (to \(act.effect)) or B (part of the sentence).")], "A", "B")
        case "effect":
            return ([ChatMessage(role: "user", content: "A dictation tool is typing what this speaker says.\n<said>\(before)«\(phrase)»\(after)</said>\n"
                + "At «\(phrase)», does the speaker want the tool to \(act.effect) instead of typing the words \"\(phrase)\"? "
                + "Answer yes or no.")], "yes", "no")
        default:
            let trim = CharacterSet.whitespaces.union(CharacterSet(charactersIn: ",;:"))
            let (head, tail) = (before.trimmingCharacters(in: trim), after.trimmingCharacters(in: trim))
            let done = act == .cancel ? tail.prefix(1).uppercased() + tail.dropFirst()
                : (head + act.mark + tail).trimmingCharacters(in: .whitespaces)
            return ([ChatMessage(role: "user", content: "A speaker dictated this to a dictation tool:\n<said>\(text)</said>\n"
                + "Which text does the speaker want typed?\nA: \(done)\nB: \(text)\nAnswer A or B.")], "A", "B")
        }
    }
}

// #182 step 3b: the layout commands the cue reads as commands, executed.
extension Pipeline {
    static func pausesBefore(_ text: String, _ at: String.Index) -> Bool {
        text[..<at].last { !" \t".contains($0) }.map { ".,;:!?\n".contains($0) } == true
    }

    /// "question mark", "exclamation mark" / "point", "period", "full stop", "new line" and "new paragraph" where
    /// `Commands.cue` reads a command: the dictation ends there, a pause is beside it, or a capitalized word follows,
    /// and no determiner or verb governs it ("put a question mark after it" stays). "period" and "full stop" also
    /// need a pause before them. An end mark goes on the word before, with the marks around it dropped ("lunch,
    /// question mark" → "lunch?"); a break keeps the mark before it. The next letter is capitalized.
    /// `spokenFormatting` has already taken the fully punctuated "new line"; an unclear phrase stays words.
    public static func spokenMarks(_ s: String) -> String {
        var out = s
        for (range, c) in Commands.found(in: s).reversed() {
            let breaks = c.act == .line || c.act == .paragraph
            guard c.kind == .layout, breaks || [.question, .exclamation, .period].contains(c.act),
                  Commands.cue(in: s, at: range, kind: .layout) == .command, !c.needsPause || pausesBefore(s, range.lowerBound) else { continue }
            var (lo, hi) = (range.lowerBound, range.upperBound)
            while lo > s.startIndex, case let p = s[s.index(before: lo)], " \t".contains(p) || (!breaks && ".,;:!?".contains(p)) { lo = s.index(before: lo) }
            while hi < s.endIndex, " \t.,;:!?".contains(s[hi]) { hi = s.index(after: hi) }
            guard lo > s.startIndex else { continue }
            // `out` is unchanged up to `hi`: later phrases were replaced first.
            let rest = out[hi...]
            let next = rest.prefix(1).uppercased() + rest.dropFirst()
            out = s[..<lo] + (breaks ? c.act.mark : String(c.act.mark.prefix(1)) + (rest.isEmpty || rest.first == "\n" ? "" : " ")) + next
        }
        return out
    }
}

// #182 step 5, shadow: the selection as a target. Whether the words said over it are its new text or an instruction
// about it, read without the edit model; the trace compares the reading with the model's action.
public enum EditIntent: String, Sendable { case dictation, instruction, unclear }

extension Pipeline {
    // ponytail: a verb list and a word count, fitted on the bench's edit cases. The edit replay's targetShadow counts
    // say how it holds on real edits; a wrong "dictation" would paste an instruction, so anything doubtful is not one.
    private static let instructionCue = try! NSRegularExpression(
        pattern: #"^(?:(?:please|can\s+you|could\s+you|would\s+you|just|now|and|no|okay|ok)[\s,]+)*"#
            + #"(?:fix|correct|change|make|replace|swap|rewrite|rephrase|reword|shorten|lengthen|expand|summari[sz]e|translate"#
            + #"|remove|delete|drop|cut|capitali[sz]e|uppercase|lowercase|bulleti[sz]e|format|turn|convert|spell|put|move"#
            + #"|add|append|prepend|insert|keep\s+(?:it|this|that)"#
            + #"|(?:it|that|this|the\s+\w+)\s+(?:should|is\s+wrong|is\s+misspell?ed)|(?:it|that|this)(?:'s|\s+is))\b"#
            // Anywhere: a closing "please", a spelling, or an edit verb on the selection ("…, fix it").
            + #"|\bplease[.!?]?$|\b(?:spelled|spelt|capital|lowercase)\b|\b[a-z](?:[\s-][a-z]\b){2,}"#
            + #"|\b(?:fix|correct|change|rewrite|shorten)\s+(?:it|this|that)\b"#,
        options: .caseInsensitive)

    /// How an utterance over a selection reads (step 5): `.instruction` when it opens with an edit verb ("make this
    /// …", "can you fix …"), names a change ("X should be Y", `changeParts`), spells a word, or ends in "please";
    /// `.dictation` when it has none of those and four words or more; `.unclear` for anything shorter, which may be
    /// a new title or a bare correction.
    static func editIntent(_ utterance: String) -> EditIntent {
        let said = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        if changeParts(said) != nil
            || instructionCue.firstMatch(in: said, range: NSRange(location: 0, length: (said as NSString).length)) != nil { return .instruction }
        return SpeechMetrics.words(said).count >= 4 ? .dictation : .unclear
    }
}
