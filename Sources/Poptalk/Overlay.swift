import AppKit
import PoptalkCore

/// Small non-activating HUD at the bottom of the screen ("glyph capsule", #63). While an outcome is shown,
/// a double tap of the trigger key undoes it (#109) and a tap accepts a vocabulary or cleanup offer (#111). It catches no keys.
/// It moves off the focused field, and can be dragged elsewhere (remembered per display; right-click resets, #78).
@MainActor
final class Overlay {
    private let panel: DragPanel
    /// Holds the current `Capsule` view, inside the glass (macOS 26+) or the HUD material.
    private let container = MorphView()
    /// Sets the glass's (or material's) corner radius: `Capsule.radius`, or half the pill's height (#205).
    private var radius: (CGFloat) -> Void = { _ in }
    private var hideWork: DispatchWorkItem?
    /// Bumped on every show/hide, so a fade-out that finishes after a newer show doesn't hide it.
    private var generation = 0
    /// The focused field or caret (AppKit coordinates), read once per press when the overlay first shows.
    private var field: CGRect?
    private var fieldRead = false
    /// Which corrected words have had their shimmer this press.
    private var sparkles = LivePreview.Sparkles()

    init() {
        panel = DragPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 48),
                        styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        container.frame = NSRect(x: 0, y: 0, width: 360, height: 48)
        container.wantsLayer = true
        container.autoresizingMask = [.width, .height]
        if #available(macOS 26, *) {
            // Regular, untinted glass: the clear variant gets faint over bright or busy windows, and the state
            // tint already lives in the glyph tile, the verb and the undo bar.
            let glass = NSGlassEffectView(frame: container.frame)
            glass.style = .regular
            glass.cornerRadius = Capsule.radius
            glass.contentView = container
            panel.contentView = glass
            radius = { glass.cornerRadius = $0 }
        } else {
            let blur = Material(frame: container.frame)
            blur.material = .hudWindow
            blur.state = .active
            blur.addSubview(container)
            panel.contentView = blur
            radius = { blur.layer?.cornerRadius = $0 }
        }
        panel.onDrop = { [unowned self] in
            guard let screen = panel.screen, let key = Self.key(screen) else { return }
            let a = OverlayPlacement.anchor(of: panel.frame, visible: screen.visibleFrame)
            Self.anchors[key] = [a.x, a.y]
            field = nil  // placed by hand: don't move it off the field again this press
        }
        panel.onReset = { [unowned self] in
            guard let screen = panel.screen else { return }
            if let key = Self.key(screen) { Self.anchors[key] = nil }
            panel.setFrame(place(panel.frame.size, on: screen), display: true, animate: true)
        }
    }

    /// Dragged anchors (`OverlayPlacement.anchor`) by display UUID; Settings → General resets them all.
    private static var anchors: [String: [Double]] {
        get { UserDefaults.standard.dictionary(forKey: OverlayPlacement.anchorsKey) as? [String: [Double]] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: OverlayPlacement.anchorsKey) }
    }

    private static func key(_ screen: NSScreen) -> String? {
        guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
              let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String
    }

    private func place(_ size: CGSize, on screen: NSScreen) -> NSRect {
        let a = Self.key(screen).flatMap { Self.anchors[$0] }.flatMap { $0.count == 2 ? CGPoint(x: $0[0], y: $0[1]) : nil }
        return OverlayPlacement.frame(size: size, visible: screen.visibleFrame, field: field, anchor: a)
    }

    /// Shown under the recording text until the next recording, e.g. "raw — model loading" (#39).
    private var note: String?

    /// Inactive subsystems for the strip in the footer of recording and outcome states (#57); set by `AppDelegate`.
    var statusStrip: () -> [StatusBadge] = { [] }

    /// The last live transcript, kept on screen while working after release.
    private var preview: String?

    /// The "⇧ hold for raw" keycap in the recording footer (#131).
    private var rawHint = false
    /// Hands-free (#238, `showHandsFree`): the footer's note, with keycaps to finish and cancel; nil while held.
    private var handsFree: String?

    /// `raw` (#131): the Shift hint or cue, if any.
    func showRecording(note: String? = nil, raw: LivePreview.RawCue = .none) {
        self.note = raw == .cue ? LivePreview.rawNote(note) : note
        (rawHint, handsFree) = (raw == .hint, nil)
        preview = nil
        fieldRead = false  // a new press
        sparkles = .init()
        redraw()
    }
    /// Shift seen mid-hold (#131): the cue replaces the hint from now on, redrawn now rather than at the next partial.
    func showRaw() {
        (note, rawHint) = (LivePreview.rawNote(note), false)
        redraw()
    }
    /// Hands-free is on (#238): `note` in the footer and keycaps to finish and cancel, redrawn now.
    func showHandsFree(_ note: String = "Hands-free") {
        handsFree = note
        redraw()
    }
    private func redraw() {
        if let preview { showPreview(preview) }
        else { show(Self.recordingHUD(preview: nil, note: note, hint: rawHint, handsFree: handsFree, strip: statusStrip()), for: nil) }
    }
    /// Provisional live transcript; long text keeps its tail so the latest words stay visible. `cleaned` (#43): the
    /// latest speculative result, run on `input`; stale (greyed) once the transcript has moved on from it.
    func showPreview(_ text: String, cleaned: LivePreview.Shown? = nil, input: String? = nil) {
        preview = text
        var h = Self.recordingHUD(preview: text, cleaned: cleaned, input: input, note: note, hint: rawHint, handsFree: handsFree, strip: statusStrip())
        h.sparkles = sparkles.sweeping(h.mainMarks, in: h.main, now: CACurrentMediaTime())
        show(h, for: nil)
    }
    /// `heard`: the final transcript; without it, the last preview (once) stays up above a small "Working…".
    func showWorking(heard: String? = nil) {
        defer { preview = nil }
        show(Self.workingHUD(heard ?? preview), for: nil)
    }
    /// `heard` and `retry` (#184): an edit that did nothing quotes the instruction as heard and how to try again.
    /// `fix`: how to fix it, small below (#242), up longer to read.
    func showError(_ msg: String, heard: String? = nil, retry: String? = nil, fix: String? = nil) {
        show(Self.errorHUD(msg, heard: heard, retry: retry, fix: fix), for: fix != nil ? 6 : heard == nil ? 3 : 4)
        Sounds.play(.problem)
    }
    /// An edit that found no word, with the nearest changes offered: a right-⌥ tap runs `onAccept` with the first, and
    /// with several the keys 1 to 4 pick one; otherwise it times out.
    func showNearest(_ msg: String, _ choices: [NearestChange], heard: String, onAccept: @escaping (Int) -> Void) {
        let seconds = max(Self.outcomeSeconds, choices.count > 1 ? 10 : 6)
        show(Self.nearestHUD(msg, choices, heard: heard, seconds: seconds), for: seconds)
        Sounds.play(.problem)
        tapAccept = { onAccept(0) }
        hidesOnTyping = true
        if choices.count > 1 { (pick, digits) = (onAccept, choices.count) }
    }
    /// The key `n` + 1, while `digits` are on.
    func picked(_ n: Int) {
        let pick = pick
        (self.pick, tapAccept, digits) = (nil, nil, 0)
        pick?(n)
    }
    private var pick: ((Int) -> Void)?
    /// How many number keys pick a change now; `onChoices` hears each change.
    private var digits = 0 { didSet { if digits != oldValue { onChoices(digits) } } }
    var onChoices: (Int) -> Void = { _ in }
    func showNotice(_ msg: String) { show(Self.noticeHUD(msg), for: 2) }

    /// "Clean up now" after a raw insert. A right-⌥ tap (`tapAccept`) runs `onAccept` if `isValid()` still holds;
    /// once invalid it just dismisses the offer.
    func showCleanupOffer(isValid: @escaping () -> Bool, onAccept: @escaping () -> Void) {
        let seconds = max(Self.outcomeSeconds, 6)
        show(Self.cleanupOfferHUD(seconds: seconds), for: seconds)
        tapAccept = { [weak self] in if isValid() { onAccept() } else { self?.hide() } }
        hidesOnTyping = true
    }

    /// What a right-⌥ tap accepts in the showing offer (vocabulary, cleanup or typed correction, #111); cleared by
    /// every other show and hide.
    private var tapAccept: (() -> Void)?
    /// What a right-⌥ double tap does while an outcome shows (#109); cleared likewise.
    private var tapUndo: (() -> Void)?
    /// Whether typing in the field hides this state (`userTyped`).
    private var hidesOnTyping = false

    /// A term learned from the user's typed fix (#86). Stays up while they type; a right-⌥ tap runs `onAccept`,
    /// otherwise it times out.
    func showTypedOffer(_ term: VocabTerm, onAccept: @escaping () -> Void) {
        let seconds = max(Self.outcomeSeconds, 6)
        show(Self.typedOfferHUD(term, seconds: seconds), for: seconds)
        tapAccept = { [weak self] in onAccept(); self?.show(Self.confirmHUD("Added “\(term.text)”"), for: 1.5) }
    }

    /// A right-⌥ tap that stood alone (#111): accepts the showing offer, if any.
    /// False when there was nothing to accept.
    @discardableResult
    func tapped() -> Bool {
        let accept = tapAccept
        (tapAccept, pick, digits) = (nil, nil, 0)
        accept?()
        return accept != nil
    }

    /// Up, or fading out.
    var isShowing: Bool { panel.isVisible }

    /// A right-⌥ double tap: undoes the showing outcome, if it has an undo.
    func doubleTapped() {
        let undo = tapUndo
        tapUndo = nil
        undo?()
    }

    /// The user started typing in the field (#86): hides an outcome or cleanup offer, whose undo would ⌘Z their
    /// typing and whose offer they have typed past. Hidden rather than redrawn without its keycaps, which would lie.
    func userTyped() {
        if hidesOnTyping { hide() }
    }

    /// How long an outcome (and its undo and offer) stays up: the "Undo window" setting, read per show.
    static var outcomeSeconds: TimeInterval { OutcomeKeys.undoWindow(.standard) }
    /// Half as long again with the hypothesis pick's differing transcripts to read (#164, `HypPick.groups`).
    static func outcomeSeconds(_ candidates: [HypCandidate]) -> TimeInterval {
        outcomeSeconds * (HypPick.groups(candidates).isEmpty ? 1 : 1.5)
    }

    /// `text`: the label; `heard`/`result`: the transcript and the text applied (#56, #184: a dictation shows the
    /// result alone, an edit quotes `heard`, its instruction, and marks what changed from `before`). `candidates`: the
    /// hypothesis pick's recognizers (#164); where their transcripts differ, a row each (`HypPick.differences`).
    /// `note`: after the label, e.g. why there's no undo.
    func showOutcome(_ text: String, heard: String? = nil, result: String? = nil, before: String? = nil, edit: Bool = false,
                     candidates: [HypCandidate] = [], note: String? = nil,
                     undo: (() async -> Bool)?, vocabularyOffer: VocabTerm?, onAccept: @escaping () -> Void) {
        let seconds = Self.outcomeSeconds(candidates), groups = HypPick.groups(candidates)
        var card = Self.outcomeHUD(text, heard: heard, result: result, before: before, edit: edit, candidates: groups,
                                   note: note, undo: undo != nil, vocabulary: vocabularyOffer?.text, strip: statusStrip(), seconds: seconds)
        card.timerStart = CACurrentMediaTime()
        show(card, for: seconds)
        Sounds.play(.done)
        // After the read time, the pill for the rest of the window (#205); longer with a diff or transcripts to read.
        let diff = edit && !(before ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if let read = OutcomeKeys.readTime(window: seconds, detailed: diff || !groups.isEmpty) {
            let g = generation
            let pill = Self.compactHUD(card, label: text, undo: undo != nil, vocabulary: vocabularyOffer != nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + read) { [weak self] in
                guard let self, self.generation == g else { return }
                self.compact(pill)
            }
        }
        // False: it couldn't be undone safely and has said so (#79).
        tapUndo = undo.map { undo in
            { [weak self] () -> Void in Task { if await undo() { self?.show(Self.confirmHUD("Undone"), for: 1) } } }
        }
        tapAccept = vocabularyOffer.map { offer in
            { [weak self] in onAccept(); self?.show(Self.confirmHUD("Added “\(offer.text)”"), for: 1.5) }
        }
        hidesOnTyping = true
    }

    func hide() {
        hideWork?.cancel()
        (tapAccept, tapUndo, hidesOnTyping, pick, digits) = (nil, nil, false, nil, 0)
        preview = nil
        fieldRead = false
        sparkles = .init()
        generation += 1
        let g = generation
        guard panel.isVisible else { return }
        NSAnimationContext.runAnimationGroup({ c in
            c.duration = 0.2
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == g else { return }
                self.panel.orderOut(nil)
            }
        })
    }

    // MARK: - States

    /// The trigger key's keycap (#245): "right ⌥" unless Settings → General picks another.
    private static var triggerCap: String { TriggerKey.current(.standard).name }

    /// Live text (#43, #184): one block, its newest words at the bottom. A dictation's cleaned text so far, the words
    /// the cleanup changed underlined, then any words heard since; what came before the sentence being spoken is
    /// grey. An edit: the instruction small on top, the planned change below ("Correct →"), old words struck through.
    static func recordingHUD(preview: String?, cleaned: LivePreview.Shown? = nil, input: String? = nil, note: String?,
                             hint: Bool = false, handsFree: String? = nil, strip: [StatusBadge]) -> HUD {
        var h = HUD(glyph: .levels, tint: .systemRed, note: note, strip: strip)
        let key = TriggerKey.current(.standard)  // #251: left ⇧ when the trigger is right ⇧
        if hint { h.keys = [(key.shiftName, "hold for raw")] }
        if let handsFree {  // #238: in place of the hold's hints
            h.note = [handsFree, note].compactMap { $0 }.joined(separator: " · ")
            h.keys = [(triggerCap, "tap to finish"), ("esc", "cancel")]
        }
        if let preview, let cleaned, let act = cleaned.act {
            (h.heard, h.heardTail) = (PreviewText.tail(preview, limit: previewLimit), true)
            (h.act, h.actTint, h.editMarks) = (act, .systemIndigo, true)
            let ns = { (r: [Range<String.Index>]) in r.map { NSRange($0, in: cleaned.text) } }
            (h.main, h.mainMarks, h.struck) = (cleaned.text, ns(cleaned.marks), ns(cleaned.struck))
            if input != preview { h.mainColor = .secondaryLabelColor }
        } else if let preview {
            var (text, marks, settled) = (preview, [NSRange](), settledLength(preview))
            if let cleaned, let input, preview.hasPrefix(input) {
                // The words heard since the cleanup ran follow its text; all of that text has settled.
                let rest = preview.dropFirst(input.count).trimmingCharacters(in: .whitespacesAndNewlines)
                text = rest.isEmpty ? cleaned.text : cleaned.text + " " + rest
                marks = cleaned.marks.map { NSRange($0, in: cleaned.text) }  // its text leads `text`
                settled = rest.isEmpty ? settledLength(cleaned.text) : cleaned.text.utf16.count
            }
            let cut = tail(text, marks)
            (h.main, h.mainMarks, h.tail) = (cut.text, cut.marks, true)
            h.settled = max(0, settled - cut.shift)
        } else {
            h.glyph = .symbol("mic")
            h.main = "Listening…"
            h.mainColor = .secondaryLabelColor
        }
        return h
    }

    /// UTF-16 length of `text` before its last sentence.
    private static func settledLength(_ text: String) -> Int {
        OutcomeText.sentences(text).last.map { text[..<$0.lowerBound].utf16.count } ?? 0
    }

    /// Characters of live text kept: well over `Capsule.maxLines` at the max width, so a cut never shortens the block.
    private static let previewLimit = 1200

    /// `PreviewText.tail` of `text`, with `ns` (ranges in `text`) moved into the cut string; `shift`: subtract it
    /// from an offset in `text` for the same place in the cut one.
    private static func tail(_ text: String, _ ns: [NSRange]) -> (text: String, marks: [NSRange], shift: Int) {
        let cut = PreviewText.tail(text, limit: previewLimit)
        guard cut != text else { return (cut, ns, 0) }
        let dropped = text.utf16.count - (cut.utf16.count - 1)  // "…" is one UTF-16 unit
        return (cut, ns.filter { $0.location >= dropped }.map { NSRange(location: $0.location - dropped + 1, length: $0.length) }, dropped - 1)
    }

    static func workingHUD(_ text: String?) -> HUD {
        guard let text, !text.isEmpty else {
            return HUD(glyph: .spinner, main: "Working…", mainColor: .secondaryLabelColor)
        }
        return HUD(glyph: .spinner, main: PreviewText.tail(text, limit: previewLimit), mainColor: .secondaryLabelColor,
                   tail: true, label: "Working…")
    }

    static func errorHUD(_ msg: String, heard: String? = nil, retry: String? = nil, fix: String? = nil) -> HUD {
        var h = HUD(glyph: .symbol("exclamationmark.triangle"), tint: .systemOrange, act: msg, label: fix)
        if let heard = heard?.trimmingCharacters(in: .whitespacesAndNewlines), !heard.isEmpty { h.heard = "“\(heard)”" }
        if let retry { (h.label, h.keys) = ("Nothing changed", [(triggerCap, retry)]) }
        return h
    }

    static func nearestHUD(_ msg: String, _ choices: [NearestChange], heard: String, seconds: TimeInterval) -> HUD {
        var h = errorHUD(msg + ".", heard: heard)
        (h.keys, h.timer) = ([(triggerCap, "tap to change it")], seconds)
        if choices.count > 1 {
            h.choices = choices.map { ($0.from, $0.to) }
            h.keys = [("1–\(choices.count)", "pick one"), (triggerCap, "tap for 1")]
        } else if let near = choices.first { h.main = "Change “\(near.from)” to “\(near.to)”?" }
        return h
    }

    static func noticeHUD(_ msg: String) -> HUD { HUD(glyph: .symbol("arrow.down.to.line"), main: msg) }

    static func confirmHUD(_ msg: String) -> HUD { HUD(glyph: .symbol("checkmark"), act: msg) }

    static func cleanupOfferHUD(seconds: TimeInterval) -> HUD {
        HUD(glyph: .symbol("sparkle"), tint: .systemGreen, act: "Model ready", keys: [(triggerCap, "tap to clean up now")],
            timer: seconds)
    }

    static func typedOfferHUD(_ term: VocabTerm, seconds: TimeInterval) -> HUD {
        HUD(glyph: .symbol("text.badge.plus"), tint: .systemGreen, heard: term.aliases.first.map { "Heard “\($0)”" },
            act: "Typed", main: term.text, keys: [(triggerCap, "tap to add to vocabulary")], timer: seconds)
    }

    /// A dictation (result, not `edit`): the result alone, the words the cleanup changed underlined, and the pick's
    /// disagreements (`candidates`, #164) in rows below. An edit (`edit`, #184): the instruction quoted on top, then the
    /// new text with the old words struck through in place when it keeps most of them, else before and after. No
    /// result: a raw insert's cleanup ("Cleaned up").
    static func outcomeHUD(_ text: String, heard: String?, result: String?, before: String? = nil, edit: Bool, candidates: [PickGroup] = [],
                           note: String? = nil, undo: Bool, vocabulary: String?, strip: [StatusBadge], seconds: TimeInterval) -> HUD {
        let r = result?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let said = heard?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var h = HUD(glyph: .symbol("checkmark"), tint: Brand.accent, label: note.map { "\(text) · \($0)" } ?? text, strip: strip)
        if r.isEmpty {
            (h.glyph, h.tint, h.act, h.label) = (.symbol("arrow.uturn.backward"), Brand.accent, text, note)
        } else if edit {
            (h.glyph, h.tint, h.editMarks) = (.symbol("pencil"), .systemIndigo, true)
            if !said.isEmpty { h.heard = "“\(said)”" }
            let old = before?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let d = WordDiff.inline(old, r)
            if old.isEmpty { h.main = r }
            else if d.mostlyKept {
                h.main = d.text
                (h.mainMarks, h.struck) = (d.added.map { NSRange($0, in: d.text) }, d.removed.map { NSRange($0, in: d.text) })
            } else { (h.before, h.main) = (old, r) }
        } else {
            h.main = r
            h.mainMarks = said.isEmpty ? [] : WordDiff.changes(said, r).added.map { NSRange($0, in: r) }
            h.rows = HypPick.differences(candidates)
            if let picked = candidates.first(where: \.picked)?.text {
                h.dotted = WordDiff.carry(h.rows.compactMap(\.span), from: picked, to: r).map { NSRange($0, in: r) }
            }
        }
        if undo { h.keys.append((triggerCap, "double-tap to undo")) }
        if let v = vocabulary { h.keys.append((triggerCap, "tap to add “\(v)” to vocabulary")) }
        if undo || vocabulary != nil { h.timer = seconds }
        return h
    }

    /// The pill an outcome shrinks to (#205): `card`'s glyph and bar, `label` and one hint (`Capsule.pill`).
    static func compactHUD(_ card: HUD, label: String, undo: Bool, vocabulary: Bool) -> HUD {
        var h = HUD(glyph: card.glyph, tint: card.tint, note: vocabulary ? "tap to add" : undo ? "\(TriggerKey.current(.standard).doubleTap) undo" : nil, label: label)
        (h.timer, h.timerStart) = (card.timer, card.timerStart)
        return h
    }

    // MARK: - Panel

    /// Shrinks the showing card into `pill` (#205), keys and hide timer unchanged. The panel's frame springs to the
    /// pill's size at its placement (bottom-centre on the anchor), so nothing outside it catches clicks; the card's
    /// content fades out early and the pill's in late. One bar, synced to the window's start like both forms' own,
    /// moves and narrows with the frame (`MorphView`), so the countdown never restarts. Reduce Motion: a crossfade.
    private func compact(_ pill: HUD) {
        guard panel.isVisible, !panel.dragging, let card = container.subviews.first, let screen = panel.screen else { return }
        let view = Capsule.pill(pill)
        let from = container.bounds.size, size = view.frame.size
        let target = place(size, on: screen)
        view.setFrameOrigin(NSPoint(x: round((from.width - size.width) / 2), y: 0))
        view.autoresizingMask = [.minXMargin, .maxXMargin, .maxYMargin]
        container.addSubview(view)
        let g = generation
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let fade = CATransition()
            fade.duration = 0.25
            container.layer?.add(fade, forKey: "fade")
            card.removeFromSuperview()
            panel.setFrame(target, display: true)
            radius(size.height / 2)
            panel.invalidateShadow()
            return
        }
        let ownBar = view.subviews.first { $0.identifier == Capsule.timerID }
        var moving: NSView?
        if let t = pill.timer, let bar = card.subviews.first(where: { $0.identifier == Capsule.timerID }) {
            bar.isHidden = true
            ownBar?.isHidden = true
            let m = Capsule.timerBar(NSRect(x: 14, y: 0, width: from.width - 28, height: 2), pill.tint, seconds: t, start: pill.timerStart)
            container.addSubview(m)
            moving = m
        }
        view.alphaValue = 0
        container.morph = (from, size, { [weak self] p in
            guard let self else { return }
            let x = 14 + (Capsule.pillBarInset - 14) * p
            moving?.frame = NSRect(x: x, y: Capsule.pillBarBottom * p, width: max(0, self.container.bounds.width - 2 * x), height: 2)
            self.radius(Capsule.radius + (size.height / 2 - Capsule.radius) * p)
        })
        NSAnimationContext.runAnimationGroup { c in
            c.duration = 0.12
            card.animator().alphaValue = 0
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            NSAnimationContext.runAnimationGroup { c in
                c.duration = 0.18
                view.animator().alphaValue = 1
            }
        }
        NSAnimationContext.runAnimationGroup({ c in
            c.duration = 0.3
            c.timingFunction = CAMediaTimingFunction(controlPoints: 0.3, 1.2, 0.55, 1)  // a light spring's overshoot
            panel.animator().setFrame(target, display: true)
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == g else { return }
                self.container.morph = nil
                card.removeFromSuperview()
                moving?.removeFromSuperview()
                ownBar?.isHidden = false
                view.alphaValue = 1
                self.radius(size.height / 2)
                self.panel.invalidateShadow()
            }
        })
    }

    private func show(_ hud: HUD, for seconds: TimeInterval?) {
        hideWork?.cancel()
        (tapAccept, tapUndo, hidesOnTyping, pick, digits) = (nil, nil, false, nil, 0)
        generation += 1
        let view = Capsule.view(hud)
        let size = view.frame.size
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
                ?? NSScreen.main ?? NSScreen.screens.first else { return }
        if !fieldRead {
            fieldRead = true
            field = TextIO.focusedRect().map { OverlayPlacement.appKit($0, primaryHeight: NSScreen.screens[0].frame.maxY) }
        }
        // Mid-drag, follow the drag (bottom-centre under the mouse) instead of the placement.
        let target = panel.dragging
            ? NSRect(x: round(panel.frame.midX - size.width / 2), y: panel.frame.minY, width: size.width, height: size.height)
            : place(size, on: screen)
        let appearing = !panel.isVisible
        // Bottom-anchored and centred, so it stays put while the panel animates to the new size.
        let old = appearing ? size : container.bounds.size
        view.setFrameOrigin(NSPoint(x: round((old.width - size.width) / 2), y: 0))
        view.autoresizingMask = [.minXMargin, .maxXMargin, .maxYMargin]
        container.morph = nil
        container.subviews.forEach { $0.removeFromSuperview() }
        container.addSubview(view)
        radius(Capsule.radius)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if appearing {
            panel.setFrame(target.offsetBy(dx: 0, dy: reduceMotion ? 0 : -6), display: true)
            panel.alphaValue = 0
            panel.orderFrontRegardless()
        } else {
            let fade = CATransition()
            fade.duration = 0.18
            container.layer?.add(fade, forKey: "fade")
        }
        NSAnimationContext.runAnimationGroup({ c in
            c.duration = panel.dragging ? 0 : appearing ? 0.22 : 0.18
            c.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)
            panel.animator().setFrame(target, display: true)
            panel.animator().alphaValue = 1
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated { self?.panel.invalidateShadow() }
        })
        guard let seconds else { return }
        let work = DispatchWorkItem { [weak self] in self?.hide() }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }
}

