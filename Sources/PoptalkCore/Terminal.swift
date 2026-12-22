import Foundation

/// Terminals (#79): ⌘Z there isn't a text undo (Ghostty's reopens a closed tab) and the line's text can't be set
/// over AX, so PopTalk takes its insert back with backspaces, guarded by "no key pressed since, same app frontmost".
public enum Terminal {
    public static let bundleIDs: Set<String> = [
        "com.mitchellh.ghostty", "com.apple.Terminal", "com.googlecode.iterm2", "net.kovidgoyal.kitty",
        "com.github.wez.wezterm", "org.alacritty", "io.alacritty", "dev.warp.Warp-Stable", "dev.warp.Warp-Preview",
        "co.zeit.hyper", "org.tabby", "com.superlogical.rex",
    ]

    public static func contains(_ bundleID: String?) -> Bool { bundleID.map(bundleIDs.contains) ?? false }

    /// The app-only profile's Terminal setting (#152), else the built-in list, else `detected` (`detect`'s answer, #92).
    public static func isTerminal(_ bundleID: String, profiles: [AppProfile], detected: Bool) -> Bool {
        profiles.first { $0.matchesAppOnly(bundleID) }?.terminal ?? (bundleIDs.contains(bundleID) || detected)
    }

    /// Whether the app at `url` is a terminal (#92): a listed bundle ID, an Info.plist that opens Unix executables as
    /// a shell (`declaresShell`), or an executable that exports libghostty symbols (`exportsGhostty`). Reads the
    /// executable, which can be hundreds of MB (~1 s for 500 MB): call off the main thread, and cache the answer.
    public static func detect(bundleID: String?, at url: URL) -> Bool {
        if contains(bundleID) { return true }
        guard let bundle = Bundle(url: url) else { return false }
        if declaresShell(bundle.infoDictionary ?? [:]) { return true }
        guard let exe = bundle.executableURL, let data = try? Data(contentsOf: exe, options: .alwaysMapped) else { return false }
        return exportsGhostty(data)
    }

    /// #231: the keys that turn `old`, right before the cursor, into `new`: backspaces from the first differing
    /// Character (one per grapheme, as `LastInsert.backspaces` counts, #89), then a paste of the rest of `new`.
    /// Characters match by scalars, not canonical equivalence: "é" and "e\u{301}" are different keystrokes.
    public static func retype(from old: String, to new: String) -> (backspaces: Int, paste: String) {
        let same = zip(old, new).prefix { $0.unicodeScalars.elementsEqual($1.unicodeScalars) }.count
        return (old.count - same, String(new.dropFirst(same)))
    }

    /// #232: the typed text between `selection` and the cursor, when the selection is on the cursor's row (`row`, from
    /// AX) exactly once and, when AX gave its UTF-16 offset in the row (`at`), there. Nil otherwise (scrollback, twice
    /// on the row, a line break): not on the input line, so the utterance is a dictation. The cursor is taken to be at
    /// the end of the typed text: the row's end, or the first run of two spaces after the selection (a right prompt,
    /// a TUI's border).
    /// ponytail: a cursor moved back with ← or a typed double space after the selection throws the count off; read
    /// the cursor's column if a terminal ever exposes it beside a selection.
    public static func afterSelection(_ selection: String, in row: String, at offset: Int?) -> String? {
        guard !selection.isEmpty, !selection.contains(where: \.isNewline) else { return nil }
        let row = row.hasSuffix("\n") ? String(row.dropLast()) : row
        var hits: [Range<String.Index>] = [], from = row.startIndex
        while let r = row.range(of: selection, range: from..<row.endIndex) { hits.append(r); from = row.index(after: r.lowerBound) }
        guard hits.count == 1, let hit = hits.first,
              offset.map({ $0 == row.utf16.distance(from: row.startIndex, to: hit.lowerBound) }) ?? true else { return nil }
        let rest = row[hit.upperBound...]
        return String(rest[..<(rest.range(of: "  ")?.lowerBound ?? rest.endIndex)])
    }

    /// #232: the keys that turn the selection `old`, `after` characters before the cursor, into `new`: ← to the end
    /// of the changed span, ⌫ over it, paste, → back (`left` each way). Nil for a `new` with a line break, which the
    /// shell could run.
    public static func lineEdit(from old: String, after: String, to new: String) -> LineEdit? {
        guard !new.contains(where: \.isNewline) else { return nil }
        let same = { (a: Character, b: Character) in a.unicodeScalars.elementsEqual(b.unicodeScalars) }
        let p = zip(old, new).prefix(while: same).count
        let q = zip(old.dropFirst(p).reversed(), new.dropFirst(p).reversed()).prefix(while: same).count
        let (cut, paste) = (old.count - p - q, String(new.dropFirst(p).dropLast(q)))
        return LineEdit(left: cut == 0 && paste.isEmpty ? 0 : after.count + q, backspaces: cut, paste: paste,
                        after: after.count)
    }

    /// An Info.plist `CFBundleDocumentTypes` entry with the Shell role for `public.unix-executable` (Ghostty, Terminal).
    public static func declaresShell(_ info: [String: Any]) -> Bool {
        (info["CFBundleDocumentTypes"] as? [[String: Any]] ?? []).contains {
            $0["CFBundleTypeRole"] as? String == "Shell"
                && ($0["LSItemContentTypes"] as? [String] ?? []).contains("public.unix-executable")
        }
    }

    /// Whether an executable's bytes contain a `_ghostty_` symbol name: Ghostty and apps built on libghostty(-vt),
    /// such as Herdr.
    /// ponytail: a byte search, so any binary merely containing the string "_ghostty_" counts as a terminal; parse the
    /// Mach-O export trie if that ever misfires.
    public static func exportsGhostty(_ data: Data) -> Bool {
        let needle = Array("_ghostty_".utf8)
        return data.withUnsafeBytes { hay in
            needle.withUnsafeBytes { memmem(hay.baseAddress, hay.count, $0.baseAddress, $0.count) != nil }
        }
    }
}

/// #232: `Terminal.lineEdit`'s keys. `after`: characters between the new text and the cursor once done.
public struct LineEdit: Equatable, Sendable {
    public let left: Int, backspaces: Int, paste: String, after: Int
}

/// A paste into a terminal: its app's pid, and the hotkey tap's count of key-downs right before the paste.
/// `after` (#232): characters between the insert and the cursor, for an edit of a selection mid-line; arrows cross them.
public struct TerminalStamp: Equatable, Sendable {
    public let app: Int32
    public let keyDowns: Int
    public let after: Int

    public init(app: Int32, keyDowns: Int, after: Int = 0) { (self.app, self.keyDowns, self.after) = (app, keyDowns, after) }
}

extension LastInsert {
    /// How many backspaces take this insert back out of its terminal: one per character it received, spacing
    /// included. Nil (leave it alone) unless it was pasted into a terminal, no key was pressed since (the cursor
    /// may have moved), the same app is frontmost, it's within `window` seconds, and it has no newline (the shell
    /// may have run it).
    /// ponytail: one backspace per grapheme; a line editor that deletes by code point would leave part of an emoji.
    public func backspaces(frontmost: Int32?, keyDowns: Int, now: Date = Date(), window: TimeInterval = 60) -> Int? {
        guard let terminal, frontmost == terminal.app, keyDowns == terminal.keyDowns, now.timeIntervalSince(at) < window
        else { return nil }
        let typed = prefix + text
        return typed.contains(where: \.isNewline) ? nil : typed.count
    }
}
