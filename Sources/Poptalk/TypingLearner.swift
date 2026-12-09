import AppKit
import Carbon
import PoptalkCore
import os

/// #199: learns the user's writing conventions from what they type anywhere, with "Learn how I write from my typing"
/// on (off by default). `Hotkey`'s event tap feeds it keystrokes; a run of at most `TypingRun.limit` characters stays in
/// memory, and at each word end the rules and word pairs it matches are counted in `conventions.json`. Only counts are
/// stored and logged, never what was typed.
///
/// The tap's callback (main thread) only updates the run and checks cheap state. Matching, the Accessibility checks,
/// the read-back and the save run on a serial background queue, so a hung app can't stall the hotkey.
///
/// Never learned from: secure input, password fields and managers, private windows, terminals (and apps still being
/// checked for one), code editors, PopTalk itself, apps whose profile turns "Learn and use writing conventions" off
/// (`front`), keys posted by another process, and input sources that aren't ASCII-capable. A match counts only if
/// the field, read back over Accessibility, ends with it; a field AX can't read counts the keystrokes.
@MainActor
final class TypingLearner {
    static let enabledKey = "learnConventions"
    static var enabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }

    let store = ConventionStore()
    /// The bundled rules and the user's `convention-rules.json` (`reloadRules`).
    private(set) var rules = ConventionRuleSet.load()
    /// The frontmost app and whether it may be learned from. AppDelegate sets it when the frontmost app, the profiles
    /// or terminal detection change, so a keystroke never decodes profiles.
    var front: (pid: pid_t, bundleID: String, allowed: Bool)?
    private var run = TypingRun()
    /// The run last counted, so Delete and the same space again don't count it twice.
    private var lastEnded: String?
    private let work = Work()
    private var keys = 0, posted = 0, loggedSource = false

    /// State used only on `queue`.
    private final class Work: @unchecked Sendable {
        let queue = DispatchQueue(label: "io.lyx.poptalk.conventions", qos: .utility)
        /// What PopTalk wrote lately, to tell the user's spellings of the same words (word pairs). In memory only.
        var written = WrittenWords()
        /// Word ends waiting: past `maxPending` (a hung app holding the queue), new ones are dropped.
        let pending = OSAllocatedUnfairLock(initialState: 0)
        static let maxPending = 16
    }

    init() { reloadRules() }

    func reloadRules() {
        rules = ConventionRuleSet.load(user: try? Data(contentsOf: ConventionRuleSet.userURL))
        store.prune(rules)  // not while a rule has problems
        if !rules.problems.isEmpty { Timing.log.info("conventions: \(self.rules.problems.count) rules disabled") }
    }

    /// The postpass for a dictation in an app with `sources` (#199): pins always, learned forms with learning on.
    func conventions(_ sources: ContextSources) -> ConventionSet? {
        guard sources.conventions else { return nil }
        let c = store.conventions(rules, learning: Self.enabled)
        return c.isEmpty ? nil : c
    }

    /// The caret or focus moved (app switch, click, PopTalk's own insert): what's typed next is a new run.
    func reset() { run.reset(); lastEnded = nil }

    /// Learning turned off: forgets what was learned (pins stay) and what's held in memory.
    func stopLearning() {
        reset()
        store.forgetAll(keepPins: true)
        let work = work
        work.queue.async { work.written = WrittenWords() }
    }

    /// PopTalk inserted `text`: its words are what the user's spellings are compared with.
    func wrote(_ text: String) {
        reset()
        guard Self.enabled else { return }
        let work = work
        work.queue.async { work.written.add(text) }
    }

    /// A typed fix of a dictation (`TypingWatch`): each change that switches a rule's form or a word's spelling counts
    /// as `ConventionStore.fixWeight` typed uses.
    func fixed(_ fix: TypedCorrection) {
        guard Self.enabled, front?.allowed == true else { return }
        let (rules, store) = (rules, store)
        let changes = fix.changes.map { ($0.old.joined(separator: " "), $0.new.joined(separator: " ")) }
        work.queue.async {
            let found = changes.flatMap { rules.fixObservations(old: $0.0, new: $0.1) }
            for o in found { store.observe(o, fixed: true) }
            if !found.isEmpty { Timing.log.info("conventions: \(found.count) from a typed fix") }
        }
    }

    func handle(_ type: CGEventType, _ event: CGEvent) {
        switch type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: reset()
        case .keyDown:
            guard Self.enabled else { reset(); return }
            // Typed on a keyboard: hardware keys carry the HID system state and no posting process. Text expanders and
            // remote-control agents post keys from a process (often with an HID-state source).
            let pid = event.getIntegerValueField(.eventSourceUnixProcessID)
            let hid = event.getIntegerValueField(.eventSourceStateID) == Int64(CGEventSourceStateID.hidSystemState.rawValue)
            if !loggedSource {  // once per launch, to confirm on a real build what hardware keys carry (no text)
                loggedSource = true
                Timing.log.info("conventions: first key: source pid \(pid), HID state \(hid ? "yes" : "no", privacy: .public)")
            }
            guard hid, pid == 0 else { posted += 1; reset(); return }
            if IsSecureEventInputEnabled() { reset(); return }  // a password field: not even held in memory
            if !event.flags.isDisjoint(with: [.maskCommand, .maskControl]) { reset(); return }  // a shortcut
            keys += 1
            switch event.getIntegerValueField(.keyboardEventKeycode) {
            case 51:  // Delete; ⌥Delete takes a word, which the run can't follow
                if event.flags.contains(.maskAlternate) { reset() } else { run.backspace() }
            case 36, 76: ended(run.type("\n")); reset()  // Return, Enter: the message or paragraph is done
            default:
                var n = 0
                var chars = [UniChar](repeating: 0, count: 8)
                event.keyboardGetUnicodeString(maxStringLength: 8, actualStringLength: &n, unicodeString: &chars)
                ended(run.type(String(utf16CodeUnits: chars, count: n)))
            }
        default: break
        }
    }

    /// A word ended `typed` (the key isn't in the field yet: the tap sees it first). Cheap checks here; the rest on
    /// the queue once the app has taken the key.
    private func ended(_ typed: String?) {
        guard let typed, typed != lastEnded else { return }
        lastEnded = typed
        guard let front, front.allowed, Self.asciiInput() else { return }
        let (rules, store, work) = (rules, store, work)
        let counts = (keys, posted)
        guard work.pending.withLock({ n in n < Work.maxPending ? { n += 1; return true }() : false }) else { return }
        work.queue.asyncAfter(deadline: .now() + 0.08) {
            defer { work.pending.withLock { $0 -= 1 } }
            let found = rules.observations(endingAt: typed) + work.written.observations(endingAt: typed)
            guard !found.isEmpty, Self.confirmed(typed, pid: front.pid, bundleID: front.bundleID) else { return }
            for o in found { store.observe(o) }
            Timing.log.info("conventions: \(found.count) observed (keys \(counts.0), posted \(counts.1))")
        }
    }

    private static func asciiInput() -> Bool {
        guard let src = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let p = TISGetInputSourceProperty(src, kTISPropertyInputSourceIsASCIICapable) else { return false }
        return CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(p).takeUnretainedValue())
    }

    /// On the queue: app `pid`'s focused field isn't a password field or in a private window, and the text before its
    /// caret ends with the run's last two words. A field AX can't read counts the keystrokes.
    nonisolated private static func confirmed(_ typed: String, pid: pid_t, bundleID: String) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        guard let field: AXUIElement = ScreenContext.attr(app, kAXFocusedUIElementAttribute) else { return true }
        var owner: pid_t = 0
        guard AXUIElementGetPid(field, &owner) == .success, owner == pid,
              !CapturePolicy.isSensitive(subrole: ScreenContext.attr(field, kAXSubroleAttribute), bundleID: bundleID),
              !ScreenContext.isPrivateWindow(pid: pid, bundleID: bundleID) else { return false }
        var v: CFTypeRef?, r = CFRange()
        guard AXUIElementCopyAttributeValue(field, kAXSelectedTextRangeAttribute as CFString, &v) == .success, let v,
              CFGetTypeID(v) == AXValueGetTypeID(), AXValueGetValue(v as! AXValue, .cfRange, &r) else { return true }
        // Just the text before the caret; the whole value only where the app lacks AXStringForRange.
        let caret = max(0, r.location + r.length), n = min(caret, 2 * TypingRun.limit)
        var want = CFRange(location: caret - n, length: n)
        var s: CFTypeRef?
        let before: String
        if let range = AXValueCreate(.cfRange, &want),
           AXUIElementCopyParameterizedAttributeValue(field, kAXStringForRangeParameterizedAttribute as CFString, range, &s) == .success,
           let text = s as? String {
            before = text
        } else if let value: String = ScreenContext.attr(field, kAXValueAttribute) {
            let u = value.utf16
            let end = u.index(u.startIndex, offsetBy: min(caret, u.count))
            before = String(u[u.index(end, offsetBy: -min(n, u.distance(from: u.startIndex, to: end)))..<end]) ?? ""
        } else { return true }
        let t = typed.split(whereSeparator: \.isWhitespace).suffix(2), b = before.split(whereSeparator: \.isWhitespace)
        // Return sent the message and emptied the field: the keystrokes count, as where AX can't read.
        return b.suffix(t.count) == t || typed.hasSuffix("\n") && b.isEmpty
    }
}
