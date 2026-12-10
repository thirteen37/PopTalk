import Foundation
import os
import Testing
@testable import PoptalkCore

private func tempDir() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("history")
}

private let t0 = Date(timeIntervalSince1970: 1_700_000_000)  // whole seconds: ISO 8601 drops fractions

private func sample(_ id: UUID = UUID()) -> HistoryRequest {
    HistoryRequest(id: id, at: t0, app: "Slack", bundleID: "com.tinyspeck.slackmacgap",
                   rawTranscript: "send it to todo list", transcript: "send it to Todoist", boost: ["Todoist"],
                   selection: nil, provider: "mlx", model: "gemma",
                   messages: [ChatMessage(role: "user", content: "<transcript>send it to Todoist</transcript>")],
                   reply: "Send it to Todoist.", outcome: .insert(" Send it to Todoist.", label: "Dictated"), latency: 0.8)
}

private func lines(_ store: HistoryStore) throws -> [Data] {
    store.flush()
    return try String(contentsOf: store.file, encoding: .utf8).split(separator: "\n").map { Data($0.utf8) }
}

@Test func requestDerivesActionTextAndLabelFromOutcome() {
    let r = sample()
    #expect(r.action == "insert" && r.text == " Send it to Todoist." && r.outcome == "Dictated")
    let e = HistoryRequest(id: UUID(), at: t0, app: "", rawTranscript: "x", transcript: "x", provider: "mlx",
                           outcome: .error("Model took too long"), latency: 20)
    #expect(e.action == "error" && e.text == nil && e.outcome == "Model took too long")
}

@Test func appendWritesOneJSONLineEachThatRoundTrips() throws {
    let store = HistoryStore(directory: tempDir()) { true }
    let r = sample()
    let ev = HistoryEvent(.correction, id: r.id, at: t0, by: UUID())
    store.append(r)
    store.append(ev)
    let ls = try lines(store)
    #expect(ls.count == 2)
    #expect(try HistoryStore.decoder.decode(HistoryRequest.self, from: ls[0]) == r)
    #expect(try HistoryStore.decoder.decode(HistoryEvent.self, from: ls[1]) == ev)
    #expect(String(decoding: ls[0], as: UTF8.self).contains(#""type":"request""#))
    #expect(String(decoding: ls[1], as: UTF8.self).contains(#""type":"correction""#))
}

