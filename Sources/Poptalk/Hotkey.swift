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

/// Hold-to-talk on the trigger key (`TriggerKey`, right ⌥ by default, #245) via a CGEventTap. Events always pass through.
/// A hold where another key is pressed (⌥+e etc.) is cancelled; a tap (under `GestureTiming.tap`) calls `onTap`, which cancels too,
/// and once the double-tap window passes with nothing else pressed, `onTapSettled`, which accepts a showing offer
/// (#111). A second tap soon after (`HotkeyGesture`) calls `onTap` and then `onDoubleTap` (undo, #109), on its
/// release so ⌥ is up before any keystrokes are sent. A press soon after a tap is `onPress(true)`: held, it's a
/// tap-then-hold, which edits the last insert (#110). Shift during a hold (`shifted`) makes it raw (#131); Command
/// (`commanded`) says it again over the hold's target (#221). Modifiers never cancel: only a key-down does.
@MainActor
final class Hotkey {
    /// Read while the key is up, so a change in Settings applies to the next press.
    private var trigger = TriggerKey.rightOption
    private let onPress: (_ afterTap: Bool) -> Void, onRelease: () -> Void, onCancel: () -> Void, onTap: () -> Void
    private let onTapSettled: () -> Void, onDoubleTap: () -> Void
    private var tap: CFMachPort?
    private var gesture = HotkeyGesture()
    /// Key-downs seen from other processes: an insert in a terminal is only taken back if none came since (#79).
    private(set) var keyDowns = 0
    /// Shift was down during this hold, or the last one (#131): insert the transcript raw.
    var shifted: Bool { gesture.shifted }
    /// Shift made the held press raw, once per press; not called when Shift was already down at the press.
    var onShift: () -> Void = {}
    /// Command (either side, but not the trigger itself) during this hold, or the last one (#221): a re-say over its target (`Resay`).
    var commanded: Bool { gesture.commanded }
    /// Command made the held press a re-say, once per press; not called when Command was already down at the press.
    var onCommand: () -> Void = {}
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
        return true
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) {
        // Ignore keystrokes PopTalk itself posts (⌘C fallback while the key is held).
        if event.getIntegerValueField(.eventSourceUnixProcessID) == Int64(getpid()) { return }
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
                let afterTap = gesture.press(at: Date())
                gesture.modifiers(shift: trigger.shift(event.flags.rawValue))  // Shift already down
                gesture.modifiers(command: trigger.command(event.flags.rawValue))  // likewise Command (#221)
                onPress(afterTap)
            } else if !down {
                let now = Date(), held = gesture.pressedAt.map { now.timeIntervalSince($0) }
                let release = gesture.release(at: now)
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
                case .hold, .editHold: onRelease()
                case nil: break
                }
            }
        case .flagsChanged:  // another modifier, never a cancel: Shift makes the hold raw (#131), Command re-says (#221)
            if gesture.modifiers(shift: trigger.shift(event.flags.rawValue)) { onShift() }
            if gesture.modifiers(command: trigger.command(event.flags.rawValue)) { onCommand() }
        default:
            break
        }
    }
}
