import Foundation

/// The change offered when an edit's word wasn't found (`Pipeline.nearestChange`): `from`, as written in the
/// selection, becoming `to`, and the whole selection with that done.
public struct NearestChange: Equatable, Sendable {
    public var from: String, to: String, text: String

    public init(from: String, to: String, text: String) { (self.from, self.to, self.text) = (from, to, text) }
}

/// #176: finding the word an edit means by how it sounds. Saying the misheard word ("change X to Y") is often heard
/// as the word meant, so X comes out as Y ("change sync to sync" over "sink") or as some other spelling.
extension Pipeline {
    /// The overlay's message when an edit names a word the selection doesn't have and no span clearly sounds like it.
    public static let notFound = "Couldn't find which word to change"

    /// A span must score this by `soundSimilarity` to be a target ("send" for "sent" scores 0.75).
    static let soundSpanMin = 0.75
    /// A bare correction ("sync", "it should be sync") needs more: there's no "change" to say a word is wrong, and
    /// inflections score 0.8–0.9 ("shorten" for "shorter").
    static let bareSpanMin = 0.95
    /// The target must beat every span elsewhere by this much (`their` vs `there` tie; "Shaun" beats "send" by 0.33).
    static let soundSpanMargin = 0.2

    /// Consonant skeletons alone are too lenient ("thedate" ≈ "tuesdayat" 0.44): the spellings, raw or folded, must
    /// score this too. 0.5 when X is heard as Y ("male"/"mail", "bear"/"bare"); when X is a spelling of its own, it is
    /// the recognizer's spelling of the screen word, so 0.6 ("Tim" isn't "team", 0.5; "their"/"there" 0.6).
    static let soundSpanSpelled = 0.5, soundSpanSpelledOwn = 0.6

    /// The better of `similarity` on the strings and on their `soundFold`s.
    static func soundSimilarity(_ a: String, _ b: String) -> Double {
        max(similarity(a, b), similarity(soundFold(a), soundFold(b)))
    }

    /// 1 − edit distance / longer length of the strings or their `soundFold`s, without `similarity`'s skeletons.
    static func spelled(_ a: String, _ b: String) -> Double {
        [(a, b), (soundFold(a), soundFold(b))].map { a, b in 1 - Double(levenshtein(Array(a), Array(b))) / Double(max(a.count, b.count, 1)) }.max()!
    }

    /// The run of 1–3 words of `selection`, as written there, that sounds most like `x` (or `y`, when `x` sounds like
    /// `y`), scoring at least `min` by `soundSimilarity` on letters and digits, lowercased, and the `soundSpanSpelled`
    /// floor by `spelled`; the same letters spaced differently, or the same `soundFold`, score 1 ("any way", "vecks
    /// macks" for "Vexmax"). Runs that are `x` or `y` word for word are left out, and so are pairs too far apart in
    /// length (4 × shorter < 3 × longer), shorter than 3, or where one starts with the other ("deleted", "delete").
    /// A run split into a different number of words than its target (#218) may be further apart (3 × shorter ≥ 2 ×
    /// longer), may start with it ("range toe" for "Rangeto" isn't an inflection), and also scores with b/d/g/v
    /// heard as p/t/k/f, as the join blurs them ("motypus" for "mode typist"). Nil unless it beats every run not
    /// overlapping one with the same text by `soundSpanMargin` (half that over a dictionary word when it is none,
    /// #218), rivals scored without the floor, and `x` heard as `y` and found as is a full rival: a wrong word replaced
    /// is worse than none.
    /// ponytail: spelling, not phonetics; "write" for "right" (0.67) is missed here, and offered by `homophoneChange`.
    static func soundSpan(_ x: String, _ y: String, in selection: String, min: Double = soundSpanMin) -> String? {
        func squash(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }
        func spoken(_ s: String) -> String { SpeechMetrics.words(s).joined(separator: " ") }
        func devoiced(_ s: String) -> String { String(soundFold(s).map { ["b": "p", "d": "t", "g": "k", "v": "f"][$0] ?? $0 }) }
        let (wx, wy) = (spoken(x), spoken(y))
        let (sx, sy) = (squash(x), squash(y))
        let targets = sx == sy || soundSimilarity(sx, sy) < min ? [(sx, wx)] : [(sx, wx), (sy, wy)]
        let floor = sx == sy ? soundSpanSpelled : soundSpanSpelledOwn
        // (as a target, as a rival): a rival needn't pass the `soundSpanSpelled` floor ("sight" still rivals "side").
        func score(_ text: String) -> (Double, Double) {
            let (w, s) = (spoken(text), squash(text))
            // "change there to there" over "their … there": the word heard may be the wrong one ("their" meant).
            if w == wx, wx == wy { return (0, 1) }
            guard w != wx, w != wy, s.count >= 3 else { return (0, 0) }
            let rw = w.lowercased().split(separator: " ")
            return targets.map { t, tw -> (Double, Double) in
                // #218: "the Zorvex" for "Zorvex" is an article put in front, not a split; other short words can be half
                // a split name ("Cal is" for "Calvis").
                let tws = tw.lowercased().split(separator: " ")
                if let f = rw.first, rw.count > 1, ["the", "a", "an"].contains(f), f != tws.first { return (0, 0) }
                if s == t || soundFold(s) == soundFold(t) { return (1, 1) }  // split or joined: "any way" for "anyway"
                let (a, b) = s.count < t.count ? (s, t) : (t, s)
                let (ns, nt) = (rw.count, tws.count)
                let split = a.count >= 5 && ns != nt
                guard a.count >= 3, split ? 3 * a.count >= 2 * b.count : 4 * a.count >= 3 * b.count, split || !b.hasPrefix(a)
                else { return (0, 0) }
                let sim = max(soundSimilarity(s, t), split && ns < nt ? similarity(devoiced(s), devoiced(t)) : 0)
                return (spelled(s, t) < floor ? 0 : sim, sim)
            }.reduce((0, 0)) { (max($0.0, $1.0), max($0.1, $1.1)) }
        }
        let ns = selection as NSString
        let tokens = token.matches(in: selection, range: NSRange(location: 0, length: ns.length)).map(\.range)
        typealias Run = (range: NSRange, text: String, score: Double, rival: Double, edits: Int)
        let runs = (1...3).flatMap { n -> [Run] in tokens.count < n ? [] : (0...(tokens.count - n)).map { i -> Run in
            let range = NSUnionRange(tokens[i], tokens[i + n - 1])
            let text = ns.substring(with: range)
            let (score, rival) = score(text)
            return (range, text, score, rival, levenshtein(Array(squash(text)), Array(sx)))
        } }
        // Ties at one spot: the closer spelling, then the shorter run.
        guard let best = runs.max(by: { ($0.score, -$0.edits, -$0.range.length) < ($1.score, -$1.edits, -$1.range.length) }),
              best.score >= min else { return nil }
        let same = runs.filter { $0.text.lowercased() == best.text.lowercased() }.map(\.range)
        let rivals = runs.filter { r in !same.contains { NSIntersectionRange($0, r.range).length > 0 } }
        // #218: a run of no dictionary words is the recognizer's try at a name; a dictionary word near it in sound is
        // less likely meant ("mightiest" 0.67 against "motypus" 0.8 for "mode typist"), so it needs half the lead. Not
        // for a run with a dictionary word in it: "motypus is the" (0.83) gains its words cheaply in the skeleton.
        let named = !best.text.split(separator: " ").contains { isCommonWord(String($0)) }
        return rivals.allSatisfy { r in
            let lead = best.score - r.rival
            return lead >= soundSpanMargin || named && lead >= soundSpanMargin / 2 && isDictionaryPhrase(r.text)
        } ? best.text : nil
    }

