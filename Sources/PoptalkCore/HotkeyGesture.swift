import Foundation

/// Presses of the trigger key (`TriggerKey`, #245) as gestures (#109). A press released within `tap` seconds is a tap; a
/// tap whose press comes within `doubleTapGap` of the previous tap's release is a double tap, which ends the sequence
/// (a third tap starts anew). That second press held for `tap` seconds or more is a tap-then-hold instead (#110), which
/// edits the last insert. A hold, or another key, also starts over. Each release decides at once: a first tap gets no
/// added latency. Space during a press locks recording on (#238, hands-free): its release keeps recording, and the
/// next press, a tap or a hold, finishes at its release.
public struct HotkeyGesture {
    /// Both from `GestureTiming` (#112), passed in so this stays pure.
    public var tap: TimeInterval
    public var doubleTapGap: TimeInterval

    /// `handsFree`: Space locked this press's recording on, so it keeps going. `finish`: the press that ends it.
    public enum Release: Equatable { case tap, doubleTap, hold, editHold, handsFree, finish }

    /// When the current press went down, nil while up.
    public private(set) var pressedAt: Date?
    /// Shift was down at some point in the current press, or the last one once released (#131): insert it raw.
    public private(set) var shifted = false
    /// Command was down at some point in the current press, or the last one once released (#221): say it again over the
    /// hold's target (`Resay`).
    public private(set) var commanded = false
    private var cancelled = false
    /// Hands-free (#238): Space during a press locked recording on, until a press finishes it or `unlock`.
    public private(set) var locked = false
    /// The current press came while locked: its release finishes.
    private var finishing = false
    /// The current press came within `doubleTapGap` of a tap.
    private var second = false
    /// The last tap's release, while a second tap may still follow.
    private var tappedAt: Date?

    public init(tap: TimeInterval = Double(GestureTiming.tapDefault) / 1000,
                doubleTapGap: TimeInterval = Double(GestureTiming.doubleTapGapDefault) / 1000) {
        (self.tap, self.doubleTapGap) = (tap, doubleTapGap)
    }

    public var isPressed: Bool { pressedAt != nil }

    /// The key went down; ignored while already down. True if it came soon after a tap: a double tap or a
    /// tap-then-hold, which its release decides. While locked, it's the press that finishes, keeping Shift and Command.
    @discardableResult
    public mutating func press(at now: Date) -> Bool {
        guard pressedAt == nil else { return false }
        pressedAt = now
        (cancelled, finishing) = (false, locked)
        if locked { tappedAt = nil; second = false; return false }
        (shifted, commanded) = (false, false)
        second = tappedAt.map { now.timeIntervalSince($0) < doubleTapGap } ?? false
        tappedAt = nil
        return second
    }

    /// Another key went down: cancels a press in progress (true the first time) and forgets a pending tap. Never while
    /// locked: only Esc (`unlock`) cancels hands-free.
    public mutating func otherKey() -> Bool {
        tappedAt = nil
        guard pressedAt != nil, !cancelled, !locked else { return false }
        cancelled = true
        return true
    }

    /// The modifier keys changed (or the key went down) with Shift down or not (#131). True when this made the press
    /// raw, once per press, so the overlay can say so at once.
    @discardableResult
    public mutating func modifiers(shift: Bool) -> Bool {
        guard shift, pressedAt != nil, !shifted else { return false }
        shifted = true
        return true
    }

    /// Likewise for Command (either side, #221): true when this made the press a re-say, once per press. A modifier, so
    /// never the other key that cancels.
    @discardableResult
    public mutating func modifiers(command: Bool) -> Bool {
        guard command, pressedAt != nil, !commanded else { return false }
        commanded = true
        return true
    }

    /// Space went down (#238): locks recording on, true the first time; not once the press is cancelled.
    @discardableResult
    public mutating func space() -> Bool {
        guard pressedAt != nil, !cancelled, !locked else { return false }
        locked = true
        return true
    }

    /// Whether a Space now is the gesture's, to keep from the app: the key is down, and the press not cancelled or
    /// locked (a held key's autorepeat after the lock, or a Space during the finishing press).
    public var grabsSpace: Bool { pressedAt != nil && (!cancelled || locked) }

    /// Ends hands-free without finishing: Esc, or the recording ended another way. A press in progress then does
    /// nothing at its release. True if it was locked.
    @discardableResult
    public mutating func unlock() -> Bool {
        guard locked else { return false }
        (locked, tappedAt) = (false, nil)
        if pressedAt != nil { cancelled = true }
        return true
    }

    /// The key came up: what the press was, nil if cancelled or not pressed.
    public mutating func release(at now: Date) -> Release? {
        guard let start = pressedAt else { return nil }
        pressedAt = nil
        if cancelled { return nil }
        if locked {
            guard finishing else { return .handsFree }
            locked = false
            return .finish
        }
        guard now.timeIntervalSince(start) < tap else { return second ? .editHold : .hold }
        if second { return .doubleTap }
        tappedAt = now
        return .tap
    }

    /// Whether the last tap stands alone (#111): the double-tap window has passed with no press or other key since,
    /// so it may accept a showing offer without a double tap also doing so. True once.
    public mutating func tapSettled(at now: Date) -> Bool {
        guard let t = tappedAt, now.timeIntervalSince(t) >= doubleTapGap else { return false }
        tappedAt = nil
        return true
    }
}

/// Settings → Advanced (#112): the gesture times, in ms, clamped like `OutcomeKeys.undoWindow`.
public enum GestureTiming {
    /// Hands-free (#238): the longest recording, then it finishes as if tapped, with a warning `handsFreeWarning`
    /// seconds before. Ten minutes is about 38 MB of audio and well past a long message.
    public static let handsFreeLimit: TimeInterval = 600
    public static let handsFreeWarning: TimeInterval = 30

    /// "Longest tap". A deliberate tap often lasts 150-300 ms, and no real dictation or edit is that short: at 150 ms
    /// a slightly slow second tap became an edit hold and the double tap did nothing (#109). The app's delayed start
    /// (HUD, context, selection) waits this long too, so a tap never replaces the showing outcome.
    public static let tapKey = "hotkeyTapMs"
    public static let tapRange = 150...500
    public static let tapDefault = 300
    /// "Double-tap speed": the longest gap from a tap's release to the next press.
    public static let doubleTapGapKey = "hotkeyDoubleTapGapMs"
    public static let doubleTapGapRange = 250...800
    public static let doubleTapGapDefault = 400

    public static func tap(_ d: UserDefaults) -> TimeInterval { seconds(d, tapKey, tapDefault, tapRange) }
    public static func doubleTapGap(_ d: UserDefaults) -> TimeInterval {
        seconds(d, doubleTapGapKey, doubleTapGapDefault, doubleTapGapRange)
    }

    private static func seconds(_ d: UserDefaults, _ key: String, _ fallback: Int, _ range: ClosedRange<Int>) -> TimeInterval {
        let ms = d.object(forKey: key) as? Int ?? fallback
        return TimeInterval(min(max(ms, range.lowerBound), range.upperBound)) / 1000
    }
}
