import Foundation
import Testing
@testable import PoptalkCore

private struct Boom: Error {}

/// Without a `reply`, a model call throws, so the edit was done in code.
private func run(_ utterance: String, over selection: String, reply: String? = nil) async -> PipelineResult {
    await Pipeline(complete: { _, _, _, _ in
        guard let reply else { throw Boom() }
        return reply
    }, vocabulary: VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")),
       cleanupModel: "small", editModel: "big")
        .run(Request(transcript: utterance, selection: selection, context: ScreenSnapshot()))
}

private let cups = "The red cup, the red plate and the red bowl."

@Test(arguments: [
    ("change the first red to blue", "The blue cup, the red plate and the red bowl."),
    ("change the second red to blue", "The red cup, the blue plate and the red bowl."),
    ("Change the third red to blue.", "The red cup, the red plate and the blue bowl."),
    ("change the 3rd red to blue", "The red cup, the red plate and the blue bowl."),
    ("change the last red to blue", "The red cup, the red plate and the blue bowl."),
    ("change the second to last red to blue", "The red cup, the blue plate and the red bowl."),
    ("change the second to the last red to blue", "The red cup, the blue plate and the red bowl."),
    ("change the third red to blue bowl", "The red cup, the red plate and the blue bowl."),  // not "bowl bowl"
    ("change the third red to the blue bowl", "The red cup, the red plate and the blue bowl."),
    ("change the third occurrence of red to blue", "The red cup, the red plate and the blue bowl."),
    ("change third occurrence of the word red to blue", "The red cup, the red plate and the blue bowl."),
    ("replace the second red with dark blue", "The red cup, the dark blue plate and the red bowl."),
    ("the second red should be blue", "The red cup, the blue plate and the red bowl."),
    ("change the third red to the blue", "The red cup, the red plate and the blue bowl."),  // not "the the blue"
    ("change the third red to a blue", "The red cup, the red plate and a blue bowl."),
    ("change the second red to R E A D", "The red cup, the read plate and the red bowl."),
    ("change the second the to a", "The red cup, a red plate and the red bowl."),
])
func theNumberedWordChanges(_ said: String, _ want: String) async {
    let r = await run(said, over: cups)
    #expect(r.outcome == .replaceSelection(want, label: "Corrected"))
    #expect(r.trace.first?.name == "oneOfSeveral")
}

@Test func wordsSharedWithTheTextAroundDoNotDouble() async {
    let boxes = "The red bowl in the box, and the red bowl in the box."
    for y in ["blue bowl in the box", "the blue bowl in the box", "and the blue bowl"] {
        #expect(await run("change the second red to \(y)", over: boxes).outcome
            == .replaceSelection("The red bowl in the box, and the blue bowl in the box.", label: "Corrected"))
    }
}

@Test func aNumberBeyondTheLastSaysHowMany() async {
    #expect(await run("change the fifth red to blue", over: cups).outcome == .error("That word is there only 3 times"))
    #expect(await run("change the fourth to last red to blue", over: cups).outcome == .error("That word is there only 3 times"))
    #expect(await run("change the second plate to dish", over: cups).outcome == .error("That word is there only once"))
}

@Test(arguments: [
    ("change the second week to the third week", "We meet in the second week, not the last week."),  // there as said
    ("change last week to this week", "Next week is busy, and so was the week before."),  // no "the"
    ("change the third green to blue", cups),  // no such word
    ("change red to blue", cups),
    ("make the third one shorter", cups),
    ("change the second red to blue and the third red to green", cups),  // two changes
    ("change the second red to blue then the third red to green", cups),
    ("change the second red to blue, the third red to green", cups),
    ("replace the second red with blue and the third red with green", cups),
    ("change the second red to blue and bowl to dish", cups),
    ("change the third red to blue please", cups),
    ("change the third red to blue not red", cups),
    ("change the second to last week", "The first week, the second and the last."),  // Y is "last week"
])
func aChangeWithoutANumberedWordGoesOn(_ said: String, _ selection: String) {
    #expect(OneOfSeveral.find(said, in: selection) == nil)
}

@Test func aNumberedHomophoneIsOfferedInItsPlace() async {
    let r = await run("change the second right to right", over: "Turn right, then right a note.")
    #expect(r.outcome == .error(Pipeline.notFound))
    #expect(r.nearest == NearestChange(from: "right", to: "write", text: "Turn right, then write a note."))
}

@Test func theModelSeesOnlyTheNumberedWord() async {
    let r = await run("change the last red to uppercase", over: cups, reply: #"{"action":"edit","text":"RED","vocabulary":null,"remember":false}"#)
    #expect(r.outcome == .replaceSelection("The red cup, the red plate and the RED bowl.", label: "Edited"))
}
