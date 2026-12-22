import Foundation
import Testing
@testable import PoptalkCore

// #242: nothing usable heard, told apart: no audio at all (dead, muted or wrong mic) or audio without speech.
@Test func verdictSpeech() {
    let tone = (0..<16_000).map { Float(sin(Double($0) * 0.1) * 0.1) }
    #expect(AudioGate.verdict(tone, held: 1) == .speech)
    #expect(AudioGate.verdict(tone, held: 0.2) == .speech)  // the samples decide, not the hold
}

@Test func verdictNoAudio() {
    #expect(AudioGate.verdict([], held: 2) == .noAudio)  // no buffers at all
    #expect(AudioGate.verdict([Float](repeating: 0, count: 32_000), held: 2) == .noAudio)
    // Below 16-bit resolution is digital silence too (the built-in mic's fade-in, #209).
    #expect(AudioGate.verdict([Float](repeating: 1e-5, count: 32_000), held: 2) == .noAudio)
}

@Test func verdictNoSpeech() {
    // A live mic in a quiet room: a noise floor well above digital silence, below the speech gate.
    let room = (0..<32_000).map { Float(sin(Double($0) * 0.7) * 0.001) }
    #expect(AudioGate.verdict(room, held: 2) == .noSpeech)
    // One audible sample is enough to say the mic works.
    var blip = [Float](repeating: 0, count: 32_000)
    blip[20_000] = 0.01
    #expect(AudioGate.verdict(blip, held: 2) == .noSpeech)
}

@Test func verdictShortHoldStaysQuiet() {
    // An accidental hold just past the tap threshold says nothing, whatever the mic sent.
    #expect(AudioGate.verdict([], held: 0.35) == .short)
    #expect(AudioGate.verdict([Float](repeating: 0, count: 8_000), held: 0.5) == .short)
    #expect(AudioGate.verdict([Float](repeating: 0.0005, count: 15_000), held: 0.95) == .short)
    #expect(AudioGate.verdict([Float](repeating: 0, count: 16_000), held: AudioGate.reportAfter) == .noAudio)
}

// #242: three stray taps (settled, accepting nothing) within 10 s ask for a hold.
private let t0 = Date(timeIntervalSince1970: 1_000)
private func taps(_ h: inout TapHint, _ at: [TimeInterval]) -> [Bool] { at.map { h.tap(at: t0 + $0) } }

@Test func tapHintAfterThreeTaps() {
    var h = TapHint()
    // Starts over after showing.
    #expect(taps(&h, [0, 2, 4, 5, 6, 7]) == [false, false, true, false, false, true])
}

@Test func tapHintWindow() {
    var h = TapHint()
    #expect(taps(&h, [0, 6, 11, 12]) == [false, false, false, true])  // the first has aged out by 11
}

@Test func tapHintReset() {
    var h = TapHint()
    #expect(taps(&h, [0, 1]) == [false, false])
    h.reset()  // a hold, a double tap or an accepted offer in between
    #expect(taps(&h, [2, 3, 4]) == [false, false, true])
}
