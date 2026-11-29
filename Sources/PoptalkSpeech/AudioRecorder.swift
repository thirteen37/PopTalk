import AVFoundation
import CoreAudio
import FluidAudio
import os

/// Captures the microphone while the hotkey is held (or, in `PoptalkBench --record`, between two Enters);
/// returns 16 kHz mono Float32.
public final class AudioRecorder: @unchecked Sendable {
    private var engine = AVAudioEngine()
    private let samples = OSAllocatedUnfairLock(initialState: [Float]())
    private var sampleRate: Double = 48_000

    public init() {}

    public func start(deviceUID: String?) throws {
        // Fresh engine each time: a long-lived one keeps a stale format after device changes
        // (AirPods connecting), and installTap then raises an uncatchable ObjC exception.
        engine = AVAudioEngine()
        if let uid = deviceUID, var id = Self.deviceID(forUID: uid), let unit = engine.inputNode.audioUnit {
            AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                 &id, UInt32(MemoryLayout<AudioDeviceID>.size))
        }
        let input = engine.inputNode
        let format = input.inputFormat(forBus: 0)
        sampleRate = format.sampleRate
        samples.withLock { $0.removeAll(keepingCapacity: true) }
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [samples] buffer, _ in
            guard let ch = buffer.floatChannelData?[0] else { return }
            let chunk = Array(UnsafeBufferPointer(start: ch, count: Int(buffer.frameLength)))
            samples.withLock { $0.append(contentsOf: chunk) }
        }
        engine.prepare()
        try engine.start()
    }

    /// Stops capture and returns the recording resampled to 16 kHz mono.
    public func stop() -> [Float] {
        // Stop before removing the tap: removing it clears AUHAL's input callback, and on a running engine the IO
        // thread can load it between its null check and its call, crashing on a null jump.
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        return snapshot()
    }

    /// The recording so far, resampled to 16 kHz mono, without stopping capture.
    public func snapshot() -> [Float] {
        let raw = samples.withLock { $0 }
        guard !raw.isEmpty else { return [] }
        return (try? AudioConverter().resample(raw, from: sampleRate)) ?? []
    }

    private static func deviceID(forUID uid: String) -> AudioDeviceID? {
        var cfUID = uid as CFString
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let status = withUnsafeMutablePointer(to: &cfUID) { uidPtr in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                                       UInt32(MemoryLayout<CFString>.size), uidPtr, &size, &id)
        }
        return status == noErr && id != 0 ? id : nil
    }

    /// Asks for microphone access (macOS prompts once, for the terminal app when run from one); true when granted.
    public static func requestAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: true
        case .notDetermined: await AVCaptureDevice.requestAccess(for: .audio)
        default: false
        }
    }
}

extension AudioRecorder {
    /// Saves 16 kHz mono samples as Apple Lossless (.m4a), for replaying against future ASR versions.
    public static func write(_ samples: [Float], to url: URL) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else { return }
        buffer.frameLength = buffer.frameCapacity
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatAppleLossless, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
            AVEncoderBitDepthHintKey: 16,
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: buffer)
    }
}
