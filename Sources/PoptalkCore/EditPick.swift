import Foundation

/// Which recognizer's hearing of an edit to use. The word an edit is about is usually one the default recognizer
/// misheard, so it mishears it again; the selection says which hearing makes sense. No model.
public enum EditPick {
    /// The index in `hearings` (the default recognizer's first) of the one that fits `selection` best. In order: a
    /// "change X to Y" with X there as said, one whose X sounds like a word there, one that gives an offer; else the
    /// default. X and Y heard alike never count as the first. Among several that fit, the Y most of them heard; ties go
    /// to the earlier recognizer. A word the default heard spelled out stays: the others can mishear a letter, and the
    /// selection can't tell.
    public static func pick(_ hearings: [String], selection: String) -> Int {
        // Most heard nothing: a word one of them makes of near silence must not replace the selection.
        if let nothing = hearings.firstIndex(where: Pipeline.isBlank), 2 * hearings.count(where: Pipeline.isBlank) > hearings.count { return nothing }
        let said = hearings.map { Pipeline.editSaid($0, selection: selection) }
        // Two letters may be the old word split ("Q A"), so those are still compared.
        if let word = Pipeline.spelledOut(said[0], selection: selection), word.count > 2 { return 0 }
        let squash = { (s: String) in s.lowercased().filter { $0.isLetter || $0.isNumber } }
        let changes = said.map { Pipeline.spokenChange($0) }
        // Only the capitals: "change Pdf to capital P, capital D, capital F" over "Pdf".
        if let caps = said.indices.first(where: { i in changes[i].map { Pipeline.recasesAbbreviation($0.x, to: $0.y, in: selection) } ?? false }) { return caps }
        var fits = said.indices.filter { i in
            changes[i].map { !squash($0.y).isEmpty && squash($0.x) != squash($0.y) && Pipeline.occurrences(of: $0.x, in: selection) > 0 } ?? false
        }
        // One that says how to write the word ("P D and all caps") gives way to one that could be read.
        let read = fits.filter { !Pipeline.saysCapitals(changes[$0]!.y) }
        if !read.isEmpty { fits = read }
        if !fits.isEmpty {
            let votes = Dictionary(fits.map { (squash(changes[$0]!.y), 1) }, uniquingKeysWith: +)
            let most = votes.values.max()!
            return fits.first { votes[squash(changes[$0]!.y)] == most }!
        }
        // The default lost only a small word: "change period question mark" for "change period to question mark".
        if changes[0] == nil, let whole = said.indices.first(where: { changes[$0] != nil && lostOneWord(said[0], of: said[$0]) }) { return whole }
        // Not when only the default heard no change: then these are guesses about something else said. When the others
        // all heard one, "change" is what the default misheard.
        guard changes[0] != nil || changes.count > 2 && !changes.dropFirst().contains(where: { $0 == nil }) else { return 0 }
        return said.indices.first { Pipeline.changeBySound(said[$0], selection: selection) != nil }
            ?? said.indices.first { Pipeline.nearestChange(said[$0], selection: selection) != nil }
            ?? changes.firstIndex { $0 != nil } ?? 0
    }

    /// Whether `s` is `whole` without its "to", "with", "into" or "for".
    private static func lostOneWord(_ s: String, of whole: String) -> Bool {
        let (short, long) = (SpeechMetrics.words(s), SpeechMetrics.words(whole))
        return long.count == short.count + 1 && long.indices.contains { i in
            ["to", "with", "into", "for"].contains(long[i]) && Array(long[..<i] + long[(i + 1)...]) == short
        }
    }

    /// `pick` with its new words `settled`, as the hypothesis pick reports its own. `raw`: the hearings without the
    /// boost; `terms`: saved, learned and boosted.
    public static func picked(_ hearings: [String], raw: [String] = [], selection: String, terms: [VocabTerm] = [], context: ScreenSnapshot = ScreenSnapshot()) -> HypPicked {
        let start = Date(), index = pick(hearings, selection: selection)
        let text = settled(hearings[index], boosted: hearings, raw: raw, selection: selection, terms: terms, screen: context.text + "\n" + context.ocrText)
        return HypPicked(text: text, index: index, candidates: hearings.count,
                         distinct: HypPick.candidates(hearings[0], alternates: Array(hearings.dropFirst())).count,
                         seconds: Date().timeIntervalSince(start))
    }
}
