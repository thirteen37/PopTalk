import Foundation

/// The reply's words aligned to the words of the transcript the model was sent (#182): one diff the Check stage's
/// repairs read (`restoreBreaks`, `restoreOpeningCue`, `restoreOpener`).
struct Alignment {
    struct Token { var word: String; var range: Range<String.Index> }
    let said: [Token], wrote: [Token]
    /// Per said word, the reply word it is aligned to; per reply word, the said word. nil: dropped / added.
    private(set) var to: [Int?], from: [Int?]

    init(said transcript: String, wrote reply: String) {
        said = Self.tokens(transcript)
        wrote = Self.tokens(reply)
        (to, from) = (Array(repeating: nil, count: said.count), Array(repeating: nil, count: wrote.count))
        var dropped: Set<Int> = [], added: Set<Int> = []
        for change in wrote.map(\.word).difference(from: said.map(\.word)) {
            switch change {
            case let .remove(offset, _, _): dropped.insert(offset)
            case let .insert(offset, _, _): added.insert(offset)
            }
        }
        var j = 0
        for i in said.indices where !dropped.contains(i) {
            while added.contains(j) { j += 1 }
            (to[i], from[j]) = (j, i)
            j += 1
        }
    }

    /// Words as `SpeechMetrics.words` reads them (lowercase, apostrophes inside only), with where each is.
    static func tokens(_ s: String) -> [Token] {
        var out: [Token] = []
        var i = s.startIndex
        while i < s.endIndex {
            guard s[i].isLetter || s[i].isNumber || "'’".contains(s[i]) else { i = s.index(after: i); continue }
            var j = i
            while j < s.endIndex, s[j].isLetter || s[j].isNumber || "'’".contains(s[j]) { j = s.index(after: j) }
            let word = s[i..<j].lowercased().replacingOccurrences(of: "’", with: "'").trimmingCharacters(in: ["'"])
            if !word.isEmpty { out.append(Token(word: word, range: i..<j)) }
            i = j
        }
        return out
    }
}

extension Pipeline {
    private static func saysCancel(_ transcript: String) -> Bool {
        cancelCue.firstMatch(in: transcript, range: NSRange(location: 0, length: (transcript as NSString).length)) != nil
    }

    /// A line break the model flattened goes back between the two words it was said between, when the reply keeps both
    /// next to each other with only spaces before the second. A break with no such place stays lost, for `dropsProtected`.
    static func restoreBreaks(_ output: String, transcript: String) -> String {
        guard output.filter({ $0 == "\n" }).count < transcript.filter({ $0 == "\n" }).count else { return output }
        let a = Alignment(said: transcript, wrote: output)
        var out = "", at = output.startIndex
        for i in a.said.indices.dropLast() {
            let br = transcript[a.said[i].range.upperBound..<a.said[i + 1].range.lowerBound].filter { $0 == "\n" }
            guard !br.isEmpty, let j = a.to[i], a.to[i + 1] == j + 1 else { continue }
            let gap = a.wrote[j].range.upperBound..<a.wrote[j + 1].range.lowerBound
            let space = output[gap].reversed().prefix(while: { $0 == " " || $0 == "\t" }).count
            guard space > 0, !output[gap].dropLast(space).contains(where: \.isWhitespace) else { continue }
            out += output[at..<output.index(gap.upperBound, offsetBy: -space)] + br
            at = gap.upperBound
        }
        return out + output[at...]
    }

    /// Puts back a cue word that opens the transcript when an accepted cleanup lost it (#105): E2B v6 takes an opening
    /// "no" or "sorry" for a self-correction with nothing before it. It goes back capitalized with ", ", and the output's
    /// first word is lowercased unless it is "I" or an "I'" contraction, has more capitals (an acronym), or the transcript
    /// capitalizes it mid-sentence (a name). Not after a spoken cancel ("never mind"), which can take the opener with it.
    static func restoreOpeningCue(_ output: String, transcript: String) -> String {
        guard let cue = transcript.firstMatch(of: openingCue)?.1, !isBlank(output), !saysCancel(transcript),
              Alignment.tokens(output).first?.word != cue.lowercased() else { return output }
        let out = output.drop(while: \.isWhitespace)
        return cue.prefix(1).uppercased() + cue.dropFirst().lowercased() + ", " + lowercasingFirstWord(out, unlessNamedIn: transcript)
    }

