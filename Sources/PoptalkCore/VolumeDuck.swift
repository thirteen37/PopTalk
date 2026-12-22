import Foundation

/// #248: the output volume lowered while PopTalk records, and whether to put it back. Kept in UserDefaults while
/// lowered, so a crash's leftover is put back at the next launch.
public struct VolumeDuck: Codable, Equatable, Sendable {
    /// Lowered to this fraction of the volume before.
    public static let fraction: Float = 0.25
    /// Reads this close are the same volume: `set` is read back after setting, so only float noise is left.
    static let tolerance: Float = 0.01

    /// The output's UID, its volume before, and the volume PopTalk set (as the device read it back).
    public let device: String, saved: Float, set: Float

    public init(device: String, saved: Float, set: Float) { (self.device, self.saved, self.set) = (device, saved, set) }

    /// The volume to lower `current` to; nil when it's (near) silent already.
    public static func target(_ current: Float) -> Float? { current > tolerance ? current * fraction : nil }

    /// What to set when the output reads `now`: `saved` while it's still what PopTalk set; nil when the user changed
    /// it meanwhile, which stays.
    public func restore(now: Float) -> Float? { abs(now - set) <= Self.tolerance ? saved : nil }
}
