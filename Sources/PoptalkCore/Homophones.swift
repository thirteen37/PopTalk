import Foundation

/// Words said the same but written differently ("sync", "sink"), so the recognizer can't tell which was meant.
enum Homophones {
    private static let table: [String: [String]] = Dictionary(uniqueKeysWithValues: list.split(separator: "\n").map {
        let words = $0.split(separator: " ").map(String.init)
        return (words[0], Array(words.dropFirst()))
    })

    /// The words said as `word` is, commonest first; none for more than one word.
    static func of(_ word: String) -> [String] {
        let words = SpeechMetrics.words(word)
        return words.count == 1 ? table[words[0]] ?? [] : []
    }
}

extension Pipeline {
    /// "change X to Y" where the two may be homophones, which the recognizer writes alike. A word of the selection said
    /// as X but written otherwise is the one meant ("change right to right" over "write", "change write to left" over
    /// "right"). Without one, a Y that's X or its homophone is the word to change, not the word wanted: "change sync to
    /// sync" over "sync" asks for the other one, the commonest first. Only ever offered. Nil when X is there as another
    /// word than Y, or the word to change is there more than once.
    static func homophoneChange(_ utterance: String, selection: String) -> NearestChange? {
        guard let (x, y) = spokenChange(utterance), isPlainWords(y) else { return nil }
        let alike = Homophones.of(x), key = { SpeechMetrics.words($0).joined(separator: " ") }
        let same = key(x) == key(y)
        guard !alike.isEmpty, same || occurrences(of: x, in: selection) == 0 else { return nil }
        func offer(_ from: String, _ to: String) -> NearestChange? {
            guard occurrences(of: from, in: selection) == 1 else { return nil }
            return replacingWord(from, with: to, in: selection, followCase: true).map { NearestChange(from: from, to: to, text: $0) }
        }
        let there = alike.filter { $0 != key(y) && occurrences(of: $0, in: selection) > 0 }
        if !there.isEmpty { return there.count == 1 ? offer(there[0], y) : nil }
        guard same || alike.contains(key(y)) else { return nil }
        return offer(key(y), same ? alike[0] : key(x))
    }

    /// `homophoneChange` for a word said twice that the selection has as heard: nothing to ask the edit model, which
    /// sees "change sync to sync" too.
    static func wantsHomophone(_ utterance: String, selection: String) -> Bool {
        guard let (x, y) = spokenChange(utterance), let change = homophoneChange(utterance, selection: selection) else { return false }
        return SpeechMetrics.words(x) == SpeechMetrics.words(y) && SpeechMetrics.words(change.from) == SpeechMetrics.words(y)
    }
}