/// What the capsule shows: a tinted glyph tile, then the heard line, the main line and a footer.
struct HUD {
    enum Glyph { case symbol(String), levels, spinner }
    var glyph: Glyph
    /// `.secondaryLabelColor` means neutral: a grey tile (working, notices, confirmations).
    var tint: NSColor = .secondaryLabelColor
    /// Small, above the rest: an edit's instruction, a typed fix's alias.
    var heard: String?
    /// Live preview (#43): `heard` kept to its end like `tail`.
    var heardTail = false
    /// An edit that changed most words (#184): its old text, small, above `main`, which is then labelled "After".
    var before: String?
    /// The action verb in the tint (or `actTint`), in front of `main` ("Correct →" Todoist).
    var act: String?
    var actTint: NSColor?
    var main = ""
    /// Words of `main` the cleanup changed, underlined (#43); with `editMarks`, an edit's new words, highlighted (#184).
    var mainMarks: [NSRange] = []
    var editMarks = false
    /// An edit's old words in `main`, struck through (#184).
    var struck: [NSRange] = []
    /// Words of `main` the speech models heard differently (`rows`), dotted (#184).
    var dotted: [NSRange] = []
    /// UTF-16 length of `main`'s start that has settled, in grey (live text, #184).
    var settled = 0
    /// The hypothesis pick's disagreements (#164, #184), a row each below `main`.
    var rows: [PickDiff] = []
    /// The changes to pick from with the number keys, a row each below `main`.
    var choices: [(from: String, to: String)] = []
    /// Of `mainMarks`, those whose shimmer is due, and when it starts (`CACurrentMediaTime`, `LivePreview.Sparkles`).
    var sparkles: [(range: NSRange, start: Double)] = []
    var mainColor: NSColor = .labelColor
    /// Live preview: wrapped up to `Capsule.maxLines`, newest words at the bottom, the top fades (#82). Otherwise
    /// whole sentences are left out to the same cap (`OutcomeText.fold`), or the text is cut in the middle (`fit`).
    var tail = false
    /// Footer text in the tint ("raw — model loading").
    var note: String?
    var label: String?
    var keys: [(cap: String, text: String)] = []
    var strip: [StatusBadge] = []
    /// The undo/accept window: a bar along the bottom edge drains over it.
    var timer: TimeInterval?
    /// When the window started (`CACurrentMediaTime`), so the card's bar and the pill's show the same progress
    /// (#205); nil: when shown.
    var timerStart: Double?
}

