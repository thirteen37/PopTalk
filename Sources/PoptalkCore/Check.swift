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
}
