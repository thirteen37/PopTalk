import Foundation

/// The key every gesture runs from (#245), Settings → General; right ⌥ by default. Modifiers only: the event tap reads
/// them from `flagsChanged`, and a tap of one reaches the app as a lone modifier press, which apps ignore. F13–F19
/// would reach the app as key presses (a terminal can print an escape sequence for one), and keeping them out needs an
/// active tap on every keystroke.
public enum TriggerKey: String, CaseIterable, Sendable {
    case rightOption, leftOption, rightCommand, rightControl, rightShift, fn

    public static let key = "triggerKey"

    public static func current(_ d: UserDefaults) -> TriggerKey {
        d.string(forKey: key).flatMap(TriggerKey.init) ?? .rightOption
    }

    /// In hints and keycaps: "hold right ⌥ to talk".
    public var name: String {
        switch self {
        case .rightOption: "right ⌥"
        case .leftOption: "left ⌥"
        case .rightCommand: "right ⌘"
        case .rightControl: "right ⌃"
        case .rightShift: "right ⇧"
        case .fn: "Fn"
        }
    }

    /// `name` to open a sentence.
    public var capitalizedName: String { name.prefix(1).uppercased() + name.dropFirst() }

    /// For the picker.
    public var title: String {
        switch self {
        case .rightOption: "Right Option (⌥)"
        case .leftOption: "Left Option (⌥)"
        case .rightCommand: "Right Command (⌘)"
        case .rightControl: "Right Control (⌃)"
        case .rightShift: "Right Shift (⇧)"
        case .fn: "Fn / Globe (🌐)"
        }
    }

    /// The undo hint in the outcome pill (#205): "⌥⌥ undo".
    public var doubleTap: String { self == .fn ? "Fn Fn" : String(repeating: String(name.suffix(1)), count: 2) }

    /// The virtual keycode of its `flagsChanged` events (kVK_*).
    public var keycode: Int64 {
        switch self {
        case .rightOption: 61
        case .leftOption: 58
        case .rightCommand: 54
        case .rightControl: 62
        case .rightShift: 60
        case .fn: 63
        }
    }

    /// This key's own bit in an event's flags (NX_DEVICE*KEYMASK), so the other side's key can't mask its release;
    /// Fn has one key, so its flag (NX_SECONDARYFNMASK).
    private var bit: UInt64 {
        switch self {
        case .rightOption: 0x40
        case .leftOption: 0x20
        case .rightCommand: 0x10
        case .rightControl: 0x2000
        case .rightShift: 0x04
        case .fn: 0x80_0000
        }
    }

    public func isDown(_ flags: UInt64) -> Bool { flags & bit != 0 }

    /// Shift for a raw dictation (#131): either side, but left ⇧ only when right ⇧ is the trigger.
    public func shift(_ flags: UInt64) -> Bool { self == .rightShift ? flags & 0x02 != 0 : flags & 0x2_0000 != 0 }

    /// Command to say it again (#221): either side, but left ⌘ only when right ⌘ is the trigger.
    public func command(_ flags: UInt64) -> Bool { self == .rightCommand ? flags & 0x08 != 0 : flags & 0x10_0000 != 0 }

    /// The raw and re-say keys as hints name them (#251): the left one when the trigger is the right.
    public var shiftName: String { self == .rightShift ? "left ⇧" : "⇧" }
    public var commandName: String { self == .rightCommand ? "left ⌘" : "⌘" }

    /// Settings' warning for Fn: a lone Fn press also runs System Settings › Keyboard › "Press 🌐 key to"
    /// (`AppleFnUsageType` in com.apple.HIToolbox: 0 Do Nothing, 1 Change Input Source, 2 Show Emoji & Symbols,
    /// 3 Start Dictation; unset is the system default), which PopTalk doesn't stop. Nil when set to Do Nothing.
    public static func fnWarning(usage: Int?) -> String? {
        let action = switch usage {
        case 0: nil as String?
        case 1: "changes the input source"
        case 2: "opens the emoji picker"
        case 3: "starts macOS Dictation"
        default: "runs its system action (the emoji picker, the input source or Dictation)"
        }
        return action.map {
            "Each Fn tap also \($0). Set System Settings › Keyboard › “Press 🌐 key to” to Do Nothing."
        }
    }
}

/// The trigger key's gestures, in Settings → General's list (#251); Setup's practice steps start from the same keys.
public enum TriggerGesture: CaseIterable, Sendable { case hold, tapThenHold, doubleTap, tap, raw, resay, handsFree }

extension TriggerKey {
    /// What to press, as an action: "Double-tap right ⌥".
    public func keys(_ g: TriggerGesture) -> String {
        switch g {
        case .hold: "Hold \(name)"
        case .tapThenHold: "Tap \(name), then hold"
        case .doubleTap: "Double-tap \(name)"
        case .tap: "Tap \(name)"
        case .raw: "Hold \(shiftName) too"
        case .resay: "Hold \(commandName) too"
        case .handsFree: "Hold \(name), press Space"
        }
    }

    /// What it does.
    public func does(_ g: TriggerGesture) -> String {
        switch g {
        case .hold: "Dictate; with text selected, edit it"
        case .tapThenHold: "Edit what was just inserted"
        case .doubleTap: "Undo"
        case .tap: "Accept an offer, or cancel a recording"
        case .raw: "Insert exactly as heard"
        case .resay: "Say it again, replacing the selection or last insert"
        case .handsFree: "Hands-free: tap \(name) to finish, Esc to cancel"
        }
    }
}
