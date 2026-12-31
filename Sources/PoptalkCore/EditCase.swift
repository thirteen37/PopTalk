import Foundation

/// How the new words of a spoken "change X to Y" are written, told from all the recognizers' hearings before the edit is
/// read: each writes capitals its own way, and only some hear an abbreviation as one. No model.
extension EditPick {
    /// `text`, the hearing picked, with its new words settled. `boosted` and `raw`: every recognizer's, with and without
    /// the vocabulary boost. `terms`: saved, learned and boosted. `screen`: the text around the selection.
    static func settled(_ text: String, boosted: [String], raw: [String], selection: String, terms: [VocabTerm], screen: String) -> String {
        guard let (x, y) = Pipeline.changeParts(text), let at = text.range(of: y, options: .backwards) else { return text }
        let heard = (boosted + raw).compactMap { Pipeline.changeParts($0)?.y }
        if let short = abbreviation(x, y, heard: heard, selection: selection, terms: terms) { return text.replacingCharacters(in: at, with: short) }
        guard Pipeline.isPlainWords(y) else { return text }
        return text.replacingCharacters(in: at, with: cased(y, heard: heard, terms: terms, screen: selection + "\n" + screen))
    }

    /// "Pdf" for "PdG" is "PDF": the new word in capitals when both are short runs of letters and either the old one has
    /// capitals in the text, or a recognizer wrote or spelled the new one in capitals. Nil otherwise, and for a casing
    /// that is known ("iOS").
    private static func abbreviation(_ x: String, _ y: String, heard: [String], selection: String, terms: [VocabTerm]) -> String? {
        func letters(_ s: String) -> String? {
            let words = s.split { !$0.isLetter && !$0.isNumber }
            guard words.count == 1 || words.count > 1 && words.allSatisfy({ $0.count == 1 }) else { return nil }
            let run = words.joined()
            return (2...5).contains(run.count) && run.allSatisfy(\.isLetter) ? run : nil
        }
        guard let new = letters(y), new.first?.isUppercase == true || new == new.lowercased(),
              !terms.contains(where: { $0.text == y }) else { return nil }
        let same = heard.compactMap(letters).filter { $0.lowercased() == new.lowercased() }
        let written = same.contains { $0 == $0.uppercased() }
        // Letters that can't be a word, once written in capitals, are an abbreviation whatever they replace.
        if written, !new.lowercased().contains(where: { "aeiouy".contains($0) }) { return new.uppercased() }
        guard let old = letters(x) else { return nil }
        let there = Pipeline.token.matches(in: selection, range: NSRange(location: 0, length: (selection as NSString).length))
            .map { (selection as NSString).substring(with: $0.range) }.first { $0.lowercased() == old.lowercased() }
        guard let there else { return nil }
        // "PdG", not "USBs" or "Rose".
        let inCapitals = { (s: String) in s.count > 1 && s.first!.isUppercase && s.last!.isUppercase }
        guard inCapitals(there) || written, written || !Pipeline.isOrdinary(new),
              inCapitals(there) || !Pipeline.isOrdinary(old) else { return nil }
        // A name spelled letter by letter ("J O H N") isn't one: the old word or a hearing in capitals has to say so.
        guard inCapitals(there) || heard.contains(where: { $0 == new.uppercased() }) else { return nil }
        return new.uppercased()
    }

    /// `y` with each word's capital only where something says it is a name: the vocabulary, the text or the screen
    /// (mid-sentence), or every recognizer that heard the word. One of them writing it small is enough to make a
    /// dictionary word an ordinary one; heard once, it stays as heard. A word that is only in the vocabulary is written as it is there.
    private static func cased(_ y: String, heard: [String], terms: [VocabTerm], screen: String) -> String {
        let forms = Set(heard.flatMap { $0.split { !$0.isLetter && !"'’".contains($0) }.map(String.init) })
        let ns = y as NSString
        return Pipeline.token.matches(in: y, range: NSRange(location: 0, length: ns.length)).reversed().reduce(ns) { out, m in
            let word = ns.substring(with: m.range), small = word.lowercased()
            if !Pipeline.isCommonWord(small), let known = terms.first(where: { $0.text.lowercased() == small }) {
                return out.replacingCharacters(in: m.range, with: known.text) as NSString
            }
            guard word != small, forms.contains(small), Pipeline.isCommonWord(small),  // not "sunday"
                  !terms.contains(where: { $0.text == word || $0.text.contains(" ") && y.contains($0.text) && $0.text.split(separator: " ").contains(Substring(word)) }),
                  Pipeline.lowercasingFirstWord(word[...], unlessNamedIn: screen) != word else { return out }
            return out.replacingCharacters(in: m.range, with: small) as NSString
        } as String
    }
}
