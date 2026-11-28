import Foundation
import Testing
@testable import PoptalkCore

// #133: the batched training-data teacher (many rows per `claude -p` call).
private func call(_ user: String, system: String = "S", json: Bool = false) -> TeacherBatch.Call {
    TeacherBatch.Call(model: "m", system: system, user: user, json: json)
}

/// Replies to a batch input as a well-behaved teacher would: each input upper-cased.
private func echo(_ input: String) -> String {
    let rows = try! JSONSerialization.jsonObject(with: Data(input.utf8)) as! [[String: String]]
    let replies = rows.map { ["id": $0["id"]!, "reply": $0["input"]!.uppercased()] }
    return String(data: try! JSONSerialization.data(withJSONObject: ["replies": replies]), encoding: .utf8)!
}

private final class Log: @unchecked Sendable {
    private let lock = NSLock()
    private var _inputs: [String] = [], _stored: [String: String] = [:]
    var inputs: [String] { lock.withLock { _inputs } }
    var stored: [String: String] { lock.withLock { _stored } }
    func sent(_ s: String) { lock.withLock { _inputs.append(s) } }
    func store(_ c: TeacherBatch.Call, _ r: String) { lock.withLock { _stored[c.user] = r } }
}

@Test func batchSystemKeepsTheAppPromptFirst() {
    let s = TeacherBatch.system("You clean up dictated speech.")
    #expect(s.hasPrefix("You clean up dictated speech.\n\n"))
    #expect(s.contains("\"replies\""))
}

@Test func keyDependsOnEveryField() {
    let a = call("x")
    #expect(a.key == call("x").key)
    #expect(a.key != call("y").key)
    #expect(a.key != call("x", system: "T").key)
    #expect(a.key != call("x", json: true).key)
    #expect(a.key != TeacherBatch.Call(model: "n", system: "S", user: "x", json: false).key)
}

@Test func parseTakesBareOrFencedJSON() {
    #expect(TeacherBatch.parse(#"{"replies": [{"id": "r1", "reply": "Hi."}]}"#) == ["r1": "Hi."])
    #expect(TeacherBatch.parse("```json\n{\"replies\": [{\"id\": \"r1\", \"reply\": \"Hi.\"}]}\n```") == ["r1": "Hi."])
    #expect(TeacherBatch.parse("Sure! Here you go.") == nil)
    #expect(TeacherBatch.parse(#"{"replies": "nope"}"#) == nil)
    // One bad entry doesn't sink the batch: it is just missing.
    #expect(TeacherBatch.parse(#"{"replies": [{"id": "r1", "reply": 3}, {"id": "r2", "reply": "Ok."}]}"#) == ["r2": "Ok."])
}

@Test func validChecksEachRowOnItsOwn() {
    #expect(TeacherBatch.valid("Done.", json: false))
    #expect(!TeacherBatch.valid("  ", json: false))
    #expect(TeacherBatch.valid(#"{"action": "replace", "text": "Hi"}"#, json: true))
    #expect(!TeacherBatch.valid("Hi", json: true))
}

@Test func answersInBatchesGroupedBySystem() async throws {
    let log = Log()
    let calls = (1...5).map { call("a\($0)") } + (1...2).map { call("e\($0)", system: "E", json: false) }
    let stats = try await TeacherBatch.answer(calls, size: 2, jobs: 2, maxCalls: nil, run: { system, input in
        #expect(system.hasPrefix("S") || system.hasPrefix("E"))
        log.sent(input)
        return echo(input)
    }, store: log.store)
    #expect(log.inputs.count == 4)  // S: 2 + 2 + 1 rows in 3 calls, E: 2 rows in 1
    #expect(log.stored.count == 7 && log.stored["a3"] == "A3")
    #expect(stats.calls == 4 && stats.answered == 7 && stats.malformed == 0)
}

@Test func malformedBatchIsRetriedOnceThenSplit() async throws {
    let log = Log()
    let calls = (1...4).map { call("a\($0)") }
    let stats = try await TeacherBatch.answer(calls, size: 4, jobs: 1, maxCalls: nil, run: { _, input in
        log.sent(input)
        let n = (try! JSONSerialization.jsonObject(with: Data(input.utf8)) as! [Any]).count
        return n > 2 ? "not json" : echo(input)
    }, store: log.store)
    #expect(log.inputs.count == 4)  // 4 rows twice, then 2 + 2
    #expect(log.stored.count == 4)
    #expect(stats.malformed == 2 && stats.calls == 4)
}

@Test func badRowsAreLeftUnansweredNotStored() async throws {
    let log = Log()
    let calls = [call("good", json: true), call("bad", json: true)]
    let stats = try await TeacherBatch.answer(calls, size: 2, jobs: 1, maxCalls: nil, run: { _, input in
        let rows = try! JSONSerialization.jsonObject(with: Data(input.utf8)) as! [[String: String]]
        let replies = rows.map { ["id": $0["id"]!, "reply": $0["input"] == "good" ? #"{"action":"replace"}"# : "oops"] }
        return String(data: try! JSONSerialization.data(withJSONObject: ["replies": replies]), encoding: .utf8)!
    }, store: log.store)
    #expect(log.stored.keys.sorted() == ["good"])
    #expect(stats.answered == 1 && stats.rejected == 1)
}

@Test func maxCallsCapsTheRun() async throws {
    let log = Log()
    let calls = (1...6).map { call("a\($0)") }
    let stats = try await TeacherBatch.answer(calls, size: 2, jobs: 1, maxCalls: 2, run: { _, input in
        log.sent(input)
        return echo(input)
    }, store: log.store)
    #expect(log.inputs.count == 2 && log.stored.count == 4 && stats.calls == 2)
}
