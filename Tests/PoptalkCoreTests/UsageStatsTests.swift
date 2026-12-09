import Foundation
import Testing
@testable import PoptalkCore

// #202: the Stats tab's counts, per local calendar day, kept with history on or off.

private let cal = Calendar.current

/// A local time on a day of December 2026.
private func at(_ day: Int, _ hour: Int = 10, _ minute: Int = 0) -> Date {
    cal.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
}

private func count(_ s: UsageStats, _ c: UsageStats.Counter, on day: Int) -> Int { s.days[UsageStats.day(at(day))]?[c] ?? 0 }

private let saved = ["Kubernetes", "Grafana", "Postgres"]

@Test func dictationsBucketByLocalDay() {
    var s = UsageStats(since: at(1))
    s.dictated(UUID(), at: at(3, 23, 59), text: "Ship the release notes today.", raw: "ship the release notes today", saved: saved)
    s.dictated(UUID(), at: at(4, 0, 1), text: "Book the room.", raw: "book the room", saved: saved)
    #expect(count(s, .dictations, on: 3) == 1 && count(s, .words, on: 3) == 5)
    #expect(count(s, .dictations, on: 4) == 1 && count(s, .words, on: 4) == 3)
    #expect(s.days.count == 2)
    #expect(UsageStats.day(at(4, 0, 1)) == "2026-12-04")
}

@Test func eachSignalCountsOncePerDictationAndFixedOnce() {
    var s = UsageStats(since: at(1))
    let a = UUID(), b = UUID()
    s.dictated(a, at: at(2), text: "Move the standup to Thursday.", raw: "move the standup to thursday", saved: saved)
    s.dictated(b, at: at(2), text: "Send the deck.", raw: "send the deck", saved: saved)
    s.undone(a)
    s.undone(a)
    s.redictated(a)
    s.redictated(a)
    #expect(count(s, .undos, on: 2) == 1 && count(s, .redictations, on: 2) == 1)
    #expect(count(s, .fixed, on: 2) == 1)
    s.typedFix(b, TypedCorrection(inserted: "Send the deck.", span: "Send the slides.", transcript: "send the deck")!)
    s.typedFix(b, TypedCorrection(inserted: "Send the deck.", span: "Send the final slides.", transcript: "send the deck")!)
    #expect(count(s, .typedFixes, on: 2) == 1 && count(s, .fixed, on: 2) == 2)
    #expect(count(s, .wordsChanged, on: 2) == 1)  // "deck." → "slides.", the first fix only
    #expect(s.keptFraction == 0)
}

@Test func signalsOnUnknownOrNonDictationTakesAreIgnored() {
    var s = UsageStats(since: at(1))
    s.undone(UUID())
    s.redictated(UUID())
    #expect(s.days.isEmpty)
    // A voice edit of something PopTalk didn't dictate here, e.g. its own earlier edit: neither a fix nor own text.
    s.voiceEdit(at: at(2), correcting: UUID(), selection: "the old plan", result: "the new plan")
    #expect(count(s, .voiceEdits, on: 2) == 1 && count(s, .ownTextEdits, on: 2) == 0 && count(s, .fixed, on: 2) == 0)
}

@Test func fixesLandOnTheDictationsDay() {
    var s = UsageStats(since: at(1))
    let id = UUID()
    s.dictated(id, at: at(5, 23, 59), text: "Call the vendor back.", raw: "call the vendor back", saved: saved)
    s.voiceEdit(at: at(6, 0, 1), correcting: id, selection: "vendor", result: "supplier")
    #expect(count(s, .voiceCorrections, on: 5) == 1 && count(s, .fixed, on: 5) == 1 && count(s, .wordsChanged, on: 5) == 1)
    #expect(count(s, .voiceEdits, on: 6) == 1 && count(s, .ownTextEdits, on: 6) == 0)
}