/// Lays out a `HUD` as a fixed-size view (frames, not constraints, so the panel size is known up front).
@MainActor
enum Capsule {
    static let radius: CGFloat = 16
    static let maxWidth: CGFloat = 640
    /// Insets: 10 left, 28 glyph, 10 gap, body, 14 right.
    private static let bodyX: CGFloat = 48, maxBody = maxWidth - bodyX - 14
    /// An edit's diff (#184): added words blue, removed ones red and struck through, so the strike carries it without
    /// colour; the speech models' other hearings orange. Each a text and a fill, for light and dark.
    private static func shade(_ light: UInt32, _ dark: UInt32) -> NSColor {
        func rgb(_ c: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat(c >> 16 & 0xFF) / 255, green: CGFloat(c >> 8 & 0xFF) / 255, blue: CGFloat(c & 0xFF) / 255, alpha: 1)
        }
        return NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .aqua ? rgb(light) : rgb(dark) }
    }
    private static let insertedText = shade(0x0753A8, 0xA8D1FF), insertedFill = shade(0xDCE8FC, 0x1D3A5C)
    private static let removedText = shade(0x9F1F14, 0xFFA39C), removedFill = shade(0xFDE3E1, 0x4D2422)
    private static let otherText = shade(0x8A3B00, 0xFFC266), otherFill = shade(0xFCE7D2, 0x4A3316)

    static func view(_ hud: HUD) -> NSView {
        let root = Flipped()
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        var y: CGFloat = 15, bodyW: CGFloat = 0
        var placed: [(NSView, CGSize)] = []
        var hairline: NSView?
        func place(_ p: (NSView, CGSize), gap: CGFloat = 3) {
            let (v, size) = p
            if !placed.isEmpty { y += gap }
            v.frame = NSRect(origin: NSPoint(x: bodyX, y: y), size: size)
            root.addSubview(v)
            placed.append((v, size))
            y += size.height
            bodyW = max(bodyW, size.width)
        }

        if let h = hud.heard {
            let heard = { (t: String) in attr(t, 11.5, .regular, .secondaryLabelColor) }
            place(hud.heardTail ? block(heard(h), lines: 3) : fitted(h, heard, lines: 3))
        }
        if let b = hud.before {
            place(fitted(b, { tagged("Before", attr($0, 12.5, .regular, .secondaryLabelColor), .secondaryLabelColor) }, lines: 3))
        }
        // `main`'s text with its marks; they index the whole text, so they're dropped once `fitted` cuts it.
        func body(_ s: String) -> NSMutableAttributedString {
            let b = NSMutableAttributedString(attributedString: attr(s, 14, .medium, hud.mainColor, spacing: 3))
            guard s == hud.main else { return b }
            let len = b.length
            func add(_ r: NSRange, _ a: [NSAttributedString.Key: Any]) { if NSMaxRange(r) <= len { b.addAttributes(a, range: r) } }
            if hud.settled > 0 { add(NSRange(location: 0, length: min(hud.settled, len)), [.foregroundColor: NSColor.secondaryLabelColor]) }
            for r in hud.mainMarks {
                add(r, hud.editMarks ? [.backgroundColor: insertedFill, .foregroundColor: insertedText]
                    : [.underlineStyle: NSUnderlineStyle.single.rawValue, .underlineColor: Brand.accent,
                       .foregroundColor: hud.mainColor == .labelColor ? Brand.accent : hud.mainColor])
            }
            for r in hud.struck {
                add(r, [.strikethroughStyle: NSUnderlineStyle.single.rawValue, .strikethroughColor: removedText,
                        .foregroundColor: removedText, .backgroundColor: removedFill])
            }
            for r in hud.dotted {
                add(r, [.underlineStyle: NSUnderlineStyle.single.union(.patternDot).rawValue, .underlineColor: NSColor.secondaryLabelColor])
            }
            return b
        }
        // The verb (or "After") in front of the text.
        func main(_ b: NSAttributedString) -> NSAttributedString {
            if hud.before != nil { return tagged("After", b, hud.tint) }
            guard let a = hud.act else { return b }
            let m = NSMutableAttributedString(attributedString: attr(a, 14, .semibold, hud.actTint ?? hud.tint, spacing: 3))
            if b.length > 0 { m.append(attr(" ", 14, .medium, hud.mainColor, spacing: 3)); m.append(b) }
            return m
        }
        let full = main(body(hud.main))
        let text: (NSView, CGSize)
        if hud.tail { text = block(full) } else {
            let limit = cap(full), whole = wrapping(full)
            // Over the cap: whole sentences left out (#184), an edit's changed ones kept, else the middle cut.
            let marked = hud.editMarks ? (hud.struck + hud.mainMarks).compactMap { Range($0, in: hud.main) } : []
            let parts = { (pieces: [Range<String.Index>?]) -> NSAttributedString in
                let all = body(hud.main), out = NSMutableAttributedString()
                for (i, p) in pieces.enumerated() {
                    if i > 0 { out.append(attr(" ", 14, .medium, hud.mainColor, spacing: 3)) }
                    out.append(p.map { all.attributedSubstring(from: NSRange($0, in: hud.main)) } ?? attr("···", 14, .medium, .tertiaryLabelColor, spacing: 3))
                }
                return main(out)
            }
            if whole.1.height <= limit { text = whole }
            else if let pieces = OutcomeText.fold(hud.main, keeping: marked, fits: { wrapping(parts($0)).1.height <= limit }) {
                text = wrapping(parts(pieces))
            } else if !marked.isEmpty {
                // ponytail: the end of a too-long edit, faded at the top, rather than a cut that loses the marks.
                text = block(full)
            } else { text = fitted(hud.main) { main(body($0)) } }
        }
        place(text)
        // The speech models' disagreements under a hairline, at most 4 rows.
        if !hud.rows.isEmpty {
            y += 6
            let line = Box(NSRect(x: bodyX, y: y, width: 0, height: 0.5), .separatorColor, radius: 0)
            root.addSubview(line)
            hairline = line
            y += 3
            let shown = hud.rows.count > 4 ? Array(hud.rows.prefix(3)) : hud.rows
            for (i, r) in shown.enumerated() { place(wrapping(row(r)), gap: i == 0 ? 2 : 3) }
            if shown.count < hud.rows.count {
                place(wrapping(attr("+\(hud.rows.count - shown.count) more", 11.5, .regular, .secondaryLabelColor)))
            }
        }
        for (i, c) in hud.choices.enumerated() {
            let line = NSMutableAttributedString(attributedString: attr("\(i + 1)   ", 13, .semibold, hud.tint))
            line.append(attr(c.from + " → ", 13, .regular, .secondaryLabelColor))
            line.append(attr(c.to, 13, .medium, .labelColor))
            place(wrapping(line), gap: i == 0 ? 6 : 4)
        }
        // Only over the whole text: a cut one has no marks.
        if !reduceMotion, !hud.sparkles.isEmpty,
           ((text.0 as? TailText)?.text.string ?? (text.0 as? NSTextField)?.stringValue) == full.string {
            // Both lay the text out 2 pt in, `TailText` bottom-anchored.
            let w = text.1.width - 4
            let h = ceil(full.boundingRect(with: CGSize(width: w, height: .greatestFiniteMagnitude), options: .usesLineFragmentOrigin).height)
            let origin = CGPoint(x: text.0.frame.minX + 2, y: text.0.frame.minY + (text.0 is TailText ? text.1.height - h : 0))
            let at = full.length - hud.main.utf16.count
            let storage = NSTextStorage(attributedString: full), layout = NSLayoutManager()
            let box = NSTextContainer(size: CGSize(width: w, height: .greatestFiniteMagnitude))
            box.lineFragmentPadding = 0
            layout.addTextContainer(box)
            storage.addLayoutManager(layout)
            for (r, start) in hud.sparkles {
                let r = NSRange(location: r.location + at, length: r.length)
                layout.enumerateEnclosingRects(forGlyphRange: layout.glyphRange(forCharacterRange: r, actualCharacterRange: nil),
                                               withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: box) { rect, _ in
                    let frame = rect.offsetBy(dx: origin.x, dy: origin.y)
                    // Clipped (faded) off the top of `TailText`.
                    guard frame.minY >= text.0.frame.minY else { return }
                    root.addSubview(Glint(full, r, frame: frame, text: NSRect(x: origin.x - frame.minX, y: origin.y - frame.minY,
                                                                               width: w, height: h), start: start))
                }
            }
        }

        // Footer: label (or note) on the left, a flexible space, then keycaps and the status strip.
        var right: [(NSView, CGSize)] = hud.keys.map(keycap)
        right += hud.strip.compactMap(badge)
        let leftText = hud.label.map { attr($0, 11, .regular, .secondaryLabelColor) }
            ?? hud.note.map { attr($0, 11, .regular, hud.tint) }
        if leftText != nil || !right.isEmpty {
            // 12 between items, 7 between strip symbols.
            let gaps: [CGFloat] = right.indices.map { i in
                i == 0 ? 0 : right[i].0 is NSImageView && right[i - 1].0 is NSImageView ? 7 : 12
            }
            let rightW = zip(right, gaps).reduce(0) { $0 + $1.0.1.width + $1.1 }
            let left = leftText.map { s -> NSTextField in
                let f = NSTextField(labelWithAttributedString: s)
                f.lineBreakMode = .byTruncatingTail
                return f
            }
            let leftNat = left.map { ceil($0.fittingSize.width) } ?? 0
            let spacer: CGFloat = left != nil && !right.isEmpty ? 12 : 0
            let footW = min(max(bodyW, leftNat + spacer + rightW), maxBody)
            bodyW = footW
            let row = Flipped()
            let h: CGFloat = 18
            if let left {
                left.frame = NSRect(x: 0, y: (h - left.fittingSize.height) / 2,
                                    width: min(leftNat, footW - spacer - rightW), height: left.fittingSize.height)
                row.addSubview(left)
            }
            var x = footW - rightW
            for ((v, s), g) in zip(right, gaps) {
                x += g
                v.frame = NSRect(x: x, y: (h - s.height) / 2, width: s.width, height: s.height)
                row.addSubview(v)
                x += s.width
            }
            place((row, CGSize(width: footW, height: h)), gap: 6)
        }

        hairline?.frame.size.width = bodyW
        let width = max(160, bodyX + bodyW + 14)
        let height = max(48, y + 10)
        root.frame = NSRect(x: 0, y: 0, width: width, height: height)

        root.addSubview(tile(hud, NSRect(x: 10, y: 10, width: 28, height: 28)))

        // Undo-window bar: drains left to right over the window; static with Reduce Motion.
        if let t = hud.timer {
            root.addSubview(timerBar(NSRect(x: 14, y: height - 2, width: width - 28, height: 2), hud.tint, seconds: t, start: hud.timerStart))
        }
        return root
    }

    /// Marks the undo-window bar in a capsule or pill, for the shrink between them (`Overlay.compact`).
    static let timerID = NSUserInterfaceItemIdentifier("timer")

    /// The undo-window bar, drained as far as `start` (now, without it) puts it; static with Reduce Motion.
    static func timerBar(_ frame: NSRect, _ tint: NSColor, seconds: TimeInterval, start: Double?) -> NSView {
        let bar = Box(frame, tint.withAlphaComponent(0.55), radius: 1)
        bar.identifier = timerID
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let a = CABasicAnimation(keyPath: "transform.scale.x")
            (a.fromValue, a.toValue, a.duration) = (1, 0, seconds)
            a.timingFunction = CAMediaTimingFunction(name: .linear)
            a.fillMode = .forwards
            a.isRemovedOnCompletion = false
            bar.animation = a
            bar.start = start
        }
        return bar
    }

    static let pillHeight: CGFloat = 46, pillBarInset: CGFloat = 18, pillBarBottom: CGFloat = 5

    /// The compact pill an outcome shrinks to (#205), `pillHeight` tall and fully rounded: `hud`'s glyph in a small
    /// tile, its `label`, its `note` as the one hint, and its bar `pillBarBottom` above the bottom edge.
    static func pill(_ hud: HUD) -> NSView {
        let root = Flipped()
        root.addSubview(tile(hud, NSRect(x: 10, y: 7, width: 26, height: 26)))
        var x: CGFloat = 46
        func text(_ s: NSAttributedString, gap: CGFloat, max: CGFloat) {
            let f = NSTextField(labelWithAttributedString: s)
            f.lineBreakMode = .byTruncatingTail
            let fit = f.fittingSize
            x += gap
            f.frame = NSRect(x: x, y: round(20 - fit.height / 2), width: min(ceil(fit.width), max), height: fit.height)
            root.addSubview(f)
            x += f.frame.width
        }
        text(attr(hud.label ?? "", 13.5, .semibold, .labelColor), gap: 0, max: 220)
        if let hint = hud.note { text(attr(hint, 12, .regular, .secondaryLabelColor), gap: 8, max: 120) }
        let width = x + 16
        root.frame = NSRect(x: 0, y: 0, width: width, height: pillHeight)
        if let t = hud.timer {
            root.addSubview(timerBar(NSRect(x: pillBarInset, y: pillHeight - pillBarBottom - 2, width: width - 2 * pillBarInset, height: 2),
                                     hud.tint, seconds: t, start: hud.timerStart))
        }
        return root
    }

    /// The tinted glyph tile; `.levels` and `.spinner` are laid out for 28 pt.
    private static func tile(_ hud: HUD, _ frame: NSRect) -> NSView {
        let side = frame.width
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let neutral = hud.tint == .secondaryLabelColor
        let tile = Box(frame, neutral ? .quaternaryLabelColor : hud.tint.withAlphaComponent(0.14), radius: 8)
        switch hud.glyph {
        case .symbol(let name):
            let config = NSImage.SymbolConfiguration(pointSize: side / 2, weight: .semibold)
            if let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config) {
                let v = NSImageView(image: img)
                v.contentTintColor = hud.tint
                v.frame = NSRect(x: (side - img.size.width) / 2, y: (side - img.size.height) / 2,
                                 width: img.size.width, height: img.size.height)
                tile.addSubview(v)
            }
        case .levels:
            for i in 0..<3 {
                let bar = Box(NSRect(x: 8.25 + CGFloat(i) * 4.5, y: 7, width: 2.5, height: 14), hud.tint, radius: 1.25)
                if !reduceMotion {
                    let a = CAKeyframeAnimation(keyPath: "transform")
                    a.values = [0.35, 1, 0.35].map { s in
                        NSValue(caTransform3D: CATransform3DConcat(CATransform3DMakeScale(1, s, 1),
                                                                   CATransform3DMakeTranslation(0, 14 * (1 - s) / 2, 0)))
                    }
                    a.duration = 0.9
                    a.repeatCount = .infinity
                    a.timeOffset = 0.3 * Double(i)
                    a.timingFunctions = [CAMediaTimingFunction(name: .easeInEaseOut), CAMediaTimingFunction(name: .easeInEaseOut)]
                    bar.animation = a
                }
                tile.addSubview(bar)
            }
        case .spinner:
            let s = NSProgressIndicator(frame: NSRect(x: 6, y: 6, width: 16, height: 16))
            s.style = .spinning
            s.controlSize = .small
            s.isDisplayedWhenStopped = true
            if !reduceMotion { s.startAnimation(nil) }
            tile.addSubview(s)
        }
        return tile
    }

    /// `text` after a small `tag` ("Before", "After") in `color`.
    private static func tagged(_ tag: String, _ text: NSAttributedString, _ color: NSColor) -> NSAttributedString {
        let s = NSMutableAttributedString(attributedString: attr(tag + "  ", 11, .semibold, color))
        s.append(text)
        return s
    }

    /// A `HypPick.differences` row: "…ping the  sync v3, Ultra   sink v2   channel…", the picked words first, in blue.
    private static func row(_ r: PickDiff) -> NSAttributedString {
        let s = NSMutableAttributedString()
        if !r.before.isEmpty { s.append(attr(r.before + "  ", 12, .regular, .secondaryLabelColor)) }
        for (i, v) in r.variants.enumerated() {
            if i > 0 { s.append(attr("    ", 12, .regular, .secondaryLabelColor)) }
            let words = NSMutableAttributedString(attributedString: attr(v.text.isEmpty ? "—" : v.text, 12, .semibold, v.picked ? insertedText : otherText))
            words.addAttribute(.backgroundColor, value: v.picked ? insertedFill : otherFill, range: NSRange(location: 0, length: words.length))
            s.append(words)
            s.append(attr(" " + (v.picked ? "✓ " : "") + v.label, 11, .regular, .secondaryLabelColor))
        }
        if !r.after.isEmpty { s.append(attr("    " + r.after, 12, .regular, .tertiaryLabelColor)) }
        return s
    }

    private static func attr(_ s: String, _ size: CGFloat, _ weight: NSFont.Weight, _ color: NSColor, spacing: CGFloat = 1.5) -> NSAttributedString {
        let p = NSMutableParagraphStyle()
        p.lineSpacing = spacing
        return NSAttributedString(string: s, attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color, .paragraphStyle: p])
    }

    /// Wrapped text keeping its end in view, at most `maxLines` tall (`TailText`, #82). The height follows the line
    /// count, so it only changes when a line is added, not on every partial.
    private static func block(_ s: NSAttributedString, lines: Int = maxLines) -> (NSView, CGSize) {
        let fit = s.boundingRect(with: CGSize(width: maxBody - 4, height: .greatestFiniteMagnitude), options: .usesLineFragmentOrigin)
        return (TailText(s), CGSize(width: min(ceil(fit.width) + 4, maxBody), height: min(ceil(fit.height), cap(s, lines: lines))))
    }

    /// `text` built by `build`, wrapped, cut in the middle to `maxLines` so its start and end stay readable (#82).
    private static func fitted(_ text: String, _ build: (String) -> NSAttributedString, lines: Int = maxLines) -> (NSView, CGSize) {
        let limit = cap(build(text), lines: lines)
        return wrapping(build(OutcomeText.fit(text) { wrapping(build($0)).1.height <= limit }))
    }

    /// 8 since #184: one block of text instead of a heard line and a result of 4 each.
    static let maxLines = 8

    /// Height of `count` lines in `s`'s font and paragraph style.
    private static func cap(_ s: NSAttributedString, lines count: Int = maxLines) -> CGFloat {
        let style = s.length > 0 ? s.attributes(at: s.length - 1, effectiveRange: nil) : [:]
        let lines = NSAttributedString(string: Array(repeating: "X", count: count).joined(separator: "\n"), attributes: style)
        return ceil(lines.boundingRect(with: CGSize(width: maxBody, height: .greatestFiniteMagnitude), options: .usesLineFragmentOrigin).height)
    }

    private static func wrapping(_ s: NSAttributedString) -> (NSView, CGSize) {
        let f = NSTextField(wrappingLabelWithString: "")
        f.attributedStringValue = s
        f.isSelectable = false
        let fit = f.cell!.cellSize(forBounds: NSRect(x: 0, y: 0, width: maxBody, height: .greatestFiniteMagnitude))
        let size = CGSize(width: ceil(min(fit.width, maxBody)), height: ceil(fit.height))
        f.preferredMaxLayoutWidth = size.width
        return (f, size)
    }

    /// "right ⌥ double-tap to undo": a small rounded key, then what it does.
    private static func keycap(_ key: (cap: String, text: String)) -> (NSView, CGSize) {
        let cap = NSTextField(labelWithAttributedString: attr(key.cap, 10.5, .semibold, .labelColor))
        let capFit = cap.fittingSize
        let keyW = max(18, ceil(capFit.width) + 6), keyH: CGFloat = 17
        let box = Box(NSRect(x: 0, y: 0, width: keyW, height: keyH), .quaternaryLabelColor, radius: 5)
        cap.frame = NSRect(x: (keyW - capFit.width) / 2, y: (keyH - capFit.height) / 2, width: capFit.width, height: capFit.height)
        box.addSubview(cap)
        let text = NSTextField(labelWithAttributedString: attr(key.text, 11, .regular, .secondaryLabelColor))
        let textFit = text.fittingSize
        let row = Flipped()
        row.addSubview(box)
        text.frame = NSRect(x: keyW + 5, y: (keyH - textFit.height) / 2, width: ceil(textFit.width), height: textFit.height)
        row.addSubview(text)
        return (row, CGSize(width: keyW + 5 + ceil(textFit.width), height: keyH))
    }

    /// A muted ~11 pt SF Symbol with an accessibility label. No tooltips: PopTalk never activates, so they wouldn't show.
    private static func badge(_ b: StatusBadge) -> (NSView, CGSize)? {
        guard let img = NSImage(systemSymbolName: b.symbol, accessibilityDescription: b.help)?
                .withSymbolConfiguration(.init(pointSize: 11, weight: .regular)) else { return nil }
        let v = NSImageView(image: img)
        v.contentTintColor = .tertiaryLabelColor
        v.setAccessibilityLabel(b.help)
        return (v, img.size)
    }
}

