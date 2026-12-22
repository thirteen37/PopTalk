import Foundation


/// Drops accidental taps and silence before any transcription or LLM work.
public enum AudioGate {
    /// - Parameter samples: 16 kHz mono. Needs ≥ 0.4 s (Parakeet rejects < 0.3 s) and RMS ≥ 0.003.
    public static func hasSpeech(_ samples: [Float]) -> Bool {
        guard samples.count >= 6_400 else { return false }
        let rms = (samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count)).squareRoot()
        return rms >= 0.003  // ponytail: fixed threshold; calibrate per mic if quiet speakers get dropped
    }

    /// "Skip silent recordings" (Settings → Advanced, on by default; #167).
    public static let skipSilentKey = "skipSilentRecordings"
    /// #167: silent history clips peaked at 0.24–0.51, speech at 0.99–1.00.
    public static let voiceThreshold: Float = 0.7

    /// No Silero VAD chunk probability reaches `voiceThreshold`: the recognizers would only invent words (#167).
    /// No chunks (the VAD failed) is not silent.
    public static func isSilent(_ probabilities: [Float]) -> Bool {
        probabilities.max().map { $0 < voiceThreshold } ?? false
    }

    /// What a released recording held (#242). `short`: nothing usable from a hold under `reportAfter`, which stays quiet.
    public enum Verdict: Equatable { case speech, short, noAudio, noSpeech }

    /// Below this hold, nothing heard is an accidental hold rather than a mic problem: no card, just the problem sound.
    /// A real try at talking lasts longer, and so does the zeros some devices send right after start (#209).
    public static let reportAfter: TimeInterval = 1

    /// `noAudio`: no buffers, or every sample below 16-bit resolution (as `StartProbe`): a dead, muted or wrong mic.
    /// Any audible sample says the mic works, so a quiet one is `noSpeech`, never blamed on the device.
    public static func verdict(_ samples: [Float], held: TimeInterval) -> Verdict {
        if hasSpeech(samples) { return .speech }
        if held < reportAfter { return .short }
        return samples.allSatisfy { abs($0) < 1.0 / 32768 } ? .noAudio : .noSpeech
    }
}
