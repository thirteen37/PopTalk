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
