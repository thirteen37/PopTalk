import AppKit
import FluidAudio
import Foundation
import PoptalkCore
import PoptalkMLX
import PoptalkSpeech

let args = CommandLine.arguments

// README screenshots: Poptalk --render-overlay <dir> (scripts/overlay-shots.zsh). First, and exits: it draws offscreen
// and never starts the app (no NSApplication run, status item, hotkey or microphone).
if args.count >= 3, args[1] == "--render-overlay" {
    try OverlayShots.render(to: URL(fileURLWithPath: args[2]))
    exit(0)
}

// Debug entry point: Poptalk --transcribe <file> [boost terms…]
if args.count >= 3, args[1] == "--transcribe" {
    let samples = try AudioConverter().resampleAudioFile(URL(fileURLWithPath: args[2]))
    // With the app's aliases (`boostTerms`), so this hears what the app does.
    let terms = Pipeline.boostTerms(saved: args.dropFirst(3).map { VocabTerm(text: $0) }, context: ScreenSnapshot(), fromScreen: false)
    let t = try await Transcriber(version: Transcriber.version(Settings.speechModel) ?? .v2)
    let start = Date()
    let text = try await t.transcribe(samples, boost: terms).text
    print(text)
    print(String(format: "total %.2fs, rescore %.3fs, %d terms",
                 Date().timeIntervalSince(start), await t.lastRescoreSeconds, terms.count))
    exit(0)
}

// Debug entry point: Poptalk --pipeline <transcript> [--selection <text>] [--context <screen text>]
if args.count >= 3, args[1] == "--pipeline" {
    func opt(_ name: String) -> String? { args.firstIndex(of: name).map { args[$0 + 1] } }
    Settings.register()
    // Uses the saved settings; override with -mlxCleanupModel/-mlxEditModel (Hugging Face ids, local MLX directories,
    //   or LoRA adapter directories).
    let sel = Settings.selection
    let complete: Pipeline.Complete
    do {
        let meta: [String: String]
        (complete, meta) = try await MLXProvider.make(preload: sel.mlxModels)
        print("loaded in \(meta["loadSeconds"]!)s, footprint \(meta["footprintMB"]!) MB")
    }
    catch { print(error); exit(1) }
    let pipeline = Pipeline(
        complete: complete,
        vocabulary: VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("poptalk-debug-vocab.json")),
        cleanupModel: sel.cleanupModel, editModel: sel.editModel)
    let ctx = opt("--context").map { ScreenSnapshot(text: $0) } ?? ScreenSnapshot()
    let start = Date()
    let r = await pipeline.run(Request(transcript: args[2], selection: opt("--selection"), context: ctx, cleanup: CleanupLevel(.standard)))
    print(r.outcome, r.vocabularyOffer.map { "offer: \($0)" } ?? "", String(format: "(%.2fs)", Date().timeIntervalSince(start)))
    exit(0)
}

// A second copy (another path, `open -n`) would add a second menu bar icon and hotkey: it reopens the running one,
// which opens Settings (#154), and quits. Before the delegate, so it can't clear the running one's busy marker. A
// failed reopen (a stale or quitting instance, #107) launches as usual.
if let id = Bundle.main.bundleIdentifier,
   let other = NSRunningApplication.runningApplications(withBundleIdentifier: id)
       .first(where: { $0 != .current && !$0.isTerminated && kill($0.processIdentifier, 0) == 0 }),
   let url = other.bundleURL,
   (try? await NSWorkspace.shared.openApplication(at: url, configuration: .init())) != nil {
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
// #250: key equivalents (⌘X ⌘C ⌘V ⌘A ⌘Z ⇧⌘Z) reach a text field only through the main menu. An accessory app never
// shows it, and it acts only while a PopTalk window is key: the hotkey tap and ⌃⌘V (a Carbon hot key) come first.
app.mainMenu = {
    let main = NSMenu()
    let appMenu = NSMenu(title: "PopTalk")
    appMenu.addItem(withTitle: "Quit PopTalk", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    let edit = NSMenu(title: "Edit")
    edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
    edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")  // capital: ⇧⌘Z
    edit.addItem(.separator())
    edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
    edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    for m in [appMenu, edit] { main.addItem(withTitle: m.title, action: nil, keyEquivalent: "").submenu = m }
    return main
}()
app.run()