@Test func voiceEditsOfOwnTextAndFailedCorrections() {
    var s = UsageStats(since: at(1))
    let id = UUID()
    s.dictated(id, at: at(2), text: "Lunch at noon.", raw: "lunch at noon", saved: saved)
    s.voiceEdit(at: at(2), correcting: nil, selection: "a paragraph the user wrote", result: "a shorter paragraph")
    #expect(count(s, .voiceEdits, on: 2) == 1 && count(s, .ownTextEdits, on: 2) == 1)
    // An edit that didn't apply still says the dictation needed fixing, but isn't an edit made.
    s.voiceEdit(at: at(2), correcting: id, selection: "noon", result: nil)
    #expect(count(s, .voiceCorrections, on: 2) == 1 && count(s, .voiceEdits, on: 2) == 1 && count(s, .wordsChanged, on: 2) == 0)
}

@Test func wordsChangedCountsEachChangedRunByItsLongerSide() {
    #expect(TypedCorrection.wordsChanged(from: "meet at the cafe on Tuesday", to: "meet at the cafe on Thursday") == 1)
    #expect(TypedCorrection.wordsChanged(from: "one two three", to: "one 2 3 three four") == 3)  // 2,3 for two; four added
    #expect(TypedCorrection.wordsChanged(from: "same words", to: "same words") == 0)
    #expect(TypedCorrection.wordsChanged(from: "", to: "brand new text") == 3)
}

@Test func savedTermUsesCountWhatTheInsertAddedAndTakeBacks() {
    var s = UsageStats(since: at(1))
    let a = UUID(), b = UUID(), c = UUID(), d = UUID()
    // Written: the inserted text spells it more often than the raw transcript.
    s.dictated(a, at: at(2), text: "Check Grafana and Kubernetes.", raw: "check graph ana and Kubernetes", saved: saved)
    #expect(s.terms["grafana"]?.uses == 1 && s.terms["grafana"]?.lastUsed == at(2) && s.terms["kubernetes"] == nil)
    s.undone(a)
    #expect(s.terms["grafana"]?.uses == 0 && s.terms["grafana"]?.lastUsed == at(2))
    s.dictated(b, at: at(3), text: "Restart Postgres and Grafana.", raw: "restart post grass and graph ana", saved: saved)
    s.typedFix(b, TypedCorrection(inserted: "Restart Postgres and Grafana.", span: "Restart Postgres and Graphite.",
                                  transcript: "restart Postgres and Grafana")!)
    #expect(s.terms["grafana"]?.uses == 0 && s.terms["postgres"]?.uses == 1)
    s.dictated(c, at: at(4), text: "Grafana is down.", raw: "graph ana is down", saved: saved)
    s.voiceEdit(at: at(4), correcting: c, selection: "Grafana", result: "The dashboard")
    #expect(s.terms["grafana"]?.uses == 0)
    // A term since deleted from vocabulary loses its entry at the next dictation.
    s.dictated(d, at: at(5), text: "Done.", raw: "done", saved: ["Kubernetes"])
    #expect(s.terms.isEmpty)
}

@Test func learnedTermsCountAddedAndReusedAndUndoTakesThemBack() {
    var s = UsageStats(since: at(1))
    let a = UUID(), b = UUID()
    s.learned(a, at: at(2), added: ["Quillmate"], reused: [])
    s.dictated(a, at: at(2), text: "Open Quillmate.", raw: "open quill mate", saved: saved)
    s.learned(b, at: at(2), added: [], reused: ["Quillmate"])
    s.dictated(b, at: at(2), text: "Quillmate again.", raw: "quill mate again", saved: saved)
    #expect(s.total(.learnedAdded) == 1 && s.total(.learnedReused) == 1)
    s.undone(b)
    #expect(s.total(.learnedAdded) == 1 && s.total(.learnedReused) == 0)
}

@Test func offersShownAcceptedAndPaidOff() {
    var s = UsageStats(since: at(1))
    s.offerShown(at: at(2))
    s.offerShown(at: at(2))
    s.offerAccepted("Grafana", at: at(2))
    #expect(s.total(.offersShown) == 2 && s.total(.offersAccepted) == 1 && s.offersPaidOff(saved: saved) == 0)
    s.dictated(UUID(), at: at(3), text: "Grafana alert.", raw: "graph ana alert", saved: saved)
    #expect(s.offersPaidOff(saved: saved) == 1 && s.terms["grafana"]?.fromOffer == true)
}

