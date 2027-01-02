import Foundation
import Testing
@testable import PoptalkCore

@Suite struct EditCheckTests {
    let text = "Put the red cup on the shelf."
    func check(_ new: String, _ heard: [String], sure: Double) async -> PipelineResult {
        await EditCheck.checked(PipelineResult(outcome: .replaceSelection(new, label: "Edited")), selection: text, heard: heard, model: "m") { _, m in
            m[1].content.contains("surely") ? sure : -sure
        }
    }

    @Test func sureChangeIsMade() async {
        let r = await check("Put the blue cup on the shelf.", ["change red to blue", "Change red to blue.", "change red to blew"], sure: 6)
        #expect(r.outcome == .replaceSelection("Put the blue cup on the shelf.", label: "Edited") && r.nearest == nil)
    }

    @Test func unsureChangeIsOffered() async {
        let new = "Put the bread cup under a shelf."
        let r = await check(new, ["change red to blue", "Change red to blue."], sure: -6)
        #expect(r.outcome == .error(EditCheck.unsure) && r.nearest?.text == new && r.nearest?.from == "red … on the")
    }

    @Test func wordsOnlyTakenOutOrPutInAreNamedWithAWordNextToThem() {
        func named(_ a: String, _ b: String) -> [String] { let n = EditCheck.named(a, b, EditCheck.changes(a, b)); return [n.0, n.1] }
        #expect(named(text, "Put the cup on the shelf.") == ["the red", "the"])
        #expect(named(text, "the red cup on the shelf.") == ["Put the", "the"])
        #expect(named(text, "Put the red cup on the top shelf.") == ["the", "the top"])
        #expect(named("Wash the cups.", "Wash the mugs.") == ["cups", "mugs"])
        #expect(named("Put the blue panels up.", "Put the panels blue up.") == ["the blue panels", "the panels blue"])
        #expect(named("Yes yes yes", "Yes yes") == ["yes yes", "yes"])
    }

    @Test func rewritesAreLeftAlone() async {
        #expect(await check("Kindly place the scarlet mug on the ledge.", ["make it more formal"], sure: -7).nearest == nil)
    }

    @Test func theNextWordsStayATapAway() async {
        var made = PipelineResult(outcome: .replaceSelection("Put the bread cup under a shelf.", label: "Edited"))
        made.others = [NearestChange(from: "red", to: "blue", text: "Put the blue cup on the shelf.")]
        let r = await EditCheck.checked(made, selection: text, heard: ["change red to blue"], model: "m") { _, _ in 0 }
        #expect(r.nearest?.text == "Put the bread cup under a shelf." && r.others == made.others)
        #expect(r.trace.last?.name == "editCheck" && r.trace.last?.fired == true)
    }

    @Test func aFailedQuestionMakesTheChange() async {
        struct Down: Error {}
        let made = PipelineResult(outcome: .replaceSelection("Put it away.", label: "Edited"))
        let r = await EditCheck.checked(made, selection: text, heard: ["x"], model: "m") { _, _ in throw Down() }
        #expect(r.outcome == made.outcome)
    }
}