@Test func typedCorrectionEventCarriesTheTextAndOlderEventsStillDecode() throws {
    let ev = HistoryEvent(.typedCorrection, id: UUID(), at: t0, text: "Send it to Todoist.")
    let line = try HistoryStore.encoder.encode(ev)
    #expect(String(decoding: line, as: UTF8.self).contains(#""type":"typedCorrection""#))
    #expect(try HistoryStore.decoder.decode(HistoryEvent.self, from: line) == ev)
    let old = Data(#"{"at":"2023-11-14T22:13:20Z","id":"\#(ev.id)","type":"undo"}"#.utf8)
    #expect(try HistoryStore.decoder.decode(HistoryEvent.self, from: old) == HistoryEvent(.undo, id: ev.id, at: t0))
    // No text key when there's none, so other events' lines are unchanged.
    #expect(!String(decoding: try HistoryStore.encoder.encode(HistoryEvent(.undo, id: ev.id, at: t0)), as: UTF8.self).contains("text"))
}

@Test func statsCountRequestsAndBytesAndWipeRemovesEverything() throws {
    let store = HistoryStore(directory: tempDir()) { true }
    let r = sample()
    store.append(r)
    store.append(HistoryEvent(.undo, id: r.id, at: t0))
    store.saveFile("\(r.id).m4a") { try Data("audio".utf8).write(to: $0) }
    // A replay kept with `scripts/replay.zsh --keep` (#210) lives in the history folder, so a wipe takes it too.
    let kept = store.directory.appendingPathComponent("replays/20261209-120000")
    try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
    try Data("{}".utf8).write(to: kept.appendingPathComponent("out-0.jsonl"))
    let s = store.stats()
    #expect(s.requests == 1 && s.bytes > 5)
    store.wipe()
    #expect(store.stats() == HistoryStore.Stats(requests: 0, bytes: 0))
    #expect(!FileManager.default.fileExists(atPath: store.directory.path))
}

@Test func nothingIsWrittenWhenDisabled() {
    let store = HistoryStore(directory: tempDir()) { false }
    store.append(sample())
    store.saveFile("a.m4a") { try Data("audio".utf8).write(to: $0) }
    store.flush()
    #expect(!FileManager.default.fileExists(atPath: store.directory.path))
}

@Test func writeErrorsAreDropped() {
    let store = HistoryStore(directory: URL(fileURLWithPath: "/dev/null/history")) { true }
    store.append(sample())
    store.saveFile("a.m4a") { _ in throw CocoaError(.fileWriteUnknown) }
    #expect(store.stats().requests == 0)
}

@Test func correctionNeedsSameFieldRecentInsertAndOverlappingSelection() {
    let id = UUID()
    let last = LastInsert(target: "slack", text: " Send it to to do list.", at: t0, requestID: id)
    #expect(last.corrected(by: "to do list", in: "slack", now: t0 + 30) == id)  // part of the insert
    #expect(last.corrected(by: "Please: Send it to to do list. Thanks", in: "slack", now: t0 + 30) == id)  // all of it, and more
    #expect(last.corrected(by: "to do list", in: "mail", now: t0 + 30) == nil)  // other field
    #expect(last.corrected(by: "to do list", in: "slack", now: t0 + 600) == nil)  // too late
    #expect(last.corrected(by: "something else", in: "slack", now: t0 + 30) == nil)
    #expect(last.corrected(by: "  ", in: "slack", now: t0 + 30) == nil)
    #expect(last.corrected(by: nil, in: "slack", now: t0 + 30) == nil)
    #expect(LastInsert(target: "slack", text: "hi", at: t0).corrected(by: "hi", in: "slack", now: t0 + 1) == nil)  // no request id
}

@Test func redictationNeedsNoSelectionSameFieldRecentInsertAndSimilarRawTranscript() {
    let id = UUID()
    let last = LastInsert(target: "notes", text: " Book the green room for Friday.", at: t0, requestID: id,
                          rawTranscript: "book the green room for friday")
    #expect(last.redictated(raw: "book the green room for friday", selection: nil, in: "notes", now: t0 + 10) == id)  // identical
    #expect(last.redictated(raw: "Book the screen room for Friday.", selection: nil, in: "notes", now: t0 + 10) == id)  // near
    #expect(last.redictated(raw: "remind me to water the plants", selection: nil, in: "notes", now: t0 + 10) == nil)  // unrelated
    #expect(last.redictated(raw: "book the green room for friday", selection: nil, in: "mail", now: t0 + 10) == nil)  // other field
    #expect(last.redictated(raw: "book the green room for friday", selection: nil, in: "notes", now: t0 + 31) == nil)  // too late
    #expect(last.redictated(raw: "book the green room for friday", selection: "green room", in: "notes", now: t0 + 10) == nil)  // a correction
    #expect(last.redictated(raw: "book the green room for friday", selection: " ", in: "notes", now: t0 + 10) == id)  // blank isn't a selection
    #expect(last.redictated(raw: "", selection: nil, in: "notes", now: t0 + 10) == nil)
    // No request id (history off), or no raw transcript kept.
    #expect(LastInsert(target: "notes", text: "hi there", at: t0, rawTranscript: "hi there")
        .redictated(raw: "hi there", selection: nil, in: "notes", now: t0 + 1) == nil)
    #expect(LastInsert(target: "notes", text: "hi there", at: t0, requestID: id)
        .redictated(raw: "hi there", selection: nil, in: "notes", now: t0 + 1) == nil)
}

@Test func redictationAfterAnObservedDeletionOrUndoGetsTheLongerWindowFromIt() {
    let id = UUID()
    var last = LastInsert(target: "notes", text: " Move the standup to Thursday.", at: t0, requestID: id,
                          rawTranscript: "move the standup to thursday")
    let near = "Move the stand up to Thursday."
    #expect(last.redictated(raw: near, selection: nil, in: "notes", now: t0 + 40) == nil)  // no deletion: too late
    // Deleted by hand (or undone) at 35 s: the window runs from then.
    last.deletedAt = t0 + 35
    #expect(last.redictated(raw: near, selection: nil, in: "notes", now: t0 + 40) == id)
    #expect(last.redictated(raw: near, selection: nil, in: "notes", now: t0 + 35 + 119) == id)
    #expect(last.redictated(raw: near, selection: nil, in: "notes", now: t0 + 35 + 121) == nil)  // outside both windows
    // Emptied because it was sent: the next take is new, not a repeat.
    #expect(last.redictated(raw: "order more coffee filters", selection: nil, in: "notes", now: t0 + 40) == nil)
    #expect(last.redictated(raw: near, selection: nil, in: "mail", now: t0 + 40) == nil)  // other field
    #expect(last.redictated(raw: near, selection: "standup", in: "notes", now: t0 + 40) == nil)  // a correction
    #expect(Redictation.deletionWindow == 120)
}

