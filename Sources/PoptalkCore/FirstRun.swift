import Foundation

/// The guided setup (#243): shown at launch until it's finished or skipped once.
public enum FirstRun {
    public static let doneKey = "firstRunDone"

    /// At launch, before anything else writes defaults. A new install has setup to do; one from before setup existed
    /// counts as set up. Once set, the key stays until `finish`, so a relaunch mid-setup shows it again.
    public static func register(_ d: UserDefaults, newInstall: Bool) {
        if d.object(forKey: doneKey) == nil { d.set(!newInstall, forKey: doneKey) }
    }

    public static func shouldShow(_ d: UserDefaults) -> Bool { !d.bool(forKey: doneKey) }

    public static func finish(_ d: UserDefaults) { d.set(true, forKey: doneKey) }
}
