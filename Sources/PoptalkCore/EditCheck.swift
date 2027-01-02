import Foundation

/// Whether an edit's change is made or only offered ("Ask before an unsure edit", on by default): the base model is asked
/// if it is surely the one that was asked for, and that goes together with how many recognizers heard the new words and how
/// much changed. Nothing is trained; the tables and the limit come from invented edits. A change held back is offered for
/// a tap, never dropped.
public enum EditCheck {
    public static let key = "askBeforeUnsureEdits"

    /// Less sure than this is offered: it held back 5 % of the right invented changes.
    static let limit = 0.314

    static let unsure = "Not sure about this one"

    static let rules = """
        You check edits made by voice. A person selected a text and said aloud how to change it. Three speech recognizers each wrote down what they heard, and any of them may have misheard. A program then changed the text. Decide whether the change is surely the one the person asked for.
        It is right when all of these hold:
        - The words that were changed are the ones the person meant. The recognizers may spell them another way, as long as they sound alike.
        - The new words are what the person said. Where the recognizers wrote different words, the one that makes sense in the text was used.
        - The new text reads as a sensible sentence, and nothing else was changed, added or lost.
        - None of the spoken request itself, such as "change" or "to", was written into the text.
        It is wrong when another word was meant, when a misheard word was written in, or when more or less was changed than was asked.
        """

    /// Each signal as its rank among the invented changes, 0...1: the model's answer at every twentieth, how many recognizers
    /// heard the new words, and the words changed.
    private static let answers = [-7.391, -3.217, -2.857, -2.516, -2.225, -1.953, -1.661, -1.343, -0.938, -0.432, 0.126, 0.713, 1.219, 1.751, 2.406, 3.286, 4.061, 5.125, 6.205, 8.364, 17.867]
    private static let heardBy = [0.052, 0.186, 0.327, 0.693]
    private static let changed = [0.712, 0.712, 0.342, 0.215, 0.15, 0.111, 0.081, 0.064, 0.049, 0.036, 0.028, 0.024, 0.02]

    /// A request for another wording of it all: there is no one right change to be sure of.
    private static let rewrite = #"\b(tone|style|voice|casual\w*|(in)?formal\w*|polite\w*|friendl\w*|professional\w*|warm\w*|soft\w*|firm\w*|nicer?|blunt|gentl\w*|stern\w*|direct|short\w*|brief\w*|concise\w*|simpl\w*|tight\w*|trim|condense\w*|summar\w*|plain\w*|wordy|long|rewrite|rephrase|reword|translate|bullets?|list|sound\w*)\b"#

    /// `result`, with a change that isn't sure enough offered instead of made. `heard`: every recognizer's.
    public static func checked(_ result: PipelineResult, selection: String, heard: [String], model: String,
                               score: Pipeline.YesNoScore) async -> PipelineResult {
        guard !heard.isEmpty, !result.asHeard, result.remembered == nil,
              case .replaceSelection(let text, _) = result.outcome, text != selection,
              2 * heard.filter({ $0.range(of: rewrite, options: [.regularExpression, .caseInsensitive]) != nil }).count <= heard.count else { return result }
        let start = Date(), parts = changes(selection, text)
        guard !parts.isEmpty else { return result }
        let messages = questions(selection, text, parts, heard).map { [ChatMessage(role: "system", content: rules), ChatMessage(role: "user", content: $0)] }
        // Not answered: made, as without the check.
        guard let surely = try? await score(model, messages[0]), let another = try? await score(model, messages[1]) else { return result }
        let sure = sureness(answer: (surely - another) / 2, parts: parts, heard: heard)
        var out = result
        let holds = sure < limit
        out.trace.append(StageRecord("editCheck", fired: holds, seconds: Date().timeIntervalSince(start), note: String(format: "%.2f", sure)))
        guard holds else { return out }
        let (from, to) = named(selection, text, parts)
        (out.outcome, out.nearest, out.vocabularyOffer) = (.error(unsure), NearestChange(from: from, to: to, text: text), nil)
        return out
    }

