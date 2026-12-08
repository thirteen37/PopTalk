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
    /// The prepass executes it in code today (as its own punctuated unit); otherwise the cleanup model is left to.
    public var executed: Bool
    /// A correction cue the v7 training data's prepass knew (`Pipeline.correctionCues`, #106, #150).
    public var trained = false

    init(_ phrase: String, _ kind: Kind, _ act: Act, executed: Bool = false, trained: Bool = false) {
        (self.phrase, self.kind, self.act, self.executed, self.trained) = (phrase, kind, act, executed, trained)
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
        Command("question mark", .layout, .question),
        Command("exclamation mark", .layout, .exclamation),
        Command("exclamation point", .layout, .exclamation),
        Command("period", .layout, .period),
        Command("full stop", .layout, .period),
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
                let step = kind == .layout ? "spokenFormatting" : kind == .cancel ? "spokenCancel" : "correctedSmall"
                if steps.contains(step) { c.executed[kind, default: 0] += 1 }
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
        if changed.contains("correctedSmall") { tags.append(Tag(range: nil, kind: .correction, act: .correction, executed: true)) }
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
