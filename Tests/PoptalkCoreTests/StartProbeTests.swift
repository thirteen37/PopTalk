import Testing
@testable import PoptalkCore

@Suite struct StartProbeTests {
    @Test func findsAudioAfterTheStartFadePastABlip() {
        // A short blip, then a fade below 16-bit resolution (not exact zeros), then audio, split across buffers; a short
        // quiet run inside the audio doesn't count.
        var p = StartProbe(silence: 10, limit: 100)
        let blip: [Float] = [0, 0, 0.2, 0.1] + Array(repeating: 1e-6, count: 20)
        let rest: [Float] = Array(repeating: 0, count: 16) + [0.3, 0.3] + Array(repeating: 0, count: 5) + [0.3]
        blip.withUnsafeBufferPointer { p.scan($0, at: 7) }
        rest.withUnsafeBufferPointer { p.scan($0, at: 9) }
        #expect(p.firstHost == 7)
        #expect(p.firstNonZero == 2)
        #expect(p.audioFrom == 40)
        #expect(p.zeros == 36)
    }

    @Test func stopsCountingAtTheLimit() {
        var p = StartProbe(silence: 2, limit: 4)
        let a: [Float] = [0.1, 0, 0, 0, 0, 0, 0.1]
        a.withUnsafeBufferPointer { p.scan($0, at: 1) }
        #expect(p.audioFrom == 0)
        #expect(p.zeros == 0)
    }
}
