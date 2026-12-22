import AppKit
import ApplicationServices
import Observation
import PoptalkCore
import SwiftUI

/// The setup window's practice field (#243), which PopTalk reads and writes in-process. AX can't reach it: `TextIO`
/// runs on the main thread, and an AX request into PopTalk's own process waits on that same thread until the
/// messaging timeout (0.25 s) fails it; and with no Edit menu, a posted ⌘V or ⌘Z does nothing here. So `TextIO` and
/// `ScreenContext` check here first and work on the text view and its undo manager.
@Observable @MainActor
final class PracticeField {
    static let shared = PracticeField()
    var checklist = PracticeChecklist()
    @ObservationIgnored weak var view: NSTextView?

    /// Stands in for the field where an `AXUIElement` is expected (`LastInsert`, `TextIO`): compared, never messaged.
    static let element = AXUIElementCreateApplication(getpid())

    static func owns(_ el: AXUIElement) -> Bool { CFEqual(el, element) }

    /// The practice view when typing goes to it: PopTalk frontmost, its window key, the view first responder.
    static var focused: NSTextView? {
        guard let v = shared.view, NSApp.isActive, let w = v.window, w.isKeyWindow, w.firstResponder === v else { return nil }
        return v
    }

    /// Ticks the checklist for something done in the practice field; a no-op anywhere else.
    static func practiced(_ tick: (inout PracticeChecklist) -> Void) {
        if focused != nil { tick(&shared.checklist) }
    }

    static func selectedText(_ v: NSTextView) -> String? {
        let s = (v.string as NSString).substring(with: v.selectedRange())
        return s.isEmpty ? nil : s
    }

    /// Replaces the selection with `s` (with none, inserts at the caret), as one undo step.
    static func insert(_ s: String, into v: NSTextView) {
        v.breakUndoCoalescing()
        v.insertText(s, replacementRange: v.selectedRange())
        v.breakUndoCoalescing()
    }

    /// Moves the caret to the selection's start or end, for an insert before or after it.
    static func collapse(_ v: NSTextView, toEnd: Bool) {
        let r = v.selectedRange()
        v.setSelectedRange(NSRange(location: toEnd ? NSMaxRange(r) : r.location, length: 0))
    }

    /// Selects the last occurrence of `s`, as `TextIO.selectLast` does over AX.
    static func selectLast(_ s: String, in v: NSTextView) -> Bool {
        let r = (v.string as NSString).range(of: s, options: .backwards)
        guard r.location != NSNotFound else { return false }
        v.setSelectedRange(r)
        return true
    }

    static func caret(_ v: NSTextView) -> Int { NSMaxRange(v.selectedRange()) }

    /// The caret's bounds in AX coordinates (top-left origin), for the overlay to keep clear of.
    static func caretRect(_ v: NSTextView) -> CGRect {
        let r = v.firstRect(forCharacterRange: v.selectedRange(), actualRange: nil)
        return CGRect(x: r.minX, y: NSScreen.screens[0].frame.maxY - r.maxY, width: max(r.width, 1), height: r.height)
    }

    /// What a press reads from the field (`ScreenContext.capture`), as AX would.
    static func snapshot(_ snap: inout ScreenSnapshot) {
        guard let v = focused else { return }
        snap.text = v.string
        snap.cursorOffset = v.selectedRange().location
        snap.fieldLength = v.string.utf16.count
    }
}

/// The practice field's text view, registered with `PracticeField` and focused when it appears.
struct PracticeTextView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.borderType = .bezelBorder
        let v = scroll.documentView as! NSTextView
        v.isRichText = false
        v.allowsUndo = true
        v.font = .systemFont(ofSize: NSFont.systemFontSize)
        v.string = "PopTalk turns what you say into text. "
        v.setSelectedRange(NSRange(location: v.string.utf16.count, length: 0))
        PracticeField.shared.view = v
        DispatchQueue.main.async { v.window?.makeFirstResponder(v) }
        return scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) {}
}
