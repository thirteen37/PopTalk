import Testing
@testable import PoptalkCore

private func settled(_ heard: [String], raw: [String]? = nil, over selection: String, terms: [VocabTerm] = [], screen: String = "", pick: Int = 0) -> String {
    EditPick.settled(heard[pick], boosted: heard, raw: raw ?? heard, selection: selection, terms: terms, screen: screen)
}

@Test(arguments: [
    // One recognizer wrote the word small: an ordinary word.
    (["Change Red to Rose.", "Change red to rose.", "Change red to Rose."], "Paint the red door.", "Change Red to rose."),
    (["Change green to They Can", "change green to they can", "change green to they can"], "Do green swim?", "Change green to they can"),
    // All agree, only one heard it, or there is only one.
    (["Change Rows to Rose.", "Change rows to Rose.", "Change Rows to Rose."], "I gave it to rows.", "Change Rows to Rose."),
    (["Change Merge to March.", "Change merge to Marge.", "Change merge to barge."], "We fly home in merge.", "Change Merge to March."),
    (["Change Merge to March."], "We fly home in merge.", "Change Merge to March."),
    // "I" is never small.
    (["Change he to I.", "Change he to i."], "he can go", "Change he to I."),
])
func aNewWordIsCasedAsTheRecognizersAgree(_ heard: [String], _ selection: String, _ want: String) {
    #expect(settled(heard, over: selection) == want)
}

@Test func aKnownNameKeepsItsCapital() {
    let heard = ["Change Rows to Rose.", "Change rows to rose.", "Change rows to rose."], text = "I gave it to rows."
    #expect(settled(heard, over: text) == "Change Rows to rose.")
    #expect(settled(heard, over: text, terms: [VocabTerm(text: "Rose")]) == "Change Rows to Rose.")
    #expect(settled(heard, over: text, screen: "Lunch with Rose at noon") == "Change Rows to Rose.")
    #expect(settled(["Change Monday to Sunday.", "Change Monday to sunday."], over: "It opens on Monday.") == "Change Monday to Sunday.")
    #expect(settled(["Change lumo to zorve."], over: "Put it on the lumo.", terms: [VocabTerm(text: "Zorve")]) == "Change lumo to Zorve.")
    #expect(settled(heard, over: text, screen: "It bloomed. Rose bushes do") == "Change Rows to rose.")
}

@Test(arguments: [
    (["Change pdg to pdf.", "Change Pdg to Pdf.", "Change PdG to PdF."], "Send the PdG today.", "Change pdg to PDF."),
    (["Change Pdg to Pdf."], "Send the PDG today.", "Change Pdg to PDF."),
    (["Change usp to Usb.", "Change usp to USB."], "Plug in the usp stick.", "Change usp to USB."),
    (["Change tier to Pr.", "Change tear to PR."], "Open the tier now.", "Change tier to PR."),
    // Only the capitals change.
    (["Change Pdf to Pdf.", "Change Pdf to PDF."], "Send the Pdf today.", "Change Pdf to PDF."),
    // Not an abbreviation: an ordinary word, a title, a spelled name, a plural, a casing of its own.
    (["Change PDF to File.", "Change PDF to file."], "Send the PDF today.", "Change PDF to file."),
    (["Change Mr to Dr.", "Change Mr to Dr."], "Ask Mr Lopez.", "Change Mr to Dr."),
    (["Change Jon to J O H N."], "Ask Jon today.", "Change Jon to J O H N."),
    (["Change Usps to Usbs.", "Change USPs to USBs."], "Two usps left.", "Change Usps to Usbs."),
    (["Change OS to iOS.", "Change OS to iOS."], "It runs on OS now.", "Change OS to iOS."),
])
func anAbbreviationGoesInAsCapitals(_ heard: [String], _ selection: String, _ want: String) {
    #expect(settled(heard, over: selection) == want)
}

@Test func anOrdinaryWordForANameStaysSmall() {
    #expect(Pipeline.changeAsSaid("Change Zorve to sofa.", selection: "Put it on the Zorve now.") == "Put it on the sofa now.")
    #expect(Pipeline.changeAsSaid("Change Bill to will.", selection: "Ask Bill now.") == "Ask Will now.")
    #expect(Pipeline.changeAsSaid("Change Dalvena to dalvenna.", selection: "It's by Dalvena now.") == "It's by Dalvenna now.")
}

@Test(arguments: [
    // Only the capitals are wrong, and only one recognizer has the word as written.
    (["Change P D F to capital Capital D.", "Change P D F to capital P, capital D, Capital F.", "Change PdF to capital P, capital D, capital F."], "Send the Pdf today.", 2),
    // How to write it, heard whole by one.
    (["Change red cup to P D and all caps.", "Change Red Cup to PdF All Caps.", "Change read cap to Pd and All Caps."], "Send the red cup today.", 1),
])
func aHearingThatSaysHowToWriteItIsPicked(_ hearings: [String], _ selection: String, _ want: Int) {
    #expect(EditPick.pick(hearings, selection: selection) == want)
}

@Test func onlyTheCapitalsOfAnAbbreviationChange() {
    #expect(Pipeline.changeAsSaid("Change Pdf to PDF.", selection: "Send the Pdf today.") == "Send the PDF today.")
    #expect(Pipeline.changeAsSaid("Change PDF to PDF.", selection: "Send the PDF today.") == nil)
    #expect(Pipeline.changeAsSaid("Change sync to Sync.", selection: "The sync is on.") == nil)
    // Words that say how to write it never go in.
    #expect(Pipeline.changeBySound("Change P D F to capital Capital D.", selection: "Send the Pdf today.") == nil)
    let said = "Change P D F to capital Capital D.", text = "Send the Pdf today."
    #expect(Pipeline.typesCapitals("Send the Capital today.", utterance: said, selection: text))
    #expect(!Pipeline.typesCapitals("Send the PDF today.", utterance: said, selection: text))
    #expect(!Pipeline.typesCapitals("Visit the capital today.", utterance: "Change town to capital.", selection: "Visit the town today."))
}
