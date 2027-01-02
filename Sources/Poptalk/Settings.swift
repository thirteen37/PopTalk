import AVFoundation
import Observation
import PoptalkCore
import ServiceManagement
import SwiftUI

/// UserDefaults-backed settings. The SwiftUI view binds the same keys via @AppStorage.
enum Settings {
    static func register() {
        let d = UserDefaults.standard
        FirstRun.register(d, newInstall: d.object(forKey: vocabularySyncKey) == nil)  // #243: before it's set below
        // #129 synced vocabulary only under history sync ("vocabularySync", on by default); it now has its own
        // opt-in toggle on the Sync tab. Carry over what was in effect.
        if d.object(forKey: vocabularySyncKey) == nil {
            let old = (d.object(forKey: "vocabularySync") as? Bool ?? true) && d.bool(forKey: "historyEnabled") && d.bool(forKey: "historySync")
            d.set(old, forKey: vocabularySyncKey)
            d.removeObject(forKey: "vocabularySync")
        }
        d.register(defaults: ModelSettings.defaults)
        d.register(defaults: [OutcomeKeys.undoWindowKey: OutcomeKeys.undoWindowDefault, AudioGate.skipSilentKey: true, EditCheck.key: true,
                            Sounds.key: true])
        ModelSettings.migrate(.standard)
    }

    /// "Sync vocabulary via iCloud" on the Sync tab, independent of history; off by default.
    static let vocabularySyncKey = "vocabularyICloudSync"

    static var selection: ModelSettings.Selection { ModelSettings.selection(.standard) }
    static var speechModel: String { ModelSettings.speechModel(UserDefaults.standard.string(forKey: "speechModel")) }
    /// The chosen input's UID, "" for the system default: Settings → General and the menu's Input (#242).
    static let inputDeviceKey = "inputDeviceUID"
    static var inputDeviceUID: String? { UserDefaults.standard.string(forKey: inputDeviceKey).flatMap { $0.isEmpty ? nil : $0 } }
    /// The microphones to choose from; their `uniqueID` is the Core Audio UID `AudioRecorder` binds.
    static var inputDevices: [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone], mediaType: .audio, position: .unspecified).devices
    }
    /// The input a recording uses: the chosen one if connected, else the system default (as `AudioRecorder` binds).
    static var inputDeviceName: String {
        (inputDeviceUID.flatMap(AVCaptureDevice.init(uniqueID:)) ?? AVCaptureDevice.default(for: .audio))?.localizedName
            ?? "the microphone"
    }
}

/// Live status for the menu and Settings; `AppDelegate` writes it.
@Observable @MainActor
final class StatusModel {
    var value = AppStatus() { didSet { if value != oldValue { onChange() } } }
    @ObservationIgnored var onChange: () -> Void = {}

    /// macOS sends no notification when a permission is granted: callers poll.
    func refreshPermissions() {
        var g = Set<Permission>()
        if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized { g.insert(.microphone) }
        if AXIsProcessTrusted() { g.insert(.accessibility) }
        if CGPreflightScreenCaptureAccess() { g.insert(.screenRecording) }
        if value.granted != g { value.granted = g }
    }
}

extension SettingsTab {
    var title: String { rawValue.capitalized }
    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .context: "text.viewfinder"
        case .apps: "square.grid.2x2"
        case .models: "cpu"
        case .permissions: "lock.shield"
        case .vocabulary: "character.book.closed"
        case .rewrites: "wand.and.stars"
        case .stats: "chart.bar"
        case .sync: "icloud"
        case .advanced: "slider.horizontal.3"
        }
    }
}

/// One Settings tab; `AppDelegate` hosts one per toolbar tab.
struct SettingsView: View {
    /// All 10 toolbar tabs show from 625 (9 at 620, #252; 9 tabs from 565, #202; 8 from 510, #168); the rest is margin.
    static let width: CGFloat = 640
    /// Content height cap for the form tabs: plus title bar and toolbar, fits a 1280×800 screen.
    static let maxHeight: CGFloat = 600
    let tab: SettingsTab
    let status: StatusModel
    let store: VocabularyStore
    let snippets: SnippetStore
    let learned: LearnedTerms
    let conventions: TypingLearner
    let history: HistoryStore
    let stats: UsageStatsStore
    /// Retries whatever failed to load (speech model and/or LLM models).
    let retry: () -> Void

    @AppStorage("speechModel") private var speechModel = ModelSettings.defaults["speechModel"]!
    @AppStorage("mlxCleanupModel") private var mlxCleanupModel = ModelSettings.defaults["mlxCleanupModel"]!
    @AppStorage("mlxEditModel") private var mlxEditModel = ModelSettings.defaults["mlxEditModel"]!
    @AppStorage(Settings.inputDeviceKey) private var inputDeviceUID = ""
    @AppStorage(OutcomeKeys.undoWindowKey) private var undoWindow = OutcomeKeys.undoWindowDefault
    @AppStorage(TriggerKey.key) private var triggerKey = TriggerKey.rightOption
    @AppStorage(GestureTiming.tapKey) private var tapMs = GestureTiming.tapDefault
    @AppStorage(GestureTiming.doubleTapGapKey) private var doubleTapGapMs = GestureTiming.doubleTapGapDefault
    @AppStorage(ContextSources.Key.focusedText) private var ctxFocusedText = true
    @AppStorage(ContextSources.Key.nearbyText) private var ctxNearbyText = true
    @AppStorage(ContextSources.Key.ocr) private var ctxOCR = true
    @AppStorage(ContextSources.Key.windowTitle) private var ctxWindowTitle = true
    @AppStorage(ContextSources.Key.screenVocabulary) private var ctxScreenVocabulary = true
    @AppStorage(ContextSources.Key.rememberScreenTerms) private var rememberScreenTerms = false
    @State private var confirmForget = false
    @State private var learnedTerms: [LearnedTerm] = []
    @AppStorage(DictationFeatures.Key.recaseTerms) private var recaseTerms = true
    @AppStorage(DictationFeatures.Key.skipGate) private var skipGate = false
    @AppStorage(AudioGate.skipSilentKey) private var skipSilent = true
    @AppStorage(EditCheck.key) private var askUnsure = true
    @AppStorage(HypPick.Key.details) private var speechModelDetails = false
    @AppStorage(DictationFeatures.Key.soundAlikeTerms) private var soundAlikeTerms = false
    @AppStorage(CleanupLevel.key) private var cleanupLevel = CleanupLevel.clean
    @AppStorage(AppFormat.key) private var formatForApp = false
    @AppStorage(ModelSettings.formatModelKey) private var formatModel = ModelSettings.formatFineTune
    @State private var editingStyles = false
    @AppStorage(LivePreview.key) private var liveCleanup = true
    @AppStorage(LivePreview.alwaysHintsKey) private var alwaysHints = false
    @AppStorage(Sounds.key) private var playSounds = true
    @AppStorage(Ducking.key) private var duckAudio = false
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var terms: [VocabTerm] = []
    @State private var vocabMessage: String?
    @State private var editing: TermDraft?
    @State private var showSnippets = false
    @State private var usage: UsageStats?