/// The panel's content view. While the card shrinks into the pill (#205), `morph` gets the progress (0 at the card's
/// size, 1 at the pill's) at each step of the panel's frame animation, so what follows it moves in step.
private final class MorphView: NSView {
    var morph: (from: CGSize, to: CGSize, step: (CGFloat) -> Void)?
    override func resizeSubviews(withOldSize old: NSSize) {
        super.resizeSubviews(withOldSize: old)
        guard let m = morph else { return }
        let dw = m.to.width - m.from.width, dh = m.to.height - m.from.height
        let p = abs(dw) >= abs(dh) ? (bounds.width - m.from.width) / dw : (bounds.height - m.from.height) / dh
        m.step(p.isFinite ? min(max(p, 0), 1) : 1)
    }
}

/// Dragged by hand with left-drag, reset with right-click. Borderless and non-activating, so it never becomes key or
/// activates PopTalk: the target app keeps focus.
private final class DragPanel: NSPanel {
    var onDrop: () -> Void = {}
    var onReset: () -> Void = {}
    private(set) var dragging = false
    /// The mouse relative to the bottom-centre at mouse-down, so a size change mid-drag stays under the mouse.
    private var grab: NSPoint?

    override func sendEvent(_ e: NSEvent) {
        let m = NSEvent.mouseLocation
        switch e.type {
        case .leftMouseDown: grab = NSPoint(x: m.x - frame.midX, y: m.y - frame.minY)
        case .leftMouseDragged:
            guard let grab else { break }
            dragging = true
            setFrameOrigin(NSPoint(x: round(m.x - grab.x - frame.width / 2), y: round(m.y - grab.y)))
        case .leftMouseUp:
            if dragging { onDrop() }
            (dragging, grab) = (false, nil)
        case .rightMouseDown: onReset()
        default: super.sendEvent(e)
        }
    }
}

