import Testing
@testable import PoptalkCore

private func applied(_ o: Outcome, asHeard: Bool = false) -> Set<PracticeStep> {
    var c = PracticeChecklist()
    c.applied(o, asHeard: asHeard)
    return c.done
}

@Test func practiceDictationTicksDictateAndRawOnlyWithShift() {
    #expect(applied(.insert("Hello there.", label: "Inserted")) == [.dictate])
    #expect(applied(.insert("hello there", label: "Raw"), asHeard: true) == [.dictate, .raw])
}

@Test func practiceSelectionEditTicksEditSelectionButRawOverASelectionIsRaw() {
    #expect(applied(.replaceSelection("Is it?", label: "Edited")) == [.editSelection])
    #expect(applied(.insertBefore("Note: ")) == [.editSelection])
    #expect(applied(.insertAfter(" Thanks.")) == [.editSelection])
    #expect(applied(.replaceSelection("as heard", label: "Raw"), asHeard: true) == [.raw])
}

@Test func practiceNothingOrErrorTicksNothing() {
    #expect(applied(.nothing).isEmpty)
    #expect(applied(.error("Couldn't edit")).isEmpty)
}

@Test func practiceIsCompleteOnceEveryStepIsDone() {
    var c = PracticeChecklist()
    c.applied(.insert("Hi.", label: "Inserted"), asHeard: true)
    c.applied(.replaceSelection("Hi?", label: "Edited"), asHeard: false)
    c.record(.undo)
    #expect(!c.isComplete)
    c.record(.editLast)
    #expect(c.isComplete)
}
