import Foundation
import Testing
@testable import PoptalkCore

private func defaults() -> UserDefaults { UserDefaults(suiteName: UUID().uuidString)! }

@Test func rewritesStartWithTheDefaults() {
    let d = defaults()
    #expect(Rewrites.load(d) == Rewrites.defaults)
    #expect(Rewrites.defaults.contains("Make it shorter"))
}

@Test func rewritesSaveTrimmedWithoutBlanksInOrder() {
    let d = defaults()
    Rewrites.save(["  Make it rhyme \n", "", " ", "Make it shorter"], to: d)
    #expect(Rewrites.load(d) == ["Make it rhyme", "Make it shorter"])
}

/// Deleting every rewrite leaves none, not the defaults again.
@Test func rewritesKeepAnEmptyList() {
    let d = defaults()
    Rewrites.save([], to: d)
    #expect(Rewrites.load(d).isEmpty)
}

@Test func rewritesKeepTheOrderSaved() {
    let d = defaults()
    let reordered = Array(Rewrites.defaults.reversed())
    Rewrites.save(reordered, to: d)
    #expect(Rewrites.load(d) == reordered)
}
