import AppKit
import PoptalkCore

/// Audio alerts (#244): "Play sounds" in Settings → General, on by default. macOS system sounds, quiet.
@MainActor
enum Sounds {
    nonisolated static let key = "playSounds"

    enum Cue: String {
        /// At the delayed start, when the recording HUD shows: a tap stays silent. The mic is already open (#209), so a
        /// speaker's Tink is in the recording; on the real-voice bench it changed no WER and Parakeet hears it alone as
        /// nothing, and Silero VAD doesn't take it for a voice (#167 skips such a hold). Trimming it would cut the
        /// words said right at the press.
        case start = "Tink"
        /// The result is in (the outcome HUD), after the mic has stopped.
        case done = "Pop"
        /// An error, or nothing heard; after the mic has stopped (Basso reads as voice to the VAD).
        case problem = "Basso"
    }

    /// Plays `cue` if the setting is on. Takes ~20 ms of the main thread (~60-90 ms the first time), after capture is
    /// already running.
    static func play(_ cue: Cue) {
        guard UserDefaults.standard.bool(forKey: key), let s = NSSound(named: cue.rawValue) else { return }
        // ponytail: fixed; a volume slider if users ask. #248: with the output lowered (Tink at the start, the
        // hands-free warning), louder by as much, so it sounds about the same (capped at 1: 0.25 for 0.3).
        s.volume = min(1, 0.3 / (Ducking.isLowered ? VolumeDuck.fraction : 1))
        s.stop()  // a cue still playing would make `play()` a no-op
        s.play()
    }
}
