import Foundation

/// A word PopTalk writes one way and the user types another (#199), applied by the postpass: `from` (PopTalk's form,
/// as written) becomes `to`. Learned by `WrittenWords` and `ConventionStore`, or pinned.
public struct WordPair: Equatable, Sendable {
    public let from: String, to: String
    public init(from: String, to: String) { (self.from, self.to) = (from, to) }
}

/// What the postpass applies to one dictation (#199): each rule with the form it writes, in order (user rules first),
/// then the word pairs. Built by `ConventionStore.conventions`; nil or empty in `Request` does nothing.
public struct ConventionSet: Sendable, Equatable {
    public let rules: [(rule: CompiledConventionRule, target: String)]
    public let words: [WordPair]

    public init(rules: [(rule: CompiledConventionRule, target: String)] = [], words: [WordPair] = []) {
        (self.rules, self.words) = (rules, words)
    }

    public var isEmpty: Bool { rules.isEmpty && words.isEmpty }

    public static func == (a: ConventionSet, b: ConventionSet) -> Bool {
        a.words == b.words && a.rules.map { "\($0.rule.rule.id)=\($0.target)" } == b.rules.map { "\($0.rule.rule.id)=\($0.target)" }
    }
}

/// One piece of convention evidence (#199): a rule's form (`key` is the rule's pool or id) or a word's typed form.
public struct ConventionObservation: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case rule(version: Int), word(wrote: String) }
    public let kind: Kind
    public let key: String
    public let form: String

    public init(_ kind: Kind, key: String, form: String) { (self.kind, self.key, self.form) = (kind, key, form) }
}

extension ConventionRuleSet {
    /// The rule forms that end `run` (text typed in one go, a word just finished; trailing whitespace ignored): at
    /// most one per rule, trying the text as is and then without up to 3 trailing punctuation marks, so "6pm." and
    /// "6 p.m.," both count while "$5.00" isn't also read as "$5".
    public func observations(endingAt run: String) -> [ConventionObservation] {
        var s = run
        while s.last?.isWhitespace == true { s.removeLast() }
        var candidates = [s]
        for _ in 0..<3 {
            guard let last = candidates.last?.last, ".,;:!?)\"'".contains(last) else { break }
            candidates.append(String(candidates.last!.dropLast()))
        }
        var out: [ConventionObservation] = []
        for rule in rules {
            for c in candidates {
                let r = NSRange(c.startIndex..., in: c)
                if let f = rule.forms.first(where: { $0.ending.firstMatch(in: c, range: r) != nil }) {
                    out.append(ConventionObservation(.rule(version: rule.rule.version), key: rule.key, form: f.id))
                    break
                }
            }
        }
        return out
    }

    /// Whether some rule's form reads `token` whole: word pairs leave such tokens to the rule.
    public func covers(_ token: String) -> Bool { rules.contains { $0.forms.contains { $0.isWhole(token) } } }

    /// Typed-fix evidence (#199, `TypedCorrection.changes`): a rule whose form in `old` (what PopTalk wrote) differs from
    /// its form in `new` (what the user typed over it), or a word whose normalized key stayed and whose spelling didn't.
    public func fixObservations(old: String, new: String) -> [ConventionObservation] {
        func forms(_ s: String) -> [String: Set<String>] {
            var d: [String: Set<String>] = [:]
            for rule in rules {
                for f in rule.forms where f.regex.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil { d[rule.key, default: []].insert(f.id) }
            }
            return d
        }
        let (a, b) = (forms(old), forms(new))
        var out: [ConventionObservation] = []
        for rule in rules where !out.contains(where: { $0.key == rule.key }) {
            guard let fa = a[rule.key], let fb = b[rule.key], fa != fb, let f = fb.subtracting(fa).first else { continue }
            out.append(ConventionObservation(.rule(version: rule.rule.version), key: rule.key, form: f))
        }
        let (o, n) = (WrittenWords.trim(old), WrittenWords.trim(new))
        if out.isEmpty, o != n, !o.isEmpty, o.split(separator: " ").count <= 2, n.split(separator: " ").count <= 2,
           WrittenWords.key(o) == WrittenWords.key(n), !covers(o), !covers(n), WrittenWords.isWordish(o) {
            out.append(ConventionObservation(.word(wrote: o), key: WrittenWords.key(o), form: n))
        }
        return out
    }
}

/// The words PopTalk wrote lately (#199), in memory only and lost at quit: dictation text is never persisted outside
/// history. Normalized key (`key`) → the form written; single words and adjacent pairs ("set up"), the newest
/// `capacity`. A word typed with the same key and another spelling is word-pair evidence (`observe`).
public struct WrittenWords: Sendable {
    public static let capacity = 2_000
    struct Entry: Sendable { var form: String, atStart: Bool, seq: Int }
    private(set) var entries: [String: Entry] = [:]
    private var seq = 0

    public init() {}

    /// Lowercased, with hyphens, dots and spaces stripped: "set up", "Set-up" and "setup" are one key.
    public static func key(_ s: String) -> String {
        s.lowercased().filter { $0 != "-" && $0 != "." && $0 != " " }
    }

