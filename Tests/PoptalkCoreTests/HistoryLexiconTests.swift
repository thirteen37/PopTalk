import Foundation
import Testing
@testable import PoptalkCore

// #206: names and jargon from earlier dictations and typed fixes, held in memory and listed in the cleanup prompt.

private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
private let day: TimeInterval = 86_400

private func dictation(_ text: String, at: Date = t0, id: UUID = UUID(), selection: String? = nil,
                       label: String = "Dictated") -> HistoryRequest {
    HistoryRequest(id: id, at: at, app: "Notes", rawTranscript: text, transcript: text, selection: selection, provider: "mlx",
                   outcome: selection == nil ? .insert(text, label: label) : .replaceSelection(text, label: label), latency: 1)
}

private func line(_ r: some Encodable) -> Data { try! HistoryStore.encoder.encode(r) }

private func tempDir() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("history")
}

@Test func lexiconKeepsNamesMixedCaseCapsAndPhrasesButNotWordsOrNumbers() {
    let terms = HistoryLexicon.terms(in: "Thanks, ask Velmora Okafor about the OKR doc in QuillDesk.\nInbox is clear. Meet at 4 PM in Harbor View, or 2027.")
    #expect(terms.contains("Velmora Okafor") && terms.contains("OKR") && terms.contains("QuillDesk") && terms.contains("Harbor View"))
    // A capitalized dictionary word starting a line or sentence isn't a term; nor is a number.
    #expect(!terms.contains("Thanks") && !terms.contains("Inbox") && !terms.contains("2027") && !terms.contains("4 PM"))
    // A possessive is the name.
    #expect(HistoryLexicon.terms(in: "It was Tarnwick's idea.") == ["Tarnwick"])
    #expect(HistoryLexicon.terms(in: "I'm sure we can't wait. Don't worry.").isEmpty)
    // "I" after a word opening a line isn't part of a name: "Should I" is just "Should" (#206 replay).
    #expect(Set(HistoryLexicon.terms(in: "Should I ask Velmora?\nAlso I think so.\nWhen I see Brindelle Okafor.")) == ["Velmora", "Brindelle Okafor"])
}

@Test func lexiconTakesUnflaggedInsertsAndTypedFixes() {
    let lex = HistoryLexicon()
    let kept = dictation("Send it to Velmora.", at: t0), undone = dictation("Ping Corbex today.", at: t0 + 10)
    let typedOver = dictation("Ask Brindle about it.", at: t0 + 20), repeated = dictation("Call Zorvath now.", at: t0 + 30)
    let voiced = dictation("Loop in Pellam.", at: t0 + 40)
    for r in [kept, undone, typedOver, repeated, voiced] { lex.add(line(r)) }
    // An edit's text is the selection rewritten: only a voice correction's counts.
    lex.add(line(dictation("Quorrin and Selvy", at: t0 + 50, selection: "x", label: "Edited")))
    lex.add(line(dictation("Ottaline", at: t0 + 60, selection: "Otta line", label: "Corrected")))
    lex.add(line(HistoryEvent(.undo, id: undone.id, at: t0 + 70)))
    lex.add(line(HistoryEvent(.typedCorrection, id: typedOver.id, at: t0 + 80, text: "Ask Brindell about it.")))
    lex.add(line(HistoryEvent(.typedCorrection, id: typedOver.id, at: t0 + 90, text: "Ask Brindelle about it.")))
    lex.add(line(HistoryEvent(.redictation, id: repeated.id, at: t0 + 100, by: UUID())))
    lex.add(line(HistoryEvent(.correction, id: voiced.id, at: t0 + 110, by: UUID())))
    lex.add(Data("not json".utf8))
    #expect(Set(lex.terms(at: t0 + 200).map(\.text)) == ["Velmora", "Ottaline", "Brindelle"])
    #expect(lex.flagged(undone.id) && !lex.flagged(kept.id))
    lex.clear()
    #expect(lex.terms(at: t0 + 200).isEmpty)
}

@Test func lexiconRanksByUseAndRecencyAndKeepsTheLatestSpelling() {
    let lex = HistoryLexicon()
    lex.load([line(dictation("Ask Velmora.", at: t0)), line(dictation("Ask Velmora again.", at: t0 + day)),
              line(dictation("And VELMORA.", at: t0 + 2 * day)), line(dictation("Ping Corbex.", at: t0 + 2 * day)),
              line(dictation("Ping Halvard.", at: t0 - 60 * day))])
    let terms = lex.terms(at: t0 + 3 * day)
    #expect(terms.map(\.text) == ["VELMORA", "Corbex", "Halvard"])
    #expect(terms[0].count == 3 && terms[0].lastUsed == t0 + 2 * day)
    // load replaces what was there.
    lex.load([line(dictation("Ping Corbex.", at: t0))])
    #expect(lex.terms(at: t0).map(\.text) == ["Corbex"])
}

