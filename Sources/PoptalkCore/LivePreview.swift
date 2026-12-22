import Foundation

/// Speculative cleanup while the key is held (#43): at each pause the pipeline runs on the transcript so far, and the
/// overlay shows the result under the raw transcript. Nothing is applied before release; a run whose input matches
/// the final transcript is inserted at release instead of running again.
public enum LivePreview {
    /// Set around a speculative pipeline run: MLX reuses stored prefixes for it but neither stores new ones nor counts
    /// it as a recent prompt, so a growing transcript can't fill the cache with near-duplicates (`PrefixCache`).
    @TaskLocal public static var speculative = false

    /// "Live cleanup preview", default on; read per key press.
    public static let key = "liveCleanupPreview"
    public static func enabled(_ d: UserDefaults) -> Bool { d.object(forKey: key) as? Bool ?? true }

    /// The recording footer once Shift is seen (#131): the raw cue, then any other note ("Editing the last insert").
    /// The degraded mode's "raw — model loading" says the same thing, so the cue replaces it (as it does itself).
    public static func rawNote(_ note: String?) -> String {
        let cue = "Raw — no cleanup"
        guard let note, !note.lowercased().hasPrefix("raw") else { return cue }
        return "\(cue) · \(note)"
    }

    /// What the recording footer says about raw (#131): the cue once Shift is seen; otherwise a "⇧ hold for raw" hint
    /// until `rawHintLimit` raw dictations (`rawHintKey`), and never while degraded, which is raw already.
    /// `always`: "Always show key hints" (`alwaysHintsKey`, #223), which ignores the limit.
    public enum RawCue: Equatable { case none, hint, cue }
    public static let rawHintKey = "rawHintUses"
    /// Re-says counted for the "⌘ say it again" keycap (#223), which stops at `rawHintLimit` too.
    public static let resayHintKey = "resayHintUses"
    /// "Always show key hints" (#223), default off: the ⇧ and ⌘ keycaps show whenever they apply, past their limits.
    public static let alwaysHintsKey = "alwaysShowKeyHints"
    public static let rawHintLimit = 3
    public static func rawCue(shifted: Bool, uses: Int, degraded: Bool, always: Bool) -> RawCue {
        shifted ? .cue : !degraded && (always || uses < rawHintLimit) ? .hint : .none
    }
    /// The "⌘ say it again" keycap (#223): while the hold has a target (`Resay.target`) and Command isn't down (the
    /// note says "Saying it again" then), until `rawHintLimit` re-says (`resayHintKey`) unless `always`. Degraded
    /// mode re-says too, raw, so it shows there.
    public static func resayHint(target: Bool, commanded: Bool, uses: Int, always: Bool) -> Bool {
        target && !commanded && (always || uses < rawHintLimit)
    }

    /// Seconds between live previews of a recording `seconds` long (#238): each re-transcribes all of it, so a long
    /// hands-free one previews less often (2 s at 2 minutes, 10 s at 10), keeping the total work linear.
    public static func interval(seconds: Double) -> Double { max(0.5, seconds / 60) }

    /// Edits preview only from this many words: shorter ones ("make this", "translate") are mostly unfinished and
    /// plan the wrong action, while short complete ones ("make it formal", "fix the typo") have three.
    public static let minEditWords = 3

    /// Run on `text` when it has new words since the last run and the speaker paused: a quiet tail, or no change
    /// since the previous tick (`previous`) for speakers whose room never goes quiet.
    public static func shouldRun(_ text: String, lastRun: String?, previous: String?, paused: Bool, edit: Bool) -> Bool {
        guard text != lastRun, paused || text == previous else { return false }
        return !edit || text.split(whereSeparator: \.isWhitespace).count >= minEditWords
    }

    /// The last `seconds` of 16 kHz audio are quiet: RMS under the silence floor or a quarter of the whole recording's.
    /// ponytail: relative energy threshold; a VAD if noisy rooms never read as paused (the unchanged-text rule covers them).
    public static func paused(_ samples: [Float], seconds: Double = 0.3) -> Bool {
        let n = Int(16_000 * seconds)
        guard samples.count >= n else { return false }
        return rms(samples.suffix(n)) < max(0.003, 0.25 * rms(samples[...]))
    }

    private static func rms(_ s: ArraySlice<Float>) -> Float { (s.reduce(0) { $0 + $1 * $1 } / Float(s.count)).squareRoot() }