    /// `s` without leading and trailing punctuation (inner hyphens and dots stay).
    static func trim(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters).union(.symbols))
    }

    /// Two or more letters, no digits (numbers are the rules' domain).
    static func isWordish(_ s: String) -> Bool { s.count(where: \.isLetter) >= 2 && !s.contains(where: \.isNumber) }

    /// The words of `text` that are word-pair candidates: (form, starts a sentence), plus adjacent pairs.
    static func tokens(_ text: String) -> [(form: String, atStart: Bool)] {
        var out: [(String, Bool)] = [], prev: (form: String, clean: Bool)?, start = true
        for raw in text.split(whereSeparator: \.isWhitespace) {
            let w = trim(String(raw))
            let atStart = start
            start = raw.last.map { ".!?".contains($0) } ?? false || raw.hasSuffix(".\"") || raw.hasSuffix("?\"")
            guard isWordish(w) else { prev = nil; continue }
            out.append((w, atStart))
            // A pair only when nothing but a space separates the words.
            if let p = prev, p.clean, String(raw).first.map({ $0.isLetter }) == true { out.append((p.form + " " + w, false)) }
            prev = (w, raw.last?.isLetter == true)
        }
        return out
    }

    /// Records what PopTalk inserted.
    public mutating func add(_ text: String) {
        for (form, atStart) in Self.tokens(text) {
            seq += 1
            let k = Self.key(form)
            // A capital that only starts a sentence says nothing about the word: keep a mid-sentence form if known.
            if atStart, let e = entries[k], !e.atStart { entries[k]!.seq = seq; continue }
            entries[k] = Entry(form: form, atStart: atStart, seq: seq)
        }
        if entries.count > Self.capacity {
            for (k, _) in entries.sorted(by: { $0.value.seq < $1.value.seq }).prefix(entries.count - Self.capacity) { entries[k] = nil }
        }
    }

    /// Word-pair evidence from `typed` (one word, or two words with a space): what PopTalk wrote for its key, and the
    /// typed form. Nil when PopTalk hasn't written the key lately, or the difference is only a capital where either
    /// form starts a sentence or is all caps. The same form as PopTalk's is returned too: agreement counts once a
    /// pair is known (`ConventionStore.observeWord`).
    public func observe(_ typed: String, atStart: Bool) -> ConventionObservation? {
        let t = Self.trim(typed)
        guard Self.isWordish(t), let e = entries[Self.key(t)] else { return nil }
        if t != e.form, t == t.uppercased(), e.form != e.form.uppercased() { return nil }  // shouting, not a spelling
        if t != e.form, t.lowercased() == e.form.lowercased() {
            let caps = t == t.uppercased() || e.form == e.form.uppercased()
            if atStart || e.atStart || caps { return nil }
        }
        if e.atStart, t != e.form, t.lowercased() != e.form.lowercased() { return nil }  // only seen capitalized at a start
        return ConventionObservation(.word(wrote: e.form), key: Self.key(t), form: t)
    }

    /// Word-pair evidence for the run of typed text ending at a word end: its last word and its last two words.
    public func observations(endingAt run: String) -> [ConventionObservation] {
        let toks = run.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let last = toks.last else { return [] }
        let before = toks.dropLast().last
        let atStart = before.map { b in b.last.map { ".!?".contains($0) } ?? false } ?? true
        var out = observe(last, atStart: atStart).map { [$0] } ?? []
        if let before, before.last?.isLetter == true, let o = observe(Self.trim(before) + " " + Self.trim(last), atStart: false) { out.append(o) }
        return out
    }
}

