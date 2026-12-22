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

    /// An engine built and prepared ahead for the next recording (#209). Creating the engine, its input node and tap
    /// and preparing it took 60-150 ms of each press, before the first frame. None of it opens the mic: only
    /// `start()` runs input IO, which is what the menu-bar mic indicator shows (`scripts/mic-start.swift` checks).
    private struct Built {
        let engine: AVAudioEngine
        let uid: String?
        let device: AudioDeviceID
        let format: AVAudioFormat
        let observer: NSObjectProtocol
    }
    private struct Ahead {
        var built: Built?
        var uid: String?  // the device the next press most likely asks for: the setting, or the last press's
        var recording = false
        var listening = false
    }
    private let ahead = OSAllocatedUnfairLock<Ahead>(uncheckedState: Ahead())
    private let builder = DispatchQueue(label: "io.lyx.poptalk.recorder", qos: .userInitiated)

    public init() {}

    /// Builds the next recording's engine in the background for `deviceUID` (nil: the default input), unless the one
    /// built already fits. From then on it is rebuilt after each `stop()` and when the default input device or the
    /// engine's configuration changes. The mic stays closed.
    public func prepare(deviceUID: String?) {
        let listen = ahead.withLockUnchecked { a in
            a.uid = deviceUID
            defer { a.listening = true }
            return !a.listening
        }
        if listen {
            var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                  mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, builder) { [weak self] _, _ in
                self?.rebuild()
            }
        }
        builder.async { [weak self] in self?.rebuild() }
    }

    /// On `builder`: replaces the engine built ahead unless it still fits. Never while recording: a second engine
    /// preparing the same device could reconfigure the one capturing; `stop()` rebuilds.
    private func rebuild() {
        let (uid, current, recording) = ahead.withLockUnchecked { ($0.uid, $0.built, $0.recording) }
        guard !recording else { return }
        if let current, fits(current, uid) { return }
        let next = build(uid)
        let old = ahead.withLockUnchecked { a -> Built? in
            guard !a.recording, a.uid == uid else { return next }  // overtaken: a later rebuild is queued
            defer { a.built = next }
            return a.built
        }
        old.map(discard)
    }

    private func discard(_ b: Built) {
        NotificationCenter.default.removeObserver(b.observer)
    }

    /// Creates, taps and prepares an engine for `uid`; no IO runs until it starts.
    private func build(_ uid: String?) -> Built {
        // A new engine per recording, never restarted: a long-lived one keeps a stale format after device changes
        // (AirPods connecting), and installTap then raises an uncatchable ObjC exception. `fits` re-checks one
        // built ahead just before it starts.
        let engine = AVAudioEngine()
        if let uid, var id = Self.deviceID(forUID: uid), let unit = engine.inputNode.audioUnit {
            AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                 &id, UInt32(MemoryLayout<AudioDeviceID>.size))
        }
        let input = engine.inputNode
        let format = input.inputFormat(forBus: 0)
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [samples, probe] buffer, when in
            guard let ch = buffer.floatChannelData?[0] else { return }
            let chunk = UnsafeBufferPointer(start: ch, count: Int(buffer.frameLength))
            probe.withLock { $0.scan(chunk, at: when.hostTime) }
            samples.withLock { $0.append(contentsOf: chunk) }
        }
        engine.prepare()
        let observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                                              queue: nil) { [weak self, weak engine] _ in
            guard let self else { return }
            let dropped = ahead.withLockUnchecked { a -> Built? in
                guard let b = a.built, b.engine === engine else { return nil }
                defer { a.built = nil }
                return b
            }
            if let dropped { discard(dropped); builder.async { [weak self] in self?.rebuild() } }
        }
        // The device it resolved to, not the input node's: that is a private aggregate device AVAudioEngine makes.
        return Built(engine: engine, uid: uid, device: Self.resolve(uid) ?? 0, format: format, observer: observer)
    }

    /// Whether an engine built ahead still matches: the same setting, the device it resolves to now, and that
    /// device's current format.
    private func fits(_ b: Built, _ uid: String?) -> Bool {
        b.uid == uid && b.device != 0 && b.device == Self.resolve(uid) && b.engine.inputNode.inputFormat(forBus: 0) == b.format
    }

    public func start(deviceUID: String?) throws {
        let t0 = mach_absolute_time()
        let ready = ahead.withLockUnchecked { a -> Built? in
            (a.uid, a.recording) = (deviceUID, true)
            defer { a.built = nil }
            return a.built
        }
        ready.map(discard)
        let prebuilt = ready.flatMap { fits($0, deviceUID) ? $0 : nil }
        var b = prebuilt ?? build(deviceUID)
        discard(b)
        let t1 = mach_absolute_time()
        do {
            try begin(b)
        } catch where prebuilt != nil {
            // Gone stale between the check and the start (a device unplugged): build afresh once.
            b.engine.inputNode.removeTap(onBus: 0)
            b = build(deviceUID)
            discard(b)
            do { try begin(b) } catch { failed(b); throw error }
        } catch {
            failed(b); throw error
        }
        let t2 = mach_absolute_time()
        let (how, rate, transport) = (prebuilt != nil ? "built ahead" : "built now", Int(b.format.sampleRate),
                                      Self.transport(b.device))
        Self.timing.info("""
            mic start \(Self.ms(t0, t2), format: .fixed(precision: 0))ms: \(how, privacy: .public) \
            \(Self.ms(t0, t1), format: .fixed(precision: 0)), start \(Self.ms(t1, t2), format: .fixed(precision: 0)), \
            \(rate) Hz, device \(deviceUID == nil ? "default" : "chosen", privacy: .public) \(transport, privacy: .public)
            """)
    }

    /// Makes `b` the recording engine and runs it.
    private func begin(_ b: Built) throws {
        engine = b.engine
        let rate = b.format.sampleRate
        sampleRate = rate
        samples.withLock { $0.removeAll(keepingCapacity: true) }
        probe.withLock { $0 = StartProbe(silence: Int(rate / 100), limit: Int(rate)) }
        try engine.start()
        let t = mach_absolute_time()
        probe.withLock { $0.running = t }
    }

    /// A start that threw: not recording, so the next engine can be built ahead again.
    private func failed(_ b: Built) {
        b.engine.inputNode.removeTap(onBus: 0)
        let wanted = ahead.withLockUnchecked { a in
            a.recording = false
            return a.listening
        }
        if wanted { builder.async { [weak self] in self?.rebuild() } }
    }

    /// Stops capture and returns the recording resampled to 16 kHz mono.
    public func stop() -> [Float] {
        // Stop before removing the tap: removing it clears AUHAL's input callback, and on a running engine the IO
        // thread can load it between its null check and its call, crashing on a null jump.
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        let wanted = ahead.withLockUnchecked { a in
            a.recording = false
            return a.listening  // only after `prepare`: PoptalkBench records without building ahead
        }
        if wanted { builder.async { [weak self] in self?.rebuild() } }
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

    /// The device `uid` resolves to now, as `build` binds it: the chosen one if present, else the default input.
    private static func resolve(_ uid: String?) -> AudioDeviceID? {
        if let uid, let id = deviceID(forUID: uid) { return id }
        var id = AudioDeviceID(0), size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id)
        return status == noErr && id != 0 ? id : nil
    }

    /// A device's transport as its four-char code (bltn built-in, blue Bluetooth, usb USB), for #209's logs.
    private static func transport(_ id: AudioDeviceID) -> String {
        var kind = UInt32(0), size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &kind) == noErr else { return "?" }
        return String(decoding: withUnsafeBytes(of: kind.bigEndian) { Array($0) }, as: UTF8.self)
    }

    /// The input device with `uid`, if connected; also binds the setup window's mic test (#243).
    public static func deviceID(forUID uid: String) -> AudioDeviceID? {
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