private final class Flipped: NSView {
    override var isFlipped: Bool { true }
}

/// A rounded fill in a dynamic colour, drawn (not a layer colour) so it follows light and dark.
/// `animation` starts once the view is on screen.
private final class Box: NSView {
    let color: NSColor, radius: CGFloat
    var animation: CAAnimation?
    /// When `animation` began (`CACurrentMediaTime`); nil: when on screen.
    var start: Double?

    init(_ frame: NSRect, _ color: NSColor, radius: CGFloat) {
        self.color = color
        self.radius = radius
        super.init(frame: frame)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        color.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
    }
    override func viewDidMoveToWindow() {
        guard window != nil, let animation else { return }
        wantsLayer = true
        if let start, let layer { animation.beginTime = layer.convertTime(start, from: nil) }
        layer?.add(animation, forKey: "motion")
    }
}

/// A light band sweeping once across one corrected word (`LivePreview.Sparkles`): the word's glyphs drawn white,
/// shown only through a moving gradient mask, so the light runs through the letters.
private final class Glint: NSView {
    let glyphs: NSAttributedString, textRect: NSRect, start: Double

    /// `frame`: the word's line rect; `text`: where the whole of `s` is drawn, in the glint's coordinates.
    init(_ s: NSAttributedString, _ range: NSRange, frame: NSRect, text: NSRect, start: Double) {
        let g = NSMutableAttributedString(attributedString: s)
        let all = NSRange(location: 0, length: g.length)
        for k in [NSAttributedString.Key.underlineStyle, .strikethroughStyle, .backgroundColor] { g.removeAttribute(k, range: all) }
        g.addAttribute(.foregroundColor, value: NSColor.clear, range: all)
        g.addAttribute(.foregroundColor, value: NSColor.white.withAlphaComponent(0.5), range: range)
        (glyphs, textRect, self.start) = (g, text, start)
        super.init(frame: frame)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) { glyphs.draw(with: textRect, options: .usesLineFragmentOrigin) }
    override func viewDidMoveToWindow() {
        guard window != nil else { return }
        wantsLayer = true
        // Full height and moved only along x, so the mask needs no flip.
        let band = CAGradientLayer(), w = max(14, bounds.width * 0.35)
        band.colors = [NSColor.clear, .white, .clear].map(\.cgColor)
        (band.startPoint, band.endPoint) = (CGPoint(x: 0, y: 0.5), CGPoint(x: 1, y: 0.5))
        band.frame = CGRect(x: bounds.width, y: 0, width: w, height: bounds.height)  // at rest: past the word
        layer?.mask = band
        let a = CABasicAnimation(keyPath: "position.x")
        (a.fromValue, a.toValue) = (-w / 2, bounds.width + w / 2)
        a.duration = LivePreview.Sparkles.duration
        a.beginTime = band.convertTime(start, from: nil)
        a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        band.add(a, forKey: "sweep")
    }
}

