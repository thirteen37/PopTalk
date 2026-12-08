import Foundation
import PoptalkCore

// `pipeline --model claude-cli:MODEL` (#133): the training-data teacher through the Claude Code CLI (`claude -p`, the
// owner's login; no API key), in batches (TeacherBatch). Rows run through the app's Pipeline with E4B's prompts (--prompts default: the adapters') and
// guards, as the E4B teacher's do; only the completion is Claude's. Rounds: run every row with replies from the cache;
// each model call a row still needs is a miss; answer the misses in batches into the cache; repeat until no misses (a
// follow-up call or a rejected reply gets another round). Rows still unanswered come out as label "error".

/// One reply per file, keyed by TeacherBatch.Call.key, so reruns cost no calls.
struct ReplyCache: Sendable {
    let dir: URL
    func get(_ c: TeacherBatch.Call) -> String? { try? String(contentsOf: dir.appendingPathComponent(c.key + ".txt"), encoding: .utf8) }
    func put(_ c: TeacherBatch.Call, _ reply: String) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? reply.write(to: dir.appendingPathComponent(c.key + ".txt"), atomically: true, encoding: .utf8)
    }
}

struct TeacherMiss: Error {}

final class Misses: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [String: TeacherBatch.Call] = [:]
    func add(_ c: TeacherBatch.Call) { lock.withLock { calls[c.key] = c } }
    /// Sorted by the stored key, once per round. Per row, use `count`: `all` there made the round quadratic (#156).
    var all: [TeacherBatch.Call] { lock.withLock { calls.sorted { $0.key < $1.key }.map(\.value) } }
    var count: Int { lock.withLock { calls.count } }
}

struct CLIError: Error, CustomStringConvertible { var description: String }

/// One `claude -p` call: `system` as the whole system prompt, `input` on stdin, no tools, MCP, CLAUDE.md, memory or
/// session; `--safe-mode` keeps the login (`--bare` would need an API key). Returns the reply text; logs token counts.
@Sendable func claudeCall(model: String, system: String, input: String) async throws -> String {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("poptalk-claude-\(UUID())")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = ["claude", "-p", "--model", model, "--safe-mode", "--tools", "", "--strict-mcp-config",
                   "--no-session-persistence", "--output-format", "json", "--system-prompt", system]
    p.currentDirectoryURL = dir
    var env = ProcessInfo.processInfo.environment
    env["CLAUDECODE"] = nil  // set inside a Claude Code session; the child is its own session
    env["CLAUDE_CODE_ENTRYPOINT"] = nil
    p.environment = env
    let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
    (p.standardInput, p.standardOutput, p.standardError) = (stdin, stdout, stderr)
    // Not waitUntilExit: on a cooperative thread it once never returned after the child had exited and been reaped.
    let exit = AsyncStream.makeStream(of: Int32.self)
    p.terminationHandler = { exit.continuation.yield($0.terminationStatus); exit.continuation.finish() }
    try p.run()
    async let out = Task.detached { stdout.fileHandleForReading.readDataToEndOfFile() }.value
    async let err = Task.detached { stderr.fileHandleForReading.readDataToEndOfFile() }.value
    stdin.fileHandleForWriting.write(Data(input.utf8))
    try? stdin.fileHandleForWriting.close()
    let killer = Task.detached { try await Task.sleep(for: .seconds(900)); p.terminate() }
    let (o, e) = await (out, err)
    var status: Int32 = -1
    for await s in exit.stream { status = s }
    killer.cancel()
    guard status == 0,
          let env = try? JSONSerialization.jsonObject(with: o) as? [String: Any], env["is_error"] as? Bool != true,
          let result = env["result"] as? String else {
        let msg = (try? JSONSerialization.jsonObject(with: o) as? [String: Any])?["result"] as? String
        throw CLIError(description: "claude exit \(status): \((msg ?? String(decoding: e, as: UTF8.self)).prefix(300))")
    }
    let u = env["usage"] as? [String: Any] ?? [:]
    let n = { (k: String) in u[k] as? Int ?? 0 }
    FileHandle.standardError.write(Data(String(format: "  call: in %d (+%d cached) out %d tokens, $%.3f\n", n("input_tokens"),
        n("cache_read_input_tokens") + n("cache_creation_input_tokens"), n("output_tokens"), env["total_cost_usd"] as? Double ?? 0).utf8))
    return result
}