    private let devices = Settings.inputDevices

    var body: some View {
        Group {
            switch tab {
            case .general: general
            case .context: context
            case .apps: AppProfilesView()
            case .models: models
            case .permissions: permissions
            case .vocabulary: vocabulary
            case .rewrites: RewritesView()
            case .stats:
                ScrollView {
                    StatsView(stats: usage ?? stats.value, saved: terms.map(\.text)) { stats.update { $0.reset(at: Date()) }; usage = stats.value }
                }
                .frame(width: SettingsView.width, height: StatsView.height)
            case .sync: SyncSettings(history: history, vocabulary: store)
            case .advanced: advanced
            }
        }
        .task {  // runs while this tab is showing
            while !Task.isCancelled {
                status.refreshPermissions()
                if tab == .vocabulary { let s = store; await Task.detached { s.sync() }.value }  // other Macs' edits (#129)
                let t = store.terms  // the overlay can save terms too
                if t != terms { terms = t }
                let l = learned.terms()
                if l != learnedTerms { learnedTerms = l }
                if [.stats, .vocabulary].contains(tab) { let u = stats.value; if u != usage { usage = u } }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private var general: some View {
        Form {
            Section {
                Picker("Trigger key", selection: $triggerKey) {
                    ForEach(TriggerKey.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                // #245: a lone Fn press also runs its system action, which PopTalk doesn't stop.
                if triggerKey == .fn, let warning = TriggerKey.fnWarning(usage: CFPreferencesCopyAppValue(
                    "AppleFnUsageType" as CFString, "com.apple.HIToolbox" as CFString) as? Int) {
                    Label(warning, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.orange)
                }
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 4) {  // #251: one per line
                    ForEach(TriggerGesture.allCases, id: \.self) { g in
                        GridRow {
                            Text(triggerKey.keys(g))
                            Text(triggerKey.does(g)).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Section("Microphone") {
                Picker("Input", selection: $inputDeviceUID) {
                    Text("System default").tag("")
                    ForEach(devices, id: \.uniqueID) { Text($0.localizedName).tag($0.uniqueID) }
                }
            }
            Section {
                Toggle("Live cleanup preview", isOn: $liveCleanup)
                Text("Shows the cleanup or edit while you talk, so release can insert it at once.")
                    .font(.footnote).foregroundStyle(.secondary)
                Toggle("Play sounds", isOn: $playSounds)
                Text("A quiet sound when recording starts, when the result is in, and on an error or when nothing was heard.")
                    .font(.footnote).foregroundStyle(.secondary)
                Toggle("Lower other audio while recording", isOn: $duckAudio)
                Text("Turns the system volume down to a quarter while you talk, and back up when you stop, unless you changed it meanwhile.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Reset Overlay Position") { UserDefaults.standard.removeObject(forKey: OverlayPlacement.anchorsKey) }
                    .help("Drag the overlay to move it on a display; right-click it to reset that display. This resets all.")
                Toggle("Launch at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, on in
                        try? on ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister()
                    }
            }
        }
        .formStyle(.grouped)
        .fitted()
    }

    /// What's read at each press (#40).
    private var context: some View {
        Form {
            Section {
                Toggle("Focused field text", isOn: $ctxFocusedText)
                Toggle("Nearby text", isOn: $ctxNearbyText)
                Toggle("Screen text (OCR)", isOn: $ctxOCR)
                Toggle("App & window title, web domain", isOn: $ctxWindowTitle)
                Toggle("Boost recognition with words on screen", isOn: $ctxScreenVocabulary)
                // Off offers to forget what was learned.
                Toggle("Remember screen terms that fix dictations", isOn: Binding(get: { rememberScreenTerms }, set: { on in
                    rememberScreenTerms = on
                    if !on, !learned.terms().isEmpty { confirmForget = true }
                })).disabled(!ctxScreenVocabulary)
                Text("A term on screen that corrected a dictation boosts later ones too. Stored on this Mac only; see Vocabulary.")
                    .font(.footnote).foregroundStyle(.secondary)
            } header: {
                Text("Context sources")
            } footer: {
                Text("What PopTalk reads on each press to understand what you're writing. Selected text is always used (edits need it), saved vocabulary always boosts recognition, and password fields are never read. Screen text needs Screen Recording. Apps turns sources off for one app or website.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ConventionsSection(learner: conventions)
        }
        .formStyle(.grouped)
        .fitted()
        .confirmationDialog("Forget the terms learned from screen?", isPresented: $confirmForget, titleVisibility: .visible) {
            Button("Forget Learned Terms", role: .destructive) { learned.forgetAll(); learnedTerms = [] }
            Button("Keep", role: .cancel) {}
        } message: {
            Text("They're no longer used while this is off. Kept, they're used again if you turn it back on.")
        }
    }

    private var models: some View {
        Form {
            Section {
                // An unknown saved id shows as the default it falls back to.
                Picker("Model", selection: Binding(get: { ModelSettings.speechModel(speechModel) }, set: { speechModel = $0 })) {
                    ForEach(ModelSettings.speechModels, id: \.id) { Text($0.name).tag($0.id) }
                }
                statusRow("Status", status.value.speech)
            } header: {
                Text("Speech model")
            } footer: {
                Text((ModelSettings.speechModels.first { $0.id == ModelSettings.speechModel(speechModel) }?.note ?? "")
                     + (ModelSettings.speechModel(speechModel) != ModelSettings.bestOf ? ""
                        : " v3 and Ultra download after v2; until then it runs as v2 alone.")
                     + " Downloads on first use; a change applies after the current dictation.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("Language model") {
                // #101: E4B needs about 3 GB (the default fine-tune about 1.6).
                if ProcessInfo.processInfo.physicalMemory <= 8 << 30, [mlxCleanupModel, mlxEditModel].contains(where: { ModelSettings.family($0) == ModelSettings.e4b }) {
                    Text("Gemma 4 E4B uses about 3 GB of memory. On this Mac, the E2B fine-tune (about 1.6 GB) may be the better choice.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                let sel = Settings.selection
                ForEach(sel.mlxModels, id: \.self) { id in
                    let role = ![sel.cleanupModel, sel.editModel].contains(id) ? "Format model"
                        : sel.cleanupModel == sel.editModel ? "Model" : id == sel.cleanupModel ? "Cleanup model" : "Edit model"
                    modelStatusRow("\(role) \(ModelSettings.displayName(id))", id)
                }
            }
            Section {
                Picker("Cleanup level", selection: $cleanupLevel) {
                    ForEach(CleanupLevel.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }
            } footer: {
                Text(cleanupLevel.note + " Apps can set their own." + (cleanupLevel == .polished && !cleanupTakesLevels ? " " + levelsNote : ""))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section {
                Toggle("Format for the app", isOn: $formatForApp)
                LabeledContent("Styles") { Button("Edit Styles…") { editingStyles = true } }
            } footer: {
                Text("Lays out each dictation for the app it goes into, without changing a word. Edit or add styles here, and pick one per app in Apps.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .fitted()
        .sheet(isPresented: $editingStyles) { FormatStylesView() }
    }

    /// Tuning details and experimental features (#113), on their own tab so the others stay short.
    private var advanced: some View {
        Form {
            Section("Timing") {
                Stepper("Undo window: \(undoWindow) s", value: $undoWindow, in: OutcomeKeys.undoWindowRange)
                    .help("How long the result stays up, with a double tap of \(triggerKey.name) to undo and a tap to add a suggested word.")
                Stepper("Longest tap: \(tapMs) ms", value: $tapMs, in: GestureTiming.tapRange, step: 25)
                Stepper("Double-tap speed: \(doubleTapGapMs) ms", value: $doubleTapGapMs, in: GestureTiming.doubleTapGapRange, step: 50)
                Text("A press of \(triggerKey.name) shorter than the longest tap is a tap; a longer setting also delays the recording bubble. Double-tap speed is the most time between two taps.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("MLX models") {
                MLXModelPicker(label: "Dictation cleanup model", id: $mlxCleanupModel)
                modelStatusRow("Status", Settings.selection.cleanupModel)
                MLXModelPicker(label: "Edit model", id: $mlxEditModel)
                modelStatusRow("Status", Settings.selection.editModel)
                // #170: the format fine-tune swapped in on the cleanup model, the cleanup model with its LoRA layers
                // off (base E2B for the fine-tune), or base E4B.
                Picker("Format model", selection: $formatModel) {
                    Text("Gemma 4 E2B · format fine-tune").tag(ModelSettings.formatFineTune)
                    Text("Cleanup model's base").tag("")
                    Text("Gemma 4 E4B").tag(ModelSettings.e4b)
                }
                if let id = Settings.selection.formatModel { modelStatusRow("Status", id) }
                Text("Lays out dictations when Format for the app is on. The format fine-tune follows styles best and runs on the E2B fine-tune's model, for about 70 MB more memory; with another cleanup model it runs as that model's base. Gemma 4 E4B is slower and uses about 3 GB more memory.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("Features") {
                Toggle("Skip silent recordings", isOn: $skipSilent)
                Text("Checks each recording for a voice before transcribing it, so silence doesn't come out as made-up words.")
                    .font(.footnote).foregroundStyle(.secondary)
                // Only E2B fine-tunes (the default, #103, and local adapter folders) use it.
                if Pipeline.recasesTerms(mlxCleanupModel) {
                    Toggle("Fix screen-term casing before cleanup", isOn: $recaseTerms)
                    Text("For the PopTalk fine-tuned models: \"meal prep\" becomes \"Meal Prep\" when the screen shows it.")
                        .font(.footnote).foregroundStyle(.secondary)
                    // #75: runs only where the casing fix does.
                    if recaseTerms {
                        Toggle("Match sound-alike terms (experimental)", isOn: $soundAlikeTerms)
                        Text("Asks the model whether words that sound like a screen or vocabulary term (\"core vanta\") are that term, and gives them its spelling.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if ModelSettings.speechModel(speechModel) == ModelSettings.bestOf {
                    Toggle("Show speech model details", isOn: $speechModelDetails)
                    Text("When v2, v3 and Ultra heard different words, the result shows what each heard and which one was picked, and stays up half as long again.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Toggle("Ask before an unsure edit", isOn: $askUnsure)
                Text("When PopTalk isn't sure a spoken edit is the one you asked for, it shows the change and waits for a tap of \(triggerKey.name) instead of making it.")
                    .font(.footnote).foregroundStyle(.secondary)
                Toggle("Skip cleanup for clean dictations (experimental)", isOn: $skipGate)
                Text("Inserts a punctuated dictation with no fillers or corrections as heard, without the language model.")
                    .font(.footnote).foregroundStyle(.secondary)
                Toggle("Always show key hints", isOn: $alwaysHints)
                Text("Keeps the \"\(triggerKey.shiftName) hold for raw\" keycap while recording, which otherwise goes after you've used it three times.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .fitted()
    }

    private func modelStatusRow(_ name: String, _ id: String) -> some View {
        statusRow(name, status.value.models[id] ?? .loading).help(id)
    }

    private func statusRow(_ name: String, _ s: ModelStatus) -> some View {
        LabeledContent(name) {
            HStack {
                Text(s.title).lineLimit(2).textSelection(.enabled)
                if s.isFailed { Button("Retry", action: retry) }
            }
        }
    }

    private var permissions: some View {
        Form {
            Section {
                ForEach(Permission.allCases, id: \.self) { p in
                    LabeledContent {
                        Button("Open System Settings") { p.openSettings() }
                    } label: {
                        Label(p.rawValue, systemImage: status.value.isGranted(p) ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(status.value.isGranted(p) ? .green : status.value.missing.contains(p) ? .orange : .secondary)
                    }
                }
            } footer: {
                Text("Input Monitoring is checked by whether the hotkey is active; Accessibility usually covers it. Screen Recording is optional: it adds on-screen text as context.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .fitted()
    }

    private var vocabulary: some View {
        VStack {
            Picker("", selection: $showSnippets) { Text("Terms").tag(false); Text("Snippets").tag(true) }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            if showSnippets { SnippetsView(store: snippets) } else { termsPane }
        }
        .padding()
        .frame(width: SettingsView.width, height: 560)
    }

    private var termsPane: some View {
        // #225: the same layout whatever is populated (header, message line and learned section always there).
        VStack(alignment: .leading) {
            HStack {
                Text("Term")
                Spacer()
                Text("Uses").frame(width: Self.usesWidth, alignment: .trailing)
                Text("Last used").frame(width: Self.lastUsedWidth, alignment: .leading)
                Color.clear.frame(width: 44, height: 1)  // over the edit and delete buttons
            }
            .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 18)
            List {
                ForEach(terms, id: \.text) { t in
                    let use = usage?.terms[t.text.lowercased()]
                    HStack {
                        VStack(alignment: .leading) {
                            Text(t.text)
                            if !t.aliases.isEmpty {
                                Text(t.aliases.joined(separator: ", ")).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Text("\(use?.uses ?? 0)").monospacedDigit().foregroundStyle(.secondary)
                            .frame(width: Self.usesWidth, alignment: .trailing)
                        Text(use?.lastUsed.map { $0.formatted(.relative(presentation: .named)) } ?? "Never")
                            .foregroundStyle(.secondary).lineLimit(1).frame(width: Self.lastUsedWidth, alignment: .leading)
                        Button { editing = TermDraft(t) } label: { Image(systemName: "pencil") }.buttonStyle(.borderless)
                            .help("Edit")
                        Button { delete(t) } label: { Image(systemName: "trash") }.buttonStyle(.borderless)
                            .help("Delete")
                    }
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { editing = TermDraft(t) }
                }
            }
            .overlay { if terms.isEmpty { Text("No saved terms").foregroundStyle(.secondary) } }
            HStack {
                Button("Add Term…") { editing = TermDraft() }
                Button("Import FluidVoice Vocabulary", action: importFluidVoice)
            }
            Text(vocabMessage ?? " ").font(.footnote).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                .help(vocabMessage ?? "")
            learnedSection
        }
        .sheet(item: $editing) { TermSheet(draft: $0, save: save) }
    }

    /// The Vocabulary list's Uses and Last used columns (#202): times PopTalk wrote the term since Stats were reset.
    private static let usesWidth: CGFloat = 40, lastUsedWidth: CGFloat = 100

    /// #87: screen terms remembered with "Remember screen terms that fix dictations", newest first.
    private var learnedSection: some View {
        VStack(alignment: .leading) {
            HStack {
                Text("Learned from screen").font(.headline)
                Spacer()
                Button("Forget All") { learned.forgetAll(); learnedTerms = [] }.disabled(learnedTerms.isEmpty)
            }
            .padding(.top, 8)
            List(learnedTerms, id: \.text) { t in
                HStack {
                    VStack(alignment: .leading) {
                        Text(t.text)
                        Text("Fixed \(t.count)× · last \(t.lastUsed.formatted(.relative(presentation: .named)))")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { promote(t) } label: { Image(systemName: "plus.circle") }.buttonStyle(.borderless)
                        .help("Move to Vocabulary")
                    Button { learned.forget([t.text]); learnedTerms = learned.terms() } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless).help("Delete")
                }
            }
            .frame(height: 140)
            .overlay { if learnedTerms.isEmpty { Text("Nothing learned yet").foregroundStyle(.secondary) } }
            Text("Not used: \"Remember screen terms that fix dictations\" is off in Context.")  // line kept when hidden
                .font(.footnote).foregroundStyle(.secondary).opacity(rememberScreenTerms ? 0 : 1)
        }
    }

    private func promote(_ t: LearnedTerm) {
        save(TermDraft(text: t.text))
        if store.terms.contains(where: { $0.text.lowercased() == t.text.lowercased() }) { learned.forget([t.text]) }
        learnedTerms = learned.terms()
    }

    private func save(_ d: TermDraft) {
        let term = VocabTerm(text: d.text, aliases: d.aliases.split(separator: ",").map(String.init))
        do {
            if let old = d.old { try store.update(old, to: term) } else { try store.add(term) }
            vocabMessage = nil
        } catch {
            vocabMessage = "Couldn't save: \(error.localizedDescription)"
        }
        terms = store.terms
    }

    private func delete(_ t: VocabTerm) {
        do { try store.remove(t.text); vocabMessage = nil } catch { vocabMessage = "Couldn't delete: \(error.localizedDescription)" }
        terms = store.terms
    }

    private func importFluidVoice() {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FluidVoice/parakeet_custom_vocabulary.json")
        do {
            let imported = try VocabularyStore.importFluidVoice(from: url)
            for t in imported where !t.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { try store.add(t) }
            vocabMessage = "Imported \(imported.count) term(s) from FluidVoice."
        } catch {
            vocabMessage = "Couldn't import FluidVoice vocabulary: \(error.localizedDescription)"
        }
        terms = store.terms
    }
}

/// A vocabulary term being added (`old` nil) or edited; aliases comma-separated.
private struct TermDraft: Identifiable {
    let id = UUID()
    var old: String?
    var text = ""
    var aliases = ""

    init(text: String = "") { self.text = text }
    init(_ t: VocabTerm) { old = t.text; text = t.text; aliases = t.aliases.joined(separator: ", ") }
}

private struct TermSheet: View {
    @State var draft: TermDraft
    let save: (TermDraft) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .trailing) {
            Form {
                TextField("Term", text: $draft.text, prompt: Text("Todoist"))
                TextField("Heard as", text: $draft.aliases, prompt: Text("todo list, to do list"))
                Text("Optional, comma-separated: how speech recognition mishears the term. Recognition listens for these and writes the term. Spoken forms like “fluid audio” for FluidAudio are added automatically.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .formStyle(.grouped)
            HStack {
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(draft.old == nil ? "Add" : "Save") { save(draft); dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft.text.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding([.horizontal, .bottom])
        }
        .frame(width: 400)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Snippets (#239): a dictation that is only a trigger inserts the text as is. On this Mac only.
private struct SnippetsView: View {
    let store: SnippetStore
    @AppStorage(TriggerKey.key) private var triggerKey = TriggerKey.rightOption
    @State private var list: [Snippet] = []
    @State private var editing: SnippetDraft?
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading) {
            List {
                ForEach(Array(list.enumerated()), id: \.offset) { i, s in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(s.trigger)
                            Text(s.text).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                        }
                        Spacer()
                        Button { editing = SnippetDraft(i, s) } label: { Image(systemName: "pencil") }.buttonStyle(.borderless)
                            .help("Edit")
                        Button { save(list.enumerated().filter { $0.offset != i }.map(\.element)) } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless).help("Delete")
                    }
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { editing = SnippetDraft(i, s) }
                }
            }
            .overlay { if list.isEmpty { Text("No snippets").foregroundStyle(.secondary) } }
            Button("Add Snippet…") { editing = SnippetDraft() }
            Text(message ?? "Say a trigger on its own and PopTalk inserts the text as saved, without cleanup. Hold \(triggerKey.shiftName) to dictate the words instead.")
                .font(.footnote).foregroundStyle(message == nil ? .secondary : .primary).fixedSize(horizontal: false, vertical: true)
        }
        .onAppear { list = store.snippets }
        .sheet(item: $editing) { draft in
            SnippetSheet(draft: draft, others: list) { d in
                var l = list
                let s = Snippet(trigger: d.trigger.trimmingCharacters(in: .whitespacesAndNewlines), text: d.text)
                if let i = d.index { l[i] = s } else { l.append(s) }
                save(l)
            }
        }
    }

    private func save(_ l: [Snippet]) {
        do { try store.save(l); message = nil } catch { message = "Couldn't save: \(error.localizedDescription)" }
        list = store.snippets
    }
}

/// A snippet being added (`index` nil) or edited.
private struct SnippetDraft: Identifiable {
    let id = UUID()
    var index: Int?
    var trigger = ""
    var text = ""

    init() {}
    init(_ i: Int, _ s: Snippet) { (index, trigger, text) = (i, s.trigger, s.text) }
}

private struct SnippetSheet: View {
    @State var draft: SnippetDraft
    let others: [Snippet]
    let save: (SnippetDraft) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let problem = Snippet.problem(trigger: draft.trigger, among: others, editing: draft.index)
        VStack(alignment: .trailing) {
            Form {
                TextField("Trigger", text: $draft.trigger, prompt: Text("office address"))
                VStack(alignment: .leading) {
                    Text("Text")
                    TextEditor(text: $draft.text).font(.body).frame(height: 120)
                }
                Text(draft.trigger.isEmpty || problem == nil
                     ? "Say the trigger as the whole dictation; case, punctuation and “um” don’t matter. The text goes in as typed here, line breaks included."
                     : problem!)
                    .font(.footnote).foregroundStyle(draft.trigger.isEmpty || problem == nil ? .secondary : Color.orange)
            }
            .formStyle(.grouped)
            HStack {
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                // No Return shortcut: Return is a line break in the text.
                Button(draft.index == nil ? "Add" : "Save") { save(draft); dismiss() }
                    .disabled(problem != nil || draft.text.allSatisfy(\.isWhitespace))
            }
            .padding([.horizontal, .bottom])
        }
        .frame(width: 440)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Per-app profiles (#96): the context sources an app or website turns off, on top of Context. On this Mac only.
private struct AppProfilesView: View {
    @AppStorage(AppProfiles.key) private var data = Data()
    @State private var editing: AppProfile?

    private var profiles: [AppProfile] { (try? JSONDecoder().decode([AppProfile].self, from: data)) ?? [] }

    var body: some View {
        VStack(alignment: .leading) {
            List {
                ForEach(profiles) { p in
                    HStack {
                        Image(nsImage: appIcon(p.bundleID))
                        VStack(alignment: .leading) {
                            Text([p.bundleID.isEmpty ? "Any app" : appName(p.bundleID), p.domain].filter { !$0.isEmpty }
                                .joined(separator: " · "))
                            Text(summary(p)).font(.footnote).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button { editing = p } label: { Image(systemName: "pencil") }.buttonStyle(.borderless).help("Edit")
                        Button { save(profiles.filter { $0.id != p.id }) } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless).help("Delete")
                    }
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { editing = p }
                }
            }
            .overlay { if profiles.isEmpty { Text("No app profiles").foregroundStyle(.secondary) } }
            HStack {
                Button("Add…") { editing = AppProfile() }
                Text("Or use \"Don't Read the Screen in…\" in the menu bar.").font(.footnote).foregroundStyle(.secondary)
            }
            Text("A profile turns context sources off in one app, on one website, or both; the most specific one applies. Sources off in Context stay off everywhere. Password fields, password managers and private windows are never read.")
                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding()
        .frame(width: SettingsView.width, height: 400)
        .sheet(item: $editing) { p in
            ProfileSheet(draft: p, others: profiles) { new in
                save(profiles.contains { $0.id == new.id } ? profiles.map { $0.id == new.id ? new : $0 } : profiles + [new])
            }
        }
    }

    private func save(_ p: [AppProfile]) { AppProfiles.save(p, to: .standard) }

    private func summary(_ p: AppProfile) -> String {
        let off = ContextSource.allCases.filter(p.off.contains).map(\.label)
        let sources = ContextSource.screen.isSubset(of: p.off) ? "Screen not read"
            : off.isEmpty ? "Nothing off" : "Off: " + off.joined(separator: ", ")
        return sources + (p.cleanup.map { " · Cleanup: \($0.displayName)" } ?? "") + (p.terminal.map { " · Terminal: \($0 ? "On" : "Off")" } ?? "")
            + (p.format.map { " · Format: \(formatName($0))" } ?? "")
    }
}

/// An app profile being added or edited (#96): match rule, then one checkbox per source.
private struct ProfileSheet: View {
    @State var draft: AppProfile
    let others: [AppProfile]
    let save: (AppProfile) -> Void
    @Environment(\.dismiss) private var dismiss
    private let global = ContextSources(.standard)
    /// What Terminal's Automatic resolves to for the draft's app (#152); nil while `Terminal.detect` runs.
    @State private var automatic: Bool?

    /// What Format's Automatic resolves to for the draft (#170): a terminal (its Terminal setting, else detected) gets Prompt.
    private var automaticFormat: AppFormat {
        AppFormat.automatic(bundleID: draft.bundleID, host: AppProfile.host(draft.domain),
                            terminal: !draft.bundleID.isEmpty && (draft.terminal ?? automatic ?? false))
    }

    /// Terminal applies to app-only profiles (`Terminal.isTerminal`).
    private var appOnly: Bool { !draft.bundleID.isEmpty && AppProfile.host(draft.domain).isEmpty }

    /// Running apps with a Dock icon, and the draft's app.
    private var apps: [String] {
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
            .compactMap(\.bundleIdentifier).filter { $0 != Bundle.main.bundleIdentifier }
        return Set(running + [draft.bundleID]).filter { !$0.isEmpty }.sorted { appName($0).localizedCompare(appName($1)) == .orderedAscending }
    }

    private var valid: Bool {
        !(draft.bundleID.isEmpty && AppProfile.host(draft.domain).isEmpty) && !AppProfiles.conflicts(draft, in: others)
    }

    var body: some View {
        VStack(alignment: .trailing) {
            Form {
                Section {
                    LabeledContent("App") {
                        HStack {
                            Picker("App", selection: $draft.bundleID) {
                                Text("Any app").tag("")
                                ForEach(apps, id: \.self) { Text(appName($0)).tag($0) }
                            }
                            .labelsHidden()
                            Button("Choose…", action: choose)
                        }
                    }
                    TextField("Website", text: $draft.domain, prompt: Text("example.com (optional)"))
                    Text("A website also matches its subdomains, in any browser unless an app is set. Not used in private windows.")
                        .font(.footnote).foregroundStyle(.secondary)
                    if AppProfiles.conflicts(draft, in: others) {
                        Text("Another profile already matches this app and website.").font(.footnote).foregroundStyle(.orange)
                    }
                }
                Section {
                    Toggle("Don't read the screen", isOn: Binding(
                        get: { ContextSource.screen.isSubset(of: draft.off) },
                        set: { on in if on { draft.off.formUnion(ContextSource.screen) } else { draft.off.subtract(ContextSource.screen) } }))
                    ForEach(ContextSource.allCases, id: \.self) { s in
                        Toggle(s.label, isOn: Binding(get: { global[s] && !draft.off.contains(s) }, set: { on in
                            if on { draft.off.remove(s) } else { draft.off.insert(s) }
                        }))
                        .toggleStyle(.checkbox)
                        .disabled(!global[s])
                        .help(global[s] ? "" : "Off in Context")
                    }
                } header: {
                    Text("Read here")
                } footer: {
                    Text("Greyed out: off in Context for every app. Selected text and saved vocabulary are still used.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section {
                    Picker("Cleanup level", selection: $draft.cleanup) {
                        Text("Same as Settings").tag(CleanupLevel?.none)
                        ForEach(CleanupLevel.allCases, id: \.self) { Text($0.displayName).tag(Optional($0)) }
                    }
                } footer: {
                    if !cleanupTakesLevels { Text(levelsNote).font(.footnote).foregroundStyle(.secondary) }
                }
                Section {
                    Picker("Format", selection: $draft.format) {
                        Text("Automatic (\(formatName(automaticFormat)))").tag(AppFormat?.none)
                        Text("None").tag(Optional(AppFormat.plain))
                        ForEach(AppFormatStyle.all(.standard)) { Text($0.name).tag(Optional($0.id)) }
                    }
                } footer: {
                    Text(AppFormat.enabled(.standard) ? "How dictations are laid out here. Words never change. Edit styles in Models."
                         : "Used once Format for the app is on in Models.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if appOnly {
                    Section {
                        Picker("Terminal", selection: $draft.terminal) {
                            Text(automatic.map { "Automatic (\($0 ? "yes" : "no"))" } ?? "Automatic").tag(Bool?.none)
                            Text("On").tag(Bool?.some(true))
                            Text("Off").tag(Bool?.some(false))
                        }
                    } footer: {
                        Text("In a terminal, PopTalk undoes and edits with backspaces, since ⌘Z isn't a text undo there.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if CapturePolicy.isCodeEditor(draft.bundleID) {
                        Section {
                            Toggle("Learn writing conventions from typing here", isOn: Binding(
                                get: { draft.learnTyping == true }, set: { draft.learnTyping = $0 ? true : nil }))
                        } footer: {
                            Text("Off by default in code editors, since most of what's typed there is code. Terminals are never learned from.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(others.contains { $0.id == draft.id } ? "Save" : "Add") {
                    draft.domain = AppProfile.host(draft.domain)
                    if !appOnly { (draft.terminal, draft.learnTyping) = (nil, nil) }
                    save(draft)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!valid)
            }
            .padding([.horizontal, .bottom])
        }
        // The form scrolls inside a sheet no taller than a small Settings window; Cancel and Save stay visible.
        .frame(width: 440)
        .frame(minHeight: 320, idealHeight: 560)
        .task(id: draft.bundleID) {
            automatic = nil
            let id = draft.bundleID
            guard !id.isEmpty else { return }
            let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
            let found = await Task.detached { Terminal.contains(id) || url.map { Terminal.detect(bundleID: id, at: $0) } ?? false }.value
            if !Task.isCancelled { automatic = found }
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        if panel.runModal() == .OK, let id = panel.url.flatMap({ Bundle(url: $0)?.bundleIdentifier }) { draft.bundleID = id }
    }
}

/// A format style's name (#170); None, or a style since deleted (which formats nothing).
private func formatName(_ id: AppFormat) -> String {
    id == .plain ? "None" : AppFormatStyle.find(id, in: AppFormatStyle.all(.standard))?.name ?? "None (style deleted)"
}

/// The format styles (#170): the built-ins, whose prompts can be edited and reset, and the owner's own, to add, edit or
/// delete. Stored in local `UserDefaults` (`AppFormatStyle.key`).
private struct FormatStylesView: View {
    @AppStorage(AppFormatStyle.key) private var data = Data()
    @State private var editing: AppFormatStyle?
    @Environment(\.dismiss) private var dismiss

    private var styles: [AppFormatStyle] {
        _ = data  // re-reads on every save
        return AppFormatStyle.all(.standard)
    }

    /// A new style's prompt until the owner writes theirs.
    private static let template = """
        Style: say what it's for.
        - How to lay it out: one line, paragraphs, or lists.
        - How to write casing and punctuation, and numbers, dates and times ("Dec 3rd" or "December third", "7pm" or "7 pm").
        """

    var body: some View {
        VStack(alignment: .leading) {
            List {
                ForEach(styles) { s in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(s.name)
                            Text(s.isBuiltIn ? s.isEdited ? "Built in, edited" : "Built in" : "Yours")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button { editing = s } label: { Image(systemName: "pencil") }.buttonStyle(.borderless).help("Edit")
                        if !s.isBuiltIn {
                            Button { save(styles.filter { $0.id != s.id }) } label: { Image(systemName: "trash") }
                                .buttonStyle(.borderless).help("Delete")
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { editing = s }
                }
            }
            Text("A style's prompt tells the model how to lay out a dictation; words never change. Shipped Chat runs without the model; an edited or added style asks it every time, which takes a moment longer.")
                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Add Style…") { editing = .new(name: "", prompt: Self.template) }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(width: 440, height: 360)
        .sheet(item: $editing) { s in
            StyleSheet(draft: s, isNew: !styles.contains { $0.id == s.id }) { new in
                save(styles.contains { $0.id == new.id } ? styles.map { $0.id == new.id ? new : $0 } : styles + [new])
            }
        }
    }

    private func save(_ styles: [AppFormatStyle]) { AppFormatStyle.save(styles, to: .standard) }
}

/// One format style's name (the owner's own only) and prompt, with Reset to Default for a built-in.
private struct StyleSheet: View {
    @State var draft: AppFormatStyle
    let isNew: Bool
    let save: (AppFormatStyle) -> Void
    @Environment(\.dismiss) private var dismiss

    private func blank(_ s: String) -> Bool { s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(alignment: .trailing) {
            Form {
                if draft.isBuiltIn { LabeledContent("Name", value: draft.name) }
                else { TextField("Name", text: $draft.name, prompt: Text("Casual email")) }
                Section {
                    TextEditor(text: $draft.prompt).font(.body.monospaced()).frame(minHeight: 280)
                } header: {
                    Text("Prompt")
                } footer: {
                    Text("Comes after PopTalk's own rules, which keep every word. Worked examples help the model most.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            HStack {
                if draft.isBuiltIn { Button("Reset to Default") { draft = draft.reset }.disabled(!draft.isEdited) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isNew ? "Add" : "Save") { save(draft); dismiss() }
                    .disabled(blank(draft.name) || blank(draft.prompt))
            }
            .padding([.horizontal, .bottom])
        }
        .frame(width: 560)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private extension ContextSource {
    var label: String {
        switch self {
        case .focusedText: "Focused field text"
        case .nearbyText: "Nearby text"
        case .ocr: "Screen text (OCR)"
        case .windowTitle: "Window title"
        case .webDomain: "Web domain"
        case .screenVocabulary: "Boost recognition with words on screen"
        case .rememberScreenTerms: "Use remembered screen terms"
        case .learnScreenTerms: "Remember screen terms from here"
        case .conventions: "Learn and use writing conventions"
        }
    }
}

/// The cleanup model takes the level tag (#96); otherwise Polished cleans as Clean, and the pickers say so in `levelsNote`.
/// Verbatim skips the model, so it works with any.
private var cleanupTakesLevels: Bool { ModelSettings.levelModels.contains(Settings.selection.cleanupModel) }
private let levelsNote = "Polished needs a model trained for it; the current model cleans it as Clean."

private extension CleanupLevel {
    var note: String {
        switch self {
        case .verbatim: "Removes um and uh only. Fillers and self-corrections stay as said."
        case .clean: "Removes fillers and applies self-corrections. Grammar stays as said."
        case .polished: "Like Clean, and also fixes grammar. Your wording stays."
        }
    }
}

/// The app's name from its bundle ID, or the ID when it isn't installed.
private func appName(_ bundleID: String) -> String {
    NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)?.deletingPathExtension().lastPathComponent ?? bundleID
}

/// The app's icon, or a globe for a website-only profile.
private func appIcon(_ bundleID: String) -> NSImage {
    let image = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID).map { NSWorkspace.shared.icon(forFile: $0.path) }
        ?? NSImage(systemSymbolName: bundleID.isEmpty ? "globe" : "app.dashed", accessibilityDescription: nil)!
    image.size = NSSize(width: 20, height: 20)
    return image
}

/// A known MLX model by name, or Custom…: a Hugging Face id or a local folder, shown by its short name.
private struct MLXModelPicker: View {
    let label: String
    @Binding var id: String
    @State private var asking = false
    @State private var draft = ""

    private var isKnown: Bool { ModelSettings.knownMLXModels.contains { $0.id == id } }
    private var localURL: URL? {
        let path = (id as NSString).expandingTildeInPath
        return path.hasPrefix("/") && FileManager.default.fileExists(atPath: path) ? URL(fileURLWithPath: path) : nil
    }

    var body: some View {
        Picker(label, selection: Binding(get: { isKnown ? id : "custom" }, set: { v in
            if v == "custom" { draft = isKnown ? "" : id; asking = true } else { id = v }
        })) {
            ForEach(ModelSettings.knownMLXModels, id: \.id) { Text($0.name).tag($0.id) }
            Text("Custom…").tag("custom")
        }
        .help(id)
        .alert("Custom model", isPresented: $asking) {
            TextField("org/model or /path/to/folder", text: $draft)
            Button("Use") { if !draft.isEmpty { id = draft } }
            Button("Choose Folder…", action: choose)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("A Hugging Face id (downloaded on first use) or a local MLX model or adapter folder.")
        }
        if !isKnown {
            LabeledContent {
                HStack {
                    Button("Choose…", action: choose)
                    Button("Reveal in Finder") { localURL.map { NSWorkspace.shared.activateFileViewerSelecting([$0]) } }
                        .disabled(localURL == nil)
                    Button("Copy") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(id, forType: .string) }
                }
            } label: {
                Text(ModelSettings.displayName(id)).lineLimit(1).truncationMode(.middle).help(id)
            }
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.directoryURL = localURL
        if panel.runModal() == .OK, let url = panel.url { id = url.path }
    }
}

/// Opt-in usage history (#38): toggles, what's stored, and a wipe; at the top of the Sync tab (#224), whose `stats` it shares.
private struct HistorySection: View {
    let history: HistoryStore
    @Binding var stats: HistoryStore.Stats?
    @AppStorage("historyEnabled") private var enabled = false
    @AppStorage("historyAudio") private var audio = false
    @AppStorage("historySync") private var sync = false
    @State private var confirmWipe = false

    var body: some View {
        Section {
            Toggle("Keep usage history", isOn: $enabled)
                .onChange(of: enabled) {
                    history.loadLexicon()  // #206: built when on, emptied when off
                    Task { stats = await historyStats(history) }
                }
            Toggle("Also save audio", isOn: $audio).disabled(!enabled)
            LabeledContent("Stored") {
                HStack {
                    Text(stats.map { "\($0.requests) requests · \(ByteCountFormatter.string(fromByteCount: Int64($0.bytes), countStyle: .file))" } ?? "…")
                    Button("Wipe History…") { confirmWipe = true }.disabled(stats?.requests == 0 && stats?.bytes == 0)
                }
            }
        } header: {
            Text("Usage history")
        } footer: {
            Text("Keeps transcripts, the context sent to the model, its replies, and your undos and corrections on this Mac, to train a better model and to spell the names you've used before right. Nothing leaves the Mac unless you sync it below.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .confirmationDialog("Delete all usage history and saved audio?", isPresented: $confirmWipe, titleVisibility: .visible) {
            if sync && enabled {
                Button("This Mac", role: .destructive) { wipe(allMacs: false) }
                Button("All Macs", role: .destructive) { wipe(allMacs: true) }
            } else {
                Button("Wipe History", role: .destructive) { wipe(allMacs: false) }
            }
        } message: {
            if sync && enabled {
                Text("This Mac deletes its history and its synced copy. All Macs also deletes the synced folder in iCloud Drive, and your other Macs delete their history the next time they check.")
            }
        }
    }

    private func wipe(allMacs: Bool) {
        history.wipe(allMacs: allMacs)
        Task { stats = await historyStats(history) }
    }
}

/// The Sync tab: usage history (#224), then iCloud Drive sync of history (#76) and of saved vocabulary (#129), each on its own.
private struct SyncSettings: View {
    let history: HistoryStore
    let vocabulary: VocabularyStore
    @AppStorage("historyEnabled") private var historyEnabled = false
    @AppStorage("historySync") private var sync = false
    @AppStorage(Settings.vocabularySyncKey) private var vocabularySync = false
    @State private var stats: HistoryStore.Stats?
    @State private var confirmSync = false
    @State private var confirmUnsync = false
    @State private var confirmVocabularyUnsync = false

    var body: some View {
        Form {
            HistorySection(history: history, stats: $stats)
            Section {
                // Off offers to delete this Mac's synced copy.
                Toggle("Sync vocabulary via iCloud", isOn: Binding(get: { vocabularySync }, set: { on in
                    vocabularySync = on
                    if on { Task.detached { [vocabulary] in vocabulary.sync() } } else { confirmVocabularyUnsync = true }
                }))
                // On asks first (and whether to copy what's here); off offers to delete this Mac's synced copy.
                Toggle("Sync history via iCloud", isOn: Binding(get: { sync }, set: { on in
                    if on { confirmSync = true } else { sync = false; confirmUnsync = true }
                })).disabled(!historyEnabled)
                if !historyEnabled {
                    Text("Turn on Keep usage history above to sync it.").font(.footnote).foregroundStyle(.secondary)
                } else if sync {
                    LabeledContent("History synced", value: stats.map(syncStatus) ?? "…")
                }
            } header: {
                Text("iCloud sync")
            } footer: {
                Text("Saved vocabulary syncs to PopTalk/vocabulary in your iCloud Drive, and history, but not audio, to PopTalk/history; each merges in your other Macs'. Terms learned from screen stay on this Mac. Synced files are end-to-end encrypted only with Advanced Data Protection on (System Settings › Apple Account › iCloud).")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .fitted()
        .task { stats = await historyStats(history) }
        .confirmationDialog("Sync history via iCloud?", isPresented: $confirmSync, titleVisibility: .visible) {
            Button("Copy Existing History") { startSync(copy: true) }
            Button("Sync New History Only") { startSync(copy: false) }
        } message: {
            Text("From now on this Mac also writes its history to iCloud Drive. Copy the history already on this Mac there too?")
        }
        .confirmationDialog("Delete this Mac's synced history from iCloud Drive?", isPresented: $confirmUnsync, titleVisibility: .visible) {
            Button("Delete from iCloud", role: .destructive) {
                history.deleteSyncedCopy()
                Task { stats = await historyStats(history) }
            }
            Button("Keep", role: .cancel) {}
        } message: {
            Text("Syncing has stopped. What's on this Mac and your other Macs' synced copies stay.")
        }
        .confirmationDialog("Delete this Mac's synced vocabulary from iCloud Drive?", isPresented: $confirmVocabularyUnsync,
                            titleVisibility: .visible) {
            Button("Delete from iCloud", role: .destructive) { vocabulary.deleteSyncedCopy() }
            Button("Keep", role: .cancel) {}
        } message: {
            Text("Vocabulary syncing has stopped. The vocabulary on this Mac and your other Macs' synced vocabulary stay.")
        }
    }

    private func syncStatus(_ s: HistoryStore.Stats) -> String {
        let macs = s.devices == 1 ? "1 Mac" : "\(s.devices) Macs"
        return "\(macs) · " + (s.lastSync.map { "last write \($0.formatted(.relative(presentation: .named)))" } ?? "nothing written yet")
    }

    private func startSync(copy: Bool) {
        sync = true
        history.startSync(copyExisting: copy)
        Task { stats = await historyStats(history) }
    }
}

/// Reads the history folder (and the synced one) off the main thread.
private func historyStats(_ h: HistoryStore) async -> HistoryStore.Stats {
    await Task.detached { h.stats() }.value
}

private extension View {
    /// Fixed width, height of the content up to `maxHeight`, past which the form scrolls (#168): the window (sized by
    /// preferredContentSize) follows tab changes but stays on a laptop screen.
    func fitted() -> some View {
        frame(width: SettingsView.width).frame(maxHeight: SettingsView.maxHeight).fixedSize(horizontal: false, vertical: true)
    }
}
