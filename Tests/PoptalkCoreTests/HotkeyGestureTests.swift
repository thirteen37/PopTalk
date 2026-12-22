import Foundation
import Testing
@testable import PoptalkCore

private let t0 = Date(timeIntervalSince1970: 1000)

private enum Event { case down(TimeInterval), up(TimeInterval), key }

/// Feeds right-⌥ presses, releases and other keys; returns what each release was (nil: cancelled).
private func run(_ events: [Event], _ gesture: HotkeyGesture = HotkeyGesture()) -> [HotkeyGesture.Release?] {
    var g = gesture
    var out: [HotkeyGesture.Release?] = []
    for e in events {
        switch e {
        case .down(let t): g.press(at: t0 + t)
        case .up(let t): out.append(g.release(at: t0 + t))
        case .key: _ = g.otherKey()
        }
    }
    return out
}

@Test func singleTap() {
    #expect(run([.down(0), .up(0.1)]) == [.tap])
}

@Test func doubleTapInWindow() {
    #expect(run([.down(0), .up(0.1), .down(0.45), .up(0.55)]) == [.tap, .doubleTap])
}

@Test func secondTapTooLate() {
    #expect(run([.down(0), .up(0.1), .down(0.6), .up(0.7)]) == [.tap, .tap])
}

@Test func tapThenHoldEditsTheLastInsert() {
    #expect(run([.down(0), .up(0.1), .down(0.3), .up(2)]) == [.tap, .editHold])
}

@Test func tapThenLateHoldIsAPlainHold() {
    #expect(run([.down(0), .up(0.1), .down(0.6), .up(2)]) == [.tap, .hold])
}

@Test func otherKeyDuringTapThenHoldCancels() {
    #expect(run([.down(0), .up(0.1), .down(0.3), .key, .up(2)]) == [.tap, nil])
}

@Test func secondPressSplitsAtTheTapThreshold() {
    #expect(run([.down(0), .up(0.1), .down(0.25), .up(0.549)]) == [.tap, .doubleTap])
    #expect(run([.down(0), .up(0.1), .down(0.25), .up(0.551)]) == [.tap, .editHold])
}

// A deliberate tap often lasts 150-300 ms; no real dictation is that short.
@Test func slowTapsStillTap() {
    #expect(run([.down(0), .up(0.2)]) == [.tap])
    #expect(run([.down(0), .up(0.28)]) == [.tap])
    #expect(run([.down(0), .up(0.31)]) == [.hold])
}

@Test func slowDoubleTapUndoes() {
    #expect(run([.down(0), .up(0.2), .down(0.4), .up(0.68)]) == [.tap, .doubleTap])
    #expect(run([.down(0), .up(0.28), .down(0.5), .up(0.7)]) == [.tap, .doubleTap])
}

@Test func secondPressIsKnownAtPress() {
    var g = HotkeyGesture()
    let first = g.press(at: t0)
    _ = g.release(at: t0 + 0.1)
    let second = g.press(at: t0 + 0.3)
    #expect(!first && second)
}

@Test func holdResetsTheSequence() {
    #expect(run([.down(0), .up(2), .down(2.1), .up(2.2), .down(2.3), .up(2.4)]) == [.hold, .tap, .doubleTap])
    #expect(run([.down(0), .up(0.1), .down(0.2), .up(2), .down(2.1), .up(2.2)]) == [.tap, .editHold, .tap])
}

@Test func otherKeyBetweenTapsResets() {
    #expect(run([.down(0), .up(0.1), .key, .down(0.3), .up(0.4)]) == [.tap, .tap])
}

@Test func threeTapsStartANewSequence() {
    let taps: [Event] = (0..<4).flatMap { i in [Event.down(Double(i) * 0.3), .up(Double(i) * 0.3 + 0.1)] }
    #expect(run(taps) == [.tap, .doubleTap, .tap, .doubleTap])
}

@Test func otherKeyDuringHoldCancelsOnce() {
    var g = HotkeyGesture()
    let idle = g.otherKey()  // nothing pressed
    g.press(at: t0)
    let (first, again) = (g.otherKey(), g.otherKey())  // the second: already cancelled
    let (released, unpressed) = (g.release(at: t0 + 1), g.release(at: t0 + 2))
    #expect(!idle && first && !again)
    #expect(released == nil && unpressed == nil)
}

@Test func repeatedPressIsIgnored() {
    var g = HotkeyGesture()
    g.press(at: t0)
    g.press(at: t0 + 0.1)  // a second "down" while held keeps the first press
    let r = g.release(at: t0 + 0.35)  // 0.25 s after the repeat: a tap had it replaced the press
    #expect(r == .hold)
}

// #111: a tap accepts a showing offer only once the double-tap window has passed with nothing else pressed.
@Test func singleTapWithOfferAcceptsAfterTheWindow() {
    var g = HotkeyGesture()
    g.press(at: t0)
    let tap = g.release(at: t0 + 0.1)
    let (early, settled, again) = (g.tapSettled(at: t0 + 0.3), g.tapSettled(at: t0 + 0.6), g.tapSettled(at: t0 + 0.7))
    #expect(tap == .tap)
    #expect(!early && settled && !again)  // once
}

