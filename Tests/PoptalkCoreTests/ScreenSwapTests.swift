import Foundation
import Testing
@testable import PoptalkCore

// #190: the cleanup model can swap spoken words for an on-screen term that doesn't sound like them. `restoreSpoken`
// puts the spoken words back where the swap is clear; `swapsScreenTerm` rejects the rest. A misheard term the model
// fixed to the screen spelling it sounds like stays.

private let terminal = "build — Quillon — 120×40"

private func dictate(_ transcript: String, reply: String, context: ScreenSnapshot) async -> PipelineResult {
    let p = Pipeline(complete: { _, _, _, _ in reply },
                     vocabulary: VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
                     cleanupModel: "s", editModel: "b")
    return await p.run(Request(transcript: transcript, selection: nil, context: context))
}

private func repaired(_ reply: String, _ said: String, _ screen: String) -> String {
    Pipeline.repairs.reduce(reply) { $1.run($0, said, screen) }
}

// Bad: a spoken name became an unrelated name from the window title. The spoken word goes back in place.
@Test func unrelatedScreenTermIsSwappedBack() {
    let said = "what goes into the larkspur summary?"
    #expect(Pipeline.restoreSpoken("What goes into the Quillon summary?", transcript: said, screen: terminal)
            == "What goes into the Larkspur summary?")
    #expect(repaired("What goes into the Quillon summary?", said, terminal) == "What goes into the Larkspur summary?")
    #expect(Pipeline.rejectedBy(reply: "What goes into the Larkspur summary?", transcript: said, screen: terminal) == nil)
    // With the repair off, the reject catches it.
    #expect(Pipeline.rejectedBy(reply: "What goes into the Quillon summary?", transcript: said, screen: terminal) == "swapsScreenTerm")
    #expect(Pipeline.rejectedBy(reply: "What goes into the Quillon summary?", transcript: said, screen: terminal,
                                off: ["swapsScreenTerm"]) == nil)
}

// Through the pipeline: the trace names the repair; the reply goes in, the spoken word back.
@Test func pipelineRestoresTheSpokenWords() async {
    let said = "Please send the marrowby figures to Dana before lunch."
    let r = await dictate(said, reply: "Please send the Quillon figures to Dana before lunch.",
                          context: ScreenSnapshot(appName: "Terminal", windowTitle: terminal))
    #expect(r.outcome == .insert("Please send the Marrowby figures to Dana before lunch.", label: "Dictated"))
    #expect(r.repaired == ["restoreSpoken"])
    #expect(r.rejectedBy == nil)
    #expect(r.trace.contains { $0.name == "restoreSpoken" && $0.fired && $0.note == nil })
}

// Unclear alignment: the swap took more than the one term, so the dictation goes in raw.
@Test(arguments: [
    // Two reply words for two spoken ones.
    ("ask the larkspur folks today", "Ask the Quillon team today."),
    // More than 3 spoken words gone for the term.
    ("ping larkspur and the crew about the release plan for Friday", "Ping Quillon about the release plan for Friday."),
])
func unclearSwapFallsBackToRaw(said: String, reply: String) async {
    #expect(Pipeline.restoreSpoken(reply, transcript: said, screen: terminal) == reply)
    #expect(Pipeline.rejectedBy(reply: reply, transcript: said, screen: terminal) == "swapsScreenTerm")
    let r = await dictate(said, reply: reply, context: ScreenSnapshot(appName: "Terminal", windowTitle: terminal,
                                                                      text: "Quillon build finished in 42 seconds with no warnings at all"))
    #expect(r.rejectedBy == "swapsScreenTerm")
    #expect(r.outcome == .insert(said, label: "Dictated (raw)"))
}

// Good: a misheard term the model fixed to the on-screen name it sounds like, sometimes 2 spoken words for 1 term,
// or a digit said as a word.
@Test(arguments: [
    ("open lazy gateway and stage the hunks", "Open lazygit and stage the hunks.", "~/src $ lazygit"),
    ("paste it into cotypers for now", "Paste it into Cotypist for now.", "Cotypist Settings"),
    ("make a new wool tree for the fix", "Make a new worktree for the fix.", "$ git worktree add ../fix"),
    ("the pop top build is ready", "The Poptalk build is ready.", "Poptalk — Release Notes"),
    ("run the bench on E for B tonight", "Run the bench on E4B tonight.", "Models: E2B, E4B"),
    ("check the Shift for logs", "Check the Siftr logs.", "Siftr — Logs"),
    ("SIFTAS crashed again", "Siftr crashed again.", "Siftr — Logs"),
])
func soundAlikeTermFixStays(said: String, reply: String, screen: String) async {
    #expect(Pipeline.screenSwaps(reply, transcript: said, screen: screen).isEmpty)
    #expect(repaired(reply, said, screen) == reply)
    #expect(Pipeline.rejectedBy(reply: reply, transcript: said, screen: screen) == nil)
    let r = await dictate(said, reply: reply, context: ScreenSnapshot(appName: "App", windowTitle: screen))
    #expect(r.outcome == .insert(reply, label: "Dictated"))
}

// Casing, a term said as is, a self-correction to a screen term, digits and plain words aren't swaps.
@Test(arguments: [
    ("ask quillon about the build", "Ask Quillon about the build."),
    ("send it to larkspur, no, to Quillon", "Send it to Quillon."),
    ("order five crates", "Order 5 crates."),
    ("gonna check the build", "Going to check the build."),
])
func otherChangesAreNotSwaps(said: String, reply: String) {
    let screen = terminal + " Going to check 5 builds"
    #expect(Pipeline.screenSwaps(reply, transcript: said, screen: screen).isEmpty)
    #expect(Pipeline.rejectedBy(reply: reply, transcript: said, screen: screen) == nil)
}

// No screen, or a screen with no such term: nothing to swap from.
@Test func noScreenOrNoScreenTermNeverFires() async {
    let said = "what goes into the larkspur summary?", reply = "What goes into the Quillon summary?"
    #expect(Pipeline.screenSwaps(reply, transcript: said, screen: "").isEmpty)
    #expect(Pipeline.screenSwaps(reply, transcript: said, screen: "the build is green").isEmpty)
    #expect(Pipeline.rejectedBy(reply: reply, transcript: said) == nil)
    let r = await dictate(said, reply: reply, context: ScreenSnapshot())
    #expect(r.outcome == .insert(reply, label: "Dictated"))
    #expect(r.repaired == [])
}
