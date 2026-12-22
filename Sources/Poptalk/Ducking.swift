import AudioToolbox
import CoreAudio
import Foundation
import PoptalkCore
import PoptalkSpeech

/// #248: "Lower other audio while recording" in Settings → General, off by default. At the delayed start (taps never
/// get there), the default output's volume goes down to `VolumeDuck.fraction` of itself; when the recording stops, it
/// goes back unless the user changed it meanwhile. Lowered, not paused: pausing needs private MediaRemote or media
/// keys, and could resume what PopTalk didn't pause. An output whose volume can't be set (some USB and HDMI) is left
/// alone. A Bluetooth headset in call mode (its mic in use) is lowered like any other output.
@MainActor
enum Ducking {
    nonisolated static let key = "duckAudio"
    /// The `VolumeDuck` while lowered. Still there at launch means a crash mid-recording: `restore` puts it back.
    private static let loweredKey = "duckedVolume"

    static var isLowered: Bool { UserDefaults.standard.data(forKey: loweredKey) != nil }

    static func lower() {
        guard UserDefaults.standard.bool(forKey: key), !isLowered, let dev = defaultOutput(), let uid = uid(dev),
              let now = volume(dev), let target = VolumeDuck.target(now), setVolume(dev, target),
              let set = volume(dev), let data = try? JSONEncoder().encode(VolumeDuck(device: uid, saved: now, set: set))
        else { return }
        UserDefaults.standard.set(data, forKey: loweredKey)
        Timing.log.info("duck: volume \(now, privacy: .public) → \(set, privacy: .public)")
    }

    /// Puts back what `lower` set, on the device it set it on, if it's still at that volume. Safe to call any time.
    static func restore() {
        guard let data = UserDefaults.standard.data(forKey: loweredKey) else { return }
        UserDefaults.standard.removeObject(forKey: loweredKey)
        guard let duck = try? JSONDecoder().decode(VolumeDuck.self, from: data),
              let dev = AudioRecorder.deviceID(forUID: duck.device), let now = volume(dev) else { return }
        let back = duck.restore(now: now)
        if let back { setVolume(dev, back) }
        Timing.log.info("duck: volume \(now, privacy: .public) → \(back.map { "\($0)" } ?? "kept, changed meanwhile", privacy: .public)")
    }

    private static func address(_ selector: AudioObjectPropertySelector,
                                _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func defaultOutput() -> AudioObjectID? {
        var a = address(kAudioHardwarePropertyDefaultOutputDevice)
        var id = AudioObjectID(0), size = UInt32(MemoryLayout<AudioObjectID>.size)
        return AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &id) == noErr && id != 0 ? id : nil
    }

    private static func uid(_ dev: AudioObjectID) -> String? {
        var a = address(kAudioDevicePropertyDeviceUID)
        var uid: Unmanaged<CFString>?, size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(dev, &a, 0, nil, &size, &uid) == noErr, let uid else { return nil }
        return uid.takeRetainedValue() as String
    }

    /// The whole output's volume, 0–1, however many channels it has.
    private static var mainVolume: AudioObjectPropertyAddress {
        address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyScopeOutput)
    }

    private static func volume(_ dev: AudioObjectID) -> Float? {
        var a = mainVolume, v = Float32(0), size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectHasProperty(dev, &a), AudioObjectGetPropertyData(dev, &a, 0, nil, &size, &v) == noErr else { return nil }
        return v
    }

    @discardableResult
    private static func setVolume(_ dev: AudioObjectID, _ volume: Float) -> Bool {
        var a = mainVolume, settable = DarwinBoolean(false), v = Float32(volume)
        guard AudioObjectIsPropertySettable(dev, &a, &settable) == noErr, settable.boolValue else { return false }
        return AudioObjectSetPropertyData(dev, &a, 0, nil, UInt32(MemoryLayout<Float32>.size), &v) == noErr
    }
}
