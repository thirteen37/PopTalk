import Foundation

/// Settings → General "Undo window": how long an outcome, its undo (a right-⌥ double tap, #109) and its offer (a
/// tap, #111) stay up (#46). The overlay catches no keys.
public enum OutcomeKeys {
    public static let undoWindowKey = "undoWindowSeconds"
    public static let undoWindowRange = 2...15
    public static let undoWindowDefault = 5

    public static func undoWindow(_ d: UserDefaults) -> TimeInterval {
        let s = d.object(forKey: undoWindowKey) as? Int ?? undoWindowDefault
        return TimeInterval(min(max(s, undoWindowRange.lowerBound), undoWindowRange.upperBound))
    }

    /// How long an outcome shows as the full card before it shrinks to the compact pill for the rest of `window`
    /// (#205): 1.5 s, or 3 s when `detailed` (an edit's diff, or the speech models' differing transcripts). Nil: the
    /// card stays for the whole window, as the pill would get under 1.5 s.
    public static func readTime(window: TimeInterval, detailed: Bool) -> TimeInterval? {
        let read: TimeInterval = detailed ? 3 : 1.5
        return window - read >= 1.5 ? read : nil
    }
}