@Test func redictationSimilarityIsATokenSequenceRatio() {
    #expect(Redictation.similarity("a b c d", "a b c d") == 1)
    #expect(Redictation.similarity("a b c d", "a x c d") == 0.75)  // 2 × 3 matches / 8 tokens
    #expect(Redictation.similarity("a b c d", "d c b a") == 0.25)  // order matters
    #expect(Redictation.similarity("", "a") == 0)
    #expect(Redictation.window == 30 && Redictation.minSimilarity == 0.6)
}

@Test func redictationEventRoundTripsAndUnknownEventTypesSurviveTheMerge() throws {
    let ev = HistoryEvent(.redictation, id: UUID(), at: t0, by: UUID())
    let line = try HistoryStore.encoder.encode(ev)
    #expect(String(decoding: line, as: UTF8.self).contains(#""type":"redictation""#))
    #expect(try HistoryStore.decoder.decode(HistoryEvent.self, from: line) == ev)
    // A newer Mac's event type this build doesn't know is kept by the merge, not dropped or counted as a request.
    let root = tempDir()
    let (store, _) = mac(root)
    let r = request(at: t0)
    store.append(r)
    store.flush()
    let future = #"{"at":"2023-11-14T22:13:30Z","id":"\#(r.id)","type":"someFutureKind"}"#
    try future.write(to: root.appendingPathComponent("history-B.jsonl"), atomically: true, encoding: .utf8)
    #expect(try store.records().map { String(decoding: $0, as: UTF8.self) } == [encoded(r), future])
    #expect(store.stats().requests == 1)
}

@Test func modelCallRecorderKeepsLastCallAndReply() async throws {
    let calls = ModelCallRecorder()
    let complete = calls.wrap { _, _, _, _ in "reply" }
    _ = try await complete("m", [ChatMessage(role: "user", content: "hi")], false, 1)
    #expect(calls.call == ModelCallRecorder.Call(model: "m", messages: [ChatMessage(role: "user", content: "hi")], reply: "reply", kind: "dictation"))
    let failing = calls.wrap { _, _, _, _ in throw Pipeline.ModelLoading() }
    _ = try? await failing("e", [], true, 1)
    #expect(calls.call == ModelCallRecorder.Call(model: "e", messages: [], reply: nil, kind: "edit"))
}

@Test func modelCallRecorderTakesPromptStatsFromTheWrappedCallAndKindFromJSON() async throws {
    let calls = ModelCallRecorder()
    let complete = calls.wrap { _, _, _, _ in
        // From a child task, as MLXProvider reports from inside its task group.
        await Task { ModelCallRecorder.current?.prompt(tokens: 120, shared: 100) }.value
        return "ok"
    }
    _ = try await complete("m", [], false, 1)
    #expect(calls.call?.kind == "dictation" && calls.call?.promptTokens == 120 && calls.call?.sharedPrefix == 100)
    _ = try await calls.wrap { _, _, _, _ in "ok" }("m", [], true, 1)
    #expect(calls.call?.kind == "edit" && calls.call?.promptTokens == nil && calls.call?.sharedPrefix == nil)
    #expect(ModelCallRecorder.current == nil)  // outside a wrapped call MLXProvider's report is a no-op
}

@Test func modelCallRecorderKeepsTheFirstTokenTimeOfTheCall() async throws {
    // A fake clock (#212): sleeps overshoot on a busy machine, so wall-clock bounds flaked.
    let clock = OSAllocatedUnfairLock(initialState: t0)
    let calls = ModelCallRecorder(now: { clock.withLock { $0 } })
    clock.withLock { $0 += 7 }  // time before the call doesn't count
    _ = try await calls.wrap { _, _, _, _ in
        clock.withLock { $0 += 0.5 }
        await Task { ModelCallRecorder.current?.firstToken() }.value
        clock.withLock { $0 += 2 }
        ModelCallRecorder.current?.firstToken()  // later chunks don't move it
        return "ok"
    }("m", [], false, 1)
    #expect(calls.call?.firstTokenSeconds == 0.5)
    _ = try await calls.wrap { _, _, _, _ in "ok" }("m", [], false, 1)
    #expect(calls.call?.firstTokenSeconds == nil)
}

