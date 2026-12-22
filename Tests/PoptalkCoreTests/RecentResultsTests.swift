import Testing
@testable import PoptalkCore

@Test func recentResultsNewestFirstTrimmedAndCapped() {
    var r = RecentResults(limit: 3)
    for s in ["One.", "  Two.\n", "", " \n ", "Three.", "Four."] { r.add(s) }
    #expect(r.items == ["Four.", "Three.", "Two."])
    #expect(r.last == "Four.")
}

@Test func recentResultsMoveARepeatUp() {
    var r = RecentResults()
    for s in ["One.", "Two.", "One. "] { r.add(s) }
    #expect(r.items == ["One.", "Two."])
}

@Test func recentResultsMenuTitleIsOneShortLine() {
    #expect(RecentResults.menuTitle("Dear team,\n\nThe  build\tis green.") == "Dear team, The build is green.")
    #expect(RecentResults.menuTitle("abcdefghij", max: 5) == "abcd…")
    #expect(RecentResults.menuTitle("abcde", max: 5) == "abcde")
}