    /// Puts back the openers starting the transcript when an accepted cleanup dropped them (#171): E2B v7 drops a
    /// "So" before a question, and an opener with the waffle after it ("And, um, I mean, the vet …"). Only when the
    /// output starts with no opener of its own and its first word is aligned to a word said after them, so a misheard
    /// name ("and I" for a name), a reworded start or a reply that starts inside the opener stays.
    /// They go back as said, capitalized; the output's first word is lowercased as in `restoreOpeningCue`, unless they
    /// end a sentence. Not after a spoken cancel, like `restoreOpeningCue`.
    /// ponytail: openers only at the very start, and a dropped "Okay" before a kept "so" stays dropped.
    static func restoreOpener(_ output: String, transcript: String) -> String {
        guard let m = transcript.firstMatch(of: opener), !isBlank(output), !saysCancel(transcript) else { return output }
        let out = output.drop(while: \.isWhitespace)
        let a = Alignment(said: transcript, wrote: output)
        let after = a.said.drop { $0.range.lowerBound < m.range.upperBound }.map(\.word)
        // Aligned, or spelled letters said after them, joined ("like G P S" → "GPS.", #208).
        let aligned = (a.from.first ?? nil).map { a.said[$0].range.lowerBound >= m.range.upperBound }
            ?? a.wrote.first.map { w in after.indices.contains { after[...$0].joined() == w.word } } ?? false
        guard out.firstMatch(of: opener) == nil, aligned else { return output }
        let lead = m.0.trimmingCharacters(in: .whitespaces).drop(while: { !$0.isLetter })
        let ends = lead.last.map { ".!?".contains($0) } == true
        return lead.prefix(1).uppercased() + lead.dropFirst() + " " + (ends ? String(out) : lowercasingFirstWord(out, unlessNamedIn: transcript))
    }

    /// A screen term must score this by `soundSimilarity` against a run of 1–3 of the spoken words it replaced, joined,
    /// digits read as words, to be a misheard term fixed (#190). Fixes score 0.57–1 ("pop top" → "Poptalk" 0.57,
    /// "cotypers" → "Cotypist" 0.63, "E for B" → "E4B" 1 on skeletons); unrelated names 0–0.25.
    static let swapMin = 0.5
    private static let digitWords = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine"]

    /// #190: where the reply put a screen term in place of spoken words that don't sound like it. A screen term here is
    /// a reply word of 3+ characters, with a letter and not a number, that wasn't said, and that the screen the model saw
    /// has as a `TermExtractor` term or as a word that isn't `isCommonWord`. The words it replaced are the transcript's
    /// between the `Alignment` anchors around it; a term added with none replaced isn't a swap. Each swap: the reply's
    /// unaligned words around the term, and the spoken words to put back when the swap is clear (those words are the
    /// term alone, and it replaced 1–3 words), else nil.
    /// ponytail: spelling, not phonetics; a swap to a name spelled much like the spoken one passes.
    static func screenSwaps(_ output: String, transcript: String, screen: String) -> [(wrote: Range<String.Index>, said: String?)] {
        let shown = Set(Alignment.tokens(screen).map(\.word))
        let a = Alignment(said: transcript, wrote: output)
        let heard = Set(a.said.map(\.word))
        func unsaid(_ w: String) -> Bool {
            w.count >= 3 && shown.contains(w) && !heard.contains(w) && w.contains(where: \.isLetter) && !isNumberPhrase(w)
        }
        guard a.wrote.contains(where: { unsaid($0.word) }) else { return [] }
        let terms = Set(TermExtractor.terms(from: screen, limit: .max).flatMap { Alignment.tokens($0.text).map(\.word) })
        func spoken(_ s: String) -> String { s.map { $0.wholeNumberValue.map { digitWords[$0] } ?? String($0) }.joined() }
        var swaps: [(wrote: Range<String.Index>, said: String?)] = [], j = 0
        while j < a.wrote.count {
            guard a.from[j] == nil else { j += 1; continue }
            let k = (j..<a.wrote.count).first { a.from[$0] != nil } ?? a.wrote.count
            let gap = a.wrote[j..<k], said = a.said[(j == 0 ? 0 : a.from[j - 1]! + 1)..<(k == a.wrote.count ? a.said.count : a.from[k]!)]
            j = k
            let runs = said.indices.flatMap { i in (i + 1...min(i + 3, said.endIndex)).map { spoken(said[i..<$0].map(\.word).joined()) } }
            guard !said.isEmpty, gap.contains(where: { t in
                unsaid(t.word) && (terms.contains(t.word) || !isCommonWord(t.word))
                    && !runs.contains { soundSimilarity(spoken(t.word), $0) >= swapMin }
            }) else { continue }
            let clear = gap.count == 1 && said.count <= 3
            swaps.append((gap.first!.range.lowerBound..<gap.last!.range.upperBound,
                          clear ? String(transcript[said.first!.range.lowerBound..<said.last!.range.upperBound]) : nil))
        }
        return swaps
    }

    /// #190: each clear `screenSwaps` term replaced by the spoken words, capitalized when the term was.
    static func restoreSpoken(_ output: String, transcript: String, screen: String) -> String {
        var out = "", at = output.startIndex
        for s in screenSwaps(output, transcript: transcript, screen: screen) {
            guard let said = s.said else { continue }
            out += output[at..<s.wrote.lowerBound] + (output[s.wrote].first!.isUppercase ? said.prefix(1).uppercased() + said.dropFirst() : said)
            at = s.wrote.upperBound
        }
        return out + output[at...]
    }
}