    /// Two questions whose answers lean opposite ways.
    static func questions(_ before: String, _ after: String, _ parts: [(old: [String], new: [String])], _ heard: [String]) -> [String] {
        func list(_ words: [[String]]) -> String {
            let all = words.filter { !$0.isEmpty }.map { $0.joined(separator: " ") }
            return all.isEmpty ? "(nothing)" : all.joined(separator: " … ")
        }
        let shown = (["Text before: \(before)", "Text after: \(after)", "Words taken out: \(list(parts.map(\.old)))", "Words put in: \(list(parts.map(\.new)))"]
            + heard.map { "Heard: \($0)" }).joined(separator: "\n")
        return ["Is this surely the change the person asked for? Reply yes or no.", "Could this be a different change from the one the person asked for? Reply yes or no."]
            .map { shown + "\n\n" + $0 }
    }

    static func sureness(answer: Double, parts: [(old: [String], new: [String])], heard: [String]) -> Double {
        let n = Double(answers.count - 1)
        let rank: Double = if answer <= answers[0] { 0 } else if let i = answers.firstIndex(where: { $0 >= answer }) {
            (Double(i) - (answers[i] - answer) / (answers[i] - answers[i - 1])) / n
        } else { 1 }
        let by = parts.filter { !$0.new.isEmpty }.map { p in heard.filter { says($0, p.new.joined(separator: " ")) }.count }.min() ?? 3
        let words = max(parts.reduce(0) { $0 + $1.old.count }, parts.reduce(0) { $0 + $1.new.count })
        return (rank + heardBy[min(by, 3)] + (words < changed.count ? changed[words] : 0.01)) / 3
    }

    /// The words that went and came, place by place.
    static func changes(_ before: String, _ after: String) -> [(old: [String], new: [String])] {
        let a = before.split(whereSeparator: \.isWhitespace).map(String.init), b = after.split(whereSeparator: \.isWhitespace).map(String.init)
        var gone = Set<Int>(), came = Set<Int>()
        for c in b.difference(from: a) {
            switch c { case .remove(let i, _, _): gone.insert(i); case .insert(let i, _, _): came.insert(i) }
        }
        var out: [(old: [String], new: [String])] = [], (i, j) = (0, 0)
        while i < a.count || j < b.count {
            var part: (old: [String], new: [String]) = ([], [])
            while gone.contains(i) || came.contains(j) {
                if gone.contains(i) { part.old.append(a[i]); i += 1 } else { part.new.append(b[j]); j += 1 }
            }
            if !part.old.isEmpty || !part.new.isEmpty { out.append(part) } else { (i, j) = (i + 1, j + 1) }
        }
        return out
    }

    private static let digits = Dictionary(uniqueKeysWithValues: "zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen twenty"
        .split(separator: " ").enumerated().map { (String($1), String($0)) })

    private static func says(_ heard: String, _ words: String) -> Bool {
        func key(_ s: String) -> String { s.lowercased().split { !$0.isLetter && !$0.isNumber }.map { digits[String($0)] ?? String($0) }.joined() }
        return key(heard).contains(key(words)) || key(words).isEmpty
    }

    /// The change in words for the offer; words only added or taken out come with the word before or after them.
    static func named(_ before: String, _ after: String, _ parts: [(old: [String], new: [String])]) -> (String, String) {
        let (old, new) = (parts.map(\.old), parts.map(\.new))
        func join(_ x: [[String]]) -> String { x.filter { !$0.isEmpty }.map { $0.joined(separator: " ") }.joined(separator: " … ") }
        // A moved word went and came the same: named with the words around, like one only added.
        if !join(old).isEmpty, !join(new).isEmpty, join(old) != join(new) {
            // "cups." to "mugs.": the mark stays, so it isn't part of the change.
            let (x, y) = (join(old), join(new))
            return x.count > 1 && y.count > 1 && x.last == y.last && x.last!.isPunctuation ? (String(x.dropLast()), String(y.dropLast())) : (x, y)
        }
        let a = before.split(whereSeparator: \.isWhitespace).map(String.init), b = after.split(whereSeparator: \.isWhitespace).map(String.init)
        let p = zip(a, b).prefix { $0 == $1 }.count, q = zip(a.reversed(), b.reversed()).prefix { $0 == $1 }.count
        let front = max(0, min(p, a.count, b.count) - 1), back = min(q, min(a.count, b.count) - min(p, a.count, b.count))
        let tail = p == 0 && back > 0 ? back - 1 : back
        return (a[front..<max(front, a.count - tail)].joined(separator: " "), b[front..<max(front, b.count - tail)].joined(separator: " "))
    }
}