    /// Every whole-word match of `x` in `selection`, any case, replaced by `y`, the rest kept byte for byte; nil
    /// when there's none. `followCase`: a match opening a sentence opens it with `y` capitalized ("Their going" →
    /// "They're going"; "some I scream" → "some ice cream"). #220: and a `y` with no capitals of its own takes the
    /// match's: word by word when the word counts match, or a one-word `y` capitalized when all the match's words are
    /// ("by Dalvena" → "by Dalvenna", "from Marrow Venko" → "from Marovenko"). Otherwise `y` as said ("the Quorbit" →
    /// "the core bit"). A capital that only opens a sentence isn't a name's.
    /// `lastOnly`: just the last match.
    static func replacingWord(_ x: String, with y: String, in selection: String, followCase: Bool = false, lastOnly: Bool = false) -> String? {
        let ns = selection as NSString
        let all = wholeWord(x).matches(in: selection, range: NSRange(location: 0, length: ns.length)), matches = lastOnly ? all.suffix(1) : all[...]
        guard !matches.isEmpty else { return nil }
        func capped<S: StringProtocol>(_ s: S) -> String { s.prefix(1).uppercased() + s.dropFirst() }
        func opens(_ r: NSRange) -> Bool {
            ns.substring(to: r.location).trimmingCharacters(in: .whitespacesAndNewlines).last.map { ".!?".contains($0) } ?? true
        }
        func cased(_ r: NSRange) -> String {
            guard followCase else { return y }
            // Not name capitals: "I" ("some I scream", "I'll"), or a word's only because it opens a sentence.
            let was = ns.substring(with: r).split(separator: " ")
            let caps = was.enumerated().map { i, w in
                w.first?.isUppercase == true && w.prefix(while: \.isLetter) != "I" && !(i == 0 && opens(r))
            }
            let yw = y.split(separator: " ", omittingEmptySubsequences: false)
            let follow = { (i: Int) in caps.count == yw.count ? caps[i] : yw.count == 1 && !caps.contains(false) }
            // A word kept stays as it's written there ("noted OS" → "note OS"), and an abbreviation gives way to another
            // in capitals ("PDF" → "CSV"), but not to an ordinary word ("PDF" → "file").
            func word(_ i: Int) -> String {
                guard follow(i) else { return String(yw[i]) }
                let old = was[was.count == yw.count ? i : 0], letters = old.filter(\.isLetter)
                if old.lowercased() == yw[i].lowercased() { return String(old) }
                guard letters.count > 1, letters.allSatisfy(\.isUppercase) else {
                    // An ordinary word for a name that is none ("Lumora" → "lunar") stays small; "Bill" → "Will" may be another name.
                    return was.count == 1 && isOrdinary(String(yw[i])) && !isCommonWord(letters) ? String(yw[i]) : capped(yw[i])
                }
                return isCommonWord(String(yw[i].filter(\.isLetter))) ? String(yw[i]) : yw[i].uppercased()
            }
            // A word Y keeps stays as it's written there ("Noted Os" to "Note Os" over "noted OS"), unless only the casing
            // changes. Y's other capitals stay as heard: "Rose" and "Will" are names and ordinary words.
            let kept = was.count == yw.count && was.map({ $0.lowercased() }) != yw.map({ $0.lowercased() })
            func asHeard(_ i: Int) -> String { String(kept && was[i].lowercased() == yw[i].lowercased() ? was[i] : yw[i]) }
            let out = yw.indices.map(y.contains(where: \.isUppercase) ? asHeard : word).joined(separator: " ")
            // #233: a match left lowercase at a sentence's opening (a selection that starts mid-sentence) stays so.
            return opens(r) && ns.substring(with: r).first?.isUppercase == true ? capped(out) : out
        }
        return matches.reversed().reduce(ns) { out, m in
            out.replacingCharacters(in: m.range, with: cased(m.range)) as NSString
        } as String
    }

