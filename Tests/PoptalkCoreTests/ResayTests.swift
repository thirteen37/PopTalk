import Foundation
import Testing
@testable import PoptalkCore

// #221: Command re-says over the last insert on a tap-then-hold, else over a selection; never without Command or a target.
@Test func resayTargetIsTheLastInsertElseTheSelection() {
    #expect(Resay.target(commanded: true, lastInsert: " Wrong take.", selection: "Wrong take.") == " Wrong take.")
    #expect(Resay.target(commanded: true, lastInsert: nil, selection: "picked") == "picked")
    #expect(Resay.target(commanded: true, lastInsert: nil, selection: "") == nil)
    #expect(Resay.target(commanded: true, lastInsert: nil, selection: nil) == nil)
    #expect(Resay.target(commanded: false, lastInsert: " Wrong take.", selection: "picked") == nil)
}

// The last insert sits just before the cursor; a selection starts at it (AX gives its start). Either is cut out, the
// cursor left where it began; the field's length shrinks with it, nearby text after it doesn't count.
@Test func removingCutsTheTargetAtTheCursor() {
    let last = ScreenSnapshot(text: "Hi, wrong take. More\nnearby", cursorOffset: 15, fieldLength: 20)
    let a = last.removing(" wrong take.")
    #expect(a.text == "Hi, More\nnearby")
    #expect(a.cursorOffset == 3)
    #expect(a.fieldLength == 8)
    let sel = ScreenSnapshot(text: "Hi, wrong take. More", cursorOffset: 4, fieldLength: 20)
    let b = sel.removing("wrong take.")
    #expect(b.text == "Hi,  More")
    #expect(b.cursorOffset == 4)
    #expect(b.fieldLength == 9)
}

// UTF-16 offsets, as AX gives them.
@Test func removingCountsUTF16() {
    let s = ScreenSnapshot(text: "Café 👍 wrong", cursorOffset: 13, fieldLength: 13)
    let r = s.removing(" wrong")
    #expect(r.text == "Café 👍")
    #expect(r.cursorOffset == 7)
}

// Not at the cursor (moved, redacted) or no cursor: the text goes in unfitted, as with no cursor.
@Test func removingDropsTheCursorWhenTheTargetIsntThere() {
    let moved = ScreenSnapshot(text: "Hi, wrong take. More", cursorOffset: 2, fieldLength: 20)
    #expect(moved.removing(" wrong take.").cursorOffset == nil)
    #expect(moved.removing(" wrong take.").text == moved.text)
    #expect(ScreenSnapshot(text: "wrong", cursorOffset: nil).removing("wrong").cursorOffset == nil)
    #expect(ScreenSnapshot(text: "abc", cursorOffset: 99).removing("abc").cursorOffset == nil)
}

// A re-say is a dictation: no selection, and the screen without the target, so it's spaced for the gap. Shift on top
// goes in as heard, still fitted there.
@Test func resayingRunsAsADictationFittedToTheGap() {
    let ctx = ScreenSnapshot(text: "Hello. Wrong take.", cursorOffset: 18, fieldLength: 18)
    let edit = Request(transcript: "right take", selection: "Wrong take.", context: ctx)
    let r = edit.resaying(" Wrong take.")
    #expect(r.selection == nil)
    #expect(r.context.text == "Hello.")
    #expect(r.context.cursorOffset == 6)
    #expect(Pipeline.asHeard(r).outcome == .insert(" right take", label: "Raw"))
    #expect(edit.resaying(nil).selection == "Wrong take.")
}
