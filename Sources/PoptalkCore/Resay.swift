import Foundation

/// Command held at any point in a hold says it again (#221): the hold's target, the last insert on a tap-then-hold
/// (#110) or the selection, is replaced by the utterance run as a plain dictation (cleanup model, prepass, guards,
/// format), never the edit model. Without a target, Command changes nothing.
public enum Resay {
    /// The recording HUD's note while it applies.
    public static let note = "Saying it again"

    /// What the hold re-says in place of: the last insert as inserted, else a non-empty selection; nil without Command.
    public static func target(commanded: Bool, lastInsert: String?, selection: String?) -> String? {
        guard commanded else { return nil }
        return lastInsert ?? selection.flatMap { $0.isEmpty ? nil : $0 }
    }
}

extension Request {
    /// This request said again in place of `target` (`Resay.target`; nil: unchanged): no selection, so it runs as a
    /// dictation, and the screen without the target (`ScreenSnapshot.removing`), so it's spaced and cased for the gap.
    public func resaying(_ target: String?) -> Request {
        guard let target else { return self }
        var r = self
        r.selection = nil
        r.context = context.removing(target)
        return r
    }
}

extension ScreenSnapshot {
    /// Without `s` where it sits at the cursor: from it (a selection, whose start AX gives as the cursor) or up to it
    /// (the last insert, the cursor after its paste). The cursor stays where `s` began. Not there (the cursor moved,
    /// the text redacted) or no cursor: the cursor is dropped, so the text goes in unfitted.
    public func removing(_ s: String) -> ScreenSnapshot {
        var out = self
        let ns = text as NSString, n = (s as NSString).length  // AX offsets are UTF-16
        guard n > 0 else { return out }
        out.cursorOffset = nil
        guard let at = cursorOffset, at >= 0, at <= ns.length else { return out }
        let start: Int
        if at + n <= ns.length, ns.substring(with: NSRange(location: at, length: n)) == s { start = at }
        else if at >= n, ns.substring(with: NSRange(location: at - n, length: n)) == s { start = at - n }
        else { return out }
        out.text = ns.replacingCharacters(in: NSRange(location: start, length: n), with: "")
        out.cursorOffset = start
        out.fieldLength = fieldLength.map { start < $0 ? max(start, $0 - n) : $0 }
        return out
    }
}
