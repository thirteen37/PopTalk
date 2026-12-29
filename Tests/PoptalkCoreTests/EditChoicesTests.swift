import Testing
@testable import PoptalkCore

private func offered(_ heard: [String], over selection: String, screen: String = "", terms: [String] = [],
                     outcome: Outcome = .error(Pipeline.notFound), nearest: NearestChange? = nil) -> PipelineResult {
    var res = PipelineResult(outcome: outcome)
    res.nearest = nearest
    return EditChoices.offered(res, selection: selection, boosted: heard, raw: heard, context: ScreenSnapshot(text: screen), terms: terms)
}

@Test func whatEachRecognizerHeardIsOffered() {
    let r = offered(["change dolly to tolly", "change dolly to dolly", "change dolly to tolley"], over: "Ask Dollie about it.")
    #expect(r.outcome == .error(Pipeline.notFound))
    #expect(r.choices.count > 1 && r.choices.count <= EditChoices.most)
    #expect(r.nearest == r.choices.first)
    #expect(r.choices.contains { $0.text == "Ask Tolly about it." })
}

@Test func aWordOnScreenThatSoundsLikeItIsOffered() {
    let r = offered(["change dolly to marovenka"], over: "Ask Dollie about it.", screen: "Marovenko wrote back.")
    #expect(r.choices.contains { $0.text == "Ask Marovenko about it." })
    #expect(offered(["change dolly to marovenka"], over: "Ask Dollie about it.", terms: ["Marovenko"]).choices.contains { $0.to == "Marovenko" })
}

@Test func theNearestOfferStaysFirst() {
    let near = NearestChange(from: "about", to: "tolly", text: "Ask Dollie tolly it.")
    #expect(offered(["change dolly to tolly"], over: "Ask Dollie about it.", nearest: near).choices.first == near)
}

@Test func onlyAnEditThatGaveUpGetsChoices() {
    let done = Outcome.replaceSelection("Ask Tolly.", label: "Corrected")
    #expect(offered(["change dolly to tolly"], over: "Ask Dollie.", outcome: done).choices.isEmpty)
    // Nothing done and no change of words said: still nothing.
    let r = offered(["make it nicer"], over: "Ask Dollie.", outcome: .nothing)
    #expect(r.outcome == .nothing && r.choices.isEmpty)
    #expect(offered(["change dolly to tolly"], over: "Ask Dollie.", outcome: .nothing).outcome == .error(Pipeline.notFound))
}
