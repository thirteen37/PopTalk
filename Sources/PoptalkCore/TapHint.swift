import Foundation

/// #242: stray taps that cancel (settled, accepting nothing). The `count`th within `window` seconds asks for a hold.
public struct TapHint {
    public static let count = 3
    public static let window: TimeInterval = 10
    private var taps: [Date] = []

    public init() {}

    /// A stray tap. True when it's time for the hint, which then starts over.
    public mutating func tap(at now: Date) -> Bool {
        taps = taps.filter { now.timeIntervalSince($0) < Self.window } + [now]
        guard taps.count >= Self.count else { return false }
        taps = []
        return true
    }

    /// A hold, a double tap or an accepted offer: the taps were meant.
    public mutating func reset() { taps = [] }
}
