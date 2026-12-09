import AVFoundation
import CoreAudio
import FluidAudio
import os
import PoptalkCore

/// Captures the microphone while the hotkey is held (or, in `PoptalkBench --record`, between two Enters);
/// returns 16 kHz mono Float32.
public final class AudioRecorder: @unchecked Sendable {
    private var engine = AVAudioEngine()
    private let samples = OSAllocatedUnfairLock(initialState: [Float]())
    private var sampleRate: Double = 48_000
    private let probe = OSAllocatedUnfairLock(initialState: StartProbe())
    private static let timing = Logger(subsystem: "io.lyx.poptalk", category: "timing")

    public init() {}

    public func start(deviceUID: String?) throws {
        let t0 = mach_absolute_time()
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
        probe.withLock { $0 = StartProbe(silence: Int(format.sampleRate / 100), limit: Int(format.sampleRate)) }
        let t1 = mach_absolute_time()
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [samples, probe] buffer, when in
            guard let ch = buffer.floatChannelData?[0] else { return }
            let chunk = UnsafeBufferPointer(start: ch, count: Int(buffer.frameLength))
            probe.withLock { $0.scan(chunk, at: when.hostTime) }
            samples.withLock { $0.append(contentsOf: chunk) }
        }
        let t2 = mach_absolute_time()
        engine.prepare()
        let t3 = mach_absolute_time()
        try engine.start()
        let t4 = mach_absolute_time()
        probe.withLock { $0.running = t4 }
        Self.timing.info("""
            mic start \(Self.ms(t0, t4), format: .fixed(precision: 0))ms: engine \(Self.ms(t0, t1), format: .fixed(precision: 0)), \
            tap \(Self.ms(t1, t2), format: .fixed(precision: 0)), prepare \(Self.ms(t2, t3), format: .fixed(precision: 0)), \
            start \(Self.ms(t3, t4), format: .fixed(precision: 0)), \(Int(format.sampleRate)) Hz, \
            device \(deviceUID == nil ? "default" : "chosen", privacy: .public) \(self.transport(), privacy: .public)
            """)
    }

    /// The input device's transport as its four-char code (bltn built-in, blue Bluetooth, usb USB), for #209's logs.
    private func transport() -> String {
        var id = AudioDeviceID(0), kind = UInt32(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard let unit = engine.inputNode.audioUnit,
              AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &id, &size) == noErr
        else { return "?" }
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &kind) == noErr else { return "?" }
        return String(decoding: withUnsafeBytes(of: kind.bigEndian) { Array($0) }, as: UTF8.self)
    }

    /// Stops capture and returns the recording resampled to 16 kHz mono.
    public func stop() -> [Float] {
        // Stop before removing the tap: removing it clears AUHAL's input callback, and on a running engine the IO
        // thread can load it between its null check and its call, crashing on a null jump.
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        let p = probe.withLock { $0 }
        if p.firstHost != 0 {
            // #209: how late capture begins (first frame's time after `start()` returned) and how long the device
            // sends digital silence (below 16-bit resolution, runs of 10 ms or more, first second) before real audio.
            let rate = sampleRate / 1000
            Self.timing.info("""
                mic first frame \(Self.ms(p.running, p.firstHost), format: .fixed(precision: 0))ms after start, \
                first audible \(p.firstNonZero < 0 ? -1 : Double(p.firstNonZero) / rate, format: .fixed(precision: 0))ms, \
                audio from \(Double(p.audioFrom) / rate, format: .fixed(precision: 0))ms, \
                silent \(Double(p.zeros) / rate, format: .fixed(precision: 0))ms
                """)
        }
        return snapshot()
    }

    /// Host time `a` to `b` in ms; negative when `b` is earlier.
    static func ms(_ a: UInt64, _ b: UInt64) -> Double {
        b >= a ? AVAudioTime.seconds(forHostTime: b - a) * 1000 : -AVAudioTime.seconds(forHostTime: a - b) * 1000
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