@Test func resetClearsDaysAndUsesKeepsLastUsed() {
    var s = UsageStats(since: at(1))
    let id = UUID()
    s.dictated(id, at: at(2), text: "Ping Grafana.", raw: "ping graph ana", saved: saved)
    s.offerAccepted("Grafana", at: at(2))
    s.reset(at: at(3))
    #expect(s.days.isEmpty && s.since == at(3))
    #expect(s.terms["grafana"] == UsageStats.TermUse(uses: 0, lastUsed: at(2), fromOffer: true))
    s.undone(id)  // a take from before the reset counts nothing after it
    #expect(s.days.isEmpty)
}

@Test func rangeSumsAndSummaryFigures() {
    var s = UsageStats(since: at(1))
    for (day, words) in [(1, "One two three."), (3, "Four five."), (3, "Six."), (8, "Seven eight nine ten.")] {
        s.dictated(UUID(), at: at(day), text: words, raw: words.lowercased(), saved: saved)
    }
    let week = s.series(.words, from: at(2), to: at(8))
    #expect(week.count == 7 && week.map(\.value) == [0, 3, 0, 0, 0, 0, 4])
    #expect(week.first?.day == cal.startOfDay(for: at(2)))
    #expect(s.total(.words) == 10 && s.total(.dictations) == 4 && s.activeDays == 3)
    #expect(s.calendarDays(to: at(9)) == 9)
    let id = UUID()
    s.dictated(id, at: at(9), text: "Ten words in this one dictation make it round now.", raw: "x", saved: saved)
    s.voiceEdit(at: at(9), correcting: id, selection: "round", result: "even")
    #expect(s.keptFraction == 0.8)
    #expect(s.wordsChangedPer100 == 5)
    #expect(UsageStats(since: at(1)).keptFraction == nil)
}

