import AppKit
import Carbon
import CoreGraphics
import PoptalkCore

/// ⌃⌘V anywhere pastes the last result (#241), the chord Wispr Flow uses. A Carbon hot key: the keystroke is consumed
/// (the app never sees it) and it needs no permission. It has no right ⌥ in it, so `Hotkey`'s gestures never see it.
/// ponytail: fixed chord; make it a setting if it clashes with an app's own ⌃⌘V (Word's Paste Special).
@MainActor
enum PasteLastKey {
    private static var action: () -> Void = {}

    static func install(_ action: @escaping () -> Void) {
        Self.action = action
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            MainActor.assumeIsolated { PasteLastKey.action() }
            return noErr
        }, 1, &spec, nil, nil)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(UInt32(kVK_ANSI_V), UInt32(cmdKey | controlKey),
                                         EventHotKeyID(signature: 0x5054_4C56, id: 1),  // "PTLV"
                                         GetApplicationEventTarget(), 0, &ref)
        if status != noErr { Timing.log.error("paste-last shortcut ⌃⌘V not registered: \(status, privacy: .public)") }
    }
}

/// Hold-to-talk on the trigger key (`TriggerKey`, right ⌥ by default, #245) via a CGEventTap. Events pass through, but for hands-free's Space and Esc.
/// A hold where another key is pressed (⌥+e etc.) is cancelled; a tap (under `GestureTiming.tap`) calls `onTap`, which cancels too,
/// and once the double-tap window passes with nothing else pressed, `onTapSettled`, which accepts a showing offer
/// (#111). A second tap soon after (`HotkeyGesture`) calls `onTap` and then `onDoubleTap` (undo, #109), on its
/// release so ⌥ is up before any keystrokes are sent. A press soon after a tap is `onPress(true)`: held, it's a
/// tap-then-hold, which edits the last insert (#110). Shift during a hold (`shifted`) makes it raw (#131). Modifiers
/// never cancel: only a key-down does.
/// Space during a press locks recording on (#238, `onLock`): the release keeps recording, and the next press finishes
/// through `onRelease`, at its release; Esc cancels through `onCancel`. A second, active tap (`grab`) keeps those Spaces
/// and that Esc from the app; it is on only while the key is down or hands-free is, so the rest of the time no
/// keystroke waits on PopTalk's main thread.
@MainActor
final class Hotkey {
    /// Read while the key is up, so a change in Settings applies to the next press.
    private var trigger = TriggerKey.rightOption
    private let onPress: (_ afterTap: Bool) -> Void, onRelease: () -> Void, onCancel: () -> Void, onTap: () -> Void
    private let onTapSettled: () -> Void, onDoubleTap: () -> Void
    private var tap: CFMachPort?
    private var grab: CFMachPort?
    private static let space: Int64 = 49, escape: Int64 = 53
    private var gesture = HotkeyGesture()
    /// Key-downs seen from other processes: an insert in a terminal is only taken back if none came since (#79).
    private(set) var keyDowns = 0
    /// Shift was down during this hold, or the last one (#131): insert the transcript raw.
    var shifted: Bool { gesture.shifted }
    /// Shift made the held press raw, once per press; not called when Shift was already down at the press.
    var onShift: () -> Void = {}
    /// Space locked recording on (#238): hands-free until the next press of the key, or Esc.
    var onLock: () -> Void = {}
    /// Hands-free is on (`unlock` ends it).
    var locked: Bool { gesture.locked }
    /// How many number keys, from 1, pick an offered change (`Overlay.onChoices`); kept from the app while they do.
    var digits = 0 { didSet { syncGrab() } }
    var onDigit: (Int) -> Void = { _ in }
    private static let digitKeys = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4].map(Int64.init)

    /// Every other process's key-down and mouse-down (#199, `TypingLearner`).
    var onEvent: (CGEventType, CGEvent) -> Void = { _, _ in }

    init(onPress: @escaping (_ afterTap: Bool) -> Void, onRelease: @escaping () -> Void, onCancel: @escaping () -> Void,
         onTap: @escaping () -> Void, onTapSettled: @escaping () -> Void, onDoubleTap: @escaping () -> Void) {
        self.onPress = onPress
        self.onRelease = onRelease
        self.onCancel = onCancel
        self.onTap = onTap
        self.onTapSettled = onTapSettled
        self.onDoubleTap = onDoubleTap
    }

    /// Returns false until Accessibility is granted.
    @discardableResult
    func install() -> Bool {
        guard tap == nil else { return true }
        let mask = (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.leftMouseDown.rawValue) | (1 << CGEventType.rightMouseDown.rawValue)
            | (1 << CGEventType.otherMouseDown.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
            eventsOfInterest: CGEventMask(mask),
            callback: { _, type, event, ctx in
                let me = Unmanaged<Hotkey>.fromOpaque(ctx!).takeUnretainedValue()
                MainActor.assumeIsolated { me.handle(type, event) }
                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque())
        else { return false }
        self.tap = tap
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        grab = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: CGEventMask(1 << CGEventType.keyDown.rawValue),
            callback: { _, type, event, ctx in
                let me = Unmanaged<Hotkey>.fromOpaque(ctx!).takeUnretainedValue()
                let keep = MainActor.assumeIsolated { me.grabbed(type, event) }
                return keep ? Unmanaged.passUnretained(event) : nil
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque())
        if let grab { CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, grab, 0), .commonModes) }
        syncGrab()
        return true
    }

    /// Ends hands-free without finishing (#238): the recording ended another way (a cancel, the time limit).
    func unlock() {
        gesture.unlock()
        syncGrab()
    }

    /// Only on a change: disabling a tap sends its callback `tapDisabledByUserInput`, and `grabbed` syncs on that, so an
    /// unconditional disable looped through WindowServer forever (#258: ~50% of a core idle, and WindowServer's too).
    private func syncGrab() {
        guard let grab else { return }
        let on = gesture.isPressed || gesture.locked || digits > 0
        if CGEvent.tapIsEnabled(tap: grab) != on { CGEvent.tapEnable(tap: grab, enable: on) }
    }

    /// Whether `event`, a key-down, is the gesture's (`grabbed`), so the listening tap leaves it alone.
    private func grabs(_ event: CGEvent) -> Bool {
        switch event.getIntegerValueField(.keyboardEventKeycode) {
        case Self.space: gesture.grabsSpace
        case Self.escape: gesture.locked
        default: digit(event) != nil
        }
    }

    /// The offered change a number key picks, 0 the first; nil with a modifier down, during a press, or without an offer.
    private func digit(_ event: CGEvent) -> Int? {
        guard digits > 0, !gesture.isPressed, !gesture.locked,
              event.flags.isDisjoint(with: [.maskCommand, .maskControl, .maskAlternate, .maskShift]),
              let n = Self.digitKeys.firstIndex(of: event.getIntegerValueField(.keyboardEventKeycode)), n < digits else { return nil }
        return n
    }

    /// The active tap: false keeps the key-down from the app. Space locks (#238), Esc cancels hands-free.
    private func grabbed(_ type: CGEventType, _ event: CGEvent) -> Bool {
        guard type == .keyDown else { syncGrab(); return true }  // disabled by a timeout: back on if still needed
        guard event.getIntegerValueField(.eventSourceUnixProcessID) != Int64(getpid()), grabs(event) else { return true }
        if let n = digit(event) {
            // After this event: the listening tap must still see `digits`, and the pick pastes.
            DispatchQueue.main.async { [weak self] in self?.onDigit(n) }
            return false
        }
        if event.getIntegerValueField(.keyboardEventKeycode) == Self.space {
            if gesture.space() { onLock() }
        } else if gesture.unlock() {
            onCancel()
        }
        syncGrab()
        return false
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) {
        // Ignore keystrokes PopTalk itself posts (⌘C fallback while the key is held).
        if event.getIntegerValueField(.eventSourceUnixProcessID) == Int64(getpid()) { return }
        if type == .keyDown, grabs(event) { return }  // `grabbed`'s, kept from the app (in either tap order)
        onEvent(type, event)
        if type == .flagsChanged, !gesture.isPressed { trigger = TriggerKey.current(.standard) }
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
        case .keyDown:
            keyDowns += 1
            if gesture.otherKey() { onCancel() }
        case .flagsChanged where event.getIntegerValueField(.keyboardEventKeycode) == trigger.keycode:
            // The key's own side (`TriggerKey.isDown`), so a held key on the other side can't mask the release.
            let down = trigger.isDown(event.flags.rawValue)
            if down, !gesture.isPressed {
                // Read at each press, so a change in Settings applies to the next one (#112).
                (gesture.tap, gesture.doubleTapGap) = (GestureTiming.tap(.standard), GestureTiming.doubleTapGap(.standard))
                let finishing = gesture.locked  // #238: the press that ends hands-free starts nothing
                let afterTap = gesture.press(at: Date())
                syncGrab()
                gesture.modifiers(shift: trigger.shift(event.flags.rawValue))  // Shift already down
                if !finishing { onPress(afterTap) }
            } else if !down {
                let now = Date(), held = gesture.pressedAt.map { now.timeIntervalSince($0) }
                let release = gesture.release(at: now)
                syncGrab()
                if let held {
                    let kind = release.map { "\($0)" } ?? "cancelled"
                    Timing.log.info("hotkey: released after \(Int(held * 1000)) ms, \(kind, privacy: .public)")
                }
                switch release {
                case .tap:
                    onTap()
                    // A little past the window, so the check after it sees the window passed.
                    DispatchQueue.main.asyncAfter(deadline: .now() + gesture.doubleTapGap + 0.01) { [weak self] in
                        guard let self, gesture.tapSettled(at: Date()) else { return }
                        onTapSettled()
                    }
                case .doubleTap: onTap(); onDoubleTap()
                case .hold, .editHold, .finish: onRelease()
                case .handsFree: break  // keeps recording
                case nil: break
                }
            }
        case .flagsChanged:  // another modifier, never a cancel: Shift makes the hold raw (#131)
            if gesture.modifiers(shift: trigger.shift(event.flags.rawValue)) { onShift() }
        default:
            break
        }
    }
}
