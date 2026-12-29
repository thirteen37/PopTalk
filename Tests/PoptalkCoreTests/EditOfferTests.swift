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
