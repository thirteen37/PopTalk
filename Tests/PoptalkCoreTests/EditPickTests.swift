import Testing
@testable import PoptalkCore

@Test(arguments: [
    // The default hears both words alike; another hears them apart.
    (["change Dolly to Dolly", "change Dolly to Tolly", "change Dolly to Dolly"], "Ask Dolly about it.", 1),
    // Two of three heard another new word.
    (["change dress to where", "change dress to wear", "change dress to wear"], "What dress today?", 1),
    // Only one has the old word as written.
    (["change tolly to dolly", "change Tolli to dolly", "change tolly to dolly"], "Ask Tolli about it.", 1),
    // A tie stays with the default, and so does everything that isn't a change.
    (["change red to blue", "change red to blew", "change red to glue"], "The red cup.", 0),
    (["make it shorter", "make it shorter", "make it sharter"], "The red cup.", 0),
    (["make it shorter", "change tram to bus", "make it shorter"], "The train is late.", 0),
    (["change red to blue"], "The red cup.", 0),
    (["range tram to bus", "change tram to bus", "change tram to bus"], "Nobody came.", 1),
    // The default lost the "to".
    (["change period question mark", "change period question mark", "change period to question mark"], "Are you in?", 2),
    (["change the ending", "change the ending", "change the red ending"], "The red cup.", 0),
    // The default's letters stay, whatever the others heard.
    (["change xls to capital X capital L capital S", "change xls to capital X capital L capital F", "change xls to capital X capital L capital F"], "Send the xls file.", 0),
    (["change ju chat to J O O space C H I A T", "change ju chat to joe space chat", "change ju chat to joe space chat"], "Meet in ju chat today.", 0),
])
func theHearingThatFitsTheSelectionIsPicked(_ hearings: [String], _ selection: String, _ want: Int) {
    #expect(EditPick.pick(hearings, selection: selection) == want)
}

@Test(arguments: [("Q A", "QA"), ("capital Q capital A", "QA"), ("capital q, capital a", "QA"), ("Qa, Q A", "QA"), ("all caps q a", "QA"),
                  ("a b", nil), ("plan A B", nil), ("Q", nil), ("Q A T", nil)] as [(String, String?)])
func twoLettersAreAnAbbreviation(_ y: String, _ want: String?) {
    #expect(Pipeline.twoLetters(y) == want)
}

@Test(arguments: [
    ("change Kewey to Q A", "Ask the QA team."),
    ("change Kewey to capital Q capital A", "Ask the QA team."),
])
func anAbbreviationIsWrittenTogether(_ said: String, _ want: String) {
    #expect(Pipeline.changeAsSpelled(said, selection: "Ask the Kewey team.") == want)
}

@Test(arguments: ["change Qa to Qa", "change QA to QA", "Ask the QA team, capital Q capital A"])
func anAbbreviationHeardAsAWordIsOffered(_ said: String) {
    #expect(Pipeline.nearestChange(said, selection: "Ask the Kewey team.") == NearestChange(from: "Kewey", to: "QA", text: "Ask the QA team."))
}

@Test func aWordHeardInNearSilenceIsNothing() {
    #expect(EditPick.picked(["Yeah.", "", ""], selection: "The red cup.").text == "")
    #expect(EditPick.pick(["change red to blue", "", "change red to blue"], selection: "The red cup.") == 0)
}

@Test func aSpellingWithoutChangeIsAChange() {
    #expect(Pipeline.editSaid("Tam to capital T H O M", selection: "Ask Tam about it.") == "change Tam to capital T H O M")
    #expect(Pipeline.editSaid("Give the keys to T H O M", selection: "Ask Tam about it.") == "Give the keys to T H O M")
    #expect(Pipeline.editSaid("Tam to the shops", selection: "Ask Tam about it.") == "Tam to the shops")
}

@Test func aHesitationInPlaceOfTheWordIsA() {
    #expect(Pipeline.editSaid("Change er to the.", selection: "Yes, order a cake.") == "Change a to the.")
    #expect(Pipeline.editSaid("change uh red to blue", selection: "Yes, order a cake.") == "change red to blue")
    #expect(Pipeline.changeAsSaid(Pipeline.editSaid("change uh to the", selection: "Yes, order a cake."), selection: "Yes, order a cake.") == "Yes, order the cake.")
    #expect(Pipeline.changeAsSaid("change a to one", selection: "Yes, order a cake.") == "Yes, order one cake.")
}

@Test(arguments: [
    ("change a to one", "Yes, one cake is what we order.", true),
    ("change dolly to tolly", "Yes, order Tolly a cake.", false),
    ("change a cake to two pies", "Yes, order two pies.", false),
    ("change order to orders", "Yes, orders cake.", true),
    ("change passive to active", "We have now ordered one.", false),
    ("change tone to formal", "We would be pleased to place an order for a cake.", false),
    ("change the ending to a question", "Yes, but shall we order a cake?", false),
])
func aChangeOfAWordLeavesTheRest(_ said: String, _ reply: String, _ rewrites: Bool) {
    #expect(Pipeline.rewritesRest(reply, utterance: said, selection: "Yes, order a cake.") == rewrites)
}
