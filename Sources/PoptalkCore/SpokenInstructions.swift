import Foundation

// The spoken-instruction pass: words said about the text ("colon", "slash", "put that in quotes", "that's j o a n")
// carried out by the cleanup model with its own LoRA adapter (`ModelSettings.instructionFineTune`) after the prepass and
// before cleanup. Which words those are is the model's call; code only checks the form of its reply.
extension Pipeline {
    /// The adapter's whole prompt, byte for byte `PROMPT` in training/meta_data.py; a change needs a retrain.
    static let instructionPrompt = "Find words in this dictation that are said about the text rather than being part of it: a spoken symbol or "
        + "punctuation mark, how to write or spell something, or a line break. Reply with one line per change, \"words as heard => as written\", or NONE."

    /// `said` with the instructions in it carried out, as said when the call fails or its reply doesn't fit, and how that went, for the trace.
    static func instructionsCarriedOut(_ said: String, model: String, call: Complete) async -> (text: String, seconds: Double, note: String?) {
        let start = Date(), words = said.split(whereSeparator: \.isWhitespace).count
        let messages = [ChatMessage(role: "system", content: instructionPrompt), ChatMessage(role: "user", content: said)]
        // A reply names each changed run twice; one longer than that is no list of edits.
        let reply = try? await $replyLimit.withValue(said.count * 2 + 80) { try await call(model, messages, false, 1 + 0.02 * Double(words)) }
        let seconds = Date().timeIntervalSince(start)
        guard let reply else { return (said, seconds, "failed") }
        guard let (text, left) = carryOut(reply, in: said) else { return (said, seconds, "void") }
        return (text, seconds, left > 0 ? "left out:\(left)" : nil)
    }

