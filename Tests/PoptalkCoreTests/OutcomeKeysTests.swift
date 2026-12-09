import Foundation
import Testing
@testable import PoptalkCore

@Test func undoWindowDefaultsAndClamps() {
    let d = UserDefaults(suiteName: "poptalk-test-\(UUID())")!
    #expect(OutcomeKeys.undoWindow(d) == 5)
    d.set(9, forKey: OutcomeKeys.undoWindowKey); #expect(OutcomeKeys.undoWindow(d) == 9)
    d.set(0, forKey: OutcomeKeys.undoWindowKey); #expect(OutcomeKeys.undoWindow(d) == 2)
    d.set(99, forKey: OutcomeKeys.undoWindowKey); #expect(OutcomeKeys.undoWindow(d) == 15)
}

@Test func readTimeBeforeTheCompactPill() {
    #expect(OutcomeKeys.readTime(window: 5, detailed: false) == 1.5)
    #expect(OutcomeKeys.readTime(window: 5, detailed: true) == 3)
    #expect(OutcomeKeys.readTime(window: 7.5, detailed: true) == 3)
    // Under 1.5 s of pill left: the card stays for the whole window.
    #expect(OutcomeKeys.readTime(window: 2, detailed: false) == nil)
    #expect(OutcomeKeys.readTime(window: 3, detailed: false) == 1.5)
    #expect(OutcomeKeys.readTime(window: 4, detailed: true) == nil)
}
