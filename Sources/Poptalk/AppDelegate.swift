import AppKit
import AVFoundation
import Carbon
import PoptalkCore
import PoptalkMLX
import PoptalkSpeech
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var settingsWindow: NSWindow?
    /// Synced with "Sync vocabulary via iCloud" on (#129, Sync tab); `syncVocabulary` merges the other Macs'.
    let store = VocabularyStore(sync: .init(defaults: .standard) { UserDefaults.standard.bool(forKey: Settings.vocabularySyncKey) })
    /// Off the main thread: reads the iCloud folder. At launch and on each press; Settings does it while open.
    private func syncVocabulary() { let s = store; Task.detached(priority: .utility) { s.sync() } }
    /// Screen terms that fixed a dictation (#87); recorded and used only with the setting on.
    let learned = LearnedTerms()
    /// Spoken shortcuts (#239), on this Mac only.
    let snippets = SnippetStore()
    private func learnedTerms(_ s: ContextSources) -> [VocabTerm] { s.rememberScreenTerms ? learned.vocabTerms() : [] }
    /// Writing conventions learned from typing, and the postpass's rules and pins (#199).
    let conventions = TypingLearner()
    /// The Stats tab's counts (#202), kept with history on or off; counts and saved-term keys only.
    let stats = UsageStatsStore()
    /// Names and jargon from the opt-in history (#206), ranked; none with history off. Prompt vocabulary only, never boosted.
    private func lexiconTerms() -> [String] { history.isEnabled ? history.lexicon.terms().map(\.text) : [] }
    private let recorder = AudioRecorder()
    let status = StatusModel()
    private var transcriber: Transcriber? { didSet { syncSpeech() } }
    /// The `ModelSettings.speechModels` id `transcriber` was loaded with.
    private var transcriberModel: String?
    /// The extra speech models `transcriber` holds for the hypothesis pick (#164, `HypPick.Key.models`); none: off.
    private var transcriberExtras: [String] = []
    /// A selection that failed to load while another model was in use: not retried on every press, only once it is
    /// selected again after another.
    private var failedSwitch: String?
    private var loadingTranscriber = false { didSet { syncSpeech() } }
    private var transcriberError: String? { didSet { syncSpeech() } }
    /// Speech model download fraction while files are fetched; nil when cached or not started.
    private var speechDownload: Double? { didSet { syncSpeech() } }
    private var hotkey: Hotkey!

    func applicationWillTerminate(_ note: Notification) { BusyMarker.set(false); Ducking.restore() }

    func applicationDidFinishLaunching(_ note: Notification) {
        BusyMarker.set(false)  // a crash mid-dictation leaves one behind
        Ducking.restore()  // likewise a lowered volume (#248)
        Settings.register()
        Brand.applyToApp()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        updateIcon()
        status.onChange = { [weak self] in self?.updateIcon() }
        overlay.statusStrip = { [unowned self] in
            return StatusStrip.badges(status.value, llm: modelStatus[Settings.selection.cleanupModel] ?? .loading,
                                      sources: profile?.sources ?? ContextSources(.standard), ocrWarm: ScreenContext.isOCRWarm,
                                      history: history.isEnabled, appOff: profile?.appOff ?? [])
        }
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        AVCaptureDevice.requestAccess(for: .audio) { _ in }
        recorder.prepare(deviceUID: Settings.inputDeviceUID)  // #209: the first press's engine, built ahead
        // Set on the system-wide element, this is the process-wide AX timeout (default ~6 s): a hung app can't freeze us.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.25)
        if ContextSources(.standard).ocr { ScreenContext.prewarmOCR() }
        history.checkSync()  // honors another Mac's "wipe all Macs"
        if stats.needsSeed {  // #202: once, from this Mac's history, if any
            let (stats, history, saved) = (stats, history, store.terms.map(\.text))
            Task.detached(priority: .utility) { stats.seed { UsageStats.seed(history.ownRecords(), saved: saved, now: Date()) } }
        }
        history.loadLexicon()
        syncVocabulary()
        if !AXIsProcessTrusted() {
            AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        }
        loadTranscriber()
        prepareModels()
        // Text fields save on every keystroke: wait for a pause before loading what was typed.
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.settingsWork?.cancel()
                let work = DispatchWorkItem {
                    self?.prepareModels(); self?.loadTranscriber(); self?.updateConventionsFront()
                    self?.recorder.prepare(deviceUID: Settings.inputDeviceUID)  // a no-op unless the input changed
                }
                self?.settingsWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
            }
        }
        // Learn whether each app is a terminal as it comes to the front, before a dictation needs to know (#92).
        if let app = NSWorkspace.shared.frontmostApplication { isTerminal(app) }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                if let app = NSWorkspace.shared.frontmostApplication { self?.isTerminal(app) }
                self?.conventions.reset()
                self?.updateConventionsFront()
            }
        }
        hotkey = Hotkey(onPress: { [weak self] in self?.pressed(afterTap: $0) },
                        onRelease: { [weak self] in self?.released() },
                        onCancel: { [weak self] in self?.cancelled() },
                        // A tap cancels at once; it accepts a showing offer only once it can't be a double tap (#111).
                        onTap: { [weak self] in self?.cancelled() },
                        onTapSettled: { [weak self] in self?.tapSettled() },
                        onDoubleTap: { [weak self] in self?.tapHint.reset(); self?.overlay.doubleTapped() })
        hotkey.onShift = { [weak self] in self?.shifted() }
        hotkey.onLock = { [weak self] in self?.lockedOn() }
        hotkey.onEvent = { [weak self] in
            self?.conventions.handle($0, $1)
            // Not a shortcut: ⌘C or a switch to another app isn't typing past the offer.
            if $0 == .keyDown, $1.flags.isDisjoint(with: [.maskCommand, .maskControl]) { self?.overlay.keyTyped() }
        }
        updateConventionsFront()
        PasteLastKey.install { [weak self] in self?.pasteLast() }
        installHotkeyWhenTrusted()  // also checks permissions
        if FirstRun.shouldShow(.standard) { showSetup() } else if let tab = status.value.launchTab { openSettings(at: tab) }
    }

    private func syncSpeech() {
        status.value.speech = transcriber != nil ? .ready
            : loadingTranscriber ? speechDownload.map { ModelStatus(downloaded: $0) } ?? .loading
            : transcriberError.map { .failed($0) } ?? .loading
    }

    private func updateIcon() {
        let attention = status.value.needsAttention
        // Template PNGs copied into Contents/Resources by install.zsh; SF Symbols if missing (e.g. `swift run`).
        let image = Bundle.main.image(forResource: attention ? "MenuBarAttention" : "MenuBar")
            ?? NSImage(systemSymbolName: attention ? "exclamationmark.triangle" : "waveform", accessibilityDescription: nil)
        image?.isTemplate = true
        image?.size = NSSize(width: 18, height: 18)
        image?.accessibilityDescription = attention ? "PopTalk needs attention" : "PopTalk"
        statusItem.button?.image = image
    }

    /// Loads (or, after a failure, retries loading) the selected speech model; the last error is kept for the overlay
    /// and Settings. Switching to another selection (#73) starts only between requests and loads alongside the current
    /// model, which keeps serving (requests hold their own reference) and is replaced once the new one is ready; a
    /// failed switch keeps it.
    private func loadTranscriber() {
        // #172: Best-of's recognizers, v2 alone until the others have downloaded (`downloadSpeechExtras`); a change in
        // them reloads like a switch.
        let setting = Settings.speechModel
        let recognizers = HypPick.recognizers(setting, downloaded: Transcriber.isDownloaded)
        let (id, extra) = (recognizers[0], Array(recognizers.dropFirst()))
        if transcriber != nil, !loadingTranscriber {
            downloadSpeechExtras(HypPick.recognizers(setting) { _ in true }.filter { !recognizers.contains($0) })
        }
        let from = transcriber == nil ? nil : transcriberModel
        let switching = from != nil && (from != id || transcriberExtras != extra)
        let key = ([id] + extra).joined(separator: ",")
        if failedSwitch != key { failedSwitch = nil }
        guard !loadingTranscriber, transcriber == nil || (switching && failedSwitch == nil && !recording && !busy) else { return }
        loadingTranscriber = true
        speechDownload = nil
        Task {
            let name = { (id: String?) in ModelSettings.speechModels.first { $0.id == id }?.name ?? id ?? "" }
            let shown = extra.isEmpty ? id : setting  // Best-of by its name once it runs more than v2
            let idle = { !self.recording && !self.busy }  // don't cover a request's overlay
            do {
                let t = try await Transcriber(.parakeet(Transcriber.version(id) ?? .v2), extra: extra.compactMap(Transcriber.engine)) { f in
                    Task { @MainActor [weak self] in self?.speechDownload = f }
                }
                (transcriber, transcriberModel, transcriberExtras, transcriberError) = (t, id, extra, nil)
                if switching, idle() { overlay.showNotice("Speech model: \(name(shown))") }
            } catch where switching {
                failedSwitch = key
                if idle() {
                    overlay.showError("Couldn't load \(name(shown)), still using \(name(from)): \(error.localizedDescription)"
                                      + " Select it again to retry.")
                }
            } catch {
                transcriberError = error.localizedDescription
            }
            loadingTranscriber = false
            loadTranscriber()  // no-op unless the selection changed while loading
        }
    }

    /// Best-of's recognizers still downloading (#172), one after another once the speech model in use is loaded;
    /// `loadTranscriber` adds them when done. A failure waits for the next `loadTranscriber` (after a dictation, a
    /// settings change) to try again.
    private var downloadingExtras = false
    private func downloadSpeechExtras(_ ids: [String]) {
        guard !ids.isEmpty, !downloadingExtras else { return }
        downloadingExtras = true
        Task {
            defer { downloadingExtras = false }
            do { for id in ids { try await Transcriber.download(id) } } catch { return }
            downloadingExtras = false
            loadTranscriber()
        }
    }

    /// MLX models of the current selection and their load state; a press before `.ready` skips the model.
    private var modelStatus: [String: ModelStatus] = [:] {
        didSet {
            status.value.models = modelStatus
            let cleanup = Settings.selection.cleanupModel
            if oldValue[cleanup] != .ready, modelStatus[cleanup] == .ready { offerCleanup() }
        }
    }

    /// What a press can do right now.
    private var runMode: RunMode {
        RunMode(speech: status.value.speech, llm: modelStatus[Settings.selection.cleanupModel] ?? .loading)
    }
    private var settingsWork: DispatchWorkItem?

    /// Loads and prewarms the selected MLX models in the background, unloading any others; on a repeat
    /// call, only retries failed loads (so presses and unrelated settings changes are cheap).
    private func prepareModels() {
        let ids = Settings.selection.mlxModels
        let todo = ids.filter { modelStatus[$0]?.isFailed ?? true }
        guard Set(ids) != Set(modelStatus.keys) || !todo.isEmpty else { return }
        modelStatus = modelStatus.filter { ids.contains($0.key) }
        Task { await MLXProvider.keepOnly(ids) }
        for id in todo {
            modelStatus[id] = .loading
            Task {
                do {
                    try await MLXProvider.prepare(id) { f in
                        Task { @MainActor [weak self] in
                            // Progress hops can land late: never step back from ready or for a deselected model.
                            if let s = self?.modelStatus[id], s != .ready { self?.modelStatus[id] = ModelStatus(downloaded: f) }
                        }
                    }
                    if modelStatus[id] != nil { modelStatus[id] = .ready }
                } catch {
                    if modelStatus[id] != nil { modelStatus[id] = .failed(error.localizedDescription) }
                }
            }
        }
    }

    /// The MLX completion function. Models still loading throw `ModelLoading`.
    private func makeComplete() async throws -> Pipeline.Complete {
        let base = try await MLXProvider.make(preload: []).0
        let ready = Set(modelStatus.filter { $0.value == .ready }.keys)
        return { model, messages, json, timeout in
            guard ready.contains(model) else { throw Pipeline.ModelLoading() }
            return try await base(model, messages, json, timeout)
        }
    }

    /// The spoken-instruction or edit-steps pass's call. It only runs on a model that is ready, so a press never waits for the load.
    private func whenReady(_ call: @escaping Pipeline.Complete) -> Pipeline.Complete {
        let ready = Set(modelStatus.filter { $0.value == .ready }.keys)
        return { model, messages, json, timeout in
            guard ready.contains(model) else { throw Pipeline.ModelLoading() }
            return try await call(model, messages, json, timeout)
        }
    }

    private func whenReady(_ score: @escaping Pipeline.YesNoScore) -> Pipeline.YesNoScore {
        let ready = Set(modelStatus.filter { $0.value == .ready }.keys)
        return { model, messages in
            guard ready.contains(model) else { throw Pipeline.ModelLoading() }
            return try await score(model, messages)
        }
    }

    /// The event tap needs Accessibility; retry until the user grants it.
    private func installHotkeyWhenTrusted() {
        status.value.hotkeyInstalled = hotkey.install()
        status.refreshPermissions()
        if status.value.hotkeyInstalled { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.installHotkeyWhenTrusted() }
    }

    private let overlay = Overlay()
    private var contextTask: Task<ScreenContext.Captured, Never>?
    /// The last press's resolved profile (#96), once its capture is done; nil shows the global sources.
    private var profile: ResolvedProfile?
    private var selectionTask: Task<String?, Never>?
    /// The hold's prefill of this press's dictation prompt (#139, `holdPrefill`).
    private var prefillTask: Task<Void, Never>?
    private var startWork: DispatchWorkItem?
    private var previewTask: Task<LiveInput?, Never>?
    /// Every stop (release, cancel, the gate's fail paths, hands-free's finish and time limit) puts the volume back (#248).
    private var recording = false { didSet { syncBusyMarker(); if !recording { Ducking.restore() } } }
    /// Going idle applies a speech model change that waited for the request (#73).
    private var busy = false { didSet { syncBusyMarker(); if !busy { loadTranscriber() } } }
    private var targetPID: pid_t?
    /// The current press came right after a tap: held, it edits the last insert (#110), `editTarget` once known.
    private var editLast = false
    private var editTarget: LastInsert<AXUIElement>?
    static let nothingToEdit = "Nothing to edit"
    /// Hands-free (#238): the warning and the stop at `GestureTiming.handsFreeLimit`.
    private var handsFreeTimers: [DispatchWorkItem] = []
    /// When the current recording started, and the last one's length once released (#242: `AudioGate.reportAfter`).
    private var recordingSince = Date()
    private var held: TimeInterval = 0

    /// Sets the marker at once; clears it a run-loop turn later, so release's recording → busy handoff
    /// (two synchronous assignments) never leaves it briefly absent.
    private func syncBusyMarker() {
        if recording || busy { BusyMarker.set(true); return }
        DispatchQueue.main.async { [weak self] in
            if let self, !recording, !busy { BusyMarker.set(false) }
        }
    }

    /// `afterTap`: a double tap or a tap-then-hold (#110), which the delayed start tells apart.
    private func pressed(afterTap: Bool) {
        guard !busy else { return }  // one request at a time
        let pressedAt = ContinuousClock.now
        // The mic first (#209): what a word said at the press needs most. `runMode` is `.noSpeech` exactly when there
        // is no transcriber, and the loads below only set one later, so with none the mic stays closed.
        var (micOn, micError) = (false, false)
        if transcriber != nil {
            do { try recorder.start(deviceUID: Settings.inputDeviceUID); micOn = true } catch { micError = true }
            if micOn { Timing.mark("press: mic running", since: pressedAt) }
        }
        syncVocabulary()
        loadTranscriber()  // retries after a failed load
        prepareModels()  // likewise for the MLX models
        let mode = runMode
        // No speech model, nothing to record: say why. Release and cancel then no-op (not recording).
        if case .noSpeech(let msg) = mode {
            if micOn { _ = recorder.stop() }  // can't happen (see above); never leave the mic open
            overlay.showNotice(msg); return
        }
        if micError { micProblem("Couldn't open", fix: "Check PopTalk's Microphone permission, or " + Self.otherInput); return }
        recording = true
        recordingSince = Date()
        (editLast, editTarget) = (afterTap, nil)
        targetPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        // A release before `GestureTiming.tap` is a tap, which cancels; only then read the selection (may post ⌘C), OCR and show the HUD.
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            tapHint.reset()  // a hold: earlier taps weren't a try at talking
            // Tap-then-hold: the last insert is the selection, for the live preview (#43) and the final pass; with
            // none that can still be edited safely, say so rather than record.
            if editLast {
                editTarget = lastInsert.flatMap { canEdit($0) && !ScreenContext.isSensitive() ? $0 : nil }
                guard editTarget != nil else { cancelled(); overlay.showNotice(Self.nothingToEdit); return }
            }
            let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "-"
            Timing.log.info("press: capture start, app \(app, privacy: .public)")
            profile = nil
            let terminal = NSWorkspace.shared.frontmostApplication.map { isTerminal($0) } ?? false
            contextTask = Task {
                let c = await ScreenContext.capture(terminal: terminal)
                profile = c.profile
                return c
            }
            selectionTask = if let text = editTarget?.text.trimmingCharacters(in: .whitespacesAndNewlines) { Task { text } }
                else { Task { await TextIO.selectedText(terminal: terminal) } }
            prefillTask = mode == .full ? holdPrefill(contextTask!, selectionTask) : nil
            overlay.showRecording(note: editTarget != nil ? "Editing the last insert"
                                  : { if case .raw(let note) = mode { note } else { nil } }(),
                                  raw: LivePreview.rawCue(shifted: hotkey.shifted,
                                                          uses: UserDefaults.standard.integer(forKey: LivePreview.rawHintKey),
                                                          degraded: { if case .raw = mode { true } else { false } }(),
                                                          always: UserDefaults.standard.bool(forKey: LivePreview.alwaysHintsKey)))
            if hotkey.locked { overlay.showHandsFree() }  // Space came within the tap threshold (#238)
            // #244: with the HUD, past the tap threshold (taps stay silent); after capture and the HUD, as it takes main ~20 ms.
            // #248: other audio goes down first; Tink is played louder by as much.
            Ducking.lower()
            Sounds.play(.start)
            // Live cleanup (#43) only with the model ready: degraded mode (#39) previews the raw transcript alone.
            startPreview(live: mode == .full && LivePreview.enabled(.standard))
        }
        startWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + GestureTiming.tap(.standard), execute: work)
    }

    private func cancelled() {
        endHandsFree()
        guard recording else { return }
        recording = false
        _ = recorder.stop()
        startWork?.cancel()
        previewTask?.cancel()
        previewTask = nil
        speculation?.task.cancel()
        speculation = nil
        prefillTask?.cancel()
        prefillTask = nil
        // Don't cancel selectionTask: its clipboard guard must finish waiting before it restores.
        // A context capture means the delayed start ran and the recording HUD is up. A tap never gets there: it
        // leaves a showing outcome up, so a second tap can still undo it (#109).
        let shown = contextTask != nil
        contextTask?.cancel()
        contextTask = nil
        if shown { overlay.hide() }
    }


    /// Shift mid-hold (#131): drop the cleaned preview and say raw now. Before the delayed start the HUD isn't up
    /// yet; it reads `hotkey.shifted` itself.
    private func shifted() {
        guard recording, contextTask != nil else { return }
        speculation?.task.cancel()
        cleaned = nil
        overlay.showRaw()
    }

    /// Space during the hold (#238): recording stays on after the release, until a press of the key finishes it
    /// (`released`), Esc cancels it, or `GestureTiming.handsFreeLimit` passes (finished, with a warning before).
    private func lockedOn() {
        guard recording else { hotkey.unlock(); return }  // busy, or nothing to record: the Space is just dropped
        Timing.log.info("hotkey: hands-free")
        if contextTask != nil { overlay.showHandsFree(); Sounds.play(.start) }  // else the delayed start shows it
        let limit = GestureTiming.handsFreeLimit, warning = GestureTiming.handsFreeWarning
        let warn = DispatchWorkItem { [weak self] in
            self?.overlay.showHandsFree("Hands-free · stops in \(Int(warning)) s"); Sounds.play(.start)
        }
        let stop = DispatchWorkItem { [weak self] in self?.released() }
        handsFreeTimers = [warn, stop]
        DispatchQueue.main.asyncAfter(deadline: .now() + limit - warning, execute: warn)
        DispatchQueue.main.asyncAfter(deadline: .now() + limit, execute: stop)
    }

    private func endHandsFree() {
        hotkey.unlock()
        handsFreeTimers.forEach { $0.cancel() }
        handsFreeTimers = []
    }

    private func released() {
        endHandsFree()
        guard recording else { return }
        // Released right at `GestureTiming.tap`, before the delayed start ran: run it now and stop the scheduled copy. It may
        // stop the recording itself (nothing to edit, #110).
        if let work = startWork, !work.isCancelled, contextTask == nil { work.perform(); work.cancel() }
        guard recording else { return }
        recording = false
        startWork = nil
        let editing = editTarget
        let asHeard = hotkey.shifted  // #131: Shift during the hold
        let preview = previewTask
        previewTask = nil
        preview?.cancel()
        let (spec, runs) = (speculation, speculativeRuns)
        (speculation, liveText, cleaned) = (nil, nil, nil)
        let samples = recorder.stop()
        Timing.log.info("release: key up")
        let system = SystemSample.now()
        let (ctx, sel, prefill) = (contextTask, selectionTask, prefillTask)
        (contextTask, selectionTask, prefillTask) = (nil, nil, nil)
        held = Date().timeIntervalSince(recordingSince)
        switch AudioGate.verdict(samples, held: held) {
        case .speech: break
        case .short: overlay.hide(); Sounds.play(.problem); return
        case .noAudio: micProblem("No sound from", fix: "Check it's on and not muted, or " + Self.otherInput); return
        case .noSpeech: noSpeech(); return
        }
        guard let transcriber else {
            overlay.showError(transcriberError.map { "Speech model failed to load (retrying): \($0)" } ?? "Speech model still loading…")
            return
        }
        // Counts raw dictations for the recording hint (#131), which stops at `LivePreview.rawHintLimit`.
        if asHeard { UserDefaults.standard.set(UserDefaults.standard.integer(forKey: LivePreview.rawHintKey) + 1, forKey: LivePreview.rawHintKey) }
        busy = true
        overlay.showWorking()
        let store = store
        let started = Date()
        let app = targetPID.flatMap { NSRunningApplication(processIdentifier: $0) }
        Task {
            defer { busy = false; offerCleanup() }  // the model may have become ready while this ran
            let t0 = Timing.start()
            let (snapshot, profile) = await ctx?.value
                ?? (ScreenSnapshot(), ResolvedProfile(sources: ContextSources(.standard), cleanup: CleanupLevel(.standard)))
            let sources = profile.sources
            Timing.mark("release: context awaited", since: t0)
            let selection = await sel?.value
            Timing.mark("release: selection awaited", since: t0)
            // An in-flight preview must not interleave with the final pass on the actor. Its terms are this press's (#149).
            let live = await preview?.value ?? nil
            Timing.mark("release: preview drained", since: t0)
            let (saved, learned) = (store.terms, live?.learned ?? learnedTerms(sources))
            let (terms, boost) = live.map { ($0.terms, $0.boost) } ?? pressTerms(snapshot, sources, learned: learned)
            let split = Pipeline.boostSources(boost, saved: saved, learned: learned)
            Timing.log.info("release: boost \(split.saved) saved, \(split.learned) learned, \(split.screen) screen")
            var heard: Transcription
            // #164, Best-of (#172): a dictation's pick needs the MLX cleanup model ready; an edit's (`EditPick`) no model.
            let models = Settings.selection
            let picking = !transcriberExtras.isEmpty && !asHeard
                && (!(selection ?? "").isEmpty || modelStatus[models.cleanupModel] == .ready)
            let recognizers = [transcriberModel ?? ""] + transcriberExtras
            // What each recognizer heard, when their words differ: for the outcome overlay and the opt-in history only.
            var candidates: [HypCandidate] = []
            var hearings: (boosted: [String], raw: [String]) = ([], [])  // an edit's, for the change to offer
            var pickChanged = false  // another recognizer's hearing than the default's, which previews use
            var pick: StageRecord?  // #182: the pick's line of the trace
            do {
                if UserDefaults.standard.bool(forKey: AudioGate.skipSilentKey), await transcriber.isSilent(samples) {
                    heard = .empty  // #167: ends as an empty transcript does
                } else if picking {
                    let all = try await transcriber.transcribeAll(samples, boost: boost)
                    heard = all.heard
                    let heardBy = [heard.text] + all.alternates.map(\.text)
                    let picked: HypPicked
                    if let selection, !selection.isEmpty {
                        hearings = (heardBy, [heard.raw] + all.alternates.map(\.raw))
                        picked = EditPick.picked(heardBy, raw: hearings.raw, selection: selection, terms: saved + learned + boost, context: snapshot)
                    } else {
                        await prefill?.value  // the scores start from the prefix it stores
                        picked = await Pipeline(complete: { _, _, _, _ in throw Pipeline.ModelLoading() }, vocabulary: store,
                                                cleanupModel: models.cleanupModel, editModel: models.editModel)
                            .pickHypothesis(heard.text, alternates: all.alternates.map(\.text), context: snapshot, cleanup: profile.cleanup,
                                            margin: UserDefaults.standard.object(forKey: HypPick.Key.margin) as? Double ?? HypPick.defaultMargin,
                                            // Base scorer (LoRA off): fewer picks made worse on both bench sets (#164).
                                            score: { try await MLXProvider.hypScores($0, $1, base: true).scores })
                    }
                    // History's `transcript` is the picked one; `rawTranscript` stays the default recognizer's.
                    if picked.distinct > 1 {
                        candidates = zip(recognizers, heardBy).enumerated().map {
                            HypCandidate(model: $1.0, transcript: $1.1, picked: $0 == picked.index)
                        }
                    }
                    heard.text = picked.text
                    pickChanged = picked.changed || picked.text != heardBy[0]  // or its new words are written another way
                    pick = StageRecord((selection ?? "").isEmpty ? "bestOfPick" : "editPick", fired: pickChanged, seconds: picked.seconds, note: "\(picked.distinct)")
                    // Beyond the default recognizer's own pass, which side by side with the others is itself slower.
                    let extra = all.seconds - heard.asrSeconds - heard.rescoreSeconds
                    Timing.log.info("release: pick \(picked.candidates) candidates, \(picked.distinct) distinct, changed \(picked.changed ? "yes" : "no", privacy: .public), score \(picked.seconds * 1000, format: .fixed(precision: 0))ms, extra asr \(extra * 1000, format: .fixed(precision: 0))ms of \(all.seconds * 1000, format: .fixed(precision: 0))ms")
                } else {
                    heard = try await transcriber.transcribe(samples, boost: boost)
                    hearings = ([heard.text], [heard.raw])
                    if let selection, !selection.isEmpty, !asHeard {
                        heard.text = EditPick.picked([heard.text], raw: [heard.raw], selection: selection, terms: saved + learned + boost, context: snapshot).text
                        pickChanged = heard.text != hearings.boosted[0]
                    }
                }
            } catch {
                overlay.showError("Transcription failed"); return
            }
            Timing.mark("release: transcribed", since: t0)
            overlay.showWorking(heard: heard.text)
            var request = Request(transcript: heard.text, selection: selection, context: snapshot, cleanup: profile.cleanup)
            request.terms = terms
            request.format = formatStyle(profile)
            request.conventions = conventions.conventions(sources)
            // #43: the speculative run already saw this exact request: insert its result (waiting if still running).
            // #175: or it heard the same words, decoded a little differently now, with nothing said since: apply what it
            // showed, as heard then. Not when Best-of picked another recognizer's hearing (#164), on purpose.
            var reused: (result: PipelineResult, calls: ModelCallRecorder)?
            if let spec {
                if !asHeard, LivePreview.sameInput(spec.request, request, heard: spec.heard, of: samples, picked: pickChanged),
                   let r = LivePreview.reusable(await spec.task.value) {
                    reused = (r, spec.calls)
                } else { spec.task.cancel() }
            }
            let reheard = reused != nil && spec?.request.transcript != request.transcript
            if reheard, let spec { request.transcript = spec.request.transcript }
            Timing.log.info("release: speculative runs \(runs), reused \(reused == nil ? "no" : reheard ? "yes, re-heard" : "yes", privacy: .public)")
            await prefill?.value  // its entry must be stored before the final pass plans its prompt
            Timing.mark("release: prefill drained", since: t0)
            await process(request, raw: heard.raw, boost: boost.map(\.text), sources: sources, samples: samples, started: started,
                          app: app, editing: editing, reused: reused, asHeard: asHeard, candidates: candidates,
                          pick: pick, hearings: asHeard ? ([], []) : hearings, since: t0, system: system)
        }
    }

    /// Runs a request through the pipeline, applies it and records it in history. `cleanup`: re-running an
    /// earlier raw insert, whose text is replaced in place rather than inserted again. `reused`: a speculative run's
    /// result and model call for this exact request (#43), applied without running the pipeline. `sources`: the press's
    /// resolved sources (#96). `editing` (#110, tap-then-hold): the last insert, which `request` edits as its selection.
    private func process(_ request: Request, raw: String, boost: [String], sources: ContextSources, samples: [Float]?, started: Date,
                         app: NSRunningApplication?, cleanup: RawInsert? = nil, editing: LastInsert<AXUIElement>? = nil,
                         reused: (result: PipelineResult, calls: ModelCallRecorder)? = nil, asHeard: Bool = false,
                         candidates: [HypCandidate] = [], pick: StageRecord? = nil,
                         hearings: (boosted: [String], raw: [String]) = ([], []), since t0: ContinuousClock.Instant,
                         system: SystemSample = .now()) async {
        typing?.end()  // before this request pastes: a fix typed in the last seconds is still checked
        typing = nil
        // Built per press, so settings changes apply to the next one. If MLX can't start, it still dictates raw.
        let complete: Pipeline.Complete
        do { complete = try await makeComplete() } catch { complete = { _, _, _, _ in throw error } }
        let models = Settings.selection
        let calls = reused?.calls ?? ModelCallRecorder()
        var pipeline = Pipeline(complete: calls.wrap(complete), vocabulary: store, learned: learnedTerms(sources),
                                lexicon: lexiconTerms(), cleanupModel: models.cleanupModel, editModel: models.editModel,
                                features: DictationFeatures(.standard, sources: sources))
        (pipeline.termScore, pipeline.fidelityScore) = (MLXProvider.termScore, MLXProvider.yesNoScore)
        pipeline.snippets = snippets.snippets
        (pipeline.formatComplete, pipeline.formatModel) = (models.formatAdapter.map(MLXProvider.formatComplete(adapter:)) ?? MLXProvider.baseComplete, models.formatModel)
        pipeline.instructionComplete = whenReady(MLXProvider.instructionComplete())
        pipeline.stepsComplete = whenReady(MLXProvider.stepsComplete())
        let id = UUID()
        // Before apply, which moves lastInsert to this request. With history on or off: Stats counts them (#202).
        let focused = cleanup == nil ? TextIO.focusedElement() : nil
        let corrects = focused.flatMap { lastInsert?.corrected(by: request.selection, in: $0) }
        // The previous take, or one undone since (#95): an undo clears lastInsert, or (an edit's, #236) puts the
        // pre-edit insert back there and leaves undone nil. Never both.
        let repeats = focused.flatMap { f in (lastInsert ?? undone)?.redictated(raw: raw, selection: request.selection, in: f) }
        let earlier = repeats != nil ? (lastInsert ?? undone)?.rawTranscript : nil
        undone = nil
        Timing.mark("release: provider ready", since: t0)
        var result = if let reused { reused.result } else if asHeard { Pipeline.asHeard(request) } else { await pipeline.run(request) }
        if let selection = request.selection, !hearings.boosted.isEmpty {
            result = EditOffer.offered(result, selection: selection, boosted: hearings.boosted, raw: hearings.raw,
                                         context: request.context, terms: store.terms.map(\.text) + boost)
            if UserDefaults.standard.bool(forKey: EditCheck.key) {
                result = await EditCheck.checked(result, selection: selection, heard: hearings.boosted, model: models.cleanupModel,
                                                 score: whenReady(MLXProvider.baseYesNoScore))
            }
        }
        // #97: a redictation re-says a misheard term; offer it as the edit offers do, the earlier hearing as alias.
        // Nothing when both takes heard it the same; the first qualifying change; the new take is taken as right.
        if result.vocabularyOffer == nil, case .insert = result.outcome, let earlier {
            result.vocabularyOffer = TypedCorrection(inserted: earlier, span: raw, transcript: earlier)?
                .offer(known: store.terms, isWord: TypingWatch.isWord)
        }
        Timing.mark("release: pipeline done", since: t0)
        if let f = result.format {  // #170: no text
            let check = f.passed.map { $0 ? "pass" : "fail" } ?? (f.failed ? "error" : "none")
            Timing.log.info("format \(f.style.rawValue, privacy: .public) \(Int((f.seconds ?? 0) * 1000)) ms, check \(check, privacy: .public)")
        }
        // Chat drops a message's final period: a sentence dictated right after it puts the period back and starts with a
        // capital, in place of the fit to the cursor.
        var period = ""
        if cleanup == nil, editing == nil, case .insert(_, let label) = result.outcome, let sentence = result.asSentence,
           let field = TextIO.focusedElement(), let last = lastInsert {
            period = last.period(before: sentence, into: field, context: request.context, keyDowns: hotkey.keyDowns)
            if !period.isEmpty { result.outcome = .insert(sentence, label: label) }
        }
        let shown = if let cleanup { await replaceRaw(cleanup, with: result, id: id) }
            else if let editing { await editInsert(editing, with: result, transcript: request.transcript, id: id) } else {
            await apply(result, period: period, cursorKnown: request.context.cursorOffset != nil && !request.context.cursorUnsure, id: id,
                        raw: RawInsert(request: request, rawTranscript: raw, boost: boost, sources: sources), candidates: candidates)
        }
        Timing.mark("release: applied", since: t0)
        let system = Timing.summary(system, since: t0)
        let call = calls.call
        var entry = HistoryRequest(
            id: id, at: started, app: app?.localizedName ?? request.context.appName, bundleID: app?.bundleIdentifier,
            rawTranscript: raw, transcript: request.transcript, boost: boost, selection: request.selection,
            provider: "mlx", model: call?.model, messages: call?.messages, reply: call?.reply,
            outcome: result.outcome, vocabularyOffer: result.vocabularyOffer?.text, remembered: result.remembered?.text,
            latency: Date().timeIntervalSince(started))
        entry.outcome = shown
        entry.system = system
        entry.speechModel = transcriberModel
        entry.cleanup = request.cleanup.rawValue
        entry.candidates = candidates.isEmpty ? nil : candidates
        if let f = result.format {
            (entry.format, entry.formatMessages, entry.formatReply, entry.formatPassed) = (f.style.rawValue, f.messages, f.reply, f.passed)
        }
        entry.trace = (pick.map { [$0] } ?? []) + result.trace
        (entry.kind, entry.promptTokens, entry.sharedPrefix) = (call?.kind, call?.promptTokens, call?.sharedPrefix)
        // #202: as `UsageStats.seed` counts the history entry; a raw insert's cleanup isn't a new dictation.
        if cleanup == nil {
            let (applied, saved) = (lastInsert?.requestID == id, store.terms.map(\.text))
            stats.update { [entry] in $0.request(entry, applied: applied, correcting: corrects, repeating: repeats, saved: saved) }
        }
        guard history.isEnabled else { return }
        if samples != nil, UserDefaults.standard.bool(forKey: "historyAudio") { entry.audio = "\(id).m4a" }
        if let audio = entry.audio, let samples { history.saveFile(audio) { try AudioRecorder.write(samples, to: $0) } }
        history.append(entry)
        if let corrects { history.append(HistoryEvent(.correction, id: corrects, by: id)) }
        if let repeats { history.append(HistoryEvent(.redictation, id: repeats, by: id)) }
    }

    /// Offers to clean up the last raw insert, if its field is focused and untouched and the model is ready.
    private func offerCleanup() {
        guard !busy, !recording, runMode == .full, let raw = lastInsert?.reprocess else { return }
        let valid = { [weak self] () -> Bool in
            guard let self, let last = lastInsert else { return false }
            return canEdit(last, raw: true)
        }
        guard valid() else { return }
        overlay.showCleanupOffer(isValid: valid) { [weak self] in
            guard let self, !busy, !recording else { return }
            busy = true
            overlay.showWorking()
            targetPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
            let app = NSWorkspace.shared.frontmostApplication
            Task {
                defer { self.busy = false }
                var request = raw.request
                request.format = nil  // #170: the offer's replacement isn't formatted (v1)
                await self.process(request, raw: raw.rawTranscript, boost: raw.boost, sources: raw.sources, samples: nil,
                                   started: Date(), app: app, cleanup: raw, since: .now)
            }
        }
    }

    /// Replaces the raw text with the cleaned text (`replaceLast`); a failure leaves the user's text as it was.
    private func replaceRaw(_ raw: RawInsert, with result: PipelineResult, id: UUID) async -> String {
        let failed = "Couldn't clean up"
        let (terminal, axUndo) = (terminalStamp(after: lastInsert?.terminal?.after ?? 0), axUndoStamp())
        guard !result.degraded, case .insert(var s, _) = result.outcome, let last = lastInsert else { overlay.showError(failed); return failed }
        // The raw text followed a period put back (`LastInsert.period`): so does the cleaned one.
        if raw.prefix.hasPrefix("."), let sentence = result.asSentence { s = sentence }
        guard await replaceLast(last, with: raw.prefix + s, raw: true)
        else { overlay.showError(failed); return failed }
        let field = TextIO.focusedElement() ?? last.target
        var now = LastInsert(target: field, text: s, requestID: id,
                             prefix: raw.prefix, terminal: terminal, axUndo: axUndo, rawTranscript: raw.rawTranscript)
        if terminal == nil { now.fieldValue = TextIO.value(of: field) }  // for a tap-then-hold edit (#110)
        now.written = written(raw, result, inserted: s)
        lastInsert = now
        remember(s)
        watchTyping(field, pasted: raw.prefix + s, transcript: raw.request.transcript, id: now.requestID, written: now.written)
        overlay.showOutcome("Cleaned up", undo: undoable(now) ? { [weak self] in
            await self?.undo(now, previous: raw.prefix + last.text, id: id) ?? false
        } : nil, vocabularyOffer: nil) {}
        return "Cleaned up"
    }

    /// Applies a tap-then-hold edit (#110) to `last` in place (`replaceLast`): the edit of its text, as if selected.
    private func editInsert(_ last: LastInsert<AXUIElement>, with result: PipelineResult, transcript: String,
                            id: UUID) async -> String {
        let core = last.text.trimmingCharacters(in: .whitespacesAndNewlines)  // the selection it was edited as
        let edited: String, label: String
        switch result.outcome {
        case .replaceSelection(let s, let l), .insert(let s, let l): (edited, label) = (s, l)
        case .insertBefore(let s): (edited, label) = (s + core, "Inserted")
        case .insertAfter(let s): (edited, label) = (core + s, "Inserted")
        case .nothing: nothing(result, heard: transcript, retry: Self.retryLast); return "Nothing"
        case .error(let msg):
            guard let near = result.nearest else { overlay.showError(msg, heard: transcript, retry: Self.retryLast); return msg }
            offerNearest(near, others: result.others, msg, heard: transcript, id: id) { [weak self] fixed in
                guard let self else { return false }
                return await editInsert(last, with: fixed, transcript: transcript, id: id) != Self.editFailed
            }
            return msg
        }
        let lead = String(last.text.prefix(while: \.isWhitespace))
        let trail = String(last.text.reversed().prefix(while: \.isWhitespace).reversed())
        let text = lead + edited + trail
        let (terminal, axUndo) = (terminalStamp(after: last.terminal?.after ?? 0), axUndoStamp())
        guard await replaceLast(last, with: last.prefix + text) else { overlay.showError(Self.editFailed); return Self.editFailed }
        PracticeField.practiced { $0.record(.editLast) }  // #243
        let gone = last.unlearned(by: text)
        if !gone.isEmpty { Timing.log.info("edit: forgot \(self.learned.forget(gone)) learned terms") }
        let field = TextIO.focusedElement() ?? last.target
        var now = LastInsert(target: field, text: text, requestID: id, prefix: last.prefix,
                             terminal: terminal, axUndo: axUndo)
        now.written = last.written  // for a further edit
        (now.droppedPeriod, now.keyDowns) = (last.droppedPeriod && Pipeline.dropsPeriod(".", text), hotkey.keyDowns)
        if terminal == nil { now.fieldValue = TextIO.value(of: field) }
        lastInsert = now
        remember(text)
        let undo: (() async -> Bool)? = undoable(now) ? { [weak self] in
            await self?.undo(now, previous: last.prefix + last.text, id: id, restore: last) ?? false
        } : nil
        return showOutcome(result, label: label, heard: transcript, text: edited, before: core, edit: true, undo: undo, id: id)
    }

    /// Offers the nearest word to an edit that found none. `apply` runs the change; false: it couldn't, and said so.
    /// `others`: the next best ones, which further taps put in its place (`showOutcome`).
    private func offerNearest(_ near: NearestChange, others: [NearestChange], _ msg: String, heard: String, id: UUID,
                              apply: @escaping (PipelineResult) async -> Bool) {
        overlay.showNearest(msg, near, others: others, heard: heard) { [weak self] in
            guard let self, !busy, !recording else { return }
            busy = true
            Task {
                defer { self.busy = false }
                var fixed = PipelineResult(outcome: .replaceSelection(near.text, label: "Corrected"))
                fixed.others = others
                guard await apply(fixed) else { return }
                self.history.append(HistoryEvent(.nearestAccepted, id: id))
            }
        }
    }

    /// The next word tapped for: the first of `others` in place of the change just made, the rest left for further taps.
    private func putNext(_ others: [NearestChange], heard: String, id: UUID) {
        guard !busy, !recording, let last = lastInsert, last.requestID == id, let next = others.first else { return }
        busy = true
        Task {
            defer { busy = false }
            var result = PipelineResult(outcome: .replaceSelection(next.text.trimmingCharacters(in: .whitespacesAndNewlines), label: "Corrected"))
            result.others = Array(others.dropFirst())
            guard await editInsert(last, with: result, transcript: heard, id: id) != Self.editFailed else { return }
            history.append(HistoryEvent(.nearestAccepted, id: id, text: next.text))
        }
    }

    static let selectionChanged = "Selection changed — nothing replaced"
    static let editFailed = "Couldn't edit the last dictation"
    static let noChange = "No change — say it another way"
    /// How to try a failed edit again (#184): over the selection, or of the last insert.
    static let retrySelection = "hold to try again", retryLast = "tap, then hold to try again"
    static let noTerminalUndo = "no undo after a line break in a terminal"
    /// #232: the terminal's input line changed before the edit landed.
    static let selectionMoved = "Selection moved — result copied to clipboard"

    /// A `.nothing` outcome: no HUD (only the problem sound, #244) when nothing was said, but an edit whose reply the pipeline rejected (an echo of
    /// the instruction, the selection doubled) says so, or the edit looks lost on release (#175), as an error quoting
    /// what was heard (#184).
    private func nothing(_ result: PipelineResult, heard: String, retry: String?) {
        if result.modelAction != nil { overlay.showError(Self.noChange, heard: heard, retry: retry) }
        else if heard.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, held >= AudioGate.reportAfter { noSpeech() }
        else { overlay.hide(); Sounds.play(.problem) }
    }

    /// #242: audio but no voice in it (the level gate, the voice check or an empty transcript), past an accidental hold.
    private func noSpeech() {
        overlay.showNotice("Didn't hear any speech")
        Sounds.play(.problem)
    }

    static let otherInput = "choose another: menu bar icon → Input"

    /// #242: the mic failed to open, or sent only digital silence. Names the input; the device name is all that's logged.
    private func micProblem(_ what: String, fix: String) {
        let name = Settings.inputDeviceName
        Timing.log.info("mic: \(what, privacy: .public) \(name, privacy: .public)")
        overlay.showError("\(what) \(name)", fix: fix)
    }

    /// Stray taps (#242): a settled tap that accepted nothing, with nothing showing. The third within 10 s says to hold.
    private var tapHint = TapHint()
    private func tapSettled() {
        if overlay.tapped() { tapHint.reset(); return }
        if !overlay.isShowing, tapHint.tap(at: Date()) { overlay.showNotice("Hold \(TriggerKey.current(.standard).name) to talk: a tap cancels") }
    }

    /// The frontmost app's pid and the key-down count, when it's a terminal (#79). Taken right before a paste, for
    /// the `LastInsert` made after it.
    /// `after` (#232): characters between the insert and the cursor, carried over from the insert it replaces.
    private func terminalStamp(after: Int = 0) -> TerminalStamp? {
        guard let app = NSWorkspace.shared.frontmostApplication, isTerminal(app) else { return nil }
        return TerminalStamp(app: app.processIdentifier, keyDowns: hotkey.keyDowns, after: after)
    }

    /// Bundle ID → `Terminal.detect` (#92).
    private var terminalApps: [String: Bool] = [:]
    /// Apps `Terminal.detect` is still checking: not learned from until it's done (#199).
    private var terminalPending: Set<String> = []

    /// #199: whether typing in the frontmost app may teach conventions, worked out when it comes to the front (or the
    /// profiles or terminal detection change), not per keystroke. Never PopTalk itself, a terminal (or an app still
    /// being checked) or password manager, a code editor unless its profile opts in, nor an app whose profile turns
    /// conventions off. Website
    /// profiles aren't looked up per keystroke: they stop the rewriting, not the learning.
    private func updateConventionsFront() {
        guard let app = NSWorkspace.shared.frontmostApplication, let id = app.bundleIdentifier else { conventions.front = nil; return }
        let terminal = isTerminal(app)
        let allowed = app.processIdentifier != getpid() && !terminalPending.contains(id)
            && AppProfiles.learnsTyping(bundleID: id, terminal: terminal, profiles: AppProfiles.load(.standard))
        conventions.front = (app.processIdentifier, id, allowed)
    }

    /// Whether `app` is a terminal: its app profile's Terminal setting (#152), else the bundle-ID list, else
    /// `Terminal.detect`, started off the main thread the first time an app is seen (on activation, see launch).
    @discardableResult private func isTerminal(_ app: NSRunningApplication) -> Bool {
        guard let id = app.bundleIdentifier else { return false }
        if terminalApps[id] == nil {
            let listed = Terminal.contains(id)
            terminalApps[id] = listed
            if !listed, let url = app.bundleURL {
                terminalPending.insert(id)
                Task { @MainActor in
                    terminalApps[id] = await Task.detached { Terminal.detect(bundleID: id, at: url) }.value
                    terminalPending.remove(id)
                    updateConventionsFront()
                }
            }
        }
        return Terminal.isTerminal(id, profiles: AppProfiles.load(.standard), detected: terminalApps[id] ?? false)
    }

    /// Like `terminalStamp`, for an app whose ⌘Z ignores PopTalk's paste (#93): it's then deleted directly (`takeBack`).
    private func axUndoStamp() -> TerminalStamp? {
        guard let app = NSWorkspace.shared.frontmostApplication, AXUndo.contains(app.bundleIdentifier) else { return nil }
        return TerminalStamp(app: app.processIdentifier, keyDowns: hotkey.keyDowns)
    }

    private func backspaces(_ last: LastInsert<AXUIElement>) -> Int? {
        last.backspaces(frontmost: NSWorkspace.shared.frontmostApplication?.processIdentifier, keyDowns: hotkey.keyDowns)
    }

    /// Whether PopTalk's last insert is still as it left it, so it can be edited in place. In a terminal (#79): no key
    /// pressed since and the same app frontmost (`raw`: and it's a raw insert). Elsewhere: its field focused with the
    /// same text (`raw`: a raw insert's, #39; else any insert's, for a tap-then-hold edit, #110).
    private func canEdit(_ last: LastInsert<AXUIElement>, raw: Bool = false) -> Bool {
        if last.terminal != nil { return backspaces(last) != nil && (!raw || last.reprocess != nil) }
        guard let field = TextIO.focusedElement() else { return false }
        let value = TextIO.value(of: field)
        return raw ? last.canReprocess(focused: field, value: value) : last.isUntouched(focused: field, value: value)
    }

    /// Replaces PopTalk's last insert with `new`, or returns false with nothing changed if `canEdit` fails. In a
    /// terminal by backspaces and a paste (#79); elsewhere by selecting it (checked by reading it back) and pasting
    /// over it. A raw insert's cleanup, and every undo in a terminal, goes through here.
    private func replaceLast(_ last: LastInsert<AXUIElement>, with new: String, raw: Bool = false) async -> Bool {
        // An `AXUndo` app (#93) may not take an AX selection (Beeper's composer): undo's steps, select else backspaces.
        if last.axUndo != nil { return await takeBack(last, putting: new) }
        guard canEdit(last, raw: raw) else { return false }
        if backspaces(last) != nil {
            let typed = last.prefix + last.text  // #89: graphemes vs UTF-16 of what the backspaces delete
            let (n, paste) = Terminal.retype(from: typed, to: new)  // #231: only from the first changed character
            Timing.log.info("""
                retype: \(n) backspaces of \(typed.count) graphemes / \(typed.utf16.count) utf16, \
                paste \(paste.count) of \(new.count) graphemes / \(paste.utf16.count) of \(new.utf16.count) utf16
                """)
            await TextIO.retype(deleting: n, then: paste, around: last.terminal?.after ?? 0)  // #232: mid-line
            return true
        }
        guard let field = TextIO.focusedElement(), await TextIO.selectLast(last.prefix + last.text, in: field) else { return false }
        await TextIO.replaceSelection(new)
        return true
    }

    /// Whether undo may take `inserted` back: in a terminal only by backspaces, since ⌘Z there is window undo (#79).
    /// In an `AXUndo` app (#93) not without a field to delete it from.
    private func undoable(_ inserted: LastInsert<AXUIElement>?) -> Bool {
        inserted.map { $0.terminal == nil || backspaces($0) != nil } ?? (terminalStamp() == nil && axUndoStamp() == nil)
    }

    /// Undo (a right-⌥ double tap, #109) on an outcome: takes `inserted` back out, putting back `previous` (what it
    /// replaced, "" for a dictation). ⌘Z, except in a terminal (#79): `replaceLast`, and in an `AXUndo` app (#93): `takeBack`; either returns false
    /// (having said so, nothing changed) once that isn't safe. Every undo goes through here.
    /// `unlearn`: the screen and learned terms the dictation wrote (`written`), forgotten with it (#130).
    /// `restore`: an edit's pre-edit insert (#236), the last insert again once undone, so a tap-then-hold can edit it anew.
    private func undo(_ inserted: LastInsert<AXUIElement>?, previous: String = "", id: UUID, unlearn: [String] = [],
                      restore: LastInsert<AXUIElement>? = nil) async -> Bool {
        // Before the undo's own keystrokes, as in editInsert.
        let (terminal, axUndo) = (terminalStamp(after: inserted?.terminal?.after ?? 0), axUndoStamp())
        let path = inserted?.terminal != nil ? "terminal backspaces" : inserted?.axUndo != nil ? "AX takeBack" : "⌘Z"
        let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "-"
        Timing.log.info("undo: \(path, privacy: .public), app \(app, privacy: .public)")
        if let inserted, inserted.terminal != nil {
            guard await replaceLast(inserted, with: previous) else { overlay.showError(Self.editFailed); return false }
        } else if let inserted, inserted.axUndo != nil {
            guard await takeBack(inserted, putting: previous) else { overlay.showError(Self.editFailed); return false }
        } else { await TextIO.undo() }
        typing?.end(flush: false)
        typing = nil
        lastInsert = nil
        undone = inserted
        undone?.deletedAt = Date()
        if let r = restore, let field = TextIO.focusedElement() ?? inserted?.target {
            var back = LastInsert(target: field, text: r.text, requestID: r.requestID, prefix: r.prefix,
                                  terminal: terminal, axUndo: axUndo, rawTranscript: r.rawTranscript)
            back.written = r.written
            (back.droppedPeriod, back.keyDowns) = (r.droppedPeriod, hotkey.keyDowns)
            if terminal == nil {
                // ⌘Z isn't waited on like a paste: give the app up to 300 ms to show the pre-edit text.
                var value = TextIO.value(of: field), waits = 0
                while value != nil, value == inserted?.fieldValue, waits < 15 {
                    try? await Task.sleep(for: .milliseconds(20))
                    (value, waits) = (TextIO.value(of: field), waits + 1)
                }
                back.fieldValue = value
            }
            (lastInsert, undone) = (back, nil)  // its own take again, so a redictation matches that, not the edit
        }
        Timing.log.info("undo: forgot \(self.learned.forget(unlearn)) learned terms")
        stats.update { $0.undone(id) }
        history.append(HistoryEvent(.undo, id: id))
        PracticeField.practiced { $0.record(.undo) }  // #243
        return true
    }

    /// #93: deletes `last` from its field without ⌘Z (`axUndoSteps`), putting `previous` back; false, nothing
    /// changed, when no step applies.
    private func takeBack(_ last: LastInsert<AXUIElement>, putting previous: String) async -> Bool {
        let field = TextIO.focusedElement()
        let steps = last.axUndoSteps(focused: field, value: field.flatMap(TextIO.value(of:)),
                                     caret: field.flatMap(TextIO.caret(in:)),
                                     frontmost: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                                     keyDowns: hotkey.keyDowns)
        for step in steps {
            switch step {
            case .select(let location, let length):
                guard let field, await TextIO.select(location: location, length: length, expecting: last.prefix + last.text,
                                               in: field) else { continue }
                typing?.end(flush: false)  // the edit isn't the user's typing
                // A paste of "" leaves the selection in some editors (ProseMirror): a Backspace deletes it.
                await TextIO.retype(deleting: previous.isEmpty ? 1 : 0, then: previous)
                Timing.log.info("undo: deleted over AX")
            case .backspaces:  // all of `prefix + text`; #231: only from the first character `previous` changes
                typing?.end(flush: false)
                let (n, paste) = Terminal.retype(from: last.prefix + last.text, to: previous)
                await TextIO.retype(deleting: n, then: paste)
                Timing.log.info("undo: \(n) backspaces")
            }
            return true
        }
        return false
    }

    /// While held, re-transcribes the growing recording for the overlay only.
    /// The loop is sequential, so a slow pass delays the next tick instead of overlapping it.
    /// `live` (#43): boosts like the final pass, from the press's context, and at each pause runs the pipeline on the
    /// transcript so far (`speculate`); otherwise unboosted, raw preview only.
    /// ponytail: re-runs the whole buffer each tick; window the tail if long dictations get slow.
    private func startPreview(live: Bool) {
        guard let transcriber else { return }
        (speculation, speculativeRuns, liveText, cleaned) = (nil, 0, nil, nil)
        let (ctx, sel, prefill) = (contextTask, selectionTask, prefillTask)
        previewTask = Task {
            var fixed: LiveInput?
            var heard = 0.0  // seconds, at the last tick
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(LivePreview.interval(seconds: heard)))  // #238: less often when long
                let tick = ContinuousClock.now
                let samples = recorder.snapshot()
                heard = Double(samples.count) / 16_000
                guard !Task.isCancelled, AudioGate.hasSpeech(samples) else { continue }
                // After the hold's prefill, so speculative runs start from its entry (#139).
                if live, fixed == nil, let ctx { await prefill?.value; fixed = await liveInput(ctx, sel) }
                guard let text = try? await transcriber.transcribe(samples, boost: fixed?.boost ?? []).text,
                      !Task.isCancelled, !text.isEmpty else { continue }
                let previous = liveText
                liveText = text
                if let s = speculation, s.request.transcript != text { s.task.cancel() }  // new words: stale
                if hotkey.shifted { speculation?.task.cancel(); cleaned = nil }  // #131: raw, nothing to clean
                else if let fixed {
                    var request = Request(transcript: text, selection: fixed.selection, context: fixed.context, cleanup: fixed.cleanup)
                    request.terms = fixed.terms
                    request.format = fixed.format
                    request.conventions = fixed.conventions
                    if LivePreview.shouldRun(text, lastRun: speculation?.request.transcript, previous: previous,
                                             paused: LivePreview.paused(samples), edit: request.selection != nil) {
                        speculate(request, fixed, heard: samples.count, since: tick)
                    }
                }
                showLive()
            }
            return fixed
        }
    }

    /// #139: once capture is done, prefills the prompt of a long dictation up to `<transcript>` (system prompt and
    /// screen) and stores it, so release prefills only the transcript. MLX only; skipped for an edit (a selection).
    /// Wasted when the press turns out a dictation of `Pipeline.shortDictationWords` or fewer, whose prompt has no
    /// screen text, or a Shift hold. Release and the first speculative run await it.
    private func holdPrefill(_ ctx: Task<ScreenContext.Captured, Never>, _ sel: Task<String?, Never>?) -> Task<Void, Never>? {
        let models = Settings.selection
        let store = store
        return Task {
            let (context, profile) = await ctx.value
            // Verbatim never calls the cleanup model (#96).
            guard (await sel?.value ?? "").isEmpty, profile.cleanup != .verbatim, !Task.isCancelled else { return }
            let p = Pipeline(complete: { _, _, _, _ in "" }, vocabulary: store, cleanupModel: models.cleanupModel, editModel: models.editModel)
            let (a, b) = p.dictationPrefix(context: context, cleanup: profile.cleanup)
            try? await MLXProvider.prefill(models.cleanupModel, a, b)  // logs "hold prefill" when it stored one
        }
    }

    /// What every speculative run of a press shares (#43): the context and selection captured at key-down, the terms
    /// and boost terms the final pass also uses (`pressTerms`), and the model settings.
    private struct LiveInput {
        let context: ScreenSnapshot, selection: String?, cleanup: CleanupLevel, terms: [VocabTerm], boost: [VocabTerm], learned: [VocabTerm]
        let lexicon: [String]
        let format: AppFormatStyle?, conventions: ConventionSet?
        let complete: Pipeline.Complete, models: ModelSettings.Selection, features: DictationFeatures
    }

    /// A press's terms, worked out once (#149): `boostTerms` with screen terms, which the pipeline recases with
    /// (`Request.terms`), and the ones speech recognition boosts: screen terms only with screen boosting on (#130).
    private func pressTerms(_ context: ScreenSnapshot, _ sources: ContextSources,
                            learned: [VocabTerm]) -> (terms: [VocabTerm], boost: [VocabTerm]) {
        let terms = Pipeline.boostTerms(saved: store.terms, learned: learned, context: context)
        return (terms, sources.screenVocabulary ? terms
                : Pipeline.boostTerms(saved: store.terms, learned: learned, context: context, fromScreen: false))
    }

    private func liveInput(_ ctx: Task<ScreenContext.Captured, Never>, _ sel: Task<String?, Never>?) async -> LiveInput {
        let (context, profile) = await ctx.value
        let sources = profile.sources
        let selection = await sel?.value
        let complete: Pipeline.Complete
        do { complete = try await makeComplete() } catch { complete = { _, _, _, _ in throw error } }
        let learned = learnedTerms(sources)
        let (terms, boost) = pressTerms(context, sources, learned: learned)
        return LiveInput(context: context, selection: selection, cleanup: profile.cleanup, terms: terms, boost: boost, learned: learned,
                         lexicon: lexiconTerms(),
                         format: formatStyle(profile), conventions: conventions.conventions(sources), complete: complete, models: Settings.selection, features: DictationFeatures(.standard, sources: sources))
    }

    /// The press's format style (#170): its profile's, with "Format for the app" on; nil (None) when off, or when the
    /// profile names a style since deleted.
    private func formatStyle(_ profile: ResolvedProfile) -> AppFormatStyle? {
        AppFormat.enabled(.standard) ? AppFormatStyle.find(profile.format, in: AppFormatStyle.all(.standard)) : nil
    }

    /// The latest speculative run of this press (#43), the samples it heard, and its model call; the task returns nil
    /// once cancelled.
    private var speculation: (request: Request, heard: Int, calls: ModelCallRecorder, task: Task<PipelineResult?, Never>)?
    private var speculativeRuns = 0
    /// The newest live transcript, and the latest cleaned preview with the transcript it ran on.
    private var liveText: String?
    private var cleaned: (input: String, shown: LivePreview.Shown)?

    /// Runs the pipeline on the transcript so far for the overlay only: nothing is applied, saved or recorded in
    /// history, and MLX keeps it out of the prompt cache (`LivePreview.speculative`).
    private func speculate(_ request: Request, _ fixed: LiveInput, heard: Int, since tick: ContinuousClock.Instant) {
        speculativeRuns += 1
        let calls = ModelCallRecorder()
        var pipeline = Pipeline(complete: calls.wrap(fixed.complete), vocabulary: store, learned: fixed.learned, lexicon: fixed.lexicon,
                                cleanupModel: fixed.models.cleanupModel,
                                editModel: fixed.models.editModel, features: fixed.features)
        pipeline.remembers = false
        pipeline.snippets = snippets.snippets  // or a reused preview would skip the snippet
        (pipeline.termScore, pipeline.fidelityScore) = (MLXProvider.termScore, MLXProvider.yesNoScore)
        // #170: the preview shows the formatted text
        (pipeline.formatComplete, pipeline.formatModel) = (fixed.models.formatAdapter.map(MLXProvider.formatComplete(adapter:)) ?? MLXProvider.baseComplete,
                                                             fixed.models.formatModel)
        pipeline.instructionComplete = whenReady(MLXProvider.instructionComplete())
        pipeline.stepsComplete = whenReady(MLXProvider.stepsComplete())
        let task = Task { [weak self] () -> PipelineResult? in
            let r = await LivePreview.$speculative.withValue(true) { await pipeline.run(request) }
            guard !Task.isCancelled else { return nil }
            if let self, recording, let shown = LivePreview.shown(r, input: request.transcript, selection: request.selection) {
                cleaned = (request.transcript, shown)
                showLive()
                Timing.mark("preview: cleaned shown", since: tick)
            }
            return r
        }
        speculation = (request, heard, calls, task)
    }

    private func showLive() {
        guard recording, let text = liveText else { return }
        overlay.showPreview(text, cleaned: cleaned?.shown, input: cleaned?.input)
    }

    /// Where PopTalk last pasted; spaces the next dictation when the cursor position is unknown.
    private var lastInsert: LastInsert<AXUIElement>?
    /// The take last undone, until the next dictation: a repeat of it is a redictation (#95).
    private var undone: LastInsert<AXUIElement>?
    /// The menu's Recent list and Paste Last Result (#241). In memory only, history on or off: gone at quit.
    private var recent = RecentResults()

    /// Adds a result to `recent`, unless it went into a password field or manager, or secure input is on.
    private func remember(_ text: String) {
        guard !ScreenContext.isSensitive(), !IsSecureEventInputEnabled() else { return }
        recent.add(text)
    }

    /// Opt-in usage history (#38); writes nothing unless enabled in Settings.
    /// With "historySync" on too, also syncs through iCloud Drive (#76).
    let history = HistoryStore(sync: .init(defaults: .standard) {
        UserDefaults.standard.bool(forKey: "historyEnabled") && UserDefaults.standard.bool(forKey: "historySync")
    }) { UserDefaults.standard.bool(forKey: "historyEnabled") }
    /// The request whose vocabulary offer is showing; resolved as accepted or declined.
    private var pendingOffer: UUID?

    private func resolveOffer(_ id: UUID, _ kind: HistoryEvent.Kind) {
        guard pendingOffer == id else { return }
        pendingOffer = nil
        history.append(HistoryEvent(kind, id: id))
    }

    /// Watches the last dictation's field for a fix typed over it (#86).
    private var typing: TypingWatch?

    /// Starts `typing` on a dictation just pasted as `pasted` into `field`, except in a terminal or a secure field. A
    /// misheard term is offered (accepted by a right-⌥ tap); the user's version goes to history, linked to request `id`.
    /// Of `written` (`written(_:_:inserted:)`), the learned terms the user typed over are forgotten (#130).
    private func watchTyping(_ field: AXUIElement, pasted: String, transcript: String, id: UUID?, written: [String] = []) {
        typing?.end()
        typing = nil
        // #243: not the practice field, whose AX observer would wait on PopTalk's own main thread.
        guard terminalStamp() == nil, !ScreenContext.isSensitive(), !PracticeField.owns(field) else { return }
        let store = store
        typing = TypingWatch(field: field, pasted: pasted, transcript: transcript, known: { store.terms },
            typed: { [weak self] in
                guard let self, !busy, !recording else { return }
                overlay.userTyped()  // this dictation's undo would ⌘Z their typing, its offer is stale
            },
            offer: { [weak self] term in
                guard let self, !busy, !recording else { return }
                stats.update { $0.offerShown(at: Date()) }
                overlay.showTypedOffer(term) { [weak self] in
                    do { try store.add(term) } catch { self?.overlay.showError("Couldn't save vocabulary"); return }
                    self?.stats.update { $0.offerAccepted(term.text, at: Date()) }
                    if let id { self?.history.append(HistoryEvent(.vocabularyAccepted, id: id, text: term.text)) }  // #202
                }
            },
            done: { [weak self] fix in
                guard let self else { return }
                if let id {
                    stats.update { $0.typedFix(id, fix) }
                    history.append(HistoryEvent(.typedCorrection, id: id, text: fix.text))
                }
                conventions.fixed(fix)
                let reverted = fix.reverted(written)
                if !reverted.isEmpty { Timing.log.info("typed fix: forgot \(self.learned.forget(reverted)) learned terms") }
            },
            deleted: { [weak self] in
                guard let self, let id, lastInsert?.requestID == id else { return }
                lastInsert?.deletedAt = Date()
            })
    }

    /// The screen and learned terms a dictation's boost or casing fix wrote into `inserted` (#130).
    private func written(_ raw: RawInsert, _ result: PipelineResult, inserted: String) -> [String] {
        let w = Pipeline.screenTermsWritten(raw, recased: result.recased, inserted: inserted, saved: store.terms.map(\.text))
        return w.boost + w.casing
    }

    /// #87: remembers the screen terms a dictation wrote (`Pipeline.termsToLearn`). Undo forgets them again.
    /// Stats (#202) count the new terms and the ones already on the list, for request `id`.
    private func learn(_ raw: RawInsert, _ result: PipelineResult, inserted: String, id: UUID) {
        guard let (fromBoost, fromCasing) = Pipeline.termsToLearn(raw, recased: result.recased, inserted: inserted,
                                                                  saved: store.terms.map(\.text)) else { return }
        let known = Set(learned.terms().map { $0.text.lowercased() })
        let wrote = fromBoost + fromCasing
        var seen = Set<String>()
        let terms = wrote.filter { seen.insert($0.lowercased()).inserted }  // once each, as `record` counts them
        stats.update { $0.learned(id, at: Date(), added: terms.filter { !known.contains($0.lowercased()) },
                                  reused: terms.filter { known.contains($0.lowercased()) }) }
        let size = learned.record(wrote)
        Timing.log.info("learned: \(fromBoost.count) from boost, \(fromCasing.count) from casing, list \(size)")
    }

    /// Applies the outcome and returns the label shown, for history.
    /// `raw`: kept on `lastInsert` for a later cleanup when the result was a raw insert while the model loaded.
    /// `period`: `LastInsert.period`, pasted before the text in place of a space.
    private func apply(_ result: PipelineResult, period: String = "", cursorKnown: Bool, id: UUID, raw: RawInsert,
                       candidates: [HypCandidate] = []) async -> String {
        let text: String
        // An edit of the selection: an error quotes the instruction and says how to retry (#184).
        let edit = (raw.request.selection ?? "").isEmpty ? nil : (heard: raw.request.transcript, retry: Self.retrySelection)
        switch result.outcome {
        case .nothing: nothing(result, heard: raw.request.transcript, retry: edit?.retry); return "Nothing"
        case .error(let msg):
            guard let near = result.nearest, let selection = raw.request.selection else {
                overlay.showError(msg, heard: edit?.heard, retry: edit?.retry); return msg
            }
            let pid = targetPID
            offerNearest(near, others: result.others, msg, heard: raw.request.transcript, id: id) { [weak self] fixed in
                guard let self else { return false }
                // Only over the same selection, still there: the paste goes wherever the selection is now.
                guard let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier == pid,
                      await TextIO.selectedText(terminal: isTerminal(front)) == selection else {
                    overlay.showError(Self.selectionChanged); return false
                }
                targetPID = pid
                _ = await apply(fixed, cursorKnown: cursorKnown, id: id, raw: raw)
                return lastInsert?.requestID == id
            }
            return msg
        case .insert(let s, _), .replaceSelection(let s, _), .insertBefore(let s), .insertAfter(let s): text = s
        }
        remember(text)
        // Focus moved while we worked: don't paste into the wrong app; leave the result on the clipboard.
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != targetPID {
            ClipboardGuard.setTemporary(text.trimmingCharacters(in: .whitespaces))  // #247: kept out of clipboard managers
            overlay.showError("App changed — result copied to clipboard")
            return "App changed — result copied to clipboard"
        }
        let label: String
        var pasted = true
        var space = ""
        let field = TextIO.focusedElement()
        var (terminal, axUndo) = (terminalStamp(), axUndoStamp())
        // #232: a terminal selection (only ever one on the input line, `TextIO.selectedText`) is edited by keys, since a
        // paste lands at the cursor and leaves it. Its insert is the whole new selection, `after` characters back.
        let lineEdit = terminal != nil ? raw.request.selection.flatMap { $0.isEmpty ? nil : $0 } : nil
        var lastText = text
        switch result.outcome {
        case _ where lineEdit != nil:
            let sel = lineEdit!
            lastText = switch result.outcome {
            case .insertBefore(let s): s + sel
            case .insertAfter(let s): sel + s
            default: text
            }
            guard let after = await TextIO.editInputLine(sel, to: lastText) else {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(lastText, forType: .string)
                overlay.showError(Self.selectionMoved)
                return Self.selectionMoved
            }
            terminal = terminal.map { TerminalStamp(app: $0.app, keyDowns: $0.keyDowns, after: after) }
            label = switch result.outcome { case .replaceSelection(_, let l), .insert(_, let l): l; default: "Inserted" }
        case .insert(let s, let l):
            // With a known cursor the pipeline already spaced it.
            // An unsure one (Beeper) may be in a new message: spaced only with no key pressed since the last insert.
            let moved = raw.request.context.cursorUnsure && lastInsert?.keyDowns != hotkey.keyDowns
            space = !period.isEmpty ? period : cursorKnown || moved ? "" : field.flatMap { lastInsert?.space(before: s, into: $0) } ?? ""
            pasted = await TextIO.insert(space + s)
            label = pasted ? l : "No text field found — copied to clipboard"
        case .replaceSelection(let s, let l): await TextIO.replaceSelection(s); label = l
        case .insertBefore(let s): await TextIO.insertBeforeSelection(s); label = "Inserted"
        case .insertAfter(let s): await TextIO.insertAfterSelection(s); label = "Inserted"
        case .nothing, .error: return ""
        }
        var reprocess: RawInsert?
        if result.degraded, let field {
            reprocess = raw
            reprocess?.prefix = space
            reprocess?.fieldValue = TextIO.value(of: field)  // after the paste: the text a cleanup must find unchanged
        }
        let wrote: [String] = if case .insert = result.outcome { written(raw, result, inserted: text) } else { [] }
        lastInsert = pasted ? field.map {
            var last = LastInsert(target: $0, text: lastText, requestID: id, reprocess: reprocess,
                                  prefix: space, terminal: terminal, axUndo: axUndo, rawTranscript: raw.rawTranscript)
            last.written = wrote
            (last.droppedPeriod, last.keyDowns) = (result.droppedPeriod, hotkey.keyDowns)
            // After the paste: the text a tap-then-hold edit (#110) must find unchanged.
            if terminal == nil, !ScreenContext.isSensitive() { last.fieldValue = TextIO.value(of: $0) }
            return last
        } : nil
        if case .insert = result.outcome, let field, let last = lastInsert {
            watchTyping(field, pasted: space + text, transcript: raw.request.transcript, id: last.requestID, written: wrote)
        }
        if case .insert = result.outcome, pasted, !result.asHeard { learn(raw, result, inserted: text, id: id) }
        if pasted { conventions.wrote(text) }  // #199: in memory, to compare the user's spellings with
        if pasted { PracticeField.practiced { $0.applied(result.outcome, asHeard: result.asHeard) } }  // #243
        // No confirmed paste: ⌘Z could undo something unrelated (e.g. a Finder move).
        let inserted = lastInsert
        // What a deleting undo (#93) puts back: the selection an edit replaced. ⌘Z restores it by itself.
        var replaced = ""
        if case .replaceSelection = result.outcome, inserted?.axUndo != nil { replaced = raw.request.selection ?? "" }
        if let lineEdit { replaced = lineEdit }  // #232: by keys again (`replaceLast`)
        let undo: (() async -> Bool)? = pasted && undoable(inserted) ? { [weak self, replaced, wrote] in
            await self?.undo(inserted, previous: replaced, id: id, unlearn: wrote) ?? false
        } : nil
        // An edit shows the selection and what became of it (#184).
        let sel = raw.request.selection ?? ""
        let (before, after): (String?, String) = switch result.outcome {
        case .replaceSelection: (sel, text)
        case .insertBefore: (sel, text + sel)
        case .insertAfter: (sel, sel + text)
        default: (nil, text)
        }
        return showOutcome(result, label: label, heard: raw.request.transcript, text: after, before: before,
                           edit: before != nil, candidates: candidates, undo: undo, id: id)
    }

    /// Shows a request's outcome with its undo and vocabulary offer; returns the label shown, for history.
    private func showOutcome(_ result: PipelineResult, label: String, heard: String, text: String, before: String? = nil, edit: Bool,
                             candidates: [HypCandidate] = [], undo: (() async -> Bool)?, id: UUID) -> String {
        // #172: what each recognizer heard only with "Show speech model details" on; history keeps them either way.
        let candidates = UserDefaults.standard.bool(forKey: HypPick.Key.details) ? candidates : []
        let shown = result.remembered.map { "\(label) · saved “\($0.text)”" } ?? label
        let store = store
        // A newer outcome replaced the old offer unanswered.
        if let old = pendingOffer { resolveOffer(old, .vocabularyDeclined) }
        if result.vocabularyOffer != nil, result.others.isEmpty {
            stats.update { $0.offerShown(at: Date()) }
            pendingOffer = id
            DispatchQueue.main.asyncAfter(deadline: .now() + Overlay.outcomeSeconds(candidates) + 0.1) { [weak self] in
                self?.resolveOffer(id, .vocabularyDeclined)
            }
        }
        // No undo in a terminal (#79) means the insert had a line break: say so rather than drop the keycap (#184).
        let note = undo == nil ? lastInsert.flatMap { $0.terminal != nil && backspaces($0) == nil ? Self.noTerminalUndo : nil } : nil
        overlay.showOutcome(shown, heard: heard, result: text, before: before, edit: edit, candidates: candidates, note: note,
                            undo: undo, vocabularyOffer: result.vocabularyOffer, next: undo == nil ? nil : result.others.first?.to,
                            onNext: { [weak self] in self?.putNext(result.others, heard: heard, id: id) }) { [weak self] in
            guard let term = result.vocabularyOffer else { return }
            self?.resolveOffer(id, .vocabularyAccepted)
            do { try store.add(term) } catch { self?.overlay.showError("Couldn't save vocabulary"); return }
            self?.stats.update { $0.offerAccepted(term.text, at: Date()) }
        }
        return shown
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        status.refreshPermissions()
        menu.removeAllItems()
        let summary = status.value.summary  // #245: says which key, once it can be used
        menu.addItem(withTitle: summary == "Ready" ? "Ready: hold \(TriggerKey.current(.standard).name) to talk" : summary,
                     action: nil, keyEquivalent: "")
        menu.addItem(.separator())
        // The status menu doesn't activate PopTalk: the frontmost app is still the one the user was in (#96).
        if let app = NSWorkspace.shared.frontmostApplication, let id = app.bundleIdentifier, id != Bundle.main.bundleIdentifier {
            let item = menu.addItem(withTitle: "Don't Read the Screen in \(app.localizedName ?? id)",
                                    action: #selector(toggleScreenOff(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = id
            item.state = AppProfiles.screenOff(id, in: AppProfiles.load(.standard)) ? .on : .off
        }
        // #241: no action, so greyed out, until there's a result.
        let paste = menu.addItem(withTitle: "Paste Last Result", action: recent.items.isEmpty ? nil : #selector(pasteLast),
                                 keyEquivalent: "v")
        paste.keyEquivalentModifierMask = [.control, .command]
        paste.target = self
        let list = menu.addItem(withTitle: "Recent", action: nil, keyEquivalent: "")
        if !recent.items.isEmpty {
            list.submenu = NSMenu()
            for text in recent.items {
                let item = list.submenu!.addItem(withTitle: RecentResults.menuTitle(text), action: #selector(copyRecent(_:)),
                                                 keyEquivalent: "")
                item.target = self
                item.representedObject = text
                item.toolTip = "Copy to the clipboard"
            }
        }
        // #242: the same setting as Settings → General; the connected mics, the one recording checked.
        let input = menu.addItem(withTitle: "Input", action: nil, keyEquivalent: "")
        input.submenu = NSMenu()
        let devices = Settings.inputDevices
        let chosen = Settings.inputDeviceUID.flatMap { uid in devices.contains { $0.uniqueID == uid } ? uid : nil } ?? ""
        let fallback = AVCaptureDevice.default(for: .audio)?.localizedName
        for (uid, name) in [("", "System Default" + (fallback.map { " (\($0))" } ?? ""))] + devices.map({ ($0.uniqueID, $0.localizedName) }) {
            let item = input.submenu!.addItem(withTitle: name, action: #selector(chooseInput(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = uid
            item.state = uid == chosen ? .on : .off
        }
        // #240: a saved instruction, run on the selection of the app the menu opened over.
        menuApp = NSWorkspace.shared.frontmostApplication
        let rewrites = menu.addItem(withTitle: "Rewrite Selection", action: nil, keyEquivalent: "")
        rewrites.submenu = NSMenu()
        for instruction in Rewrites.load(.standard) {
            let item = rewrites.submenu!.addItem(withTitle: RecentResults.menuTitle(instruction),
                                                 action: busy || recording ? nil : #selector(runRewrite(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = instruction
        }
        rewrites.submenu!.addItem(.separator())
        rewrites.submenu!.addItem(withTitle: "Edit Rewrites…", action: #selector(editRewrites), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "About PopTalk", action: #selector(showAbout), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Setup…", action: #selector(showSetup), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Settings…", action: #selector(showSettings), keyEquivalent: ",").target = self
        menu.addItem(withTitle: "Quit PopTalk", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    /// ⌃⌘V or the menu (#241): pastes the last result where the cursor is, through the normal paste and clipboard guard.
    @objc private func pasteLast() {
        guard !busy, !recording, let text = recent.last else { return }
        busy = true  // a second paste inside this one's clipboard guard would leave the result on the clipboard
        Task {
            await TextIO.pasteWhenKeysUp(text)
            busy = false
        }
    }

    @objc private func chooseInput(_ item: NSMenuItem) {
        guard let uid = item.representedObject as? String else { return }
        UserDefaults.standard.set(uid, forKey: Settings.inputDeviceKey)
    }

    /// The app the status menu last opened over (#240).
    private var menuApp: NSRunningApplication?
    static let nothingSelected = "Nothing selected"

    /// Rewrite Selection (#240): runs a saved instruction on the selection as a hold over it with the instruction said
    /// would, without audio: the same pipeline, overlay diff, undo, history and Stats. The status menu doesn't take
    /// focus; if focus moved anyway, the app it opened over is brought back first.
    @objc private func runRewrite(_ item: NSMenuItem) {
        guard let instruction = item.representedObject as? String, !busy, !recording else { return }
        busy = true
        let app = menuApp
        Task {
            defer { busy = false; offerCleanup() }
            if let app, NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier {
                app.activate()
                try? await Task.sleep(for: .milliseconds(200))  // ponytail: fixed wait; poll frontmost if an app is slower
            }
            let front = NSWorkspace.shared.frontmostApplication
            targetPID = front?.processIdentifier
            let (started, t0) = (Date(), Timing.start())
            guard let selection = await TextIO.selectedText() else { overlay.showNotice(Self.nothingSelected); return }
            overlay.showWorking(heard: instruction)
            let (snapshot, profile) = await ScreenContext.capture(terminal: front.map { isTerminal($0) } ?? false)
            await process(Request(transcript: instruction, selection: selection, context: snapshot, cleanup: profile.cleanup),
                          raw: instruction, boost: [], sources: profile.sources, samples: nil, started: started, app: front, since: t0)
        }
    }

    @objc private func editRewrites() { openSettings(at: .rewrites) }

    /// A Recent item: copies its text, marked so clipboard managers don't record or show it.
    @objc private func copyRecent(_ item: NSMenuItem) {
        guard let text = item.representedObject as? String else { return }
        ClipboardGuard.setTemporary(text)
    }

    /// Creates or updates the app's profile (Settings → Apps); unchecking turns its screen sources back on.
    @objc private func toggleScreenOff(_ item: NSMenuItem) {
        guard let id = item.representedObject as? String else { return }
        var profiles = AppProfiles.load(.standard)
        AppProfiles.setScreenOff(item.state != .on, bundleID: id, in: &profiles)
        AppProfiles.save(profiles, to: .standard)
    }

    /// Launching PopTalk while it runs (Finder, Spotlight, `open -a`) opens Settings, as the menu item does (#154).
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showSettings()
        return false
    }

    @objc private func showSettings() {
        // Lands on the problem when there is one.
        openSettings(at: status.value.needsAttention ? (status.value.missing.isEmpty ? .models : .permissions) : nil)
    }

    @objc private func showAbout() { About.show() }

    private var setupWindow: NSWindow?

    /// The guided setup (#243). Built afresh each time; closing it (Done, Skip or the close button) counts as done and
    /// stops its mic test.
    @objc private func showSetup() {
        guard !recording, !busy else { return }  // never take focus from a dictation
        if setupWindow == nil {
            let meter = MicMeter()
            let view = SetupView(status: status, meter: meter, retry: { [weak self] in self?.loadTranscriber(); self?.prepareModels() },
                                 close: { [weak self] in self?.setupWindow?.close() })
            let w = SetupWindow(contentViewController: NSHostingController(rootView: view.tint(Brand.accentColor)))
            w.title = "PopTalk Setup"
            w.styleMask.remove(.resizable)
            w.isReleasedWhenClosed = false
            w.center()
            w.onClose = { [weak self] in
                meter.stop()
                FirstRun.finish(.standard)
                self?.setupWindow = nil
            }
            setupWindow = w
        }
        NSApp.activate()
        setupWindow?.makeKeyAndOrderFront(nil)
        setupWindow?.orderFrontRegardless()  // as in `openSettings` (#153)
    }

    /// Opens Settings at `tab`, or at the last-viewed tab when nil.
    private func openSettings(at tab: SettingsTab?) {
        if settingsWindow == nil {
            // Toolbar-style tabs, as in System Settings-era apps; the window resizes to each tab's content.
            let tabs = NSTabViewController()
            tabs.tabStyle = .toolbar
            // The window's title is bound to this; while it's nil it shows the selected tab's title (#203).
            tabs.title = "PopTalk Settings"
            for t in SettingsTab.allCases {
                let view = SettingsView(tab: t, status: status, store: store, snippets: snippets, learned: learned, conventions: conventions, history: history, stats: stats) { [weak self] in
                    self?.loadTranscriber()  // each only retries what failed
                    self?.prepareModels()
                }
                let host = NSHostingController(rootView: view.tint(Brand.accentColor))
                host.sizingOptions = .preferredContentSize  // window tracks the content's fitting size
                let item = NSTabViewItem(viewController: host)
                item.label = t.title
                item.image = NSImage(systemSymbolName: t.symbol, accessibilityDescription: t.title)
                tabs.addTabViewItem(item)
            }
            let w = NSWindow(contentViewController: tabs)
            w.styleMask.remove(.resizable)
            w.toolbarStyle = .preference
            w.isReleasedWhenClosed = false
            settingsWindow = w
        }
        if let tab, let tabs = settingsWindow?.contentViewController as? NSTabViewController {
            tabs.selectedTabViewItemIndex = SettingsTab.allCases.firstIndex(of: tab)!
        }
        NSApp.activate()
        settingsWindow?.makeKeyAndOrderFront(nil)
        // macOS 14+ may decline the cooperative activate() when PopTalk isn't
        // active (opened from the status-bar menu, #96), leaving the window
        // behind the frontmost app; orderFrontRegardless raises it anyway (#153).
        settingsWindow?.orderFrontRegardless()
    }
}
