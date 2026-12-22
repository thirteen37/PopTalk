import Foundation
import Testing
@testable import PoptalkCore

// #239: a snippet fires when the whole dictation, normalised, is its trigger.
private let office = Snippet(trigger: "office address", text: "123 Example Street\nSpringfield")
private let link = Snippet(trigger: "Calendar link", text: "https://example.com/book")
private let snippets = [office, link]

@Test(arguments: ["office address", "Office address.", "OFFICE ADDRESS!", "Um, office address", "office, uh, address?",
                  "  office-address  ", "calendar link", "Calendar Link."])
func snippetMatchesWholeDictation(_ said: String) {
    #expect(Snippet.match(said, in: snippets) != nil)
}

@Test(arguments: ["my office address is on Main Street", "office", "the office address", "office address please",
                  "calendar links", "", "um"])
func snippetNearMissesDontFire(_ said: String) {
    #expect(Snippet.match(said, in: snippets) == nil)
}

@Test func snippetMatchPicksItsOwn() {
    #expect(Snippet.match("Calendar link.", in: snippets) == link)
    #expect(Snippet.match("office address", in: []) == nil)
}

// An empty trigger (or one that is only a filler) never fires.
@Test func emptyTriggerNeverFires() {
    #expect(Snippet.match("um", in: [Snippet(trigger: "", text: "x"), Snippet(trigger: "um", text: "y")]) == nil)
}

@Test func snippetTriggerProblems() {
    #expect(Snippet.problem(trigger: "  ", among: snippets) == "The trigger can't be empty.")
    #expect(Snippet.problem(trigger: "Office Address.", among: snippets) == "Another snippet has this trigger.")
    #expect(Snippet.problem(trigger: "office address", among: snippets, editing: 0) == nil)
    #expect(Snippet.problem(trigger: "home address", among: snippets) == nil)
}

@Test func snippetStoreRoundTrips() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
    defer { try? FileManager.default.removeItem(at: url) }
    #expect(SnippetStore(url: url).snippets.isEmpty)
    try SnippetStore(url: url).save(snippets)
    #expect(SnippetStore(url: url).snippets == snippets)
}

// In the pipeline: before the cleanup model, inserted as is; over a selection it replaces it.
private final class Called: @unchecked Sendable { var n = 0 }

private func pipeline(_ called: Called) -> Pipeline {
    var p = Pipeline(complete: { _, _, _, _ in called.n += 1; return "Reworded." },
                     vocabulary: VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
                     cleanupModel: "small", editModel: "big")
    p.snippets = snippets
    return p
}

@Test func snippetSkipsTheModel() async {
    let called = Called()
    let r = await pipeline(called).run(Request(transcript: "Um, office address.", selection: nil, context: ScreenSnapshot()))
    #expect(r.outcome == .insert(office.text, label: "Snippet"))
    #expect(r.asHeard)  // nothing learned from it
    #expect(called.n == 0)
}

@Test func snippetSpacesAfterText() async {
    let ctx = ScreenSnapshot(text: "Send it to", cursorOffset: 10)
    let r = await pipeline(Called()).run(Request(transcript: "calendar link", selection: nil, context: ctx))
    #expect(r.outcome == .insert(" " + link.text, label: "Snippet"))
}

@Test func snippetReplacesSelection() async {
    let called = Called()
    let r = await pipeline(called).run(Request(transcript: "Calendar link.", selection: "TBD", context: ScreenSnapshot()))
    #expect(r.outcome == .replaceSelection(link.text, label: "Snippet"))
    #expect(called.n == 0)
}

@Test func nearMissStillGoesToTheModel() async {
    let called = Called()
    let r = await pipeline(called).run(Request(transcript: "my office address is downtown", selection: nil, context: ScreenSnapshot()))
    #expect(!r.asHeard)
    #expect(called.n == 1)
}