@Test func doubleTapWithOfferUndoesWithoutAccepting() {
    var g = HotkeyGesture()
    g.press(at: t0)
    _ = g.release(at: t0 + 0.1)
    g.press(at: t0 + 0.3)
    let settled = g.tapSettled(at: t0 + 0.6)
    let second = g.release(at: t0 + 0.4)
    let later = g.tapSettled(at: t0 + 1)
    #expect(!settled && second == .doubleTap && !later)
}

@Test func tapThenHoldWithOfferEditsWithoutAccepting() {
    var g = HotkeyGesture()
    g.press(at: t0)
    _ = g.release(at: t0 + 0.1)
    g.press(at: t0 + 0.3)
    let settled = g.tapSettled(at: t0 + 0.6)
    let second = g.release(at: t0 + 2)
    let later = g.tapSettled(at: t0 + 3)
    #expect(!settled && second == .editHold && !later)
}

@Test func singleTapCancelsAtOnce() {
    var g = HotkeyGesture()
    g.press(at: t0)
    let tap = g.release(at: t0 + 0.1)  // decided at the release: the cancel doesn't wait for the window
    #expect(tap == .tap)
}

@Test func otherKeyAfterTapDropsTheAccept() {
    var g = HotkeyGesture()
    g.press(at: t0)
    _ = g.release(at: t0 + 0.1)
    _ = g.otherKey()
    let settled = g.tapSettled(at: t0 + 0.6)
    #expect(!settled)
}

// #112: both times are settings, in ms, clamped to a sane range.
@Test func gestureTimingDefaultsAndClamps() {
    let d = UserDefaults(suiteName: "poptalk-test-\(UUID())")!
    #expect(GestureTiming.tap(d) == 0.3 && GestureTiming.doubleTapGap(d) == 0.4)
    d.set(200, forKey: GestureTiming.tapKey); d.set(600, forKey: GestureTiming.doubleTapGapKey)
    #expect(GestureTiming.tap(d) == 0.2 && GestureTiming.doubleTapGap(d) == 0.6)
    d.set(0, forKey: GestureTiming.tapKey); d.set(0, forKey: GestureTiming.doubleTapGapKey)
    #expect(GestureTiming.tap(d) == 0.15 && GestureTiming.doubleTapGap(d) == 0.25)
    d.set(9999, forKey: GestureTiming.tapKey); d.set(9999, forKey: GestureTiming.doubleTapGapKey)
    #expect(GestureTiming.tap(d) == 0.5 && GestureTiming.doubleTapGap(d) == 0.8)
}

@Test func longerTapAndGap() {
    let slow = HotkeyGesture(tap: 0.5, doubleTapGap: 0.7)
    #expect(run([.down(0), .up(0.45)], slow) == [.tap])  // a hold at the default 300 ms
    #expect(run([.down(0), .up(0.1), .down(0.75), .up(0.85)], slow) == [.tap, .doubleTap])  // too late at 0.4 s
    #expect(run([.down(0), .up(0.1), .down(0.75), .up(1.3)], slow) == [.tap, .editHold])
    var g = slow
    g.press(at: t0)
    _ = g.release(at: t0 + 0.1)
    let (early, settled) = (g.tapSettled(at: t0 + 0.6), g.tapSettled(at: t0 + 0.9))
    #expect(!early && settled)
}

@Test func shorterTapAndGap() {
    let quick = HotkeyGesture(tap: 0.15, doubleTapGap: 0.25)
    #expect(run([.down(0), .up(0.2)], quick) == [.hold])  // a tap at the default 300 ms
    #expect(run([.down(0), .up(0.1), .down(0.4), .up(0.5)], quick) == [.tap, .tap])  // a double tap at 0.4 s
    #expect(run([.down(0), .up(0.1), .down(0.4), .up(2)], quick) == [.tap, .hold])
}

// #131: Shift at any point in a hold makes it raw; the flag stays readable after release, until the next press.
@Test func shiftDuringAHoldIsRemembered() {
    var g = HotkeyGesture()
    g.modifiers(shift: true)  // before the press: not this hold's
    g.press(at: t0)
    #expect(!g.shifted)
    // Newly raw once per press: the overlay redraws then.
    let changes = [g.modifiers(shift: false), g.modifiers(shift: true), g.modifiers(shift: true)]
    #expect(changes == [false, true, false])
    g.modifiers(shift: false)  // let go again: still raw
    #expect(g.release(at: t0 + 2) == .hold)
    #expect(g.shifted)
    g.press(at: t0 + 3)
    #expect(!g.shifted)
}

