import Testing
@testable import PoptalkCore

private func offered(_ heard: [String], over selection: String, screen: String = "", terms: [String] = [],
                     outcome: Outcome = .error(Pipeline.notFound), nearest: NearestChange? = nil) -> PipelineResult {
    var res = PipelineResult(outcome: outcome)
    res.nearest = nearest
    return EditOffer.offered(res, selection: selection, boosted: heard, raw: heard, context: ScreenSnapshot(text: screen), terms: terms)
}

@Test func theYMostHeardIsOffered() {
    let r = offered(["change dolly to tolly", "change dolly to dolly", "change dolly to tolly"], over: "Ask Dollie about it.")
    #expect(r.outcome == .error(Pipeline.notFound))
    #expect(r.nearest?.text == "Ask Tolly about it.")
}

@Test func aWordOnScreenOrInTheVocabularyCanBeTheY() {
    let around = ["Marovenko"], heard = ["change dolly to marovenka"]
    let ranked = EditOffer.ranked(selection: "Ask Dollie about it.", boosted: heard, raw: heard, around: around)
    #expect(ranked.contains { $0.text == "Ask Marovenko about it." })
}

@Test func aNearestChangeStays() {
    let near = NearestChange(from: "about", to: "tolly", text: "Ask Dollie tolly it.")
    #expect(offered(["change dolly to tolly"], over: "Ask Dollie about it.", nearest: near).nearest == near)
}

@Test func onlyAnEditThatGaveUpGetsAnOffer() {
    let done = Outcome.replaceSelection("Ask Tolly.", label: "Corrected")
    #expect(offered(["change dolly to tolly"], over: "Ask Dollie.", outcome: done).nearest == nil)
    // Nothing done and no change of words said: still nothing.
    let r = offered(["make it nicer"], over: "Ask Dollie.", outcome: .nothing)
    #expect(r.outcome == .nothing && r.nearest == nil)
    #expect(offered(["change dolly to tolly"], over: "Ask Dollie.", outcome: .nothing).outcome == .error(Pipeline.notFound))
}

@Test func allCanBeTheWordToChange() {
    #expect(offered(["change all to fall"], over: "They all down.").nearest?.text == "They fall down.")
    #expect(offered(["change all to fall"], over: "They ran.").nearest == nil)
}

@Test func aSentenceSaidAgainOffersWhatDiffers() {
    let text = "Yes, order a cake for Sunday."
    let r = offered(["yes order a cake for sunday", "Yes, ordered the cake for Sunday.", "yes order a cake for sunday"], over: text, outcome: .nothing)
    #expect(r.nearest == NearestChange(from: "order a", to: "ordered the", text: "Yes, ordered the cake for Sunday."))
    // Three different hearings: not the one with a word that doesn't exist.
    #expect(offered(["yes orderd the cake for sunday", "yes ordered the cake for sunday", "yes order the kake for sunday"], over: text, outcome: .nothing)
        .nearest?.to == "ordered the")
    // Only an added word: with the one before it.
    #expect(offered(["yes order a big cake for sunday"], over: text, outcome: .nothing).nearest?.text == "Yes, order a big cake for Sunday.")
    #expect(offered(["we could go to the beach instead"], over: text, outcome: .nothing).nearest == nil)
    #expect(offered(["a cat"], over: "The cat.", outcome: .nothing).nearest == nil)
}

@Test func theNextBestChangesFollowTheFirst() {
    let heard = ["change dolly to tolly", "change dolly to nolly", "change dolly to tolly"]
    let r = offered(heard, over: "Ask Dollie about it.")
    #expect(r.nearest?.to == "tolly")
    #expect(r.others.first?.text == "Ask Nolly about it." && r.others.count <= 2)
    // After a change that was made: only when the recognizers heard different words, and never the same words again.
    let made = Outcome.replaceSelection("Ask Tolly about it.", label: "Corrected")
    let after = offered(heard, over: "Ask Dollie about it.", outcome: made)
    #expect(after.outcome == made && after.nearest == nil)
    #expect(after.others.first?.text == "Ask Nolly about it.")
    #expect(!after.others.contains { $0.text == "Ask Tolly about it." })
    #expect(offered(["change dolly to tolly", "change Dolly to Tolly."], over: "Ask Dollie about it.", outcome: made).others.isEmpty)
}

// "panels" for "the panel" and for "panel" is one word, not two to choose from.
@Test func theSameNewWordIsNotOfferedAgain() {
    let heard = ["change pannel to panels", "change the pannel to panels", "change pannel two to panels"], text = "Put the panel two rows up."
    #expect(EditOffer.ranked(selection: text, boosted: heard, raw: heard, around: []).filter { $0.to == "panels" }.count > 1)
    let r = offered(heard, over: text)
    #expect(r.nearest?.to == "panels" && r.others.isEmpty)
    let made = Outcome.replaceSelection("Put the panels two rows up.", label: "Corrected")
    #expect(offered(heard, over: text, outcome: made).others.isEmpty)
    let two = offered(heard + ["change pannel to pedals"], over: text)
    #expect(Set(([two.nearest].compactMap { $0 } + two.others).map { $0.to.lowercased() }).count == 1 + two.others.count)
}

@Test func aPartSaidAgainIsThatChange() {
    let text = "Print the planter with a draft underneath so it sticks."
    #expect(EditOffer.partSaidAgain("Raft.", selection: text)?.text == "Print the planter with a raft underneath so it sticks.")
    #expect(EditOffer.partSaidAgain("Let's talk tomorrow.", selection: text) == nil)  // new text for the selection
    #expect(EditOffer.partSaidAgain("Draft", selection: text) == nil)
    #expect(EditOffer.partSaidAgain("Raft", selection: "draft") == nil)
}