    /// `said` with the reply's edits in, made left to right: each line changes the first place its left side is found
    /// after the edit before it. Nil when a line isn't an edit or its left side isn't there. An edit that doesn't
    /// `showsInstruction` is left out and counted; the others stay.
    static func carryOut(_ reply: String, in said: String) -> (text: String, left: Int)? {
        let lines = reply.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n")
            .filter { $0.trimmingCharacters(in: .whitespaces) != "NONE" }
        guard !lines.isEmpty else { return (said, 0) }
        let ns = said as NSString
        var out = "", at = 0, left = 0
        for line in lines {
            guard let sep = line.range(of: " => ") else { return nil }
            let x = line[..<sep.lowerBound].replacingOccurrences(of: "\\n", with: "\n"), y = line[sep.upperBound...].replacingOccurrences(of: "\\n", with: "\n")
            // Transparent bounds: the character before `at` still counts for the lookbehind.
            guard !x.isEmpty, let re = try? NSRegularExpression(pattern: #"(?<!\w)"# + NSRegularExpression.escapedPattern(for: x) + #"(?!\w)"#),
                  let r = re.firstMatch(in: said, options: .withTransparentBounds, range: NSRange(location: at, length: ns.length - at))?.range
            else { return nil }
            out += ns.substring(with: NSRange(location: at, length: r.location - at))
            if showsInstruction(x, y) { out += x.contains("\"") ? y : curled(y, after: out.last) } else { (out, left) = (out + ns.substring(with: r), left + 1) }
            at = NSMaxRange(r)
        }
        out += ns.substring(from: at)
        return (out.replacingOccurrences(of: #"[ \t]*(\n+)[ \t]*"#, with: "$1", options: .regularExpression), left)
    }

    /// The straight quotes the adapter writes as the ones the prepass writes: opening at the start of a word, closing elsewhere.
    private static func curled(_ y: String, after before: Character?) -> String {
        var last = before
        return String(y.map { c in
            defer { last = c }
            return c != "\"" ? c : last.map { $0.isWhitespace || "([{—/".contains($0) } ?? true ? "“" : "”"
        })
    }

    static func isSpelledOut(_ s: String) -> Bool { spelledOut.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil }

    private static let spelledOut = try! NSRegularExpression(pattern: #"(?<!\w)(?:[^\W\d_][ ,-]+){2,}[^\W\d_](?!\w)"#)

    /// Whether `x` => `y` has the form of an instruction carried out, whatever its words are (`fits` in
    /// training/meta_data.py): `y` says nothing `x` didn't (its words are `x`'s, in order, perhaps joined), and it shows
    /// something the words can't say themselves: a mark, symbol or line break `x` lacks, words joined, capitals, or a
    /// word `x` spells out. An instruction carried out also uses up the words that said it, so but for a spelled word `y`
    /// has fewer ("data base" => "database" was never asked for). An edit that only drops or rewords what was said is no instruction; that is the cleanup model's job.
    static func showsInstruction(_ x: String, _ y: String) -> Bool {
        func words(_ s: String) -> [String] { s.lowercased().split { !$0.isLetter }.map(String.init) }
        let said = words(x)
        var at = 0, used = 0, joined = false
        for w in words(y) {
            var found: (end: Int, run: Int)?
            for i in at..<max(at, said.count) where found == nil {
                var run = ""
                for j in i..<said.count where run.count < w.count {
                    run += said[j]
                    if run == w { found = (j + 1, j + 1 - i) }
                }
            }
            guard let found else { return false }
            (at, used, joined) = (found.end, used + found.run, joined || found.run > 1)
        }
        func marks(_ s: String) -> [Character: Int] {
            // Curly and straight quotes are one mark: a new style of quote is no instruction.
            s.replacingOccurrences(of: "[“”]", with: "\"", options: .regularExpression)
                .replacingOccurrences(of: "[‘’]", with: "'", options: .regularExpression).reduce(into: [:]) { if !$1.isLetter, !$1.isNumber, !" ,.".contains($1) { $0[$1, default: 0] += 1 } }
        }
        let had = marks(x)
        func stops(_ s: String) -> Int { s.count(where: { ",.".contains($0) }) }
        func capitals(_ s: String) -> Int { s.count(where: \.isUppercase) }
        // An emoji only for someone who says "emoji": the word "heart" alone is a word. ("™" and "→" show as text, so not those.)
        func hasEmoji(_ s: String) -> Bool { s.unicodeScalars.contains { $0.properties.isEmojiPresentation || $0 == "\u{FE0F}" } }
        if hasEmoji(y), !hasEmoji(x), !said.contains("emoji"), !said.contains("emojis") { return false }
        if isSpelledOut(x) { return true }
        return used < said.count
            && (marks(y).contains { $1 > had[$0, default: 0] } || joined || capitals(y) > capitals(x) || stops(y) > stops(x))
    }

    /// "change X to Y" with Y written as marks only ("/", "://") and X there exactly once: the marks in its place, a
    /// closing mark on the word before, nothing left after "//". Nil otherwise, for the paths a change took before.
    static func changeToMarks(_ x: String, _ y: String, selection: String) -> String? {
        guard !y.isEmpty, y.allSatisfy({ !$0.isLetter && !$0.isNumber && !$0.isWhitespace }) else { return nil }
        // One dash for the three it can be written as; the same length, so ranges carry over.
        let dashed = { (s: String) in s.replacingOccurrences(of: #"[—–]"#, with: "-", options: .regularExpression) }
        let (ns, x) = (selection as NSString, dashed(x))
        let bounded = x.first.map { $0.isLetter || $0.isNumber } == true
        guard let re = try? NSRegularExpression(pattern: bounded ? #"(?<!\w)"# + NSRegularExpression.escapedPattern(for: x) + #"(?!\w)"#
                                                                 : NSRegularExpression.escapedPattern(for: x), options: .caseInsensitive) else { return nil }
        let found = x.isEmpty ? [] : re.matches(in: dashed(selection), range: NSRange(location: 0, length: ns.length))
        guard found.count == 1, let r = found.first?.range else { return nil }
        var (before, after) = (ns.substring(to: r.location), Substring(ns.substring(from: NSMaxRange(r))))
        if let c = y.first, ":;,.!?".contains(c) { while before.last == " " { before.removeLast() } }
        if y.hasSuffix("//") { after = after.drop { $0 == " " } }
        return before + y + after
    }
}
