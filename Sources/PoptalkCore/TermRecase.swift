import AppKit

extension Pipeline {
    /// #75: whether `recaseTerms` runs before the cleanup model: PopTalk fine-tunes on any base (the default v7, #123,
    /// the E4B Clean adapter, #156, and local adapter folders from `training/`), which keep the transcript's casing and
    /// spacing as given. Base E4B fixes screen terms itself and regressed when some were pre-fixed.
    public static func recasesTerms(_ model: String) -> Bool { model.lowercased().contains("-poptalk") }
    /// PoptalkBench `--recase-terms on|off`, over the setting and the model check; the app never sets it.
    public nonisolated(unsafe) static var recaseOverride: Bool?

    /// Rewrites each span of `transcript` that equals one of `terms` (saved vocabulary, learned and screen terms, as
    /// `boostTerms` lists them: a phrase of only dictionary words comes from saved vocabulary alone, #138) up to case
    /// and whitespace to the term's spelling: "meal prep" → "Meal Prep", "fluid audio" → "FluidAudio". There are no
    /// labels, so it holds back:
    /// - whole words only; a term under 5 characters joins only pieces of 3+ characters or single letters
    ///   ("d b t" → "DBT", but not "an a" → "Ana");
    /// - a single-word term made of dictionary words ("Inbox", "Work", "follow-up") is skipped, and a phrase
    ///   mixing dictionary words and names ("Call Priya") gives only its names;
    /// - a term `screen` shows in more than one spelling ("PopTalk" and "Poptalk", "Meal Prep" and "meal prep").
    public static func recaseTerms(_ transcript: String, terms: [String], screen: String) -> String {
        let onScreen = Folded(screen)
        var text = Folded(transcript)
        for term in recaseCandidates(terms) {
            let key = Folded.fold(term), hits = text.spans(key)
            guard !hits.isEmpty else { continue }
            let shown = Set(onScreen.spans(key).map { screen[$0].split(whereSeparator: \.isWhitespace).joined(separator: " ") })
            guard shown.count <= 1 else { continue }
            let length = term.count { !$0.isWhitespace }, own = term.lowercased().split(separator: " ")
            var out = "", from = text.source.startIndex
            for r in hits {
                let pieces = text.source[r].lowercased().split(whereSeparator: \.isWhitespace)
                guard length >= 5 || pieces.count == 1 || pieces == own || pieces.allSatisfy({ $0.count >= 3 })
                        || pieces.allSatisfy({ $0.count == 1 }) else { continue }
                out += text.source[from..<r.lowerBound] + term
                from = r.upperBound
            }
            if from > text.source.startIndex { text = Folded(out + text.source[from...]) }
        }
        return text.source
    }

    /// The terms worth recasing, longest first: no single dictionary words; a phrase of only dictionary words (saved
    /// vocabulary, #138: "Meal Prep") as is; any other phrase without its leading dictionary words ("Call Priya" → "Priya",
    /// "Yarrowly Freight" stays) and each of its other words alone.
    static func recaseCandidates(_ terms: [String]) -> [String] {
        var seen = Set<String>()
        return terms.flatMap { t -> [String] in
            let words = t.split(separator: " ").map(String.init)
            let common = words.map(isCommonWord)
            if !common.contains(false) { return words.count > 1 ? [t] : [] }
            let names = zip(words, common).filter { !$1 }.map(\.0)
            return [words.drop { isCommonWord($0) }.joined(separator: " ")] + (words.count > 1 ? names : [])
        }
        .filter { seen.insert($0.lowercased()).inserted }
        .sorted { $0.count > $1.count }
    }

    /// `source` lowercased per Character, without whitespace, with each lowercased Character's range in `source`: the
    /// casing fix's matching, once per string (#121). Per Character, so offsets stay right after non-ASCII text.
    struct Folded {
        let source: String
        private(set) var chars: [Character] = [], ranges: [Range<String.Index>] = []