@Test func requestPromptStatsAreOptionalAndRoundTrip() throws {
    var r = sample()
    (r.kind, r.promptTokens, r.sharedPrefix) = ("dictation", 120, 100)
    #expect(try HistoryStore.decoder.decode(HistoryRequest.self, from: HistoryStore.encoder.encode(r)) == r)
    // A line written before these fields existed still decodes.
    let old = try HistoryStore.decoder.decode(HistoryRequest.self, from: HistoryStore.encoder.encode(sample()))
    #expect(old.kind == nil && old.promptTokens == nil && old.sharedPrefix == nil)
}

@Test func requestCandidatesAreOptionalAndRoundTrip() throws {
    var r = sample()
    r.candidates = [HypCandidate(model: "v2", transcript: "ask Marah now", picked: false),
                    HypCandidate(model: "ultra", transcript: "ask Mara now", picked: true)]
    #expect(try HistoryStore.decoder.decode(HistoryRequest.self, from: HistoryStore.encoder.encode(r)) == r)
    // A request without a pick, or whose recognizers agreed, writes no candidates; an older line decodes.
    let line = try HistoryStore.encoder.encode(sample())
    #expect(!String(decoding: line, as: UTF8.self).contains("candidates"))
    #expect(try HistoryStore.decoder.decode(HistoryRequest.self, from: line).candidates == nil)
}

@Test func requestSpeechModelIsOptionalAndRoundTrips() throws {
    var r = sample()
    r.speechModel = "ultra"
    #expect(try HistoryStore.decoder.decode(HistoryRequest.self, from: HistoryStore.encoder.encode(r)) == r)
    // A line written before #73 has no speechModel and still decodes.
    let line = try HistoryStore.encoder.encode(sample())
    #expect(!String(decoding: line, as: UTF8.self).contains("speechModel"))
    #expect(try HistoryStore.decoder.decode(HistoryRequest.self, from: line).speechModel == nil)
}

// MARK: iCloud sync (#76). A temp directory stands in for iCloud Drive.

private func defaults(_ name: String = "poptalk-test-\(UUID())") -> UserDefaults { UserDefaults(suiteName: name)! }

/// A Mac with its own local history and defaults, syncing via `root` while its defaults' "sync" is true.
private func mac(_ root: URL, sync on: Bool = true) -> (HistoryStore, UserDefaults) {
    let name = "poptalk-test-\(UUID())"
    let d = defaults(name)
    d.set(on, forKey: "sync")
    let sync = HistoryStore.Sync(root: root, defaults: d) { defaults(name).bool(forKey: "sync") }
    return (HistoryStore(directory: tempDir(), sync: sync) { true }, d)
}

private func request(at: Date) -> HistoryRequest {
    var r = sample()
    r.at = at
    return r
}

private func encoded(_ r: some Encodable) throws -> String { String(decoding: try HistoryStore.encoder.encode(r), as: UTF8.self) }

private func contents(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }

private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

@Test func deviceIDIsAStableUUIDAndNamesTheDeviceFile() {
    let d = defaults()
    let id = HistoryStore.deviceID(d)
    #expect(UUID(uuidString: id) != nil && HistoryStore.deviceID(d) == id)
    #expect(HistoryStore.deviceID(defaults()) != id)
    let root = tempDir()
    let sync = HistoryStore.Sync(root: root, defaults: d) { true }
    #expect(sync.deviceID == id && sync.file == root.appendingPathComponent("history-\(id).jsonl"))
}

@Test func syncOffWritesNothingToICloud() {
    let root = tempDir()
    let (store, _) = mac(root, sync: false)
    store.append(sample())
    store.saveFile("a.m4a") { try Data("audio".utf8).write(to: $0) }
    store.checkSync()
    #expect(store.stats().requests == 1)
    #expect(!exists(root))
}

