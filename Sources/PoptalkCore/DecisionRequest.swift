import Foundation

public enum DecisionKind: String, Codable, Sendable { case noul, choice, score, rank }

/// One question about a state: noul has no options, choice and rank 2–20, score 2–11 levels (lowest first).
public struct DecisionQuestion: Codable, Sendable, Equatable {
    public var kind: DecisionKind, question: String, options: [String]
    public init(kind: DecisionKind, question: String, options: [String]) {
        (self.kind, self.question, self.options) = (kind, question, options)
    }
}

/// The decider's request text (#75, docs/plans/2026-11-29-decision-heads.md §7), a port of training/decider_request.py:
/// the readout and its training data were made from Python's text, so it must match character for character
/// (DecisionRequestTests checks every row of decider_golden.jsonl). The state's token cap needs the tokenizer, so it
/// lives in PoptalkMLX (`DecisionPrompt`).
public enum DecisionRequest {
    public static let promptVersion = "decider-v2"
    public static let codes = (0 ..< 20).map { String(UnicodeScalar(65 + $0)!) }
    public static let answer: [DecisionKind: String] = [
        .noul: "Answer yes or no.", .choice: "Answer with the letter of the best option.",
        .score: "Answer with the letter of the level.", .rank: "Answer with the letter of the best option.",
    ]

    // NSRegularExpression (UTF-16, as Python's code points for these ASCII patterns); `useUnixLineSeparators` makes `^`
    // match only after "\n", as Python's re.M does, not after "\r" or U+2028.
    private static let tag = try! NSRegularExpression(pattern: "<(/?)(state|question)>")
    private static let codeAtLine = try! NSRegularExpression(
        pattern: "^([A-T])\\. ", options: [.anchorsMatchLines, .useUnixLineSeparators])

    /// Neutralises our tags in user text so it can't forge a section; in option text also a line opening with a code
    /// ("B. "), so a multi-line option can't forge the next option.
    public static func escape(_ text: String, option: Bool = false) -> String {
        func sub(_ re: NSRegularExpression, _ s: String, _ template: String) -> String {
            re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: template)
        }
        let t = sub(tag, text, "< $1$2>")
        return option ? sub(codeAtLine, t, "$1) ") : t
    }

    public static func validate(_ q: DecisionQuestion) throws {
        let n = q.options.count
        let ok = switch q.kind {
        case .noul: n == 0
        case .choice, .rank: (2 ... 20).contains(n)
        case .score: (2 ... 11).contains(n)
        }
        if !ok { throw LLMError(description: "bad \(q.kind.rawValue) question with \(n) options") }
    }

    /// The one user message. `state` is already escaped and capped (`DecisionPrompt.tokens` does both, escape first);
    /// the question and options are escaped here.
    public static func messages(state: String, question q: DecisionQuestion) -> [ChatMessage] {
        let opts = zip(codes, q.options).map { "\($0). \(escape($1, option: true))\n" }.joined()
        return [ChatMessage(role: "user", content:
            "<state>\(state)</state>\n<question>\(escape(q.question))</question>\n\(opts)\(answer[q.kind]!)")]
    }
}