extension Pipeline {
    /// The postpass (#199): rewrites tokens the conventions cover into the user's forms. Last on a dictation's text
    /// (before `fitToCursor`), on raw fallbacks too; never on Shift-raw inserts or edits. One pass over the text as
    /// given: a rewritten span isn't rewritten again; earlier rules win overlaps, word pairs come last. Skipped:
    /// URLs, email addresses, anything with a slash or backslash (paths), code spans, `keep` terms (saved vocabulary
    /// and screen terms), and tokens glued to letters or digits. A capital starting a sentence stays; a period that
    /// ended the sentence stays when "p.m." becomes "pm"; a period isn't doubled. Returns the text and the rewrites.
    /// `deadline`: seconds after which it gives up and changes nothing (`NSRegularExpression` has no timeout; a user
    /// rule's regex could still be slow on some text); the count is then -1.
    public static func applyConventions(_ text: String, _ set: ConventionSet, keep: [String] = [],
                                        deadline: TimeInterval = 0.05) -> (text: String, count: Int) {
        guard !set.isEmpty, !text.isEmpty else { return (text, 0) }
        let end = Date().addingTimeInterval(deadline)
        let ns = text as NSString, all = NSRange(location: 0, length: ns.length)
        var blocked = conventionSkipZones.flatMap { $0.matches(in: text, range: all).map(\.range) }
        for term in keep where term.count >= 2 {
            let re = try? NSRegularExpression(pattern: #"(?<![\p{L}\p{N}])"# + NSRegularExpression.escapedPattern(for: term) + #"(?![\p{L}\p{N}])"#,
                                              options: .caseInsensitive)
            blocked += re?.matches(in: text, range: all).map(\.range) ?? []
        }
        func free(_ r: NSRange) -> Bool { !blocked.contains { NSIntersectionRange($0, r).length > 0 } }
        var edits: [(range: NSRange, text: String)] = []
        func take(_ r: NSRange, _ source: String, _ out: String) {
            guard free(r), out != source else { return }
            var out = out
            let start = isSentenceStart(ns, at: r.location)
            if start, source.first?.isUppercase == true, let f = out.first, f.isLowercase { out = f.uppercased() + out.dropFirst() }
            let next = r.location + r.length < ns.length ? ns.substring(with: NSRange(location: r.location + r.length, length: 1)) : ""
            if source.hasSuffix("."), !out.hasSuffix("."), endsSentence(ns, after: r.location + r.length) { out += "." }
            if out.hasSuffix("."), next == "." { out.removeLast() }
            edits.append((r, out))
            blocked.append(r)
        }
        for (rule, target) in set.rules {
            guard let to = rule.form(target), to.template != nil else { continue }
            for from in rule.forms where from.id != target && from.form.rewriteFrom != false {
                guard Date() < end else { return (text, -1) }
                for m in from.regex.matches(in: text, range: all) {
                    guard let out = to.render(from.groups(m, in: text)) else { continue }
                    take(m.range, ns.substring(with: m.range), out)
                }
            }
        }
        for pair in set.words where !pair.from.isEmpty {
            guard Date() < end else { return (text, -1) }
            var forms = [pair.from]
            if let f = pair.from.first, f.isLowercase { forms.append(f.uppercased() + pair.from.dropFirst()) }
            for form in forms {
                let re = try? NSRegularExpression(pattern: #"(?<![\p{L}\p{N}\-.])"# + NSRegularExpression.escapedPattern(for: form) + #"(?![\p{L}\p{N}]|[-.][\p{L}\p{N}])"#)
                for m in re?.matches(in: text, range: all) ?? [] {
                    let source = ns.substring(with: m.range)
                    // The capitalized form only where it starts a sentence (it's the same word there).
                    if form != pair.from, !isSentenceStart(ns, at: m.range.location) { continue }
                    take(m.range, source, pair.to)
                }
            }
        }
        var out = text
        for e in edits.sorted(by: { $0.range.location > $1.range.location }) {
            out = (out as NSString).replacingCharacters(in: e.range, with: e.text)
        }
        return (out, edits.count)
    }

    nonisolated(unsafe) private static let conventionSkipZones: [NSRegularExpression] = [
        #"\b(?:https?://|www\.)\S+"#,
        #"[\w.+-]+@[\w-]+(?:\.[\w-]+)+"#,
        #"\S*[/\\]\S*"#,
        "```[\\s\\S]*?(?:```|\\z)",
        "`[^`\\n]*`",
    ].map { try! NSRegularExpression(pattern: $0) }

    /// Position `i` starts the text or a sentence: only whitespace (or opening quotes) since a ".", "!", "?" or a newline.
    static func isSentenceStart(_ ns: NSString, at i: Int) -> Bool {
        var j = i - 1
        while j >= 0, let c = Character(utf16: ns.character(at: j)), c == " " || c == "\t" || c == "\"" || c == "(" { j -= 1 }
        guard j >= 0, let c = Character(utf16: ns.character(at: j)) else { return true }
        return ".!?\n".contains(c)
    }

    /// The text ends at `i` (closing quotes and brackets aside), or a newline or a capitalized word follows.
    static func endsSentence(_ ns: NSString, after i: Int) -> Bool {
        let rest = ns.substring(from: i).drop { "\"')]".contains($0) }
        guard let f = rest.first else { return true }
        if f.isNewline { return true }
        let word = rest.drop(while: { $0 == " " || $0 == "\t" })
        return f.isWhitespace && word.first?.isUppercase == true
    }
}

private extension Character {
    init?(utf16 u: unichar) { guard let s = Unicode.Scalar(u) else { return nil }; self.init(s) }
}

/// What was typed since the caret last jumped (#199), for matching conventions at each word end: at most `limit`
/// characters, in memory only, never logged.
public struct TypingRun: Sendable {
    public static let limit = 64
    public private(set) var text = ""

    public init() {}

    public mutating func reset() { text = "" }
    public mutating func backspace() { if !text.isEmpty { text.removeLast() } }

    /// Appends a keystroke's characters; returns the run when they end a word (whitespace after anything else). A
    /// control or function-key character (arrows, Home, Tab, Escape) moves the caret or focus: the run starts over.
    public mutating func type(_ s: String) -> String? {
        var ended: String?
        for c in s {
            if c != "\n", c != " ", c.unicodeScalars.contains(where: {
                [.control, .privateUse].contains($0.properties.generalCategory) }) {
                reset(); return nil
            }
            if c.isWhitespace, let last = text.last, !last.isWhitespace { ended = text + String(c) }
            text.append(c)
        }
        if text.count > Self.limit { text = String(text.suffix(Self.limit)) }
        return ended
    }
}
