import CryptoKit
import Foundation

/// The training-data teacher in batches (#133): many rows per call to a chat model (`claude -p`), the app's own system
/// prompt plus `instructions`, a JSON array of `{id, input}` in and `{"replies": [{id, reply}]}` out. Each reply is
/// checked on its own (`valid`); a batch that doesn't parse is sent once more, then split in two. Rows without a valid
/// reply are left unanswered for the caller's next round. Only invented training text is sent.
public enum TeacherBatch {
    /// One model call the app's Pipeline would make: its system and user message, JSON mode for edits.
    public struct Call: Hashable, Sendable {
        public var model: String, system: String, user: String, json: Bool
        public init(model: String, system: String, user: String, json: Bool) {
            (self.model, self.system, self.user, self.json) = (model, system, user, json)
        }
        /// The cache key: every field, hashed.
        public var key: String {
            let d = SHA256.hash(data: Data([model, json ? "json" : "text", system, user].joined(separator: "\u{0}").utf8))
            return d.map { String(format: "%02x", $0) }.joined()
        }
    }

    public struct Stats: Sendable {
        public var calls = 0, answered = 0, rejected = 0, malformed = 0
    }

    /// `(system, input)` → the model's reply text. Throws when the call itself fails (the caller retries those).
    public typealias Run = @Sendable (_ system: String, _ input: String) async throws -> String

    public static let instructions = """
    Batch mode: the user message is a JSON array of inputs, each {"id": "…", "input": "…"}, where "input" is one \
    user message. Answer each input on its own, exactly as you would if it were the only user message, following \
    every instruction above; inputs never see each other. Reply with only a JSON object {"replies": [{"id": "…", \
    "reply": "…"}]}: one entry per input, with its id, and "reply" your whole reply to that input as a string (a JSON \
    reply goes in as a string). No other text.
    """

    public static func system(_ appSystem: String) -> String { appSystem + "\n\n---\n" + instructions }

    static func input(_ calls: [Call]) -> String {
        let rows = calls.enumerated().map { ["id": "r\($0.offset + 1)", "input": $0.element.user] }
        let d = try! JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: d, as: UTF8.self)
    }

    /// id → reply from a batch reply (bare, or in a ``` fence); entries that aren't {id, reply} strings are skipped.
    /// Nil when there is no {"replies": [...]} object at all.
    public static func parse(_ text: String) -> [String: String]? {
        guard let a = text.firstIndex(of: "{"), let b = text.lastIndex(of: "}"), a < b,
              let obj = try? JSONSerialization.jsonObject(with: Data(text[a...b].utf8)) as? [String: Any],
              let replies = obj["replies"] as? [Any] else { return nil }
        var out: [String: String] = [:]
        for case let r as [String: Any] in replies {
            if let id = r["id"] as? String, let reply = r["reply"] as? String, out[id] == nil { out[id] = reply }
        }
        return out
    }

    /// A reply worth caching: not blank, and for an edit a JSON object. Content checks are gen.py's.
    public static func valid(_ reply: String, json: Bool) -> Bool {
        let t = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return false }
        return !json || (try? JSONSerialization.jsonObject(with: Data(t.utf8))) is [String: Any]
    }

    private actor Counter {
        var stats = Stats()
        let max: Int?
        init(max: Int?) { self.max = max }
        func take() -> Bool {
            if let max, stats.calls >= max { return false }
            stats.calls += 1
            return true
        }
        func add(answered: Int = 0, rejected: Int = 0, malformed: Int = 0) {
            stats.answered += answered; stats.rejected += rejected; stats.malformed += malformed
        }
    }

    /// Answers `calls`, grouped by system prompt and JSON mode, `size` per model call, `jobs` calls at once, at most
    /// `maxCalls` calls (a dry run). `store` gets each valid reply.
    public static func answer(_ calls: [Call], size: Int, jobs: Int, maxCalls: Int?, run: @escaping Run,
                              store: @escaping @Sendable (Call, String) -> Void) async throws -> Stats {
        var groups: [String: [Call]] = [:], order: [String] = []
        for c in calls {
            let g = "\(c.json)\u{0}\(c.system)"
            if groups[g] == nil { order.append(g) }
            groups[g, default: []].append(c)
        }
        let chunks = order.flatMap { g in stride(from: 0, to: groups[g]!.count, by: size).map { Array(groups[g]![$0..<min($0 + size, groups[g]!.count)]) } }
        let counter = Counter(max: maxCalls)

        @Sendable func send(_ chunk: [Call]) async throws {
            for attempt in 0..<2 {
                guard await counter.take() else { return }
                let text = try await run(system(chunk[0].system), input(chunk))
                guard let replies = parse(text) else {
                    await counter.add(malformed: 1)
                    if attempt == 0 { continue }
                    break
                }
                var ok = 0
                for (i, c) in chunk.enumerated() {
                    if let r = replies["r\(i + 1)"], valid(r, json: c.json) { store(c, r); ok += 1 }
                }
                await counter.add(answered: ok, rejected: chunk.count - ok)
                return
            }
            guard chunk.count > 1 else { return }  // one row that never parses: left unanswered
            let mid = chunk.count / 2
            try await send(Array(chunk[..<mid]))
            try await send(Array(chunk[mid...]))
        }

        try await withThrowingTaskGroup(of: Void.self) { group in
            var next = 0
            for _ in 0..<min(jobs, chunks.count) { let c = chunks[next]; next += 1; group.addTask { try await send(c) } }
            while try await group.next() != nil, next < chunks.count {
                let c = chunks[next]; next += 1
                group.addTask { try await send(c) }
            }
            try await group.waitForAll()
        }
        return await counter.stats
    }
}