@Test func picksOnlyTermsThatSoundOrSpellCloseToWhatWasSaid() {
    let lex = ["Velmora", "Corbex", "Harbor View", "Brindelle Okafor", "QuillDesk"]
    // Near misses, by spelling or sound; casing alone on a name.
    #expect(Pipeline.lexiconPicks("send it to vel mora", lexicon: lex, saved: []) == ["Velmora"])
    #expect(Pipeline.lexiconPicks("ask brin dell about it", lexicon: lex, saved: []) == ["Brindelle Okafor"])
    #expect(Pipeline.lexiconPicks("open quill desk", lexicon: lex, saved: []) == ["QuillDesk"])
    #expect(Pipeline.lexiconPicks("ping corbex", lexicon: lex, saved: []) == ["Corbex"])
    // Already spelled right, unrelated, saved already, or a dictionary phrase that differs only in case.
    #expect(Pipeline.lexiconPicks("send it to Velmora", lexicon: lex, saved: []).isEmpty)
    #expect(Pipeline.lexiconPicks("the weather is nice today", lexicon: lex, saved: []).isEmpty)
    #expect(Pipeline.lexiconPicks("send it to vel mora", lexicon: lex, saved: ["velmora"]).isEmpty)
    #expect(Pipeline.lexiconPicks("a room with a harbor view", lexicon: lex, saved: []).isEmpty)
    #expect(Pipeline.lexiconPicks("a room with a harbor vew", lexicon: lex, saved: []) == ["Harbor View"])
    // Closeness by spelling or sound, not by consonant skeleton alone: "more" isn't "Mara".
    #expect(Pipeline.lexiconPicks("tell me more", lexicon: ["Mara"], saved: []).isEmpty)
    // #206 replay: a term of 5 letters or fewer needs the same letters or sounds ("Mac OS"), not one edit ("makes").
    #expect(Pipeline.lexiconPicks("this makes sense", lexicon: ["macOS"], saved: []).isEmpty)
    #expect(Pipeline.lexiconPicks("on a Mac OS level", lexicon: ["macOS"], saved: []) == ["macOS"])
    #expect(Pipeline.lexiconPicks("lgtm", lexicon: ["LGTM"], saved: []) == ["LGTM"])
    // A possessive heard right but for case is still only a casing difference.
    #expect(Pipeline.lexiconPicks("the HarborView's lobby", lexicon: ["Harbor View"], saved: []).isEmpty)    // At most `lexiconCap`, the closest first.
    let many = (0..<10).map { "Zarnak\($0 == 0 ? "" : String(UnicodeScalar(97 + $0)!))" }
    #expect(Pipeline.lexiconPicks("call zarnak", lexicon: many, saved: []).count == Pipeline.lexiconCap)
    #expect(Pipeline.lexiconPicks("call zarnak", lexicon: many, saved: []).first == "Zarnak")
}

@Test func pipelineListsPickedLexiconTermsAfterSavedVocabulary() async throws {
    let store = VocabularyStore(url: tempDir().appendingPathComponent("v.json"))
    try store.add(VocabTerm(text: "Quillmate"))
    let sent = Sent()
    func run(_ t: String, lexicon: [String]) async -> PipelineResult {
        await Pipeline(complete: { _, m, _, _ in sent.set(m.last!.content); return "Ok." }, vocabulary: store, lexicon: lexicon,
                       cleanupModel: "small", editModel: "big")
            .run(Request(transcript: t, selection: nil, context: ScreenSnapshot()))
    }
    let r = await run("send the draft to vel mora and corbex today", lexicon: ["Velmora", "Halvard"])
    #expect(sent.value.contains("<vocabulary>Quillmate, Velmora</vocabulary>"))
    #expect(r.lexicon == ["Velmora"] && r.trace.first { $0.name == "lexicon" } == StageRecord("lexicon", fired: true, note: "1"))
    // No lexicon: the prompt and trace are as before.
    let plain = await run("send the draft to vel mora and corbex today", lexicon: [])
    #expect(sent.value.contains("<vocabulary>Quillmate</vocabulary>") && plain.lexicon.isEmpty && !plain.trace.contains { $0.name == "lexicon" })
}

@Test func historyStoreFeedsItsLexiconAndWipeClearsIt() throws {
    let dir = tempDir()
    let store = HistoryStore(directory: dir) { true }
    store.append(dictation("Send it to Velmora.", at: t0))
    store.flush()
    #expect(store.lexicon.terms(at: t0).map(\.text) == ["Velmora"])
    // Rebuilt from the files, as at launch.
    let again = HistoryStore(directory: dir) { true }
    again.loadLexicon()
    again.flush()
    #expect(again.lexicon.terms(at: t0).map(\.text) == ["Velmora"])
    again.wipe()
    again.flush()
    #expect(again.lexicon.terms(at: t0).isEmpty)
    // History off: nothing is written, nothing is learned, nothing is loaded.
    let off = HistoryStore(directory: dir) { false }
    off.append(dictation("Ping Corbex.", at: t0))
    off.loadLexicon()
    off.flush()
    #expect(off.lexicon.terms(at: t0).isEmpty)
}

private final class Sent: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = ""
    var value: String { lock.withLock { _value } }
    func set(_ s: String) { lock.withLock { _value = s } }
}
