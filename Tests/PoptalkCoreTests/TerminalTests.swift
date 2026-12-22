import Foundation
import Testing
@testable import PoptalkCore

private let t0 = Date(timeIntervalSince1970: 1000)

@Test func detectsTerminalsByBundleID() {
    for id in ["com.mitchellh.ghostty", "com.apple.Terminal", "com.googlecode.iterm2", "net.kovidgoyal.kitty",
               "com.github.wez.wezterm", "org.alacritty", "dev.warp.Warp-Stable", "com.superlogical.rex"] {
        #expect(Terminal.contains(id), "\(id)")
    }
    #expect(!Terminal.contains("com.apple.TextEdit"))
    #expect(!Terminal.contains(nil))
}

@Test func detectsShellHandlersByInfoPlist() {
    let shell: [String: Any] = ["CFBundleTypeRole": "Shell", "LSItemContentTypes": ["public.unix-executable"]]
    let folders: [String: Any] = ["CFBundleTypeRole": "Editor", "LSItemContentTypes": ["public.directory"]]
    #expect(Terminal.declaresShell(["CFBundleDocumentTypes": [folders, shell]]))  // Ghostty's
    #expect(!Terminal.declaresShell(["CFBundleDocumentTypes": [folders]]))
    #expect(!Terminal.declaresShell(["CFBundleDocumentTypes": [["CFBundleTypeRole": "Shell", "LSItemContentTypes": ["public.directory"]]]]))
    #expect(!Terminal.declaresShell([:]))  // Herdr's, Beeper's
}

@Test func detectsLibghosttyExports() {
    #expect(Terminal.exportsGhostty(Data("\0\0_main\0_ghostty_terminal_new\0".utf8)))
    #expect(!Terminal.exportsGhostty(Data("\0_main\0_ghostty\0ghostty_\0".utf8)))
    #expect(!Terminal.exportsGhostty(Data()))
}

@Test func detectsTerminalBundles() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    func app(_ name: String, docs: [[String: Any]] = [], exe: String = "_main") throws -> URL {
        let url = dir.appendingPathComponent("\(name).app"), macOS = url.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let info: [String: Any] = ["CFBundleExecutable": name, "CFBundleIdentifier": "test.\(name)", "CFBundleDocumentTypes": docs]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: url.appendingPathComponent("Contents/Info.plist"))
        try Data(exe.utf8).write(to: macOS.appendingPathComponent(name))
        return url
    }
    let plain = try app("Plain")
    #expect(!Terminal.detect(bundleID: "test.Plain", at: plain))
    #expect(Terminal.detect(bundleID: "com.apple.Terminal", at: plain))
    let shell = try app("Shell", docs: [["CFBundleTypeRole": "Shell", "LSItemContentTypes": ["public.unix-executable"]]])
    #expect(Terminal.detect(bundleID: "test.Shell", at: shell))
    #expect(Terminal.detect(bundleID: "test.Vt", at: try app("Vt", exe: "_ghostty_terminal_new")))
}

@Test func backspacesCountWhatTheTerminalReceived() {
    let stamp = TerminalStamp(app: 42, keyDowns: 7)
    let ins = LastInsert(target: "ghostty", text: "café 👍🏽 ok", at: t0, prefix: " ", terminal: stamp)
    #expect(ins.backspaces(frontmost: 42, keyDowns: 7, now: t0 + 5) == 10)  // graphemes plus the leading space
}

@Test func backspacesRefusedUnlessUntouched() {
    let ins = LastInsert(target: "ghostty", text: "hello", at: t0, terminal: TerminalStamp(app: 42, keyDowns: 7))
    #expect(ins.backspaces(frontmost: 42, keyDowns: 8, now: t0 + 5) == nil)  // a key pressed since
    #expect(ins.backspaces(frontmost: 9, keyDowns: 7, now: t0 + 5) == nil)  // another app frontmost
    #expect(ins.backspaces(frontmost: nil, keyDowns: 7, now: t0 + 5) == nil)
    #expect(ins.backspaces(frontmost: 42, keyDowns: 7, now: t0 + 61) == nil)  // too late
    // Not typed into a terminal: never by backspaces.
    #expect(LastInsert(target: "mail", text: "hello", at: t0).backspaces(frontmost: 42, keyDowns: 7, now: t0 + 1) == nil)
}

@Test func backspacesRefusedForNewlines() {
    // The shell may already have run it.
    for text in ["ls\n", "one\ntwo", "a\r\nb"] {
        let ins = LastInsert(target: "ghostty", text: text, at: t0, terminal: TerminalStamp(app: 42, keyDowns: 7))
        #expect(ins.backspaces(frontmost: 42, keyDowns: 7, now: t0 + 1) == nil)
    }
}

