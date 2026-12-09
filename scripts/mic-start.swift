// Mic start latency on the default input device (#209): `swiftc -O -o .build/mic-start scripts/mic-start.swift && .build/mic-start`
// Starts AVAudioEngine input several ways and prints, per start, the ms each setup step and `start()` take, when the
// first frame was captured relative to `start()` returning, how much digital silence (below 16-bit resolution, runs of
// 10 ms or more, first 1 s) comes before real audio, and the peak level per 20 ms. Counts and levels only: no samples
// are kept or written. Needs mic access for the terminal app.
import AVFoundation
import CoreAudio

func ms(_ a: UInt64, _ b: UInt64) -> Double {
    b >= a ? AVAudioTime.seconds(forHostTime: b - a) * 1000 : -AVAudioTime.seconds(forHostTime: a - b) * 1000
}

final class Probe: @unchecked Sendable {
    let lock = NSLock()
    var firstHost: UInt64 = 0, seen = 0, run = 0, audioFrom = 0, zeros = 0, firstNonZero = -1
    var limit = 48_000, silence = 480
    var peaks = [Float](repeating: 0, count: 15)  // per 20 ms block, first 300 ms
    func reset(rate: Double) {
        lock.withLock { (firstHost, seen, run, audioFrom, zeros, firstNonZero) = (0, 0, 0, 0, 0, -1)
            peaks = [Float](repeating: 0, count: 15)
            (limit, silence) = (Int(rate), Int(rate / 100)) }
    }
    func scan(_ b: AVAudioPCMBuffer, _ t: AVAudioTime) {
        guard let ch = b.floatChannelData?[0] else { return }
        lock.withLock {
            if firstHost == 0 { firstHost = t.hostTime }
            for v in UnsafeBufferPointer(start: ch, count: Int(b.frameLength)) where seen < limit {
                let blk = seen / (limit / 50)
                if blk < peaks.count { peaks[blk] = max(peaks[blk], abs(v)) }
                if abs(v) < 1.0 / 32768 { run += 1 } else {
                    if firstNonZero < 0 { firstNonZero = seen }  // first sample a 16-bit file keeps
                    if run >= silence { (audioFrom, zeros) = (seen, zeros + run) }
                    run = 0
                }
                seen += 1
            }
        }
    }
}

func defaultInput() -> String {
    var id = AudioDeviceID(0), size = UInt32(MemoryLayout<AudioDeviceID>.size)
    var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                       mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &id)
    var transport = UInt32(0)
    size = UInt32(MemoryLayout<UInt32>.size)
    a.mSelector = kAudioDevicePropertyTransportType
    AudioObjectGetPropertyData(id, &a, 0, nil, &size, &transport)
    let kinds: [UInt32: String] = [kAudioDeviceTransportTypeBuiltIn: "built-in", kAudioDeviceTransportTypeBluetooth: "bluetooth",
                                   kAudioDeviceTransportTypeBluetoothLE: "bluetooth-le", kAudioDeviceTransportTypeUSB: "usb",
                                   kAudioDeviceTransportTypeAggregate: "aggregate", kAudioDeviceTransportTypeVirtual: "virtual"]
    return kinds[transport] ?? "other"
}

/// Whether the mic is open, two ways: the default input device runs for any client ('gone'), and this process runs
/// input ('piri', what the menu-bar mic indicator tracks). "device/process" as 0 or 1.
func micOpen() -> String {
    func get(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ qual: pid_t? = nil) -> UInt32 {
        var a = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal,
                                           mElement: kAudioObjectPropertyElementMain)
        var v = UInt32(0), size = UInt32(MemoryLayout<UInt32>.size)
        if var pid = qual {
            AudioObjectGetPropertyData(obj, &a, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &v)
        } else {
            AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &v)
        }
        return v
    }
    let system = AudioObjectID(kAudioObjectSystemObject)
    let device = get(system, kAudioHardwarePropertyDefaultInputDevice)
    let process = get(system, kAudioHardwarePropertyTranslatePIDToProcessObject, getpid())
    return "\(get(device, kAudioDevicePropertyDeviceIsRunningSomewhere))/\(process == 0 ? "?" : String(get(process, kAudioProcessPropertyIsRunningInput)))"
}

setvbuf(stdout, nil, _IONBF, 0)
let probe = Probe()
let recordFor = 1.2