/// A failed call (not a malformed reply) gets two more tries, 30 s and 120 s later; then the run stops. The cache
/// keeps what finished, so a rerun picks up there.
func claudeRun(model: String) -> TeacherBatch.Run {
    { system, input in
        var last: Error?
        for wait in [0, 30, 120] {
            if wait > 0 { try await Task.sleep(for: .seconds(wait)) }
            do { return try await claudeCall(model: model, system: system, input: input) } catch {
                last = error
                FileHandle.standardError.write(Data("  \(error)\n".utf8))
            }
        }
        throw last!
    }
}

@MainActor func claudePipeline(_ items: [Item], model: String, emit: (PipelineOut) -> Void) async throws {
    // --prompts default (#156): the prompts the adapters train and run on (Prompts.dictationSystem / editSystem), as
    // any non-E4B id gets them; E2B's id, so no adapter-only step (term recasing) runs that `render` doesn't. Else E4B's.
    let pipelineModel = opt("--prompts") == "default" ? ModelSettings.e2b : ModelSettings.e4b
    try await claudeRounds(items, model: model, run: { try await runPipeline($0, model: pipelineModel, complete: $1) },
                           unanswered: { PipelineOut(id: $0.id, label: "error", output: "no teacher reply") }, emit: emit)
}

/// `format` (#170): each item's `input` through `Pipeline.format` in its `style`, the model called at any length, with
/// Claude's replies: the app's own format prompt and word check. `passed` nil: no reply.
struct FormatOut: Encodable { var id, output: String; var reply: String?; var passed: Bool? }

@MainActor func claudeFormat(_ items: [Item], model: String, emit: (FormatOut) -> Void) async throws {
    try await claudeRounds(items, model: model, run: { it, complete in
        let (text, run) = await Pipeline.format(it.input ?? "", style: it.style, keep: [], model: "teacher", call: complete, minWords: 0)
        return FormatOut(id: it.id, output: text, reply: run?.reply, passed: run?.passed)
    }, unanswered: { FormatOut(id: $0.id, output: "", passed: nil) }, emit: emit)
}

/// The teacher's rounds: run every item with replies from the cache; each model call an item still needs is a miss;
/// answer the misses in batches into the cache; repeat until no misses, at most 5 rounds. Items never answered
/// come out as `unanswered`.
@MainActor func claudeRounds<O: Encodable>(_ items: [Item], model: String, run: (Item, @escaping Pipeline.Complete) async throws -> O,
                                           unanswered: (Item) -> O, emit: (O) -> Void) async throws {
    let cache = ReplyCache(dir: URL(fileURLWithPath: opt("--cache") ?? "training/out/claude-cache"))
    let size = opt("--batch").flatMap(Int.init) ?? 25, jobs = opt("--jobs").flatMap(Int.init) ?? 4
    var budget = opt("--max-batches").flatMap(Int.init)  // a dry run: at most this many calls in all
    var outs: [String: O] = [:]
    for round in 1...5 {
        let misses = Misses()
        for it in items where outs[it.id] == nil {
            let before = misses.count
            let complete: Pipeline.Complete = { _, messages, json, _ in
                let c = TeacherBatch.Call(model: model, system: messages.first { $0.role == "system" }?.content ?? "",
                                          user: messages.last { $0.role == "user" }?.content ?? "", json: json)
                if let r = cache.get(c) { return r }
                misses.add(c)
                throw TeacherMiss()
            }
            let out = try await run(it, complete)
            if misses.count == before { outs[it.id] = out }
        }
        let todo = misses.all
        FileHandle.standardError.write(Data("round \(round): \(outs.count)/\(items.count) rows done, \(todo.count) calls to make\n".utf8))
        guard !todo.isEmpty, round < 5, budget ?? 1 > 0 else { break }
        let stats = try await TeacherBatch.answer(todo, size: size, jobs: jobs, maxCalls: budget, run: claudeRun(model: model),
                                                  store: { cache.put($0, $1) })
        budget = budget.map { $0 - stats.calls }
        FileHandle.standardError.write(Data(("round \(round): \(stats.calls) batch calls, \(stats.answered) replies, "
            + "\(stats.rejected) rejected, \(stats.malformed) malformed\n").utf8))
    }
    for it in items { emit(outs[it.id] ?? unanswered(it)) }
}