    /// The final request is what the speculative run saw: same selection and screen, and the same transcript, or
    /// (#175) one heard again from the same words: the run heard `samples` up to `heard`, and no 0.3 s of the rest is
    /// louder than `paused` allows. Release re-decodes the whole hold, which can change a word or a stop without a
    /// word said since; the preview the speaker waited on is then the one to apply, not a fresh run on the re-decode.
    /// `picked`: a Best-of pick (#164) chose another recognizer's hearing than the default's, which previews use: a
    /// different hearing on purpose, so only an exact match counts. (The pick runs for dictations only, not edits.)
    public static func sameInput(_ ran: Request, _ final: Request, heard: Int? = nil, of samples: [Float] = [],
                                 picked: Bool = false) -> Bool {
        guard ran.selection == final.selection, ran.context == final.context, ran.cleanup == final.cleanup,
              ran.format == final.format, ran.conventions == final.conventions else { return false }
        if ran.transcript == final.transcript { return true }
        guard !picked, let heard, heard <= samples.count else { return false }
        let floor = max(0.003, 0.25 * rms(samples[...]))
        return stride(from: heard, to: samples.count, by: 4_800).allSatisfy { rms(samples[$0 ..< min($0 + 4_800, samples.count)]) < floor }
    }

    /// A finished speculative result fit to insert as is; nil (cancelled), errors, "remember" edits (only the final run
    /// saves vocabulary) and raw inserts without a reject run again.
    public static func reusable(_ r: PipelineResult?) -> PipelineResult? {
        // #170: like a failed cleanup, a failed format call may succeed on a second try.
        guard let r, !r.degraded, r.remembered == nil, r.format?.failed != true else { return nil }
        switch r.outcome {
        case .error: return nil
        // A failed or timed-out cleanup (e.g. while the GPU was busy) may succeed on a second try. A guard's reject
        // (#147) would only reject again at temperature 0, `length`'s the slowest, so it is reused.
        case .insert(_, "Dictated (raw)") where r.rejectedBy == nil: return nil
        default: return r
        }
    }

    /// What the overlay shows of a speculative result: an edit's planned action ("Correct →"), the text, and in it the
    /// new or changed words (`marks`) and, for an edit that keeps most words, the old words struck through (`struck`).
    public struct Shown: Equatable, Sendable {
        public var act: String?
        public var text: String
        public var marks: [Range<String.Index>]
        public var struck: [Range<String.Index>] = []
    }

    /// Nil for an error: the overlay keeps the raw transcript alone.
    public static func shown(_ r: PipelineResult, input: String, selection: String?) -> Shown? {
        func edit(_ act: String, _ text: String) -> Shown {
            let d = WordDiff.inline(selection ?? "", text)
            // A rewrite, a translation: striking most of it through says nothing.
            return d.mostlyKept ? Shown(act: act, text: d.text, marks: d.added, struck: d.removed) : Shown(act: act, text: text, marks: [])
        }
        switch r.outcome {
        case .insert(let s, _):
            let text = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return Shown(act: nil, text: text, marks: WordDiff.changes(input, text).added)
        case .replaceSelection(let s, let label):
            let verb = ["Corrected": "Correct", "Replaced": "Replace", "Edited": "Edit"][label] ?? label
            return edit(verb + " →", s)
        case .insertBefore(let s): return edit("Insert before →", s + (selection ?? ""))
        case .insertAfter(let s): return edit("Insert after →", (selection ?? "") + s)
        case .nothing: return Shown(act: "No change", text: "", marks: [])
        case .error: return nil
        }
    }

    /// The light sweeping across a newly corrected word (iOS 27's): once per press per word, keyed by its text since
    /// every partial moves it. The overlay rebuilds on each partial, so a sweep carries on from when it started.
    public struct Sparkles: Sendable {
        public static let duration = 0.7, stagger = 0.08
        private var started: [String: Double] = [:]
        public init() {}

        /// `marks` (ranges in `text`) whose sweep hasn't ended at `now`, with when it starts; words new at `now` start
        /// then, `stagger` apart.
        public mutating func sweeping(_ marks: [NSRange], in text: String, now: Double) -> [(range: NSRange, start: Double)] {
            let ns = text as NSString
            var fresh = 0.0
            return marks.compactMap { r in
                let word = ns.substring(with: r)
                if started[word] == nil { started[word] = now + fresh * Self.stagger; fresh += 1 }
                let start = started[word]!
                return now < start + Self.duration ? (r, start) : nil
            }
        }
    }
}

/// `WordDiff.inline`: the old and new words of an edit in one text.
public struct InlineDiff: Equatable, Sendable {
    public var text: String
    public var removed: [Range<String.Index>]
    public var added: [Range<String.Index>]
    public var mostlyKept: Bool
}

/// Word-level diff for the live preview (#43): what a cleanup changed, ignoring punctuation and a sentence's capital.
public enum WordDiff {
    /// Ranges of the words in `old` the new text dropped or changed, and of the words in `new` that are new or changed.
    public static func changes(_ old: String, _ new: String) -> (removed: [Range<String.Index>], added: [Range<String.Index>]) {
        let a = tokens(old), b = tokens(new)
        var removed: [Range<String.Index>] = [], added: [Range<String.Index>] = []
        for op in align(a, b, removedFirst: false) {
            switch op {
            case .keep: break
            case .remove(let i): removed.append(a[i].range)
            case .add(let j): added.append(b[j].range)
            }
        }
        return (removed, added)
    }

