import AppKit
import Carbon
import PoptalkCore

/// #199: learns the user's writing conventions from what they type anywhere, with "Learn how I write from my typing"
/// on (off by default). `Hotkey`'s event tap feeds it keystrokes; a run of at most `TypingRun.limit` characters stays in
/// memory, and at each word end the rules and word pairs it matches are counted in `conventions.json`. Only counts are
/// stored and logged, never what was typed.
///
/// Never learned from: secure input, password fields and managers, private windows, terminals, code editors, apps or
/// profiles that turn "Learn and use writing conventions" off (`allowed`), synthetic keystrokes, and input sources that
/// aren't ASCII-capable. A match counts only if the field, read back over Accessibility, ends with it; a field AX can't
/// read counts the keystrokes.
@MainActor
final class TypingLearner {
    static let enabledKey = "learnConventions"
    static var enabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }

    let store = ConventionStore()
    /// The bundled rules and the user's `convention-rules.json` (`reloadRules`).
    private(set) var rules = ConventionRuleSet.load()
    /// Whether typing in the frontmost app may be learned from: AppDelegate checks terminals and profiles.
    var allowed: (NSRunningApplication) -> Bool = { _ in false }
    private var run = TypingRun()
    /// What PopTalk wrote lately, to tell the user's spellings of the same words (word pairs). In memory only.
    private var written = WrittenWords()
    private var keys = 0, synthetic = 0

    init() { reloadRules() }

    func reloadRules() {
        rules = ConventionRuleSet.load(user: try? Data(contentsOf: ConventionRuleSet.userURL))
        store.prune(known: rules.keys)
        if !rules.problems.isEmpty { Timing.log.info("conventions: \(self.rules.problems.count) rules disabled") }
    }

    /// The postpass for a dictation in an app with `sources` (#199): pins always, learned forms with learning on.
    func conventions(_ sources: ContextSources) -> ConventionSet? {
        guard sources.conventions else { return nil }
        let c = store.conventions(rules, learning: Self.enabled)
        return c.isEmpty ? nil : c
    }

    /// The caret or focus moved (app switch, click, PopTalk's own insert): what's typed next is a new run.
    func reset() { run.reset() }

    /// PopTalk inserted `text`: its words are what the user's spellings are compared with.
    func wrote(_ text: String) {
        run.reset()
        if Self.enabled { written.add(text) }
    }

    /// A typed fix of a dictation (`TypingWatch`): each change that switches a rule's form or a word's spelling counts
    /// as `ConventionStore.fixWeight` typed uses.
    func fixed(_ fix: TypedCorrection) {
        guard Self.enabled, mayLearn() else { return }
        let found = fix.changes.flatMap { rules.fixObservations(old: $0.old.joined(separator: " "), new: $0.new.joined(separator: " ")) }
        for o in found { store.observe(o, fixed: true) }
        if !found.isEmpty { Timing.log.info("conventions: \(found.count) from a typed fix") }
    }

    func handle(_ type: CGEventType, _ event: CGEvent) {
        switch type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: run.reset()
        case .keyDown:
            guard Self.enabled else { return }
            // Typed on a keyboard: not posted by another app (a text expander, a remote session's injected keys).
            guard event.getIntegerValueField(.eventSourceStateID) == Int64(CGEventSourceStateID.hidSystemState.rawValue) else {
                synthetic += 1; run.reset(); return
            }
            keys += 1
            if !event.flags.isDisjoint(with: [.maskCommand, .maskControl]) { run.reset(); return }  // a shortcut
            switch event.getIntegerValueField(.keyboardEventKeycode) {
            case 51: run.backspace()  // Delete
            case 36, 76: ended(run.type("\n"))  // Return, Enter
            default:
                var n = 0
                var chars = [UniChar](repeating: 0, count: 8)
                event.keyboardGetUnicodeString(maxStringLength: 8, actualStringLength: &n, unicodeString: &chars)
                ended(run.type(String(utf16CodeUnits: chars, count: n)))
            }
        default: break
        }
    }

    /// A word ended `typed` (the key isn't in the field yet: the tap sees it first).
    private func ended(_ typed: String?) {
        guard let typed else { return }
        let found = rules.observations(endingAt: typed) + written.observations(endingAt: typed)
        guard !found.isEmpty, mayLearn() else { return }
        // Read back once the app has taken the key: autocorrect, an IME or a missed caret move would show here.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self, Self.fieldEnds(with: typed) else { return }
            for o in found { store.observe(o) }
            Timing.log.info("conventions: \(found.count) observed (keys \(self.keys), synthetic \(self.synthetic))")
        }
    }

    private func mayLearn() -> Bool {
        guard !IsSecureEventInputEnabled(), Self.asciiInput(), let app = NSWorkspace.shared.frontmostApplication,
              allowed(app), !ScreenContext.isSensitive(), !ScreenContext.isPrivateWindow() else { return false }
        return true
    }

    private static func asciiInput() -> Bool {
        guard let src = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let p = TISGetInputSourceProperty(src, kTISPropertyInputSourceIsASCIICapable) else { return false }
        return CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(p).takeUnretainedValue())
    }

    /// The text before the caret ends with the run's last two words; true when the field can't be read.
    private static func fieldEnds(with typed: String) -> Bool {
        guard let field = TextIO.focusedElement(), let value = TextIO.value(of: field), let caret = TextIO.caret(in: field)
        else { return true }
        let u = value.utf16
        let end = u.index(u.startIndex, offsetBy: min(caret, u.count))
        let start = u.index(end, offsetBy: -min(caret, 2 * TypingRun.limit, u.count))
        let t = typed.split(whereSeparator: \.isWhitespace).suffix(2)
        return (String(u[start..<end]) ?? "").split(whereSeparator: \.isWhitespace).suffix(t.count) == t
    }
}