@Test func appOnlyProfileOverridesTheListAndDetection() {
    let p = [AppProfile(bundleID: "com.apple.Terminal", terminal: false), AppProfile(bundleID: "com.example.Shell", terminal: true),
             AppProfile(bundleID: "com.example.Vt", off: [.ocr])]  // terminal nil: automatic
    #expect(!Terminal.isTerminal("com.apple.Terminal", profiles: p, detected: true))  // a built-in turned off
    #expect(Terminal.isTerminal("COM.EXAMPLE.SHELL", profiles: p, detected: false))  // turned on; IDs match case-blind
    #expect(Terminal.isTerminal("com.googlecode.iterm2", profiles: p, detected: false))  // built-in
    #expect(Terminal.isTerminal("com.example.Vt", profiles: p, detected: true))  // detected
    #expect(!Terminal.isTerminal("com.example.Vt", profiles: p, detected: false))
    #expect(!Terminal.isTerminal("com.example.Vt", profiles: [AppProfile(bundleID: "com.example.Vt", terminal: false)], detected: true))
}

@Test func appAndDomainProfilesNeverAffectTerminals() {
    let p = [AppProfile(bundleID: "com.apple.Terminal", domain: "example.com", terminal: false),
             AppProfile(domain: "example.com", terminal: true)]
    #expect(Terminal.isTerminal("com.apple.Terminal", profiles: p, detected: false))
    #expect(!Terminal.isTerminal("com.example.Editor", profiles: p, detected: false))
}

@Test func retypeSkipsTheCommonPrefix() {
    func edit(_ old: String, _ new: String) -> [String] {
        let r = Terminal.retype(from: old, to: new)
        return ["\(r.backspaces)", r.paste]
    }
    #expect(edit(" the cat sat", " the cat sat.") == ["0", "."])  // pure extension
    #expect(edit(" the cat sat.", " the cat ran.") == ["4", "ran."])  // change near the end
    #expect(edit(" the dog ran", "the dog ran") == ["12", "the dog ran"])  // change at the start: delete it all
    #expect(edit(" same text", " same text") == ["0", ""])  // identical: send nothing
    #expect(edit(" one two three", " one two") == ["6", ""])  // removal only
    #expect(edit(" hi", "") == ["3", ""])  // undo of a dictation
    #expect(edit("", " hi") == ["0", " hi"])
    // Graphemes (#89): one backspace per Character, never splitting one.
    #expect(edit("go 👍🏽 now", "go 👍🏿 now") == ["5", "👍🏿 now"])  // skin tones share the first scalar
    #expect(edit("cafe", "cafe\u{301}") == ["1", "e\u{301}"])  // a combining accent joins the last letter
    #expect(edit("caf\u{E9}", "cafe\u{301}") == ["1", "e\u{301}"])  // canonically equal, different bytes
}

@Test func selectionCountsOnlyOnTheCursorRow() {
    let row = "~/src % git commit -m 'fix the bug'"
    #expect(Terminal.afterSelection("bug", in: row, at: nil) == "'")  // the typed text from the selection to the cursor
    #expect(Terminal.afterSelection("bug", in: row, at: 31) == "'")  // AX's offset agrees
    #expect(Terminal.afterSelection("'fix the bug'", in: row + "\n", at: nil) == "")  // the row's own line break
    #expect(Terminal.afterSelection("bug", in: row, at: 4) == nil)  // same text, but AX put the highlight elsewhere
    #expect(Terminal.afterSelection("status", in: row, at: nil) == nil)  // scrollback: not on the row
    #expect(Terminal.afterSelection("t", in: row, at: nil) == nil)  // more than once: which one?
    #expect(Terminal.afterSelection("aa", in: "% aaa", at: nil) == nil)  // overlapping counts twice
    #expect(Terminal.afterSelection("bug'\n$ ls", in: row, at: nil) == nil)  // spans lines
    #expect(Terminal.afterSelection("", in: row, at: nil) == nil)
    // The cursor sits at the end of the typed text: before a right prompt or a TUI's border, past one typed space.
    #expect(Terminal.afterSelection("git", in: "% git status         main ✓", at: nil) == " status")
    #expect(Terminal.afterSelection("git", in: "│ > git status      │", at: nil) == " status")
    #expect(Terminal.afterSelection("git", in: "% git status ", at: nil) == " status ")
}

@Test func lineEditTouchesOnlyTheChangedSpan() {
    func keys(_ old: String, after: String, _ new: String) -> [String] {
        guard let e = Terminal.lineEdit(from: old, after: after, to: new) else { return ["nil"] }
        return ["\(e.left)", "\(e.backspaces)", e.paste, "\(e.after)"]
    }
    #expect(keys("bug", after: "'", "issue") == ["1", "3", "issue", "1"])  // ← past the quote, ⌫ 3, paste, → 1
    #expect(keys("the bug", after: "", "the issue") == ["0", "3", "issue", "0"])  // common prefix kept
    #expect(keys("main branch", after: " -v", "dev branch") == ["10", "4", "dev", "3"])  // common suffix kept
    #expect(keys("colour", after: "", "color") == ["1", "1", "", "0"])  // a deletion only
    #expect(keys("same", after: " x", "same") == ["0", "0", "", "2"])  // no change: no keys
    #expect(keys("foo", after: "", "foo\nbar") == ["nil"])  // a line break could run the command
    #expect(keys("go 👍🏽", after: " now", "go 👍🏿") == ["4", "1", "👍🏿", "4"])  // one key per Character
}

@Test func terminalStampKeepsItsDistanceFromTheCursor() {
    #expect(TerminalStamp(app: 1, keyDowns: 2).after == 0)
    #expect(TerminalStamp(app: 1, keyDowns: 2, after: 5).after == 5)
}