        init(_ s: String) {
            source = s
            for i in s.indices where !s[i].isWhitespace {
                let r = i..<s.index(after: i)
                for c in Self.fold(s[i]) { chars.append(c); ranges.append(r) }
            }
        }

        static func fold(_ c: Character) -> [Character] {
            Array(c.lowercased())
        }
        static func fold(_ s: String) -> [Character] { s.filter { !$0.isWhitespace }.flatMap(fold) }

        /// The ranges of `source` that fold to `key`, whole Characters, with no letter or digit right before or after,
        /// left to right without overlaps.
        func spans(_ key: [Character]) -> [Range<String.Index>] {
            guard let first = key.first else { return [] }
            func wordy(_ c: Character) -> Bool { c.isLetter || c.isNumber }
            var out: [Range<String.Index>] = [], i = 0
            while i + key.count <= chars.count {
                let j = i + key.count - 1
                if chars[i] == first, chars[i...j].elementsEqual(key),
                   i == 0 || ranges[i - 1] != ranges[i], j + 1 == chars.count || ranges[j + 1] != ranges[j] {
                    let r = ranges[i].lowerBound..<ranges[j].upperBound
                    if !(r.lowerBound > source.startIndex && wordy(source[source.index(before: r.lowerBound)]))
                        && !(r.upperBound < source.endIndex && wordy(source[r.upperBound])) {
                        out.append(r)
                        i = j + 1
                        continue
                    }
                }
                i += 1
            }
            return out
        }
    }

    /// Every word of `term` is a dictionary word (`isCommonWord`): "Inbox", "Meal Prep", "Pull Requests".
    static func isDictionaryPhrase(_ term: String) -> Bool { term.split(separator: " ").allSatisfy { isCommonWord(String($0)) } }

    /// A number, time or amount, alone or with a short unit or dictionary words ("425", "4:25", "6 PM", "3rd",
    /// "twenty-two", "$40", "5GB", "1.5x", "May 5", "room 4"): never vocabulary. A name with a digit in it ("E4B",
    /// "Parakeet v3", "Gemma 4", "1Password") isn't one.
    public static func isNumberPhrase(_ term: String) -> Bool {
        let tokens = term.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        let numeric = { (t: String) in t.wholeMatch(of: /\d+[a-z]{0,3}/) != nil || isNumberWord(t) }
        return tokens.contains(where: numeric) && tokens.allSatisfy { numeric($0) || dateAbbreviations.contains($0) || isCommonWord($0) }
    }

    /// Weekdays and months as written in a date ("Mon 21", "Sept 3"), which the spell checker doesn't all know.
    private static let dateAbbreviations: Set<String> = ["mon", "tue", "tues", "wed", "thu", "thur", "thurs", "fri", "sat",
        "sun", "jan", "feb", "mar", "apr", "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec"]

    nonisolated(unsafe) private static var common: [String: Bool] = [:]
    private static let commonLock = NSLock()

    /// No digits, and every run of letters is spelled right in English, lowercased ("inbox", "follow-up"), and not one
    /// the user taught macOS with "Learn Spelling" (#146: a name to them; `hasLearnedWord` ignores case).
    /// NSSpellChecker isn't documented as thread-safe: calls are serialized and cached, so a word learned while
    /// PopTalk runs counts from its next launch.
    static func isCommonWord(_ word: String) -> Bool {
        guard !word.contains(where: \.isNumber) else { return false }
        let runs = word.lowercased().split { !$0.isLetter }.map(String.init)
        return !runs.isEmpty && commonLock.withLock {
            runs.allSatisfy { run in
                if let known = common[run] { return known }
                let checker = NSSpellChecker.shared
                let miss = checker.checkSpelling(of: run, startingAt: 0, language: "en", wrap: false,
                                                 inSpellDocumentWithTag: 0, wordCount: nil)
                common[run] = miss.location == NSNotFound && !checker.hasLearnedWord(run)
                return common[run]!
            }
        }
    }
}
