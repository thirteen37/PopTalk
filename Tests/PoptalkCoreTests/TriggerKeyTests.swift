import Foundation
import Testing
@testable import PoptalkCore

// Device-independent and device bits of a flagsChanged event's flags (NX_*MASK).
private let shift: UInt64 = 0x20000, command: UInt64 = 0x100000, option: UInt64 = 0x80000
private let lShift: UInt64 = 0x02, rShift: UInt64 = 0x04, lCmd: UInt64 = 0x08, rCmd: UInt64 = 0x10
private let lAlt: UInt64 = 0x20, rAlt: UInt64 = 0x40

// #245: the trigger is a setting, right ⌥ unless another is saved.
@Test func triggerKeyDefaultsToRightOption() {
    let d = UserDefaults(suiteName: "poptalk-test-\(UUID())")!
    #expect(TriggerKey.current(d) == .rightOption)
    d.set("rightCommand", forKey: TriggerKey.key)
    #expect(TriggerKey.current(d) == .rightCommand)
    d.set("capsLock", forKey: TriggerKey.key)  // unknown: the default
    #expect(TriggerKey.current(d) == .rightOption)
}

@Test func triggerKeyNamesForHints() {
    #expect(TriggerKey.rightOption.name == "right ⌥")
    #expect(TriggerKey.leftOption.name == "left ⌥")
    #expect(TriggerKey.fn.name == "Fn")
    #expect(TriggerKey.rightOption.capitalizedName == "Right ⌥")
    #expect(TriggerKey.fn.capitalizedName == "Fn")
    #expect(TriggerKey.rightOption.doubleTap == "⌥⌥")
    #expect(TriggerKey.fn.doubleTap == "Fn Fn")
    #expect(Set(TriggerKey.allCases.map(\.keycode)).count == TriggerKey.allCases.count)
}

@Test func triggerKeyIsDownBySide() {
    #expect(TriggerKey.rightOption.isDown(option | rAlt))
    #expect(!TriggerKey.rightOption.isDown(option | lAlt))  // a held left ⌥ can't mask the release
    #expect(TriggerKey.leftOption.isDown(option | lAlt))
    #expect(!TriggerKey.leftOption.isDown(option | rAlt))
    #expect(TriggerKey.rightCommand.isDown(command | rCmd))
    #expect(!TriggerKey.rightCommand.isDown(command | lCmd))
    #expect(TriggerKey.rightControl.isDown(0x40000 | 0x2000))
    #expect(TriggerKey.rightShift.isDown(shift | rShift))
    #expect(TriggerKey.fn.isDown(0x800000))
    #expect(!TriggerKey.fn.isDown(0))
}

// The ⇧ raw gesture: either side, but never the trigger itself.
@Test func triggerKeyModifiersSkipTheTrigger() {
    #expect(TriggerKey.rightOption.shift(shift | rShift) && TriggerKey.rightOption.shift(shift | lShift))
    #expect(!TriggerKey.rightShift.shift(shift | rShift))  // the trigger alone
    #expect(TriggerKey.rightShift.shift(shift | rShift | lShift))  // left ⇧ too
    #expect(TriggerKey.rightCommand.shift(shift | rShift))  // another trigger: either side
    // Hints name the side that works (#251).
    #expect(TriggerKey.rightShift.shiftName == "left ⇧" && TriggerKey.rightOption.shiftName == "⇧")
}

// A lone Fn press runs System Settings › Keyboard › "Press 🌐 key to" (AppleFnUsageType), which PopTalk doesn't stop.
@Test func fnWarningUnlessSetToDoNothing() {
    #expect(TriggerKey.fnWarning(usage: 0) == nil)
    #expect(TriggerKey.fnWarning(usage: 2)?.contains("emoji") == true)
    #expect(TriggerKey.fnWarning(usage: 3)?.contains("Dictation") == true)
    #expect(TriggerKey.fnWarning(usage: 1)?.contains("input source") == true)
    #expect(TriggerKey.fnWarning(usage: nil) != nil)  // never set: the system default acts
}

// Settings → General's gesture list and Setup's practice steps name the chosen key (#251).
@Test func triggerGesturesNameTheKey() {
    let fn = TriggerKey.fn
    for g in TriggerGesture.allCases where g != .raw { #expect(fn.keys(g).contains("Fn")) }
    #expect(TriggerKey.rightShift.keys(.raw) == "Hold left ⇧ too")
    #expect(TriggerKey.leftOption.does(.handsFree).contains("tap left ⌥ to finish"))
}
