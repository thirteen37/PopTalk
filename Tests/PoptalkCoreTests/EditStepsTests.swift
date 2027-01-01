import Foundation
import Testing
@testable import PoptalkCore

private struct Boom: Error {}

/// The steps pass replies `steps`; without `reply` a call of the edit model throws.
private func run(_ utterance: String, over selection: String, steps: String?, reply: String? = nil) async -> PipelineResult {
    var p = Pipeline(complete: { _, _, _, _ in
        guard let reply else { throw Boom() }
        return reply
    }, vocabulary: VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")),
       cleanupModel: "small", editModel: "big")
    p.stepsComplete = { model, messages, _, _ in
        #expect(model == "small")
        #expect(messages.last?.content == "Text: \(selection)\nSaid: \(utterance)")
        guard let steps else { throw Boom() }
        return steps
    }
    return await p.run(Request(transcript: utterance, selection: selection, context: ScreenSnapshot()))
}

private let cups = "The red cup, the red plate and the red bowl."

@Test(arguments: [
    ("change | 3 | red | blue", "The red cup, the red plate and the blue bowl."),
    ("change | -2 | red | blue", "The red cup, the blue plate and the red bowl."),
    ("change | 1,3 | red | blue", "The blue cup, the red plate and the blue bowl."),
    ("change | not 1 | red | blue", "The red cup, the blue plate and the blue bowl."),
    ("change | all | red | blue", "The blue cup, the blue plate and the blue bowl."),
    ("change | 2 | red | blue\nchange | -1 | red | green", "The red cup, the blue plate and the green bowl."),
    ("change | ? | cup | mug\nchange | 2 | red | blue", "The red mug, the blue plate and the red bowl."),
    ("change | 1 | the red | A blue", "A blue cup, the red plate and the red bowl."),
    ("change | 2 | the red | blue", "The red cup, the blue plate and the red bowl."),
    ("change | 3 | red | a blue", "The red cup, the red plate and a blue bowl."),
    ("change | 3 | red | blue bowl", "The red cup, the red plate and the blue bowl."),  // not "bowl bowl"
    ("change | 3 | red | the blue bowl", "The red cup, the red plate and the blue bowl."),
    ("change | 2 | red | N O U R A", "The red cup, the Noura plate and the red bowl."),
    ("change | 2 | red | Kai, K A I", "The red cup, the Kai plate and the red bowl."),
    ("change | 1 | the | a", "A red cup, the red plate and the red bowl."),
])
func theStepsAreDone(_ steps: String, _ want: String) async {
    let r = await run("do that to the cups for me", over: cups, steps: steps)
    #expect(r.outcome == .replaceSelection(want, label: "Corrected"))
    #expect(r.trace.first { $0.name == "editSteps" }?.fired == true)
}

@Test(arguments: [
    ("remove | 2 | red", cups, "The red cup, the plate and the red bowl."),
    ("remove | 1 | the", cups, "Red cup, the red plate and the red bowl."),
    ("remove | -1 | very", "It is very late, very very.", "It is very late, very."),
])
func aNumberedWordIsRemoved(_ steps: String, _ text: String, _ want: String) async {
    #expect(await run("take that one out, the very red one", over: text, steps: steps).outcome == .replaceSelection(want, label: "Edited"))
}

@Test func aNumberBeyondTheLastSaysHowMany() async {
    #expect(await run("the fifth red should be blue", over: cups, steps: "change | 5 | red | blue").outcome == .error("That word is there only 3 times"))
    #expect(await run("drop the second plate", over: cups, steps: "remove | 2 | plate").outcome == .error("That word is there only once"))
}

@Test func aNumberedHomophoneIsOfferedInItsPlace() async {
    let r = await run("change the second right to right", over: "Turn right, then right a note.", steps: "change | 2 | right | right")
    #expect(r.outcome == .error(Pipeline.notFound))
    #expect(r.nearest == NearestChange(from: "right", to: "write", text: "Turn right, then write a note."))
}

// NONE, a step without a place, a reply that doesn't fit and a failed call all leave the edit to the paths there were.
@Test(arguments: [("NONE", "none"), ("change | ? | red | blue", "plain"), ("change | all | plate | dish", "plain"), ("change | 2 | green | blue", "void"), ("change red to blue", "void"),
                  ("change | 0 | red | blue\nrest", "void"), ("change | 1 | red | blue\nchange | 1 | red | green", "void"), (nil, "failed")] as [(String?, String)])
