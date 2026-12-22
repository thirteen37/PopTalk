import Foundation
import Testing
@testable import PoptalkCore

@Test func volumeDuckLowersToAQuarterAndSkipsSilence() {
    #expect(VolumeDuck.target(0.8) == 0.2)
    #expect(VolumeDuck.target(0) == nil)  // muted to zero already: nothing to lower
    #expect(VolumeDuck.target(0.005) == nil)
}

@Test func volumeDuckRestoresOnlyWhatPopTalkSet() {
    let duck = VolumeDuck(device: "BuiltInSpeakerDevice", saved: 0.5, set: 0.125)
    #expect(duck.restore(now: 0.125) == 0.5)
    #expect(duck.restore(now: 0.12499) == 0.5)  // the device's rounding, read back
    #expect(duck.restore(now: 0.1875) == nil)  // the user turned it up a step mid-recording
    #expect(duck.restore(now: 0.0625) == nil)  // or down
    #expect(duck.restore(now: 0.5) == nil)  // or back up already
}

@Test func volumeDuckSurvivesARelaunch() throws {
    let duck = VolumeDuck(device: "uid", saved: 0.75, set: 0.1875)
    #expect(try JSONDecoder().decode(VolumeDuck.self, from: JSONEncoder().encode(duck)) == duck)
}