// #221: Command at any point in a hold says it again, like Shift: once per press, readable after release, never a
// cancel, and on its own (Shift stays as it was).
@Test func commandDuringAHoldIsRememberedAndNeverCancels() {
    var g = HotkeyGesture()
    g.modifiers(command: true)  // before the press: not this hold's
    g.press(at: t0)
    #expect(!g.commanded)
    let changes = [g.modifiers(command: false), g.modifiers(command: true), g.modifiers(command: true)]
    #expect(changes == [false, true, false])
    g.modifiers(command: false)
    #expect(!g.shifted)
    #expect(g.release(at: t0 + 2) == .hold)
    #expect(g.commanded)
    // A tap-then-hold with Command is still an edit hold, now re-said.
    g.press(at: t0 + 3)
    #expect(!g.commanded)
    #expect(g.release(at: t0 + 3.1) == .tap)
    g.press(at: t0 + 3.3)
    g.modifiers(command: true)
    #expect(g.release(at: t0 + 5) == .editHold)
    #expect(g.commanded)
}

// #238: hands-free. Space while the key is down locks recording on; releasing keeps it going; the next press of the
// key, a tap or a hold, finishes at its release. Esc (`unlock`) cancels.
@Test func spaceLocksAndTheNextPressFinishes() {
    var g = HotkeyGesture()
    g.press(at: t0)
    let (lock, again) = (g.space(), g.space())
    #expect(lock && !again && g.locked)
    #expect(g.release(at: t0 + 2) == .handsFree)
    #expect(g.locked)
    let afterTap = g.press(at: t0 + 60)  // never an edit's second press
    #expect(!afterTap)
    #expect(g.release(at: t0 + 60.1) == .finish)
    #expect(!g.locked)
    var h = HotkeyGesture()  // a hold finishes too
    h.press(at: t0); h.space(); _ = h.release(at: t0 + 1)
    h.press(at: t0 + 5)
    #expect(h.release(at: t0 + 7) == .finish)
}

@Test func spaceInTheTapWindowStillLocks() {
    var g = HotkeyGesture()
    g.press(at: t0)
    g.space()
    #expect(g.release(at: t0 + 0.1) == .handsFree)  // a tap's length, not a tap
}

@Test func spaceLocksATapThenHold() {
    var g = HotkeyGesture()
    g.press(at: t0)
    #expect(g.release(at: t0 + 0.1) == .tap)
    let edit = g.press(at: t0 + 0.3)
    g.space()
    let held = g.release(at: t0 + 2)
    #expect(edit && held == .handsFree)
    g.press(at: t0 + 10)
    #expect(g.release(at: t0 + 10.1) == .finish)
}

@Test func otherKeysDontCancelWhileLocked() {
    var g = HotkeyGesture()
    g.press(at: t0)
    g.space()
    let held = g.otherKey()
    #expect(g.release(at: t0 + 1) == .handsFree)
    let up = g.otherKey()
    g.press(at: t0 + 5)
    let finishing = g.otherKey()
    #expect(!held && !up && !finishing)
    #expect(g.release(at: t0 + 5.1) == .finish)
}

@Test func unlockCancelsHandsFree() {
    var g = HotkeyGesture()
    let idle = g.unlock()
    g.press(at: t0); g.space(); _ = g.release(at: t0 + 1)
    let (first, again) = (g.unlock(), g.unlock())
    #expect(!idle && first && !again && !g.locked)
    g.press(at: t0 + 5)  // a plain tap again
    #expect(g.release(at: t0 + 5.1) == .tap)
    // Esc while holding the key to finish: that press does nothing.
    var h = HotkeyGesture()
    h.press(at: t0); h.space(); _ = h.release(at: t0 + 1)
    h.press(at: t0 + 5)
    let esc = h.unlock()
    #expect(esc)
    #expect(h.release(at: t0 + 5.1) == nil)
}

// The Space is kept from the app while the key is down (a lock, or held while locked); once a hold is cancelled, or
// with the key up, Space is just another key.
@Test func grabsSpaceOnlyWithTheKeyDown() {
    var g = HotkeyGesture()
    #expect(!g.grabsSpace)
    g.press(at: t0)
    #expect(g.grabsSpace)
    g.space()
    #expect(g.grabsSpace)
    _ = g.release(at: t0 + 1)
    #expect(!g.grabsSpace && g.locked)
    g.press(at: t0 + 5)
    #expect(g.grabsSpace)
    var h = HotkeyGesture()
    h.press(at: t0)
    _ = h.otherKey()  // ⌥E: cancelled
    let space = h.space()
    #expect(!h.grabsSpace && !space)
    #expect(h.release(at: t0 + 1) == nil)
}

@Test func shiftAndCommandLastUntilTheFinish() {
    var g = HotkeyGesture()
    g.press(at: t0)
    g.modifiers(shift: true)
    g.space()
    _ = g.release(at: t0 + 1)
    g.press(at: t0 + 5)
    g.modifiers(command: true)  // during the finishing press
    #expect(g.release(at: t0 + 5.1) == .finish)
    #expect(g.shifted && g.commanded)
}

@Test func finishingTapStartsNoDoubleTap() {
    var g = HotkeyGesture()
    g.press(at: t0); g.space(); _ = g.release(at: t0 + 1)
    g.press(at: t0 + 5)
    _ = g.release(at: t0 + 5.1)
    let second = g.press(at: t0 + 5.3)
    let tap = g.release(at: t0 + 5.4)
    #expect(!second && tap == .tap)
}
