import Foundation

/// Saved rewrite instructions (#240): the menu bar's Rewrite Selection runs one on the selection as if it were said
/// while holding over it. Each is the instruction text itself, which is also its menu title. Local `UserDefaults` only.
public enum Rewrites {
    public static let key = "rewrites"
    public static let defaults = ["Make it more formal", "Make it shorter", "Turn into bullet points",
                                  "Fix grammar and spelling", "Translate to English"]

    /// The saved list, in order; the defaults until one is saved (an empty one included).
    public static func load(_ d: UserDefaults) -> [String] { d.stringArray(forKey: key) ?? defaults }

    /// Saves `list` trimmed, without blank entries.
    public static func save(_ list: [String], to d: UserDefaults) {
        d.set(list.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }, forKey: key)
    }
}
