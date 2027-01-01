import Foundation
import Testing
@testable import PoptalkCore

// #182 step 0: every stage and rule has a name, and a run leaves a trace of the ones it reached.

private func pipeline(reply: String?) -> Pipeline {
    Pipeline(complete: { _, _, _, _ in
        guard let reply else { throw URLError(.timedOut) }
        return reply
    }, vocabulary: VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
       cleanupModel: "s", editModel: "b")
}

private func run(_ t: String, reply: String?, selection: String? = nil) async -> PipelineResult {
    await pipeline(reply: reply).run(Request(transcript: t, selection: selection, context: ScreenSnapshot()))
}

private func fired(_ r: PipelineResult) -> [String] { r.trace.filter(\.fired).map(\.name) }

@Test func rulesAreNamedOnceAndCoverTheGuards() {
    let names = Pipeline.rules.map(\.name)
    #expect(Set(names).count == names.count)
    #expect(Set(Pipeline.guardNames).isSubset(of: names))
    // The lists' order is the registry's order within their stage.
    #expect(names.filter(Pipeline.guardNames.contains) == Pipeline.guardNames)
}

@Test func dictationTraceNamesWhatRanAndWhatChangedSomething() async {
    let r = await run("um No, send it, new line, thanks", reply: "<think></think>Send it,\nthanks.")
    #expect(r.outcome == .insert("No, send it,\nthanks.", label: "Dictated"))
    #expect(fired(r) == ["stripHesitations", "commandCue", "spokenFormatting", "commandTags", "shortScreen", "cleanup", "stripChatter", "openingCue"])
    #expect(r.trace.first { $0.name == "commandTags" }?.note == "layout:1,correction:1")
    // Every step it reached is there, fired or not, in run order, and every name is a registered rule.
    let names = r.trace.map(\.name)
    #expect(names == ["stripHesitations", "commandCue", "spokenFormatting", "spokenMarks", "spokenCancel", "spokenNumbers", "correctedUnit", "commandTags", "shortScreen", "cleanup",
                      "stripChatter", "restoreMarks", "openingCue", "opener", "restoreSpoken", "empty", "echoesContext", "length", "dropsContent",
                      "dropsCorrection", "dropsProtected", "swapsScreenTerm", "fitToCursor"])
    #expect(Set(names).isSubset(of: Pipeline.rules.map(\.name)))
    #expect(r.trace.first { $0.name == "cleanup" }?.seconds != nil)
}

@Test func rejectAndTimeoutAreInTheTrace() async {
    let long = await run("Send the report by Friday.", reply: String(repeating: "lorem ipsum dolor ", count: 8))
    #expect(long.rejectedBy == "length")
    #expect(fired(long).contains("length") && !long.trace.contains { $0.name == "dropsContent" })
    let failed = await run("Send the report by Friday.", reply: nil)
    #expect(failed.trace.last { $0.name == "cleanup" }?.note == "failed")
    #expect(!fired(failed).contains("cleanup"))
}

@Test func editTraceNamesTheShortcutOrTheModelRules() async {
    #expect(fired(await run("literally hello", reply: nil, selection: "x")) == ["literally"])
    #expect(fired(await run("replace this with see you soon", reply: nil, selection: "bye")) == ["replaceWith"])
    let insert = await run("see you soon", reply: #"{"action":"insertAfter","text":" See you soon.","vocabulary":null,"remember":false}"#, selection: "Bye.")
    #expect(insert.outcome == .replaceSelection("See you soon.", label: "Replaced"))
    #expect(fired(insert) == ["editModel", "asksToInsert"])
    #expect(insert.trace.map(\.name) == ["stripHesitations", "literally", "changeAsSpelled", "spelledWord", "replaceWith", "changeAsSaid", "changeBySound", "homophone", "editModel",
                                          "asksToInsert", "blankReplacement", "spliceChange", "keepsEveryX", "doublesSelection", "echoesInstruction", "keepsSpelling", "rewritesRest", "bareReplace", "partSaidAgain"])
    let change = await run("change Tuesday to Thursday", reply: #"{"action":"correct","text":"Thursday","vocabulary":null,"remember":false}"#,
                           selection: "Let's meet on Tuesday at the usual place.")
    #expect(change.outcome == .replaceSelection("Let's meet on Thursday at the usual place.", label: "Corrected"))
    #expect(fired(change) == ["changeAsSaid"])
}

@Test func traceIsCountsOnly() async throws {
    // History stores it (#182): names, whether each fired, seconds and a short code. No text.
    let r = await run("um No, send it, new line, thanks", reply: "Send it,\nthanks.")
    let json = String(decoding: try JSONEncoder().encode(r.trace), as: UTF8.self)
    for word in ["send", "thanks", "Send"] { #expect(!json.contains(word)) }
}

@Test func formatStepIsInTheTrace() async {
    // #170: a dictation with a style runs the format step, before the cursor fit; without one it isn't there.
    var r = Request(transcript: "Send the report by Friday.", selection: nil, context: ScreenSnapshot())
    #expect(!(await pipeline(reply: "Send the report by Friday.").run(r)).trace.contains { $0.name == "format" })
    r.format = AppFormatStyle.builtIn[0]
    let names = (await pipeline(reply: "Send the report by Friday.").run(r)).trace.map(\.name)
    #expect(names.suffix(2) == ["format", "fitToCursor"])
}
