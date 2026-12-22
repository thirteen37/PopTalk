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
    @AppStorage(TriggerKey.key) private var triggerKey = TriggerKey.rightOption  // #251: follows Settings while open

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
        .frame(width: 520, height: 460)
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

    /// Try each gesture in the field (#243); each ticks as PopTalk applies it there (`PracticeField`).
    private var practice: some View {
        VStack(alignment: .leading, spacing: 10) {
            PracticeTextView().frame(height: 90)
            let done = PracticeField.shared.checklist.done
            ForEach(PracticeStep.allCases, id: \.self) { s in
                Label(s.task(triggerKey), systemImage: done.contains(s) ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(done.contains(s) ? .green : .primary)
            }
            Text("A tap cancels a recording or accepts an offer. Hold \(triggerKey.commandName) too to say it again in place of the selection or last insert. Every app works the same way.")
                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private extension PracticeStep {
    /// Names `key`, the chosen trigger (#245); the view passes its observed value (#251).
    func task(_ key: TriggerKey) -> String {
        switch self {
        case .dictate: "Hold \(key.name), say a sentence, and let go"
        case .undo: "Double-tap \(key.name) while the result shows, to undo it"
        case .editSelection: "Select some text, hold \(key.name) and say \"make it a question\""
        case .editLast: "Tap \(key.name), then hold it, to edit what was just inserted"
        case .raw: "Hold \(key.shiftName) too while you dictate, to insert it exactly as heard"
        }
    }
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