/// One capture with `engine` (a new one is what PopTalk does per press), then `then` (stop or pause).
func capture(_ label: String, engine: AVAudioEngine, then: (AVAudioEngine) -> Void) {
    let t0 = mach_absolute_time()
    let input = engine.inputNode
    let format = input.inputFormat(forBus: 0)
    let ta = mach_absolute_time()
    probe.reset(rate: format.sampleRate)
    input.removeTap(onBus: 0)
    input.installTap(onBus: 0, bufferSize: 4096, format: format) { b, t in probe.scan(b, t) }
    let tb = mach_absolute_time()
    engine.prepare()
    let t1 = mach_absolute_time()
    do { try engine.start() } catch { print("\(label): start failed: \(error)"); return }
    let t2 = mach_absolute_time()
    Thread.sleep(forTimeInterval: recordFor)
    then(engine)  // stop / pause
    input.removeTap(onBus: 0)
    let r = format.sampleRate / 1000
    probe.lock.withLock {
        let first = probe.firstHost == 0 ? "none" : String(format: "%.0f", ms(t2, probe.firstHost))
        print(String(format: "%-30@ node %4.0f tap %3.0f prepare %4.0f start() %4.0f | first frame %4@ | non-zero %4.0f audio from %4.0f zeros %4.0f",
                     label as NSString, ms(t0, ta), ms(ta, tb), ms(tb, t1), ms(t1, t2), first as NSString,
                     Double(probe.firstNonZero) / r, Double(probe.audioFrom) / r, Double(probe.zeros) / r))
        // Peak level per 20 ms block (dBFS): a fade-in below -96 dBFS is digital silence once saved as 16-bit.
        print("    dBFS/20ms:", probe.peaks.map { $0 > 0 ? String(Int((20 * log10($0)).rounded())) : "-inf" }.joined(separator: " "))
    }
}

let stop: (AVAudioEngine) -> Void = { $0.stop() }
let pause: (AVAudioEngine) -> Void = { $0.pause() }

guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        || { let s = DispatchSemaphore(value: 0); nonisolated(unsafe) var ok = false
             AVCaptureDevice.requestAccess(for: .audio) { ok = $0; s.signal() }; s.wait(); return ok }()
else { print("no microphone access for this terminal app"); exit(1) }

print("default input: \(defaultInput()). All ms. node = engine + inputNode + format; first frame = its capture time after")
print("start() returned; non-zero = first sample above 16-bit resolution; audio from = end of the leading digital silence\n")

// Cold: nothing has opened the mic in this process yet.
capture("1 cold, fresh engine", engine: AVAudioEngine(), then: stop)
// Fresh engine each time, as PopTalk does, after various idle gaps.
for gap in [0.5, 3.0, 10.0] {
    Thread.sleep(forTimeInterval: gap)
    capture("2 fresh engine after \(gap)s", engine: AVAudioEngine(), then: stop)
}
// One engine reused: stop() releases prepared resources; pause() keeps them.
let reused = AVAudioEngine()
capture("3 reused, stop (first)", engine: reused, then: stop)
for gap in [0.5, 3.0] {
    Thread.sleep(forTimeInterval: gap)
    capture("3 reused after stop, \(gap)s", engine: reused, then: stop)
}
capture("4 reused, pause (first)", engine: reused, then: pause)
for gap in [0.5, 3.0, 10.0] {
    Thread.sleep(forTimeInterval: gap)
    capture("4 reused after pause, \(gap)s", engine: reused, then: pause)
}
reused.stop()
// Prepared ahead: prepare() well before the press, then only start() at the press.
print("mic open (device/process): before build \(micOpen())", terminator: "")
let ahead = AVAudioEngine()
ahead.inputNode.installTap(onBus: 0, bufferSize: 4096, format: ahead.inputNode.inputFormat(forBus: 0)) { _, _ in }
ahead.prepare()
Thread.sleep(forTimeInterval: 2)
let tq = mach_absolute_time()
_ = ahead.inputNode.inputFormat(forBus: 0)
print(String(format: ", built + prepared 2 s %@ (format re-query %.2f ms)", micOpen() as NSString, ms(tq, mach_absolute_time())))
capture("5 prepared 2s ahead", engine: ahead, then: stop)
print("mic open (device/process): after stop \(micOpen())")
// Running: the engine is already running when the "press" comes; the tap is added then.
let live = AVAudioEngine()
_ = live.inputNode.inputFormat(forBus: 0)
try live.start()
Thread.sleep(forTimeInterval: 2)
print("mic open (device/process): engine running \(micOpen())")
do {
    let format = live.inputNode.inputFormat(forBus: 0)
    probe.reset(rate: format.sampleRate)
    let t0 = mach_absolute_time()
    live.inputNode.installTap(onBus: 0, bufferSize: 4096, format: format) { b, t in probe.scan(b, t) }
    let t1 = mach_absolute_time()
    Thread.sleep(forTimeInterval: recordFor)
    live.inputNode.removeTap(onBus: 0)
    live.stop()
    let r = format.sampleRate / 1000
    probe.lock.withLock {
        print(String(format: "%-30@ installTap %4.0f | first frame %4.0f | non-zero %4.0f audio from %4.0f zeros %4.0f",
                     "6 running 2s, tap added" as NSString, ms(t0, t1), ms(t1, probe.firstHost),
                     Double(probe.firstNonZero) / r, Double(probe.audioFrom) / r, Double(probe.zeros) / r))
        print("    dBFS/20ms:", probe.peaks.map { $0 > 0 ? String(Int((20 * log10($0)).rounded())) : "-inf" }.joined(separator: " "))
    }
}
