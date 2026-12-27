import Foundation

/// PopTalk's last paste, so a dictation into the same field soon after can be spaced even when the
/// cursor position is unknown (Electron apps, browsers, OCR-only context). Assumes the cursor is still after it.
/// ponytail: a click elsewhere or a typed Enter within `window` can give a stray space; read the real
/// preceding character (kAXStringForRangeParameterizedAttribute) where an app supports it.
public struct LastInsert<Target: Equatable> {
    public let target: Target
    public let text: String
    public let at: Date
    /// The history request that inserted it, when history is on.
    public let requestID: UUID?
    /// Set when it was inserted raw while the language model loaded (#39).
    public let reprocess: RawInsert?
    /// Spacing pasted before `text`.
    public let prefix: String
    /// Set when pasted into a terminal (#79), where it's taken back by backspaces instead.
    public let terminal: TerminalStamp?
    /// Set when pasted into an app whose ⌘Z ignores the paste (#93, `AXUndo`), where it's deleted directly instead.
    public let axUndo: TerminalStamp?
    /// Parakeet's unboosted text for this take, in memory only, for `redictated` (#95).
    public let rawTranscript: String?
    /// The field's text right after the paste (nil: unreadable), for `isUntouched` (#110).
    public var fieldValue: String?
    /// When the insert was seen deleted (or the field sent, #94) or undone, for `redictated` (#95).
    public var deletedAt: Date?
    /// The screen and learned terms the dictation's boost or casing fix wrote into `text`, for `unlearned` (#130).
    public var written: [String] = []
    /// Its format style took the final period off (`PipelineResult.droppedPeriod`), for `period`.
    public var droppedPeriod = false
    /// The key-down count right after the paste, for `period`.
    public var keyDowns: Int?

    public init(target: Target, text: String, at: Date = Date(), requestID: UUID? = nil, reprocess: RawInsert? = nil,
                prefix: String = "", terminal: TerminalStamp? = nil, axUndo: TerminalStamp? = nil, rawTranscript: String? = nil) {
        self.target = target
        self.text = text
        self.at = at
        self.requestID = requestID
        self.reprocess = reprocess
        self.prefix = prefix
        self.terminal = terminal
        self.axUndo = axUndo
        self.rawTranscript = rawTranscript
    }

    /// Whether `target` is focused with its text exactly as PopTalk left it, so the insert can be found and edited.
    public func isUntouched(focused: Target?, value: String?) -> Bool {
        fieldValue != nil && focused == target && value == fieldValue
    }

    /// The `written` terms a tap-then-hold edit of `text` into `edited` took out (#130): spelled exactly, as whole
    /// words, more often before than after, as `TypedCorrection.reverted` judges a typed fix.
    public func unlearned(by edited: String) -> [String] {
        written.filter { Pipeline.count($0, in: text) > Pipeline.count($0, in: edited) }
    }

    /// The space to put before `s` being dictated into `target`.
    public func space(before s: String, into target: Target, now: Date = Date(), window: TimeInterval = 20) -> String {
        guard target == self.target, deletedAt == nil, now.timeIntervalSince(at) < window, s.first?.isWhitespace == false
        else { return "" }
        return Pipeline.leadingSpace(after: text.last)
    }

    /// The period this insert's style (Chat) dropped, to put back before `s`, a sentence dictated right after it into
    /// `target`: "." and a space, or "." alone before a line break. "" when none was dropped, `s` opens with a mark, or the cursor isn't right
    /// after the insert. With a sure cursor in `context`, the field's text before it must end with the insert. Without one,
    /// as for `space`, plus no key pressed since: typed text or a send would leave a stray period.
    /// ponytail: a space typed after the insert means no period; delete it first if that shows up.
    public func period(before s: String, into target: Target, context: ScreenSnapshot, keyDowns: Int, now: Date = Date(),
                       window: TimeInterval = 20) -> String {
        guard droppedPeriod, target == self.target, deletedAt == nil, let first = s.first, !".,;:!?…)".contains(first) else { return "" }
        if !context.cursorUnsure, let cursor = context.cursorOffset {
            let ns = context.text as NSString  // AX offsets are UTF-16
            guard !text.isEmpty, cursor >= 0, cursor <= ns.length, ns.substring(to: cursor).hasSuffix(text) else { return "" }
        } else {
            guard keyDowns == self.keyDowns, now.timeIntervalSince(at) < window else { return "" }
        }
        return first.isNewline ? "." : ". "
    }
}
