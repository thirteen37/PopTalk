import Foundation

/// A history lexicon term (#206): its latest spelling, when last used, and in how many dictations or typed fixes.
public struct LexiconTerm: Equatable, Sendable {
    public var text: String
    public var lastUsed: Date
    public var count: Int
}

/// Names and jargon the user has used before (#206), derived from the opt-in history and held in memory only:
/// `terms(in:)` of each inserted dictation and voice correction that was never undone, redictated, corrected or
/// typed over, plus each typed fix's text (the latest per dictation). `HistoryStore` feeds it every line it writes,
/// and rebuilds it from the files at launch (`loadLexicon`). Nothing of it is stored.
public final class HistoryLexicon: @unchecked Sendable {
    private struct Line: Decodable {
        var type: String, id: UUID, at: Date
        var action: String?, outcome: String?, selection: String?, text: String?
    }
    private struct Use { var at: Date; var terms: [String] }

    private let lock = NSLock()
    private var said: [UUID: Use] = [:], fixed: [UUID: Use] = [:], flags: Set<UUID> = []

    public init() {}

    /// Replaces the lexicon with one built from `lines` (history JSONL lines, any order of requests and events).
    public func load(_ lines: [Data]) {
        clear()
        lines.forEach(add)
    }

    public func clear() { lock.withLock { (said, fixed, flags) = ([:], [:], []) } }

    /// Takes in one history line; anything that isn't a request or event it uses is ignored.
    public func add(_ data: Data) {
        guard let l = try? HistoryStore.decoder.decode(Line.self, from: data) else { return }
        switch l.type {
        case "request":
            let dictated = l.action == "insert" && (l.selection ?? "").isEmpty
            guard dictated || l.outcome?.hasPrefix("Corrected") == true, let text = l.text else { return }
            let terms = Self.terms(in: text)
            lock.withLock { said[l.id] = Use(at: l.at, terms: terms) }
        case "typedCorrection":
            let terms = l.text.map(Self.terms) ?? []
            lock.withLock {
                flags.insert(l.id)
                if fixed[l.id].map({ $0.at <= l.at }) ?? true { fixed[l.id] = Use(at: l.at, terms: terms) }
            }
        case "undo", "correction", "redictation":
            _ = lock.withLock { flags.insert(l.id) }
        default: return
        }
    }

    /// Whether request `id` was undone, corrected, redictated or typed over.
    public func flagged(_ id: UUID) -> Bool { lock.withLock { flags.contains(id) } }

    /// Every term, the most used and recent first: uses weighed down by a week of age.
    public func terms(at now: Date = Date()) -> [LexiconTerm] {
        let uses = lock.withLock { said.filter { !flags.contains($0.key) }.map(\.value) + fixed.values }
        var by: [String: LexiconTerm] = [:]
        for u in uses.sorted(by: { $0.at < $1.at }) {
            for t in u.terms {
                let n = by[t.lowercased()]?.count ?? 0
                by[t.lowercased()] = LexiconTerm(text: t, lastUsed: u.at, count: n + 1)
            }
        }
        // ponytail: hand-tuned recency weight; it only orders ties among picks (`Pipeline.lexiconPicks`).
        func score(_ t: LexiconTerm) -> Double { Double(t.count) / (1 + max(0, now.timeIntervalSince(t.lastUsed)) / 604_800) }
        return by.values.sorted { (score($0), $0.lastUsed, $1.text) > (score($1), $1.lastUsed, $0.text) }
    }

    /// The terms of `text` a lexicon keeps: `TermExtractor`'s, possessives as the name, without numbers, and without a
    /// single dictionary word ("Thanks" opening a line). Mixed-case, all-caps and multi-word terms stay even when every
    /// word is a dictionary word ("Harbor View", "ACE"); a phrase with a name loses its leading dictionary words
    /// ("Ask Velmora" → "Velmora"), and single letters at its ends ("Should I" → "Should", then left out).
    static func terms(in text: String) -> [String] {
        var seen = Set<String>()
        return TermExtractor.terms(from: text, limit: .max).compactMap { t -> String? in
            var words = t.text.replacing(/['’]s$/, with: "").split(separator: " ").map(String.init)
            while words.count > 1, words.last!.count == 1 { words.removeLast() }
            while words.count > 1, words.first!.count == 1 { words.removeFirst() }
            let t = words.joined(separator: " ")
            // A contraction opening a line ("I'm", "Don't") isn't a name; "O'Brien" is.
            guard !Pipeline.isNumberPhrase(t), t.wholeMatch(of: /.*['’](m|ll|ve|d|t|re)/.ignoresCase()) == nil else { return nil }
            let common = words.map(Pipeline.isCommonWord)
            if common.contains(false) { return words.drop { Pipeline.isCommonWord($0) }.joined(separator: " ") }
            let mixed = zip(t, t.dropFirst()).contains { $0.isLowercase && $1.isUppercase }
            let caps = t.count >= 2 && t.allSatisfy { !$0.isLowercase }
            return words.count > 1 || mixed || caps ? t : nil
        }.filter { seen.insert($0.lowercased()).inserted }
    }
}

extension Pipeline {
    /// The most lexicon terms one dictation's prompt lists (#206).
    public static let lexiconCap = 5
    /// How close a run must spell or sound to a lexicon term (`spelled`, no consonant skeletons) to list it (#206).
    public static let lexiconMinScore = 0.75

    /// The `lexicon` terms (#206) this dictation's prompt lists after saved vocabulary: those `termShortlist` finds a
    /// near miss of in `transcript` (a run of 1–3 words spelled or sounding at least 0.75 like the term or one of its
    /// names, not already spelled right), at most `lexiconCap`, the closest first. Not `saved` ones (case-insensitive),
    /// and not a phrase of only dictionary words heard right but for case ("harbor view" for "Harbor View"): a casing
    /// fix, not a misheard name (a possessive "'s" heard counts as the name). A term of 5 letters or fewer needs the
    /// same letters ("Mac OS" for "macOS", not "makes"). The rest of the lexicon never reaches the model: a term near
    /// nothing said can only be a false swap.
    public static func lexiconPicks(_ transcript: String, lexicon: [String], saved: [String],
                                    minScore: Double = lexiconMinScore) -> [String] {
        let known = Set(saved.map { $0.lowercased() })
        let terms = lexicon.filter { !known.contains($0.lowercased()) }
        guard !terms.isEmpty else { return [] }
        func squash(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }
        // A candidate's `term` is a lexicon term or a name in one ("Okafor" of "Brindelle Okafor").
        var owner: [String: String] = [:]
        for t in terms where t.contains(" ") {
            for w in t.split(separator: " ").map(String.init) where !isCommonWord(w) { owner[w] = owner[w] ?? t }
        }
        for t in terms { owner[t] = t }
        var out: [String] = []
        let scored = termShortlist(transcript, terms: terms).map { c in
            let heard = squash(c.heard.replacing(/['’]s$/, with: ""))
            return (c, heard, spelled(heard, squash(c.term)))
        }
        for (c, heard, score) in scored.sorted(by: { $0.2 > $1.2 }) where score >= minScore {
            guard let t = owner[c.term], !out.contains(t), score == 1 || squash(c.term).count > 5,
                  !(isDictionaryPhrase(t) && heard == squash(t)) else { continue }
            out.append(t)
            if out.count == lexiconCap { break }
        }
        return out
    }
}
