import Foundation

/// The reply's words aligned to the words of the transcript the model was sent (#182): one diff the Check stage's
/// repairs read, in place of each searching the reply its own way.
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
    /// The repairs that read the alignment, by `repairs` name. Same results as the ones they replace wherever the
    /// reply keeps the said words in order; the trace's `alignCheck` counts where they differ.
    public static let alignedRepairs: [String: @Sendable (_ out: String, _ said: String) -> String] = [
        "restoreMarks": { restoreMarks($0, transcript: $1) { alignedBreaks($0, transcript: $1) } },
        "openingCue": { alignedOpeningCue($0, transcript: $1) },
        "opener": { alignedOpener($0, transcript: $1) },
    ]

    private static func saysCancel(_ transcript: String) -> Bool {
        cancelCue.firstMatch(in: transcript, range: NSRange(location: 0, length: (transcript as NSString).length)) != nil
    }

    /// A line break the model flattened goes back between the two words it was said between, when the reply keeps both
    /// next to each other with only spaces before the second. A break with no such place stays lost, for `dropsProtected`.
    static func alignedBreaks(_ output: String, transcript: String) -> String {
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

    /// `restoreOpeningCue` off the alignment: the transcript's first word is a cue and the reply's first word isn't it.
    static func alignedOpeningCue(_ output: String, transcript: String) -> String {
        guard let cue = transcript.firstMatch(of: openingCue)?.1, !isBlank(output), !saysCancel(transcript),
              Alignment.tokens(output).first?.word != cue.lowercased() else { return output }
        let out = output.drop(while: \.isWhitespace)
        return cue.prefix(1).uppercased() + cue.dropFirst().lowercased() + ", " + lowercasingFirstWord(out, unlessNamedIn: transcript)
    }

    /// `restoreOpener` off the alignment: the reply's first word is aligned to a word said after the openers.
    static func alignedOpener(_ output: String, transcript: String) -> String {
        guard let m = transcript.firstMatch(of: opener), !isBlank(output), !saysCancel(transcript) else { return output }
        let out = output.drop(while: \.isWhitespace)
        let a = Alignment(said: transcript, wrote: output)
        guard out.firstMatch(of: opener) == nil, let first = a.from.first ?? nil,
              a.said[first].range.lowerBound >= m.range.upperBound else { return output }
        let lead = m.0.trimmingCharacters(in: .whitespaces).drop(while: { !$0.isLetter })
        let ends = lead.last.map { ".!?".contains($0) } == true
        return lead.prefix(1).uppercased() + lead.dropFirst() + " " + (ends ? String(out) : lowercasingFirstWord(out, unlessNamedIn: transcript))
    }
}