// The seed replays history through the same updates, so it must match live counting of the same session.
@Test func seedFromHistoryMatchesLiveCounting() throws {
    let d1 = UUID(), d2 = UUID(), d3 = UUID(), edit = UUID(), own = UUID(), redo = UUID(), failed = UUID()
    var live = UsageStats(since: at(1))
    live.dictated(d1, at: at(1), text: "Deploy to Kubernetes tonight.", raw: "deploy to cooper netties tonight", saved: saved)
    live.offerShown(at: at(1))
    live.dictated(d2, at: at(2), text: "Meet at the cafe on Tuesday.", raw: "meet at the cafe on tuesday", saved: saved)
    live.voiceEdit(at: at(2, 10, 1), correcting: d2, selection: "Tuesday", result: "Thursday")
    live.voiceEdit(at: at(2, 11), correcting: nil, selection: "my own sentence here", result: "my sentence")
    live.dictated(d3, at: at(3), text: "Restart Postgres now.", raw: "restart post grass now", saved: saved)
    live.undone(d3)
    live.dictated(redo, at: at(3, 10, 1), text: "Restart Postgres now please.", raw: "restart post grass now please", saved: saved)
    live.redictated(d3)
    live.typedFix(d1, TypedCorrection(inserted: "Deploy to Kubernetes tonight.", span: "Deploy to Kubernetes tomorrow.",
                                      transcript: "deploy to Kubernetes tonight")!)
    live.offerAccepted("Grafana", at: at(4))

    let enc = HistoryStore.encoder
    func req(_ id: UUID, _ when: Date, raw: String, text: String, selection: String? = nil, label: String = "Dictated",
             offer: String? = nil) -> HistoryRequest {
        let r = HistoryRequest(id: id, at: when, app: "Notes", rawTranscript: raw, transcript: raw, selection: selection,
                               provider: "mlx", outcome: selection == nil ? .insert(text, label: label) : .replaceSelection(text, label: label),
                               vocabularyOffer: offer, latency: 1)
        return r
    }
    let records: [Data] = try [
        enc.encode(req(d1, at(1), raw: "deploy to cooper netties tonight", text: "Deploy to Kubernetes tonight.", offer: "Kubernetes")),
        enc.encode(req(d2, at(2), raw: "meet at the cafe on tuesday", text: "Meet at the cafe on Tuesday.")),
        enc.encode(req(edit, at(2, 10, 1), raw: "make it thursday", text: "Thursday", selection: "Tuesday", label: "Corrected")),
        enc.encode(HistoryEvent(.correction, id: d2, at: at(2, 10, 1), by: edit)),
        enc.encode(req(own, at(2, 11), raw: "shorter", text: "my sentence", selection: "my own sentence here", label: "Edited")),
        enc.encode(req(d3, at(3), raw: "restart post grass now", text: "Restart Postgres now.")),
        enc.encode(HistoryEvent(.undo, id: d3, at: at(3))),
        enc.encode(req(redo, at(3, 10, 1), raw: "restart post grass now please", text: "Restart Postgres now please.")),
        enc.encode(HistoryEvent(.redictation, id: d3, at: at(3, 10, 1), by: redo)),
        // Not applied: neither a dictation nor counted.
        enc.encode(req(failed, at(3, 12), raw: "lost words", text: "Lost words.", label: "App changed — result copied to clipboard")),
        enc.encode(HistoryEvent(.typedCorrection, id: d1, at: at(3, 13), text: "Deploy to Kubernetes tomorrow.")),
        enc.encode(HistoryEvent(.vocabularyAccepted, id: d1, at: at(4), text: "Grafana")),
        Data(#"{"type":"futureKind","id":"\#(UUID())","at":"2026-12-04T00:00:00Z"}"#.utf8),
    ]
    let seeded = UsageStats.seed(records, saved: saved, now: at(9))
    #expect(seeded.days == live.days)
    #expect(seeded.terms == live.terms)
    #expect(seeded.since == at(1))
    #expect(UsageStats.seed([], saved: saved, now: at(9)).since == at(9))
}

@Test func storeSavesCountsOnlyAndSeedsOnce() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("stats.json")
    let store = UsageStatsStore(url: url, now: at(1))
    #expect(store.needsSeed)
    store.seed { UsageStats(since: at(1)) }
    store.update {
        $0.learned(UUID(), at: at(2), added: ["Quillmate"], reused: [])
        $0.dictated(UUID(), at: at(2), text: "A private sentence about Grafana.", raw: "a private sentence about graph ana", saved: saved)
    }
    let json = try String(contentsOf: url, encoding: .utf8)
    #expect(!json.contains("private") && !json.contains("Quillmate"))
    #expect(json.contains("grafana"))
    let perms = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    #expect(perms == 0o600)
    let again = UsageStatsStore(url: url, now: at(5))
    #expect(!again.needsSeed && again.value.since == at(1) && again.value.total(.dictations) == 1)
    again.seed { UsageStats(since: at(5)) }  // no re-seed once a file exists, after a reset too
    #expect(again.value.total(.dictations) == 1)
}

@Test func ownRecordsReadThisMacsFilesOnly() throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let name = "stats-test-\(UUID())"
    let d = UserDefaults(suiteName: name)!
    let sync = HistoryStore.Sync(root: base.appendingPathComponent("icloud"), defaults: d) { false }
    let store = HistoryStore(directory: base.appendingPathComponent("history"), sync: sync) { true }
    let fm = FileManager.default
    try fm.createDirectory(at: store.directory, withIntermediateDirectories: true)
    try fm.createDirectory(at: sync.root, withIntermediateDirectories: true)
    func line(_ id: UUID, _ day: Int) throws -> String {
        try String(decoding: HistoryStore.encoder.encode(HistoryEvent(.undo, id: id, at: at(day))), as: UTF8.self) + "\n"
    }
    let (a, b, c) = (UUID(), UUID(), UUID())
    try (line(a, 2)).write(to: store.file, atomically: true, encoding: .utf8)
    try (line(a, 2) + line(b, 1)).write(to: sync.file, atomically: true, encoding: .utf8)  // this Mac's synced copy
    try (line(c, 3)).write(to: sync.root.appendingPathComponent("history-OTHER.jsonl"), atomically: true, encoding: .utf8)
    let ids = try store.ownRecords().map { try HistoryStore.decoder.decode(HistoryEvent.self, from: $0).id }
    #expect(ids == [b, a])
}
