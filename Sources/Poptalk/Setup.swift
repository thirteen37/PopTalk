import AVFoundation
import AudioToolbox
import CoreAudio
import Observation
import PoptalkCore
import PoptalkSpeech
import SwiftUI

extension Permission {
    /// Opens this permission's System Settings pane; Screen Recording first asks, which adds PopTalk to its list.
    @MainActor func openSettings() {
        if self == .screenRecording { CGRequestScreenCaptureAccess() }
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
    }
}

/// The guided first run (#243): permissions, models, a mic test and the gestures. Shown at launch until finished or
/// skipped once (`FirstRun`), and from the menu bar's Setup….
struct SetupView: View {
    enum Step: Int, CaseIterable { case permissions, models, microphone, practice }

    let status: StatusModel
    let meter: MicMeter
    let retry: () -> Void
    let close: () -> Void
    @State private var step = Step.permissions
    @AppStorage("inputDeviceUID") private var inputDeviceUID = ""

    private let devices = AVCaptureDevice.DiscoverySession(
        deviceTypes: [.microphone], mediaType: .audio, position: .unspecified).devices

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(.title2.bold())
            Group {
                switch step {
                case .permissions: permissions
                case .models: models
                case .microphone: microphone
                case .practice: practice
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
            HStack {
                Button("Skip Setup", action: close)
                Spacer()
                Text("\(step.rawValue + 1) of \(Step.allCases.count)").foregroundStyle(.secondary)
                Button("Back") { step = Step(rawValue: step.rawValue - 1)! }.disabled(step == .permissions)
                if let next = Step(rawValue: step.rawValue + 1) {
                    Button("Continue") { step = next }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Done", action: close).keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 520, height: 420)
        .task {  // macOS sends no notification when a permission is granted
            while !Task.isCancelled {
                status.refreshPermissions()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private var title: String {
        switch step {
        case .permissions: "Welcome to PopTalk"
        case .models: "Models"
        case .microphone: "Microphone"
        case .practice: "Try it"
        }
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("PopTalk needs a few permissions. Grant each in System Settings; this page updates when you do.")
            // Input Monitoring only when the hotkey still isn't working with Accessibility granted (`AppStatus.missing`).
            let shown: [Permission] = [.microphone, .accessibility]
                + (status.value.missing.contains(.inputMonitoring) ? [.inputMonitoring] : []) + [.screenRecording]
            ForEach(shown, id: \.self) { p in
                let granted = status.value.isGranted(p)
                HStack {
                    Image(systemName: granted ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(granted ? .green : .secondary)
                    VStack(alignment: .leading) {
                        Text(p.rawValue + (p == .screenRecording ? " (optional)" : ""))
                        Text(Self.why[p] ?? "").font(.footnote).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !granted { Button("Open System Settings") { p.openSettings() } }
                }
            }
        }
    }

    private static let why: [Permission: String] = [
        .microphone: "To hear you while you hold the key.",
        .accessibility: "For the hotkey, and to read and insert text.",
        .inputMonitoring: "For the hotkey, if Accessibility alone doesn't cover it.",
        .screenRecording: "Reads on-screen text as context. macOS may ask to quit and reopen PopTalk.",
    ]

    private var models: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("The speech and language models download now and run on this Mac; the language model alone is a 3.3 GB download. You can carry on while they do.")
            row("Speech", status.value.speech)
            ForEach(Settings.selection.mlxModels, id: \.self) { id in
                row(ModelSettings.displayName(id), status.value.models[id] ?? .loading)
            }
            Text("Until the language model is ready, dictations go in as heard.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func row(_ name: String, _ s: ModelStatus) -> some View {
        LabeledContent(name) {
            switch s {
            case .downloading(let f): ProgressView(value: f).frame(width: 160)
            case .loading: HStack { ProgressView().controlSize(.small); Text("loading…") }
            case .ready: Label("ready", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case .failed: HStack { Text(s.title).lineLimit(2); Button("Retry", action: retry) }
            }
        }
    }

    private var microphone: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Say something: the bar should move. If it doesn't, pick another input.")
            Picker("Input", selection: $inputDeviceUID) {
                Text("System default").tag("")
                ForEach(devices, id: \.uniqueID) { Text($0.localizedName).tag($0.uniqueID) }
            }
            ProgressView(value: meter.level)
            if !status.value.isGranted(.microphone) {
                Text("Microphone access isn't granted yet (step 1).").font(.footnote).foregroundStyle(.orange)
            }
        }
        // Only while this step shows: the mic indicator is on while it runs.
        .onAppear { meter.start(uid: inputDeviceUID) }
        .onDisappear { meter.stop() }
        .onChange(of: inputDeviceUID) { meter.start(uid: inputDeviceUID) }
        .onChange(of: status.value.isGranted(.microphone)) { meter.start(uid: inputDeviceUID) }
    }

    private var practice: some View {
        VStack(alignment: .leading, spacing: 12) {
            Grid(alignment: .leading, verticalSpacing: 6) {
                ForEach(Self.gestures.indices, id: \.self) { i in
                    GridRow {
                        Text(Self.gestures[i].0).bold()
                        Text(Self.gestures[i].1)
                    }
                }
            }
            Text("The practice page opens in TextEdit, with a few things to try. Any app works the same way.")
                .font(.footnote).foregroundStyle(.secondary)
            Button("Open Practice Page", action: openPractice)
        }
    }

    private static let gestures = [
        ("Hold right ⌥", "Dictate; release to insert"),
        ("Select, then hold", "Edit the selection: \"make it shorter\""),
        ("Tap", "Cancel a recording, or accept an offer"),
        ("Double tap", "Undo"),
        ("Tap, then hold", "Edit what was just inserted"),
        ("Hold ⇧ too", "Insert exactly as heard, no cleanup"),
        ("Hold ⌘ too", "Say it again: replace the selection or last insert"),
    ]

    /// A text file in TextEdit, not a field here: PopTalk reads and writes the focused field of another app.
    private func openPractice() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("PopTalk Practice.txt")
        try? Self.practiceText.write(to: url, atomically: true, encoding: .utf8)
        NSWorkspace.shared.open([url], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"),
                                configuration: NSWorkspace.OpenConfiguration())
    }

    private static let practiceText = """
        PopTalk practice

        1. Click at the end of this page, hold right Option, say a sentence and let go.
        2. Double-tap right Option while the result shows, to undo it.
        3. Dictate again. Then tap right Option, press again and hold, and say "make that shorter".
        4. Select this sentence, hold right Option and say "turn this into a question".
        5. Hold Shift as well while you dictate, to insert exactly what was heard.

        """
}

/// Runs `onClose` for the close button and for Done and Skip, not when PopTalk quits.
final class SetupWindow: NSWindow {
    var onClose: () -> Void = {}
    override func close() { onClose(); super.close() }
}

/// The setup window's input level: an engine of its own, so the dictation recorder is left alone.
@Observable @MainActor
final class MicMeter {
    private(set) var level = 0.0
    @ObservationIgnored private var engine: AVAudioEngine?

    /// Starts (or restarts, after a device change) listening to `uid`, empty for the default input.
    func start(uid: String) {
        stop()
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        let e = AVAudioEngine()
        if var id = AudioRecorder.deviceID(forUID: uid), let unit = e.inputNode.audioUnit {
            AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                 &id, UInt32(MemoryLayout<AudioDeviceID>.size))
        }
        let format = e.inputNode.inputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { return }
        e.inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { @Sendable [weak self] buffer, _ in  // audio thread, not main
            guard let ch = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
            let samples = UnsafeBufferPointer(start: ch, count: Int(buffer.frameLength))
            let rms = (samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count)).squareRoot()
            let level = Double(max(0, min(1, (20 * log10(max(rms, 1e-6)) + 60) / 60)))  // -60 dBFS empty, 0 full
            Task { @MainActor in self?.level = level }
        }
        do { try e.start(); engine = e } catch { e.inputNode.removeTap(onBus: 0) }
    }

    func stop() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        level = 0
    }
}