func otherRepliesLeaveTheEditAlone(_ steps: String?, _ note: String) async {
    let r = await run("tidy the cups up", over: cups, steps: steps, reply: #"{"action":"edit","text":"Red cup, plate and bowl.","vocabulary":null,"remember":false}"#)
    #expect(r.outcome == .replaceSelection("Red cup, plate and bowl.", label: "Edited"))
    let record = r.trace.first { $0.name == "editSteps" }
    #expect(record?.fired == false && record?.note == note)
}

@Test(arguments: [
    ("change plate to dish", "The red cup, the red dish and the red bowl.", "Corrected"),
    ("change plate to Priya, P R I Y A", "The red cup, the red Priya and the red bowl.", "Corrected"),
    ("change plate to extra large serving dish", "The red cup, the red extra large serving dish and the red bowl.", "Corrected"),
    ("replace this with see you at noon", "See you at noon.", "Replaced"),
])
func anEditWithNothingToAskDoesNotWait(_ said: String, _ want: String, _ label: String) async {
    let r = await run(said, over: cups, steps: nil)
    guard case .replaceSelection(let text, let how) = r.outcome else { Issue.record("\(r.outcome)"); return }
    #expect(text.trimmingCharacters(in: .punctuationCharacters) == want.trimmingCharacters(in: .punctuationCharacters) && how == label)
    #expect(!r.trace.contains { $0.name == "editSteps" })
}

@Test(arguments: [
    ("change the first three reallys to very", "It is really, really, really late.", true),
    ("grinding to squealing, left to right, and louder to worse", "A grinding noise on the left side gets louder.", true),
    ("make it friendlier", "A grinding noise on the left side gets louder.", false),
    ("change grinding noise to squeal", "A grinding noise on the left side gets louder.", false),
])
func onlyAnEditThatMayHoldAChoiceOrTwoChangesAsks(_ said: String, _ text: String, _ asks: Bool) {
    #expect(Pipeline.mayNeedSteps(said, selection: text) == asks)
}

@Test func theStepsPromptIsTheTrainedOne() throws {
    let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../training/ops_data.py")
    let source = try String(contentsOf: script, encoding: .utf8)
    let from = try #require(source.range(of: "PROMPT = (")), to = try #require(source.range(of: ")\n\nRULES", range: from.upperBound..<source.endIndex))
    let prompt = source[from.upperBound..<to.lowerBound].components(separatedBy: "\n")
        .map { $0.trimmingCharacters(in: .whitespaces).dropFirst().dropLast() }.joined().replacingOccurrences(of: #"\'"#, with: "'")
    #expect(prompt == Pipeline.stepsPrompt)
}

@Test(arguments: [
    ("drop the really", "It is a really good plan.", "remove | ? | really", "It is a good plan."),
    ("lose the rain or shine", "We leave at six, rain or shine, and walk.", "remove | ? | rain or shine", "We leave at six, and walk."),
    ("delete the big one please", "Grab me a coffee, the big one please.", "remove | ? | the big one please", "Grab me a coffee."),
    ("delete parking is on me", "Row F. Parking is on me. See you.", "remove | ? | Parking is on me", "Row F. See you."),
    ("delete parking is on me", "Row F. Parking is on me.", "remove | ? | Parking is on me", "Row F."),
    ("take out honestly", "Honestly, we should go.", "remove | ? | Honestly", "We should go."),
])
func aWordThereOnceIsRemoved(_ said: String, _ text: String, _ steps: String, _ want: String) async {
    let r = await run(said, over: text, steps: steps)
    #expect(r.outcome == .replaceSelection(want, label: "Edited"))
    #expect(r.trace.contains { $0.name == "removeByStep" && $0.fired })
}

@Test(arguments: [
    ("drop the bit about the driver", "Your driver was lovely. Thanks.", "remove | ? | driver was lovely"),  // not as said
    ("drop the really", "It is good.", "remove | ? | really"),
    ("make it really good", "It is a really good plan.", "NONE"),
])
func otherRemovalsGoToTheEditModel(_ said: String, _ text: String, _ steps: String) async {
    let r = await run(said, over: text, steps: steps, reply: #"{"action":"edit","text":"By the model."}"#)
    #expect(r.trace.contains { $0.name == "editModel" && $0.fired })
}