    /// `new` with the words of `old` it dropped put back in front of what replaced them (#184): an edit's outcome
    /// strikes `removed` through and marks `added`, both ranges in `text`. Punctuation and a sentence's capital alone
    /// are no change; kept words are spelled as in `new`. `mostlyKept`: at least half the words of the longer text
    /// are kept, else the overlay shows before and after instead.
    public static func inline(_ old: String, _ new: String) -> InlineDiff {
        let a = tokens(old, all: true), b = tokens(new, all: true)
        var text = "", removed: [Range<Int>] = [], added: [Range<Int>] = [], kept = 0
        func put(_ s: String, _ t: Token, _ marks: inout [Range<Int>]?) {
            let gap = text.isEmpty ? "" : s[..<t.range.lowerBound].reversed().prefix(while: \.isWhitespace).contains(where: \.isNewline) ? "\n" : " "
            let at = text.count + gap.count
            text += gap + s[t.range]
            guard marks != nil else { return }
            // A run of removed (or added) words is one mark.
            if let last = marks!.last, last.upperBound == at - gap.count { marks![marks!.count - 1] = last.lowerBound..<text.count }
            else { marks!.append(at..<text.count) }
        }
        var none: [Range<Int>]? = nil, r: [Range<Int>]? = [], d: [Range<Int>]? = []
        for op in align(a, b, removedFirst: true) {
            switch op {
            case .keep(_, let j): put(new, b[j], &none); kept += 1
            case .remove(let i): put(old, a[i], &r)
            case .add(let j): put(new, b[j], &d)
            }
        }
        (removed, added) = (r!, d!)
        func range(_ x: Range<Int>) -> Range<String.Index> { text.index(text.startIndex, offsetBy: x.lowerBound)..<text.index(text.startIndex, offsetBy: x.upperBound) }
        let words = max(tokens(old).count, tokens(new).count)
        return InlineDiff(text: text, removed: removed.map(range), added: added.map(range), mostlyKept: words > 0 && kept * 2 >= words)
    }

    /// The words of `new` that are words of `old` within `ranges`, kept by the change from `old` to `new`.
    public static func carry(_ ranges: [Range<String.Index>], from old: String, to new: String) -> [Range<String.Index>] {
        let a = tokens(old), b = tokens(new)
        return align(a, b, removedFirst: false).compactMap {
            guard case .keep(let i, let j) = $0, ranges.contains(where: { $0.overlaps(a[i].range) }) else { return nil }
            return b[j].range
        }
    }

    enum Op: Equatable { case keep(Int, Int), remove(Int), add(Int) }

    /// The longest common subsequence of `a` and `b` under `same`, as a walk through both; at a change, `removedFirst`
    /// puts the words of `a` before those of `b`.
    /// ponytail: O(n·m) LCS; fine for a dictation's few hundred words.
    static func align(_ a: [Token], _ b: [Token], removedFirst: Bool, same: (Token, Token) -> Bool = same) -> [Op] {
        var lcs = [[Int]](repeating: [Int](repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in a.indices.reversed() {
            for j in b.indices.reversed() {
                lcs[i][j] = same(a[i], b[j]) ? lcs[i + 1][j + 1] + 1 : max(lcs[i + 1][j], lcs[i][j + 1])
            }
        }
        var (i, j, ops) = (0, 0, [Op]())
        while i < a.count || j < b.count {
            if i < a.count, j < b.count, same(a[i], b[j]) { ops.append(.keep(i, j)); i += 1; j += 1 }
            else if j == b.count || i < a.count && (removedFirst ? lcs[i + 1][j] >= lcs[i][j + 1] : lcs[i + 1][j] > lcs[i][j + 1]) {
                ops.append(.remove(i)); i += 1
            } else { ops.append(.add(j)); j += 1 }
        }
        return ops
    }

    struct Token { let range: Range<String.Index>; let key: String; let sentenceStart: Bool }

    /// Whitespace-separated words, keyed by their letters and digits; punctuation-only tokens are left out, or with
    /// `all` keyed by themselves.
    static func tokens(_ s: String, all: Bool = false) -> [Token] {
        var out: [Token] = [], start = true
        for m in s.matches(of: /\S+/) {
            let key = String(m.output.filter { $0.isLetter || $0.isNumber })
            if !key.isEmpty || all { out.append(Token(range: m.range, key: key.isEmpty ? String(m.output) : key, sentenceStart: start)) }
            start = m.output.last.map { ".!?:".contains($0) } ?? false || (key.isEmpty && start)
        }
        return out
    }

    /// Equal words, or the same word with only its first letter's case changed at a sentence start.
    static func same(_ a: Token, _ b: Token) -> Bool {
        if a.key == b.key { return true }
        guard a.sentenceStart || b.sentenceStart, a.key.dropFirst() == b.key.dropFirst() else { return false }
        return a.key.prefix(1).lowercased() == b.key.prefix(1).lowercased()
    }
}