@Test func syncOnMirrorsNewLinesPerWriteAndCopiesOldOnesOnlyWhenAsked() throws {
    let root = tempDir()
    let (store, d) = mac(root, sync: false)
    let (r1, r2) = (request(at: t0), request(at: t0 + 1))
    store.append(r1)
    store.flush()
    d.set(true, forKey: "sync")  // read per write: takes effect at once
    store.startSync(copyExisting: false)
    store.append(r2)
    store.saveFile("a.m4a") { try Data("audio".utf8).write(to: $0) }
    store.flush()
    let synced = try #require(store.sync?.file)
    #expect(try contents(synced) == encoded(r2) + "\n")  // no copy without the confirmation, and no audio
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == [synced.lastPathComponent])
    store.startSync(copyExisting: true)
    store.flush()
    #expect(try contents(synced) == encoded(r1) + "\n" + encoded(r2) + "\n")
    #expect(try FileManager.default.attributesOfItem(atPath: synced.path)[.posixPermissions] as? Int == 0o600)
    d.set(false, forKey: "sync")
    store.append(request(at: t0 + 2))
    store.flush()
    #expect(try contents(synced) == encoded(r1) + "\n" + encoded(r2) + "\n")  // off: stops writing, leaves the file
    store.deleteSyncedCopy()
    store.flush()
    #expect(!exists(synced))
}

@Test func mergedRecordsAreOrderedDeduplicatedAndSkipMalformedAndEvictedFiles() throws {
    let root = tempDir()
    let (store, _) = mac(root)
    let (early, mid, late) = (request(at: t0), request(at: t0 + 10), request(at: t0 + 20))
    let undo = HistoryEvent(.undo, id: late.id, at: t0 + 30)
    store.append(late)
    store.append(mid)
    store.flush()
    let other = [try encoded(mid), "{not json", try encoded(early), try encoded(undo), ""].joined(separator: "\n")
    try other.write(to: root.appendingPathComponent("history-B.jsonl"), atomically: true, encoding: .utf8)
    try "evicted".write(to: root.appendingPathComponent(".history-C.jsonl.icloud"), atomically: true, encoding: .utf8)
    try "x".write(to: root.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
    struct ID: Decodable { var id: UUID }
    let ids = try store.records().map { try HistoryStore.decoder.decode(ID.self, from: $0).id }
    #expect(ids == [early.id, mid.id, late.id, late.id])  // the last is the undo
    let s = store.stats()
    #expect(s.requests == 3 && s.devices == 3 && s.lastSync != nil)
}

@Test func wipingAllMacsLeavesATombstoneOtherMacsHonorOnce() throws {
    let root = tempDir()
    let (a, _) = mac(root)
    let (b, _) = mac(root)
    for m in [a, b] {
        m.startSync(copyExisting: false, now: t0)
        m.append(request(at: t0))
        m.flush()  // each store has its own queue: B's write must land before A's wipe
    }
    a.wipe(allMacs: true, now: t0 + 60)
    a.flush()
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["wiped-\(Int((t0 + 60).timeIntervalSince1970 * 1000))"])
    #expect(!exists(a.directory))
    // C turns sync on after the wipe: the tombstone is older, so C keeps its history.
    let (c, cd) = mac(root, sync: false)
    c.append(request(at: t0))
    c.flush()
    cd.set(true, forKey: "sync")
    c.startSync(copyExisting: true, now: t0 + 120)
    b.checkSync()
    c.checkSync()
    b.flush()
    c.flush()  // C's copy must land before B reads it
    #expect(!exists(b.directory) && !exists(b.sync!.file))
    #expect(b.stats().requests == 1)  // both see only C's request
    #expect(c.stats().requests == 1)
    b.append(request(at: t0 + 200))
    b.checkSync()
    b.flush()
    #expect(exists(b.file))  // honored once
}

@Test func wipingThisMacKeepsOtherMacsCopies() {
    let root = tempDir()
    let (a, _) = mac(root)
    let (b, _) = mac(root)
    a.append(request(at: t0))
    b.append(request(at: t0))
    b.flush()  // B's queue isn't A's: wait for B's write, or the check races it
    a.wipe()
    a.flush()
    #expect(!exists(a.directory) && !exists(a.sync!.file) && exists(b.sync!.file))
    #expect(a.stats().requests == 1)  // B's, merged
}
