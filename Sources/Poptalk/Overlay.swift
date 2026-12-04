import AppKit
import PoptalkCore

/// Small non-activating HUD at the bottom of the screen ("glyph capsule", #63). While an outcome is shown,
/// a right-⌥ double tap undoes it (#109) and a tap accepts a vocabulary or cleanup offer (#111). It catches no keys.
/// It moves off the focused field, and can be dragged elsewhere (remembered per display; right-click resets, #78).
@MainActor
final class Overlay {
    private let panel: DragPanel
    /// Holds the current `Capsule` view, inside the glass (macOS 26+) or the HUD material.
    private let container = NSView()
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
        } else {
            let blur = Material(frame: container.frame)
            blur.material = .hudWindow
            blur.state = .active
            blur.addSubview(container)
            panel.contentView = blur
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

    /// `raw` (#131): the Shift hint or cue, if any.
    func showRecording(note: String? = nil, raw: LivePreview.RawCue = .none) {
        self.note = raw == .cue ? LivePreview.rawNote(note) : note
        rawHint = raw == .hint
        preview = nil
        fieldRead = false  // a new press
        sparkles = .init()
        show(Self.recordingHUD(preview: nil, note: self.note, hint: rawHint, strip: statusStrip()), for: nil)
    }
    /// Shift seen mid-hold (#131): the cue replaces the hint from now on, redrawn now rather than at the next partial.
    func showRaw() {
        (note, rawHint) = (LivePreview.rawNote(note), false)
        if let preview { showPreview(preview) } else { show(Self.recordingHUD(preview: nil, note: note, strip: statusStrip()), for: nil) }
    }
    /// Provisional live transcript; long text keeps its tail so the latest words stay visible. `cleaned` (#43): the
    /// latest speculative result, run on `input`; stale (greyed) once the transcript has moved on from it.
    func showPreview(_ text: String, cleaned: LivePreview.Shown? = nil, input: String? = nil) {
        preview = text
        var h = Self.recordingHUD(preview: text, cleaned: cleaned, input: input, note: note, hint: rawHint, strip: statusStrip())
        h.sparkles = sparkles.sweeping(h.mainMarks, in: h.main, now: CACurrentMediaTime())
        show(h, for: nil)
    }
    /// `heard`: the final transcript; without it, the last preview (once) stays up above a small "Working…".
    func showWorking(heard: String? = nil) {
        defer { preview = nil }
        show(Self.workingHUD(heard ?? preview), for: nil)
    }
    func showError(_ msg: String) { show(Self.errorHUD(msg), for: 3) }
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
    func tapped() {
        let accept = tapAccept
        tapAccept = nil
        accept?()
    }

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

    /// `heard`/`result`: the transcript and the text applied, shown above the label (#56); `edit` puts the label
    /// in front of the result as its action. `candidates`: the hypothesis pick's recognizers (#164); when their
    /// transcripts differ, a line each replaces `heard`.
    func showOutcome(_ text: String, heard: String? = nil, result: String? = nil, edit: Bool = false, candidates: [HypCandidate] = [],
                     undo: (() async -> Bool)?, vocabularyOffer: VocabTerm?, onAccept: @escaping () -> Void) {
        let seconds = Self.outcomeSeconds(candidates)
        show(Self.outcomeHUD(text, heard: heard, result: result, edit: edit, candidates: HypPick.groups(candidates), undo: undo != nil,
                             vocabulary: vocabularyOffer?.text, strip: statusStrip(), seconds: seconds),
             for: seconds)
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
        (tapAccept, tapUndo, hidesOnTyping) = (nil, nil, false)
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

    /// With a cleaned preview (#43): the raw transcript small on top, words the cleanup dropped struck through; the
    /// cleaned text below, the words it changed underlined in the accent colour (an edit: "Correct →" Todoist).
    static func recordingHUD(preview: String?, cleaned: LivePreview.Shown? = nil, input: String? = nil, note: String?,
                             hint: Bool = false, strip: [StatusBadge]) -> HUD {
        var h = HUD(glyph: .levels, tint: .systemRed, note: note, strip: strip)
        if hint { h.keys = [("⇧", "hold for raw")] }
        if let preview, let cleaned {
            let stale = input != preview
            // Marks index `input`, which is `preview` when not stale.
            (h.heard, h.heardMarks) = stale ? tail(preview, []) : tail(input!, cleaned.rawMarks)
            h.heardTail = true
            h.act = cleaned.act
            h.actTint = .systemIndigo
            if cleaned.act == nil {
                (h.main, h.mainMarks) = tail(cleaned.text, cleaned.marks)
                h.tail = true
            } else {
                (h.main, h.mainMarks) = (cleaned.text, cleaned.marks.map { NSRange($0, in: cleaned.text) })
            }
            if stale { h.mainColor = .secondaryLabelColor }
        } else if let preview {
            h.main = PreviewText.tail(preview, limit: previewLimit)
            h.tail = true
        } else {
            h.glyph = .symbol("mic")
            h.main = "Listening…"
            h.mainColor = .secondaryLabelColor
        }
        return h
    }

    /// Characters of live text kept: well over `Capsule.maxLines` at the max width, so a cut never shortens the block.
    private static let previewLimit = 600

    /// `PreviewText.tail` of `text`, with `marks` (ranges in `text`) moved into the cut string.
    private static func tail(_ text: String, _ marks: [Range<String.Index>]) -> (String, [NSRange]) {
        let cut = PreviewText.tail(text, limit: previewLimit)
        let ns = marks.map { NSRange($0, in: text) }
        guard cut != text else { return (cut, ns) }
        let dropped = text.utf16.count - (cut.utf16.count - 1)  // "…" is one UTF-16 unit
        return (cut, ns.filter { $0.location >= dropped }.map { NSRange(location: $0.location - dropped + 1, length: $0.length) })
    }

    static func workingHUD(_ text: String?) -> HUD {
        guard let text, !text.isEmpty else {
            return HUD(glyph: .spinner, main: "Working…", mainColor: .secondaryLabelColor)
        }
        return HUD(glyph: .spinner, main: PreviewText.tail(text, limit: previewLimit), mainColor: .secondaryLabelColor,
                   tail: true, label: "Working…")
    }

    static func errorHUD(_ msg: String) -> HUD {
        HUD(glyph: .symbol("exclamationmark.triangle"), tint: .systemOrange, act: msg)
    }

    static func noticeHUD(_ msg: String) -> HUD { HUD(glyph: .symbol("arrow.down.to.line"), main: msg) }

    static func confirmHUD(_ msg: String) -> HUD { HUD(glyph: .symbol("checkmark"), act: msg) }

    static func cleanupOfferHUD(seconds: TimeInterval) -> HUD {
        HUD(glyph: .symbol("sparkle"), tint: .systemGreen, act: "Model ready", keys: [("right ⌥", "tap to clean up now")],
            timer: seconds)
    }

    static func typedOfferHUD(_ term: VocabTerm, seconds: TimeInterval) -> HUD {
        HUD(glyph: .symbol("text.badge.plus"), tint: .systemGreen, heard: term.aliases.first.map { "Heard “\($0)”" },
            act: "Typed", main: term.text, keys: [("right ⌥", "tap to add to vocabulary")], timer: seconds)
    }

    /// A dictation (result, not `edit`), an edit (`edit`: "Corrected Todoist") or a raw insert's cleanup (no result:
    /// "Cleaned up").
    static func outcomeHUD(_ text: String, heard: String?, result: String?, edit: Bool, candidates: [PickGroup] = [], undo: Bool,
                           vocabulary: String?, strip: [StatusBadge], seconds: TimeInterval) -> HUD {
        let lines = OutcomeText.lines(heard: heard, result: result, label: text, edit: false)
        var h = HUD(glyph: .symbol("checkmark"), tint: .systemBlue, heard: lines.heard, strip: strip)
        // The picked candidate's line is the heard line.
        if lines.result != nil, !candidates.isEmpty { (h.heard, h.candidates) = (nil, candidates.map { g in
            var g = g
            g.text = OutcomeText.middle(g.text.trimmingCharacters(in: .whitespacesAndNewlines), limit: OutcomeText.limit)
            return g
        }) }
        if let r = lines.result, edit {
            (h.glyph, h.tint, h.act, h.main) = (.symbol("pencil"), .systemIndigo, text, r)
        } else if let r = lines.result {
            (h.main, h.label) = (r, text)
        } else {
            (h.glyph, h.tint, h.act) = (.symbol("arrow.uturn.backward"), .systemTeal, text)
        }
        if undo { h.keys.append(("right ⌥", "double-tap to undo")) }
        if let v = vocabulary { h.keys.append(("right ⌥", "tap to add “\(v)” to vocabulary")) }
        if undo || vocabulary != nil { h.timer = seconds }
        return h
    }

    // MARK: - Panel

    private func show(_ hud: HUD, for seconds: TimeInterval?) {
        hideWork?.cancel()
        (tapAccept, tapUndo, hidesOnTyping) = (nil, nil, false)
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
        container.subviews.forEach { $0.removeFromSuperview() }
        container.addSubview(view)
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
    var heard: String?
    /// Live preview (#43): `heard` kept to its end like `tail`, with the words the cleanup dropped struck through.
    var heardTail = false
    var heardMarks: [NSRange] = []
    /// In place of `heard`: the hypothesis pick's differing transcripts (#164), a line each, the picked one's checked.
    var candidates: [PickGroup] = []
    /// The action verb in the tint (or `actTint`), in front of `main` ("Corrected" Todoist).
    var act: String?
    var actTint: NSColor?
    var main = ""
    /// Words of `main` the cleanup changed, underlined (#43).
    var mainMarks: [NSRange] = []
    /// Of `mainMarks`, those whose shimmer is due, and when it starts (`CACurrentMediaTime`, `LivePreview.Sparkles`).
    var sparkles: [(range: NSRange, start: Double)] = []
    var mainColor: NSColor = .labelColor
    /// Live preview: wrapped up to `Capsule.maxLines`, newest words at the bottom, the top fades (#82). Otherwise
    /// the text is cut in the middle to the same cap (`OutcomeText.fit`).
    var tail = false
    /// Footer text in the tint ("raw — model loading").
    var note: String?
    var label: String?
    var keys: [(cap: String, text: String)] = []
    var strip: [StatusBadge] = []
    /// The undo/accept window: a bar along the bottom edge drains over it.
    var timer: TimeInterval?
}

/// Lays out a `HUD` as a fixed-size view (frames, not constraints, so the panel size is known up front).
@MainActor
enum Capsule {
    static let radius: CGFloat = 16
    static let maxWidth: CGFloat = 640
    /// Insets: 10 left, 28 glyph, 10 gap, body, 14 right.
    private static let bodyX: CGFloat = 48, maxBody = maxWidth - bodyX - 14
    /// Corrected words' text: the accent, 30% darker in light mode so it reads on the glass.
    private static let corrected = NSColor(name: nil) { a in
        a.bestMatch(from: [.aqua, .darkAqua]) == .aqua ? NSColor.controlAccentColor.blended(withFraction: 0.3, of: .black)! : .controlAccentColor
    }

    static func view(_ hud: HUD) -> NSView {
        let root = Flipped()
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        var y: CGFloat = 15, bodyW: CGFloat = 0
        var placed: [(NSView, CGSize)] = []
        func place(_ p: (NSView, CGSize), gap: CGFloat = 3) {
            let (v, size) = p
            if !placed.isEmpty { y += gap }
            v.frame = NSRect(origin: NSPoint(x: bodyX, y: y), size: size)
            root.addSubview(v)
            placed.append((v, size))
            y += size.height
            bodyW = max(bodyW, size.width)
        }

        // Marks index the whole text, so they're dropped once `fitted` cuts it.
        if let h = hud.heard {
            func heard(_ t: String) -> NSAttributedString {
                let s = NSMutableAttributedString(attributedString: attr(t, 11.5, .regular, .secondaryLabelColor))
                for r in t == h ? hud.heardMarks : [] {
                    s.addAttributes([.strikethroughStyle: NSUnderlineStyle.single.rawValue, .foregroundColor: NSColor.tertiaryLabelColor], range: r)
                }
                return s
            }
            place(hud.heardTail ? block(heard(h)) : fitted(h, heard))
        }
        // Together at most `maxLines`, as `heard` alone (more than `maxLines` candidates: a line each).
        // ponytail: the middle cut can hide the words that differ in a long transcript; cut around them if it matters.
        for g in hud.candidates {
            func line(_ t: String) -> NSAttributedString {
                let s = NSMutableAttributedString(attributedString: attr((g.picked ? "✓ " : "") + g.label + "  ", 11.5, .semibold,
                                                                         g.picked ? hud.tint : .secondaryLabelColor))
                s.append(attr(t, 11.5, .regular, g.picked ? .labelColor : .secondaryLabelColor))
                return s
            }
            place(fitted(g.text, line, lines: max(1, maxLines / hud.candidates.count)))
        }
        func main(_ body: String) -> NSAttributedString {
            let main = NSMutableAttributedString()
            if let a = hud.act { main.append(attr(a, 13, .semibold, hud.actTint ?? hud.tint)) }
            guard !body.isEmpty else { return main }
            let at = main.length + (hud.act == nil ? 0 : 1)
            main.append(attr((hud.act == nil ? "" : " ") + body, 13, .medium, hud.mainColor))
            for r in body == hud.main ? hud.mainMarks : [] {
                main.addAttributes([.underlineStyle: NSUnderlineStyle.single.rawValue, .underlineColor: NSColor.controlAccentColor,
                                    .foregroundColor: hud.mainColor == .labelColor ? corrected : hud.mainColor],
                                   range: NSRange(location: r.location + at, length: r.length))
            }
            return main
        }
        let full = main(hud.main)
        let text = hud.tail ? block(full) : fitted(hud.main, main)
        place(text)
        // Only over the whole text: a cut one has no marks.
        if !reduceMotion, !hud.sparkles.isEmpty,
           ((text.0 as? TailText)?.text.string ?? (text.0 as? NSTextField)?.stringValue) == full.string {
            // Both lay the text out 2 pt in, `TailText` bottom-anchored.
            let w = text.1.width - 4
            let h = ceil(full.boundingRect(with: CGSize(width: w, height: .greatestFiniteMagnitude), options: .usesLineFragmentOrigin).height)
            let origin = CGPoint(x: text.0.frame.minX + 2, y: text.0.frame.minY + (hud.tail ? text.1.height - h : 0))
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

        let width = max(160, bodyX + bodyW + 14)
        let height = max(48, y + 10)
        root.frame = NSRect(x: 0, y: 0, width: width, height: height)

        // Glyph tile.
        let neutral = hud.tint == .secondaryLabelColor
        let tile = Box(NSRect(x: 10, y: 10, width: 28, height: 28),
                       neutral ? .quaternaryLabelColor : hud.tint.withAlphaComponent(0.14), radius: 8)
        root.addSubview(tile)
        switch hud.glyph {
        case .symbol(let name):
            let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
            if let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config) {
                let v = NSImageView(image: img)
                v.contentTintColor = hud.tint
                v.frame = NSRect(x: (28 - img.size.width) / 2, y: (28 - img.size.height) / 2,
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

        // Undo-window bar: drains left to right over the window; static with Reduce Motion.
        if let t = hud.timer {
            let bar = Box(NSRect(x: 14, y: height - 2, width: width - 28, height: 2), hud.tint.withAlphaComponent(0.55), radius: 1)
            if !reduceMotion {
                let a = CABasicAnimation(keyPath: "transform.scale.x")
                (a.fromValue, a.toValue, a.duration) = (1, 0, t)
                a.timingFunction = CAMediaTimingFunction(name: .linear)
                a.fillMode = .forwards
                a.isRemovedOnCompletion = false
                bar.animation = a
            }
            root.addSubview(bar)
        }
        return root
    }

    private static func attr(_ s: String, _ size: CGFloat, _ weight: NSFont.Weight, _ color: NSColor) -> NSAttributedString {
        let p = NSMutableParagraphStyle()
        p.lineSpacing = 1.5
        return NSAttributedString(string: s, attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color, .paragraphStyle: p])
    }

    /// Wrapped text keeping its end in view, at most `maxLines` tall (`TailText`, #82). The height follows the line
    /// count, so it only changes when a line is added, not on every partial.
    private static func block(_ s: NSAttributedString) -> (NSView, CGSize) {
        let fit = s.boundingRect(with: CGSize(width: maxBody - 4, height: .greatestFiniteMagnitude), options: .usesLineFragmentOrigin)
        return (TailText(s), CGSize(width: min(ceil(fit.width) + 4, maxBody), height: min(ceil(fit.height), cap(s))))
    }

    /// `text` built by `build`, wrapped, cut in the middle to `maxLines` so its start and end stay readable (#82).
    private static func fitted(_ text: String, _ build: (String) -> NSAttributedString, lines: Int = maxLines) -> (NSView, CGSize) {
        let limit = cap(build(text), lines: lines)
        return wrapping(build(OutcomeText.fit(text) { wrapping(build($0)).1.height <= limit }))
    }

    static let maxLines = 4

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
        g.removeAttribute(.underlineStyle, range: all)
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
