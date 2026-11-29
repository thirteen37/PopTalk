import Foundation

/// One Claude-written decision for the generic decision heads (#75): a state, a question, its options and a target
/// distribution over them (noul: `[p_true]`, no options).
public struct DecisionItem: Codable, Equatable, Sendable {
    public var kind: String, state: String, question: String
    public var options: [String], target: [Double]
    public var family: String?

    public init(kind: String, state: String, question: String, options: [String], target: [Double], family: String? = nil) {
        (self.kind, self.state, self.question, self.options, self.target, self.family) = (kind, state, question, options, target, family)
    }

    /// Whether the item has the shape the heads train on: a kind, an option count in range (noul none, choice and
    /// rank 2-20, score 2-11), a target of one probability (noul) or a distribution over the options, and for a rank
    /// the best option first.
    public var isWellFormed: Bool {
        guard !state.isEmpty, !question.isEmpty, target.allSatisfy({ $0 >= 0 && $0 <= 1 }) else { return false }
        switch kind {
        case "noul": return options.isEmpty && target.count == 1
        case "choice", "score", "rank":
            let max = kind == "score" ? 11 : 20
            guard (2...max).contains(options.count), target.count == options.count,
                  abs(target.reduce(0, +) - 1) <= 1e-3 else { return false }
            return kind != "rank" || zip(target, target.dropFirst()).allSatisfy { $0 >= $1 }
        default: return false
        }
    }

    /// The items of a reply, `{"items": [...]}` or a bare array (bare or in a ``` fence), as `(kept, total)`;
    /// malformed ones are dropped.
    public static func parseCounted(_ reply: String) -> (items: [DecisionItem], total: Int) {
        guard let raw = jsonArray(reply) else { return ([], 0) }
        let kept = raw.compactMap { o -> DecisionItem? in
            guard let d = try? JSONSerialization.data(withJSONObject: o),
                  let it = try? JSONDecoder().decode(DecisionItem.self, from: d), it.isWellFormed else { return nil }
            return it
        }
        return (kept, raw.count)
    }

    public static func parse(_ reply: String) -> [DecisionItem] { parseCounted(reply).items }

    /// The array in `reply`: the value of "items" in the outermost object, else the outermost array.
    public static func jsonArray(_ reply: String, key: String = "items") -> [Any]? {
        if let a = reply.firstIndex(of: "{"), let b = reply.lastIndex(of: "}"), a < b,
           let obj = try? JSONSerialization.jsonObject(with: Data(reply[a...b].utf8)) as? [String: Any],
           let arr = obj[key] as? [Any] { return arr }
        if let a = reply.firstIndex(of: "["), let b = reply.lastIndex(of: "]"), a < b,
           let arr = try? JSONSerialization.jsonObject(with: Data(reply[a...b].utf8)) as? [Any] { return arr }
        return nil
    }
}
