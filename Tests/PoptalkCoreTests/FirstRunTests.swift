import Foundation
import Testing
@testable import PoptalkCore

private func defaults() -> UserDefaults { UserDefaults(suiteName: UUID().uuidString)! }

@Test func firstRunShowsOnANewInstallUntilDone() {
    let d = defaults()
    FirstRun.register(d, newInstall: true)
    #expect(FirstRun.shouldShow(d))
    FirstRun.finish(d)
    #expect(!FirstRun.shouldShow(d))
}

@Test func firstRunSkipsAnInstallFromBeforeIt() {
    let d = defaults()
    FirstRun.register(d, newInstall: false)
    #expect(!FirstRun.shouldShow(d))
}

/// Quitting mid-setup (macOS asks to after granting Screen Recording) shows it again: the second launch is no longer
/// a new install, but setup was never finished.
@Test func firstRunShowsAgainAfterARelaunchMidSetup() {
    let d = defaults()
    FirstRun.register(d, newInstall: true)
    FirstRun.register(d, newInstall: false)
    #expect(FirstRun.shouldShow(d))
}