    /// `x` as whole words, any case.
    static func wholeWord(_ x: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: #"(?<![\p{L}\p{N}])"# + NSRegularExpression.escapedPattern(for: x) + #"(?![\p{L}\p{N}])"#,
                                 options: .caseInsensitive)
    }

    static func occurrences(of x: String, in s: String) -> Int {
        wholeWord(x).numberOfMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length))
    }

    /// A Y that says how to change X rather than what to put there ("uppercase", "the past tense").
    /// ponytail: a word list; extend it if replays show other descriptions spliced in literally.
    private static let describes = try! NSRegularExpression(
        pattern: #"^(?:(?:the|its|a|an|all|in)\s+)*(?:(?:upper|lower|title|sentence)\s?case|caps|capitals?|capital letters|bold|italics?|plural|singular|(?:past|present|future) tense|digits|numerals?|numbers?|words|shorter|longer|something\b.*)$"#,
        options: .caseInsensitive)

    /// Words in a Y that tell how to write it rather than being it ("with a capital B", "one word", "the word …").
    /// ponytail: a short list from replayed misses; extend it if replays show other instructions spliced in.
    private static let howToWrite = try! NSRegularExpression(
        pattern: #"\b(?:capitals?|caps|uppercase|lowercase|space|spelled|spelling|one word|two words|the word|with a)\b"#)

    /// #233: X and Y of a "change X to Y" that swaps words: nil when Y is X (#218) or `describes` the change, when X
    /// opens with an article Y lacks ("the date" to "Friday" means the date's value), or when Y has a letter other
    /// than "a" or "I" (a spelling, #188, even after the word: "Bar B A R", "B-O-O-X"), a hesitation, or `howToWrite`
    /// words. Those went to the model before #233 and still do.
    static func literalChange(_ utterance: String) -> (x: String, y: String)? {
        guard let (x, y) = changeParts(utterance), !y.isEmpty, x.caseInsensitiveCompare(y) != .orderedSame else { return nil }
        let article = { (w: [String]) in ["the", "a", "an"].contains(w.first ?? "") }
        // "a" or "the" on its own is the word itself.
        guard isPlainWords(y), SpeechMetrics.words(x).count == 1 || !article(SpeechMetrics.words(x)) || article(SpeechMetrics.words(y)) else { return nil }
        return (x, y)
    }

    /// Words to put in as they are: no letter other than "a" or "I", nothing that `describes` a change, no
    /// hesitation and no `howToWrite` words.
    static func isPlainWords(_ y: String) -> Bool {
        let all = NSRange(location: 0, length: (y as NSString).length), said = SpeechMetrics.words(y).joined(separator: " ")
        return !said.split(separator: " ").contains(where: { $0.count == 1 && $0.first!.isLetter && $0 != "a" && $0 != "i" })
            && describes.firstMatch(in: y, range: all) == nil
            && hesitation.firstMatch(in: y, range: all) == nil
            && howToWrite.firstMatch(in: said, range: NSRange(location: 0, length: (said as NSString).length)) == nil
    }

    /// #233: a `literalChange` whose X is in the selection exactly once, as whole words, any case: the selection with
    /// Y in its place, cased as `replacingWord(followCase:)` does. The model can change the wrong word, and the guards
    /// pass it with Y in the reply. Nil, for the model, when Y would double the word next to X ("to" to "get" over
    /// "To get there").
    static func changeAsSaid(_ utterance: String, selection: String) -> String? {
        if let (x, y) = changeParts(utterance), recasesAbbreviation(x, to: y, in: selection) { return replacingWord(x, with: y, in: selection) }
        guard let (x, y) = literalChange(utterance), occurrences(of: x, in: selection) == 1,
              let r = wholeWord(x).firstMatch(in: selection, range: NSRange(location: 0, length: (selection as NSString).length))?.range
        else { return nil }
        let (ns, yw) = (selection as NSString, SpeechMetrics.words(y))
        guard SpeechMetrics.words(ns.substring(to: r.location)).last != yw.first,
              SpeechMetrics.words(ns.substring(from: NSMaxRange(r))).first != yw.last else { return nil }
        return replacingWord(x, with: y, in: selection, followCase: true)
    }

    /// Whether "change Pdf to PDF" is about the capitals only: X there once, and Y the same letters all in capitals. Not
    /// for an ordinary word, which is heard the same as its homophone ("sync").
    static func recasesAbbreviation(_ x: String, to y: String, in selection: String) -> Bool {
        guard y.count > 1, y.allSatisfy({ $0.isLetter && $0.isUppercase }), x.lowercased() == y.lowercased(), occurrences(of: x, in: selection) == 1 else { return false }
        return !isOrdinary(y) && replacingWord(x, with: y, in: selection) != selection
    }

    /// A dictionary word with a vowel: the spelling check knows "pdf" too.
    static func isOrdinary(_ word: String) -> Bool { word.lowercased().contains { "aeiouy".contains($0) } && isCommonWord(word) }

    /// Whether `y` still has words that say to write capitals ("capital Capital D", "P D and all caps").
    static func saysCapitals(_ y: String) -> Bool {
        y.range(of: #"\bcapital\s+(?:capital\b|\p{L}\b)|\ball\s+caps\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Whether a reply to such a change has "capital" or "caps" in it, which the selection hasn't.
    static func typesCapitals(_ reply: String, utterance: String, selection: String) -> Bool {
        guard let y = changeParts(utterance)?.y, saysCapitals(y) else { return false }
        return !Set(SpeechMetrics.words(reply)).subtracting(SpeechMetrics.words(selection)).isDisjoint(with: ["capital", "caps"])
    }

    /// The instructions `writtenAs` carries out: (1) "in caps", "all caps", or "or caps" (heard for "all caps") right
    /// after a letter; (2) "one word"; (3) "with a capital F".
    private static let writeAs = try! NSRegularExpression(
        pattern: #"\b(?:((?:in\s+|all\s+|in\s+all\s+)caps|(?<=\b\p{L}[\s,]{1,3})or\s+caps)|(one\s+word)|with\s+a\s+capital\s+([a-z]))\b"#,
        options: .caseInsensitive)

    /// #234: the Y of "change X to Y" as the words to write, when it spells them after saying them ("Jinja, J I N J A",
    /// "file F I L E"), spells words with "space" between them ("K A I space L E E"), or says how to write them ("in
    /// caps", "one word", "with a capital F"; with no words left, X is the words: "change post code to one word").
    /// A spelling is single letters, hyphenated or not, each word of it 2+ letters and 3+ in all, "capital" before a
    /// letter uppercasing it; two letters heard as one token ("Fi L E") count when next to a single letter. The words
    /// said before it must spell about the same (`similarity` 0.6), or be X said again ("change ginger to Ginger, J I N
    /// J A": the misheard word repeated, so the spelling is all that's new). The spelling wins, cased as said when they spell the same ("file", "Jinja"), else each word capitalized ("Kai Lee"), as
    /// `spelledWord` cases a name. Then "one word" drops the spaces, caps uppercases all, and "with a capital F"
    /// lowercases all but the first F ("Fairprice"; "FairPrice" needs the model). Nil for anything else, a bare
    /// spelling included (#188 and #211 have it), so it goes where it went before.
    /// ponytail: three instructions, from the replayed misses; add others ("two words", "lowercase") if replays show them.
    static func writtenAs(_ y: String, x: String) -> String? {
        if let abbreviation = twoLetters(y) { return abbreviation }
        let ns = y as NSString
        let said = writeAs.matches(in: y, range: NSRange(location: 0, length: ns.length))
        let has = { (g: Int) in said.contains { $0.range(at: g).location != NSNotFound } }
        let (caps, join) = (has(1), has(2))
        let capital = said.last { $0.range(at: 3).location != NSNotFound }.map { ns.substring(with: $0.range(at: 3)).lowercased() }
        let rest = said.reversed().reduce(ns) { $0.replacingCharacters(in: $1.range, with: " ") as NSString } as String
        let tokens = rest.split { !($0.isLetter || $0.isNumber || $0 == "'") }.map(String.init)
        // The trailing spelling, a word per group: letters, "capital" before one, "space" between groups.
        var groups: [[(c: Character, up: Bool)]] = [[]], i = tokens.count
        let single = { (t: String) in t.count == 1 && t.first!.isLetter }
        while i > 0 {
            let t = tokens[i - 1].lowercased()
            // ponytail: a 2-letter token by a single letter is two letters ("Fi L E"); "to A B C" reads "to" so too,
            // and the words-match check then turns it down. Longer merges ("Fil E") go to the model.
            let pair = t.count == 2 && t.allSatisfy(\.isLetter)
                && (i < tokens.count && single(tokens[i]) || i > 1 && single(tokens[i - 2]))
            if single(t) || pair {
                let up = i > 1 && tokens[i - 2].lowercased() == "capital"
                groups[0].insert(contentsOf: t.enumerated().map { (c: $1, up: up && $0 == 0) }, at: 0)
                i -= up ? 2 : 1
            } else if t == "space", !groups[0].isEmpty { groups.insert([], at: 0); i -= 1 }
            else { break }
        }
        let words = tokens[..<i].joined(separator: " "), letters = String(groups.joined().map(\.c))
        let squashed = words.lowercased().filter(\.isLetter)
        let instructed = caps || join || capital != nil
        guard words.isEmpty || isPlainWords(words) else { return nil }
        var out: String
        if letters.isEmpty {
            guard instructed else { return nil }
            out = words.isEmpty ? x : words
        } else {
            guard letters.count >= 3, groups.allSatisfy({ $0.count >= 2 }), instructed || !words.isEmpty || groups.count > 1,
                  words.isEmpty || similarity(squashed, letters) >= 0.6 || squashed == x.lowercased().filter(\.isLetter)
            else { return nil }
            let marked = groups.joined().contains(where: \.up)
            func cased(_ g: [(c: Character, up: Bool)]) -> String {
                let s = String(g.map(\.c))
                return marked ? String(g.map { $0.up ? Character($0.c.uppercased()) : $0.c }) : s.prefix(1).uppercased() + s.dropFirst()
            }
            out = squashed == letters && !marked ? words : groups.map(cased).joined(separator: " ")
        }
        if join { out = out.filter { $0 != " " } }
        if caps { out = out.uppercased() }
        if let capital {
            out = out.lowercased()
            guard let k = out.range(of: capital) else { return nil }
            out.replaceSubrange(k, with: capital.uppercased())
        }
        return out
    }

    /// Two letters said as all of a Y, maybe after the abbreviation they spell: "Q A", "capital Q capital A", "Qa, Q A"
    /// → "QA". The recognizer writes a letter it hears as a capital, so "a b" isn't one.
    static func twoLetters(_ y: String) -> String? {
        var tokens = y.split { !($0.isLetter || $0.isNumber || $0 == "'") }.map(String.init)
        let marked = tokens.contains { ["capital", "caps"].contains($0.lowercased()) }
        tokens.removeAll { ["capital", "all", "in", "caps"].contains($0.lowercased()) }
        let letters = tokens.suffix(2)
        guard letters.count == 2, letters.allSatisfy({ $0.count == 1 && $0.first!.isLetter && (marked || $0.first!.isUppercase) })
        else { return nil }
        let word = letters.joined()
        return tokens.count == 2 || tokens.count == 3 && tokens[0].lowercased() == word.lowercased() ? word.uppercased() : nil
    }

    /// How a two-letter abbreviation sounds ("qa" → "cueay"); nil for anything else, an ordinary word ("to") included.
    private static func lettersAloud(_ s: String) -> String? {
        let letters = s.filter { $0.isLetter || $0.isNumber }
        guard letters.count == 2, letters.allSatisfy(\.isUppercase) || !isCommonWord(letters) else { return nil }
        let names = letters.lowercased().compactMap { letterNames[$0] }
        return names.count == 2 ? names.joined() : nil
    }

    /// #234: "change X to Y" with X in the selection exactly once and Y `writtenAs` words: the selection with those
    /// words in X's place, cased as `replacingWord(followCase:)` does. Nil otherwise, for the paths these took before.
    static func changeAsSpelled(_ utterance: String, selection: String) -> String? {
        guard let (x, y) = changeParts(utterance), occurrences(of: x, in: selection) == 1,
              let words = writtenAs(y, x: x) else { return nil }
        return replacingWord(x, with: words, in: selection, followCase: true)
    }

    /// #188: a Y that is only spelled letters ("K A F K A", "all caps S Q L") as the word, cased as `spelledWord` does.
    static func bareSpelling(_ y: String) -> String? {
        let letters = SpeechMetrics.words(y)
        guard letters.allSatisfy({ $0.count == 1 || ["capital", "all", "caps"].contains($0) }) else { return nil }
        return spelledWord(y, selection: letters.filter { $0.count == 1 }.joined())
    }

    private static let onSelection = try! NSRegularExpression(
        pattern: #"\b(?:change|replace|swap)d?\s+(?:(?:this|that|it|these|those|them|everything|all|the\s+(?:selection|text))\b|(?:with|to|for)\b)"#,
        options: .caseInsensitive)

    /// Whether an utterance ending in a spelling is about one word of a longer `selection`, not all of it: "change X
    /// to …" with an X shorter than the selection, or no X ("it's Priya, P R I Y A") over 4+ words. "Replace this
    /// with …" is about all of it.
    static func spelledNamesAWord(_ utterance: String, selection: String) -> Bool {
        let shown = SpeechMetrics.words(selection).count
        if let x = changeParts(utterance)?.x { return shown > SpeechMetrics.words(x).count }
        return shown >= 4 && onSelection.firstMatch(in: utterance, range: NSRange(location: 0, length: (utterance as NSString).length)) == nil
    }

    /// The selection with the run that sounds like the utterance's X, or else like the spelled `word`, replaced by the
    /// spelling, plus that run and what went in; nil when no run clearly wins. In "change lee to K A I space L E E"
    /// `word` is only the last word spelled, so Y `writtenAs` goes first.
    static func spelledBySound(_ utterance: String, word: String, selection: String) -> (text: String, span: String, word: String)? {
        let said = changeParts(utterance)
        let word = said.flatMap { writtenAs($0.y, x: $0.x) } ?? word
        // As said ("change the ginger to …" over "some ginger tea"; "it's Priya, P R I Y A" over "ask priya"), else by sound.
        let x = said.map { droppingPointer($0.x) } ?? word
        // The word there already, X only spaced differently ("change ab C to capital A capital B capital C" over "abc"): its casing.
        let squash = { (s: String) in s.lowercased().filter { $0.isLetter || $0.isNumber } }
        let there = [x] + (squash(x) == squash(word) ? [word] : [])
        guard let span = there.first(where: { occurrences(of: $0, in: selection) > 0 }) ?? soundSpan(x, word, in: selection) ?? soundSpan(word, word, in: selection),
              let text = replacingWord(span, with: word, in: selection), text != selection else { return nil }
        return (text, span, word)
    }

    /// The word or words an utterance spells, for `Pipeline.run` to put in without the model: the Y of a change as
    /// `writtenAs`, several words spelled with "space" between, `spelledWord`, or, when X isn't in the selection as
    /// said, a bare spelling unlike anything said ("change Jutiet to K A F K A"). With X there that last one goes to
    /// the model, and `spliceChange` puts the letters in.
    static func spelledOut(_ utterance: String, selection: String) -> String? {
        let said = changeParts(utterance)
        if let (x, y) = said, saysLetters(y), let word = writtenAs(y, x: x) { return word }
        return spelledPhrase(utterance) ?? spelledWord(utterance, selection: selection)
            ?? said.flatMap { occurrences(of: droppingPointer($0.x), in: selection) == 0 ? bareSpelling($0.y) : nil }
    }

    /// Two or more letters on their own.
    static func saysLetters(_ s: String) -> Bool { SpeechMetrics.words(s).count { $0.count == 1 && $0.first!.isLetter } >= 2 }

    /// Words spelled with "space" between them at the end of an utterance ("it's J O O space C H I A T" → "Joo Chiat"),
    /// two letters heard as one token included ("Jo O"). The recognizer writes a letter as a capital, so the "is" or
    /// "to" before the letters isn't one of them.
    static func spelledPhrase(_ utterance: String) -> String? {
        let ns = utterance as NSString
        guard let m = phrase.firstMatch(in: utterance, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return writtenAs(ns.substring(with: m.range), x: "")
    }

    private static let phrase = try! NSRegularExpression(
        pattern: #"(?<![\p{L}'’])\p{Lu}\p{L}?(?:[\s,.-]+\p{Lu}\p{L}?)*(?:[\s,.-]+[Ss]pace(?:[\s,.-]+\p{Lu}\p{L}?)+)+[\s.,!?]*$"#)

    /// Whether a model's `reply` to a change has the letters said at its end, whatever its spacing and casing; true when
    /// under 3 were said. The first few may be a name heard as letters ("R J A J A Y" is "Ajay"), so the last half,
    /// at least 3, will do.
    static func keepsSpelling(_ reply: String, utterance: String) -> Bool {
        let letters = lettersAtEnd(utterance)
        guard letters.count >= 3 else { return true }
        return reply.lowercased().filter(\.isLetter).contains(letters.suffix(max(3, (letters.count + 1) / 2)))
    }

    /// The letters said one by one at the end of an utterance, lowercased and joined.
    private static func lettersAtEnd(_ utterance: String) -> String {
        SpeechMetrics.words(utterance).reversed().prefix { $0.count == 1 && $0.first!.isLetter }.reversed().joined()
    }

    /// An edit's `text` with a spelled-out homophone of the word it replaced ("change no to K N O W") in lowercase,
    /// when that word was: a spelling is capitalized as a name, and "Know" isn't one. Only for `Homophones`, as any
    /// other word spelled out may well be a name ("Grace", "Elixir"). Nil when nothing changes: another casing was
    /// asked for, or the word was said with a capital before its letters ("Sale, S A L E").
    static func spelledInLowercase(_ text: String, utterance: String, selection: String) -> String? {
        let letters = lettersAtEnd(utterance), name = letters.prefix(1).uppercased() + letters.dropFirst()
        let casing = ["capital", "capitals", "caps", "uppercase", "upper"]
        guard letters.count >= 3, !SpeechMetrics.words(utterance).contains(where: casing.contains),
              !utterance.split(whereSeparator: { !$0.isLetter }).contains(where: { $0 == name }) else { return nil }
        let shared = zip(text, selection).prefix { $0 == $1 }.count
        let rest = text.dropFirst(shared)
        let was = String(selection.dropFirst(shared).prefix { $0.isLetter || "'’".contains($0) })
        guard rest.hasPrefix(name), rest.dropFirst(name.count).first?.isLetter != true,
              was.first?.isLowercase == true, Homophones.of(was).contains(letters) else { return nil }
        return String(text.prefix(shared)) + letters + String(rest.dropFirst(name.count))
    }

    /// X without the words that only point at it: "the", "where it says" (#218).
    static func droppingPointer(_ x: String) -> String {
        let words = x.split(separator: " ")
        return words.dropFirst(pointers(words)).joined(separator: " ")
    }

    private static func pointers(_ words: [Substring]) -> Int {
        words.dropLast().prefix { ["the", "where", "it", "says", "said"].contains($0.lowercased()) }.count
    }

    /// #233: a `literalChange` of an X the selection has more than once, the reply still having every X and other
    /// words changed: the model changed a word next to X. Not when Y holds X ("draft" to "final draft").
    static func keepsEveryX(_ reply: String, utterance: String, selection: String) -> Bool {
        guard let (x, y) = literalChange(utterance), occurrences(of: x, in: y) == 0 else { return false }
        let n = occurrences(of: x, in: selection)
        return n > 1 && occurrences(of: x, in: reply) == n && SpeechMetrics.words(reply) != SpeechMetrics.words(selection)
    }

    /// #176: "change X to Y" whose X isn't a word of the selection to change (absent, or only already spelled Y),
    /// with the `soundSpan` of X replaced by Y (a spelled Y as its word); nil when it isn't one, X is there, or no span
    /// clearly wins. Words that only point at X ("the", "where it says") are dropped first, and from Y too when it opens with them (#218).
    static func changeBySound(_ utterance: String, selection: String) -> String? {
        guard let (x, y) = spokenChange(utterance), !saysCapitals(y) else { return nil }
        // X there as said is the target, even said twice ("change Zorvex to Zorvex" over "the Zorvex sync", #218).
        guard replacingWord(x, with: y, in: selection) == nil,
              let span = soundSpan(x, y, in: selection) else { return nil }
        return replacingWord(span, with: y, in: selection, followCase: true)
    }

    /// `changeParts` without the words that only point at X, and with a spelled Y as its word.
    static func spokenChange(_ utterance: String, allIsAWord: Bool = false) -> (x: String, y: String)? {
        guard let said = changeParts(utterance, allIsAWord: allIsAWord), !said.y.isEmpty else { return nil }
        let (xw, yw) = (said.x.split(separator: " "), said.y.split(separator: " "))
        let k = pointers(xw)
        let (x, heard) = (xw.dropFirst(k).joined(separator: " "),
                      yw.count > k && yw.prefix(k).map { $0.lowercased() } == xw.prefix(k).map { $0.lowercased() }
                          ? yw.dropFirst(k).joined(separator: " ") : said.y)
        // A spelled Y goes in as the word, not as its letters.
        return (x, bareSpelling(heard) ?? writtenAs(heard, x: x) ?? heard)
    }

    /// `isPlainWords`, or that but for one letter on its own ("vitamin C"): the offer shows Y, so the user can judge it.
    /// More letters are a spelling that couldn't be read.
    static func isOfferable(_ y: String) -> Bool {
        let words = y.split(separator: " ")
        let rest = words.filter { !($0.count == 1 && $0.first!.isLetter) }
        return isPlainWords(y) || words.count == rest.count + 1 && !rest.isEmpty && isPlainWords(rest.joined(separator: " "))
    }

    /// A run this close may be offered: under `soundSpanMin`, since the user confirms it.
    static let nearestMin = 0.5, nearestSpelled = 0.4
    /// The offered run must lead every other spot by this much, sound and spelling added: a tie offers nothing.
    static let nearestMargin = 0.05
    /// A run with more words than X must be spelled this close: it is X heard split ("ban sister" for "banister"), not
    /// a word with its neighbour.
    static let nearestSplit = 0.6

    /// Letters said by name are spelled nothing like the word they were heard as.
    static let nearestAloud = 0.3

    /// `replacingWord` for an X said after "the" or "a" with a Y that has a determiner of its own ("change the draft to
    /// this draft"): the article in the text goes too.
    private static func replacingNamed(_ x: String, with y: String, utterance: String, in selection: String) -> String? {
        let articles = ["the", "a", "an"]
        if let said = changeParts(utterance), let first = SpeechMetrics.words(said.x).first, articles.contains(first),
           let own = SpeechMetrics.words(y).first, Commands.determiners.contains(own) {
            for article in articles where !SpeechMetrics.words(x).starts(with: [article]) {
                if let text = replacingWord(article + " " + x, with: y, in: selection, followCase: true) { return text }
            }
        }
        return replacingWord(x, with: y, in: selection, followCase: true)
    }

    /// For an edit whose word wasn't found: the run of 1–3 words of `selection` closest to X (or to Y, when X sounds
    /// like it; or to a spelled word said without an X), and the selection with it changed. Only ever offered, never
    /// applied, so it needs less than `soundSpan`: `nearestMin` by sound, `nearestSpelled` by spelling, at most twice
    /// the length, and no close second. X there once as said is offered as it is. Nil when it's there more
    /// than once (which one is the question then) or Y is an instruction rather than words.
    static func nearestChange(_ utterance: String, selection: String) -> NearestChange? {
        func squash(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }
        let said = spokenChange(utterance)
        guard let (x, y) = said ?? spelledWord(utterance, selection: selection).map({ (x: $0, y: $0) }), isOfferable(y) else { return nil }
        let (sx, sy) = (squash(x), squash(y))
        // X there once as said, and the edit still failed: that word is the one, so offer it whatever kept it back.
        if sx != sy, occurrences(of: x, in: selection) == 1, let text = replacingNamed(x, with: y, utterance: utterance, in: selection) {
            return text == selection ? nil : NearestChange(from: x, to: y, text: text)
        }
        if let change = homophoneChange(utterance, selection: selection) { return change }
        // An abbreviation is in the text as the word its letters sound like ("Kewey" for "QA").
        let aloud = [x, y].compactMap(lettersAloud)
        guard sx.count >= 3 || !aloud.isEmpty, sx == sy || occurrences(of: x, in: selection) == 0 else { return nil }
        // A spelled Y is sure, and the word it corrects is usually a try at it, however X was heard.
        let spelt = changeParts(utterance).map { saysLetters($0.y) } ?? false
        let targets = sx == sy || !spelt && soundSimilarity(sx, sy) < soundSpanMin ? [(sx, x)] : [(sx, x), (sy, y)]
        let articles = ["the", "a", "an"]
        let ns = selection as NSString
        let tokens = token.matches(in: selection, range: NSRange(location: 0, length: ns.length)).map(\.range)
        typealias Run = (range: NSRange, text: String, score: Double)
        func closeness(_ s: String, _ t: String, spelling floor: Double) -> Double? {
            guard 2 * Swift.min(s.count, t.count) >= Swift.max(s.count, t.count) else { return nil }
            let (sound, spelling) = (soundSimilarity(s, t), spelled(s, t))
            return sound >= nearestMin && spelling >= floor ? sound + spelling : nil
        }
        let runs = (1...3).flatMap { n -> [Run] in tokens.count < n ? [] : (0...(tokens.count - n)).compactMap { i -> Run? in
            let range = NSUnionRange(tokens[i], tokens[i + n - 1])
            let text = ns.substring(with: range), s = squash(text), words = SpeechMetrics.words(text)
            // Not Y itself, nor Y with a neighbour, which the change would delete.
            guard s.count >= 3, occurrences(of: y, in: text) == 0 else { return nil }
            let score = targets.compactMap { t, heard -> Double? in
                if n > 1, let f = words.first, articles.contains(f), f != SpeechMetrics.words(heard).first { return nil }
                return t.count < 3 ? nil : closeness(s, t, spelling: n > SpeechMetrics.words(heard).count ? nearestSplit : nearestSpelled)
            }.max()
            let named = n > 2 || words.contains(where: articles.contains) ? nil : aloud.compactMap { closeness(s, $0, spelling: nearestAloud) }.max()
            return [score, named].compactMap { $0 }.max().map { (range, text, $0) }
        } }
        // "Qa" is how the recognizer writes "QA".
        let written = lettersAloud(y) != nil ? y.uppercased() : y
        // Ties at one spot: the shorter run.
        guard let best = runs.max(by: { ($0.score, -$0.range.length) < ($1.score, -$1.range.length) }) else { return nil }
        let same = runs.filter { $0.text.lowercased() == best.text.lowercased() }.map(\.range)
        guard runs.allSatisfy({ r in
            same.contains { NSIntersectionRange($0, r.range).length > 0 } || best.score - r.score >= nearestMargin
        }), let text = replacingNamed(best.text, with: written, utterance: utterance, in: selection), text != selection else { return nil }
        return NearestChange(from: best.text, to: written, text: text)
    }

    private static let bare = try! NSRegularExpression(pattern: #"^(?:(?:it|that)\s+should\s+(?:be|say|read)\s+(\S+(?:\s+\S+){0,2})|(\S+(?:\s+\S+)?))$"#,
                                                       options: .caseInsensitive)

    /// #176: a bare correction over a passage ("sync", "it should be sync": 1–2 words, or up to 3 after "it should
    /// be") that the edit model answered with a short `correct` (`reply`): the passage with the `soundSpan` of the
    /// reply, at `bareSpanMin`, replaced by it. Nil otherwise, or when the passage isn't 3+ words longer.
    static func bareCorrection(_ reply: String, utterance: String, selection: String) -> String? {
        let said = trimmedSpan(utterance), y = trimmedSpan(reply)
        guard changeParts(utterance) == nil,
              bare.firstMatch(in: said, range: NSRange(location: 0, length: (said as NSString).length)) != nil,
              !y.isEmpty, SpeechMetrics.words(y).count <= 3,
              SpeechMetrics.words(selection).count >= SpeechMetrics.words(y).count + 3,
              let span = soundSpan(y, y, in: selection, min: bareSpanMin) else { return nil }
        return replacingWord(span, with: y, in: selection, followCase: true)
    }

    /// #185: a bare correction the edit model answered with `replace`, its reply mostly the utterance's words rather
    /// than the selection's ("It should be synced." for "it should be sync"): `bareCorrection` with the utterance's
    /// own word(s) as the reply. Nil otherwise, so a real replace stays one.
    static func bareReplace(_ reply: String, utterance: String, selection: String) -> String? {
        let said = trimmedSpan(utterance), ns = said as NSString
        let words = SpeechMetrics.words(reply)
        let (heard, shown) = (Set(SpeechMetrics.words(utterance)), Set(SpeechMetrics.words(selection)))
        guard words.count(where: heard.contains) > words.count(where: shown.contains),
              let m = bare.firstMatch(in: said, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let y = ns.substring(with: m.range(at: 1).location != NSNotFound ? m.range(at: 1) : m.range(at: 2))
        return bareCorrection(y, utterance: utterance, selection: selection)
    }
}
