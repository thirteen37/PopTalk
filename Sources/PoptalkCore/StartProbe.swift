/// How a recording begins (#209): the first buffer's host time and, over the first `limit` samples, the first audible
/// sample and where real audio starts after runs of digital silence at least `silence` samples long. Silence is below
/// 16-bit resolution, not exact zeros: the built-in mic fades in from about -150 dBFS for ~165 ms after each IO start,
/// which history saves as zeros. Counts only, never the samples.
public struct StartProbe: Sendable {
    public var running: UInt64 = 0
    public private(set) var firstHost: UInt64 = 0
    public private(set) var firstNonZero = -1
    public private(set) var audioFrom = 0
    public private(set) var zeros = 0
    private var seen = 0, run = 0
    private let silence: Int, limit: Int

    public init(silence: Int = 480, limit: Int = 48_000) {
        (self.silence, self.limit) = (silence, limit)
    }

    public mutating func scan(_ chunk: UnsafeBufferPointer<Float>, at hostTime: UInt64) {
        if firstHost == 0 { firstHost = hostTime }
        guard seen < limit else { return }
        for v in chunk where seen < limit {
            if abs(v) < 1.0 / 32768 {
                run += 1
            } else {
                if firstNonZero < 0 { firstNonZero = seen }
                if run >= silence { (audioFrom, zeros) = (seen, zeros + run) }
                run = 0
            }
            seen += 1
        }
    }
}
