/// Fitting the outcome overlay's text to its line cap (#82, #184).
public enum OutcomeText {
    /// At most `limit` characters, keeping the start and end around a "…", cut between words when it can be (#82).
    public static func middle(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        let keep = limit - 1
        var head = text.prefix(keep - keep / 2), tail = text.suffix(keep / 2)
        if !text[head.endIndex].isWhitespace, let i = head.lastIndex(where: \.isWhitespace) { head = head[..<i] }
        if !text[text.index(before: tail.startIndex)].isWhitespace, let i = tail.firstIndex(where: \.isWhitespace) { tail = tail[i...] }
        return head + "…" + tail
    }

    /// The longest `middle` cut of `text` that `fits` (the overlay's line cap, #82); `text` itself when it fits.
    public static func fit(_ text: String, _ fits: (String) -> Bool) -> String {
        guard !fits(text) else { return text }
        var (lo, hi, best) = (1, text.count - 1, "…")
        while lo <= hi {
            let mid = (lo + hi) / 2, s = middle(text, limit: mid)
            if fits(s) { (best, lo) = (s, mid + 1) } else { hi = mid - 1 }
        }
        return best
    }

    /// Sentences of `text`, without the whitespace around them: each ends after a run of ".!?" (and a closing quote or
    /// bracket) followed by whitespace, or at a line break.
    public static func sentences(_ text: String) -> [Range<String.Index>] {
        var out: [Range<String.Index>] = [], start: String.Index?, end = text.startIndex
        for i in text.indices {
            let c = text[i]
            guard c.isWhitespace else {
                if start == nil { start = i }
                end = text.index(after: i)
                continue
            }
            guard let s = start else { continue }
            let last = text[text.index(before: end)]
            let stop = ".!?".contains(last)
                || "\"”')]".contains(last) && end > text.index(after: s) && ".!?".contains(text[text.index(end, offsetBy: -2)])
            if c.isNewline || stop { out.append(s..<end); start = nil }
        }
        if let s = start { out.append(s..<end) }
        return out
    }

    /// The parts of `text` to show when it's too long for the overlay (#184), whole sentences in order, `nil` for each
    /// run of sentences left out ("···", `joined`); `fits` says whether a choice fits. All of it if that fits. With
    /// `marks` (an edit's changes): the sentences that hold them, else nil. Without: from the start and the end
    /// alternately while they fit; nil when not even the first does.
    public static func fold(_ text: String, keeping marks: [Range<String.Index>],
                            fits: ([Range<String.Index>?]) -> Bool) -> [Range<String.Index>?]? {
        let all = sentences(text)
        guard let first = all.first, let last = all.last else { return nil }
        func pieces(_ keep: Set<Int>) -> [Range<String.Index>?] {
            var out: [Range<String.Index>?] = []
            for (i, r) in all.enumerated() {
                if !keep.contains(i) {
                    if out.last != .some(nil) { out.append(nil) }
                } else if keep.contains(i - 1), let prev = out.last, let p = prev {
                    out[out.count - 1] = p.lowerBound..<r.upperBound
                } else { out.append(r) }
            }
            return out
        }
        if fits([first.lowerBound..<last.upperBound]) { return [first.lowerBound..<last.upperBound] }
        if !marks.isEmpty {
            let keep = Set(all.indices.filter { i in marks.contains { $0.overlaps(all[i]) } })
            return fits(pieces(keep)) ? pieces(keep) : nil
        }
        var keep = Set<Int>()
        for k in 0..<all.count {
            let i = k % 2 == 0 ? k / 2 : all.count - 1 - k / 2
            guard fits(pieces(keep.union([i]))) else { break }
            keep.insert(i)
        }
        return keep.isEmpty ? nil : pieces(keep)
    }

    /// `fold`'s parts of `text` as shown: a gap is "···".
    public static func joined(_ text: String, _ pieces: [Range<String.Index>?]) -> String {
        pieces.map { $0.map { String(text[$0]) } ?? "···" }.joined(separator: " ")
    }
}