/// Wrapped text that keeps its end in view: when too tall, it's bottom-anchored and the top fades out (#82).
private final class TailText: NSView {
    let text: NSAttributedString
    init(_ text: NSAttributedString) {
        self.text = text
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(text.string)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        // 2 pt in from each side, like an NSTextField's text.
        let w = bounds.width - 4
        let h = ceil(text.boundingRect(with: CGSize(width: w, height: .greatestFiniteMagnitude), options: .usesLineFragmentOrigin).height)
        let r = NSRect(x: 2, y: bounds.height - h, width: w, height: h)
        guard h > bounds.height, let ctx = NSGraphicsContext.current?.cgContext else {
            return text.draw(with: r, options: .usesLineFragmentOrigin)
        }
        ctx.clip(to: bounds)
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        text.draw(with: r, options: .usesLineFragmentOrigin)
        let fade: CGFloat = 14
        let g = CGGradient(colorsSpace: nil, colors: [NSColor.black.cgColor, NSColor.black.withAlphaComponent(0).cgColor] as CFArray,
                           locations: [0, 1])!
        ctx.setBlendMode(.destinationOut)
        ctx.drawLinearGradient(g, start: .zero, end: CGPoint(x: 0, y: fade), options: [])
        ctx.endTransparencyLayer()
    }
}

/// The pre-macOS 26 material, with a hairline border that follows light and dark.
private final class Material: NSVisualEffectView {
    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        wantsLayer = true
        layer?.cornerRadius = Capsule.radius
        layer?.masksToBounds = true
        layer?.borderWidth = 0.5
        viewDidChangeEffectiveAppearance()
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance { layer?.borderColor = NSColor.separatorColor.cgColor }
    }
}
