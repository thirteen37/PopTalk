import Foundation
import Testing
@testable import PoptalkCore

private let t0 = Date(timeIntervalSince1970: 1000)

@Test func spaceAfterRecentInsertIntoSameField() {
    let last = LastInsert(target: "slack", text: "Hello world.", at: t0)
    #expect(last.space(before: "How are you?", into: "slack", now: t0 + 5) == " ")
}

@Test func noSpaceForOtherFieldStaleInsertOrSpacedText() {
    let last = LastInsert(target: "slack", text: "Hello world.", at: t0)
    #expect(last.space(before: "Hi", into: "mail", now: t0 + 5) == "")
    #expect(last.space(before: "Hi", into: "slack", now: t0 + 60) == "")
    #expect(last.space(before: " Hi", into: "slack", now: t0 + 5) == "")
    #expect(LastInsert(target: "slack", text: "Dear (", at: t0).space(before: "Hi", into: "slack", now: t0 + 5) == "")
    #expect(LastInsert(target: "slack", text: "Line\n", at: t0).space(before: "Hi", into: "slack", now: t0 + 5) == "")
    var deleted = last
    deleted.deletedAt = t0 + 3  // deleted (or sent, #95): nothing left to space after
    #expect(deleted.space(before: "Hi", into: "slack", now: t0 + 5) == "")
}

// #110: tap-then-hold edits the last insert only while its field is focused and its text as PopTalk left it.
@Test func editableInPlaceOnlyUntouchedInItsField() {
    var last = LastInsert(target: "slack", text: "hello", at: t0)
    #expect(!last.isUntouched(focused: "slack", value: "Hi hello"))  // field text never read
    last.fieldValue = "Hi hello"
    #expect(last.isUntouched(focused: "slack", value: "Hi hello"))
    #expect(!last.isUntouched(focused: "mail", value: "Hi hello"))
    #expect(!last.isUntouched(focused: nil, value: "Hi hello"))
    #expect(!last.isUntouched(focused: "slack", value: "Hi hello!"))
    #expect(!last.isUntouched(focused: "slack", value: nil))
}

// #130: a tap-then-hold edit that takes out a term the dictation's boost or casing fix wrote unlearns it.
@Test func unlearnedAreTheWrittenTermsAnEditTookOut() {
    var last = LastInsert(target: "notes", text: "I Install Quillmate on Yarrowly.")
    last.written = ["Install", "Quillmate", "Yarrowly"]
    #expect(last.unlearned(by: "I installed Quillmate on Yarrowly.") == ["Install"])
    #expect(last.unlearned(by: "I install Quillman on Yarrowly!") == ["Install", "Quillmate"])
    #expect(last.unlearned(by: "I Install Quillmate on Yarrowly today.").isEmpty)  // kept: nothing forgotten
    #expect(LastInsert(target: "notes", text: "I Install it.").unlearned(by: "I installed it.").isEmpty)  // wrote nothing
}

// Chat drops the final period: a sentence dictated right after the insert puts it back.
private func chat(_ text: String) -> LastInsert<String> {
    var last = LastInsert(target: "slack", text: text, at: t0)
    (last.droppedPeriod, last.keyDowns) = (true, 7)
    return last
}

private func at(_ text: String, _ cursor: Int? = nil) -> ScreenSnapshot {
    ScreenSnapshot(text: text, cursorOffset: cursor ?? text.utf16.count, fieldLength: text.utf16.count)
}

@Test func periodBeforeTheNextSentence() {
    let last = chat("running late")
    // The cursor right after the insert, however long ago; or unknown, soon and with no key pressed.
    #expect(last.period(before: "See you at noon", into: "slack", context: at("running late"), keyDowns: 9, now: t0 + 600) == ". ")
    #expect(last.period(before: "See you", into: "slack", context: at("ok. running late tonight", 16), keyDowns: 7, now: t0) == ". ")
    #expect(last.period(before: "See you at noon", into: "slack", context: ScreenSnapshot(), keyDowns: 7, now: t0 + 5) == ". ")
    #expect(last.period(before: "\nSee you", into: "slack", context: ScreenSnapshot(), keyDowns: 7, now: t0 + 5) == ".")
}

@Test func noPeriodUnlessTheSentenceFollowsTheInsert() {
    let last = chat("running late"), empty = ScreenSnapshot()
    // Sent (the field is empty), typed on, or the cursor elsewhere.
    #expect(last.period(before: "See you", into: "slack", context: at(""), keyDowns: 7, now: t0 + 5) == "")
    #expect(last.period(before: "See you", into: "slack", context: at("running late, but"), keyDowns: 7, now: t0 + 5) == "")
    #expect(last.period(before: "See you", into: "slack", context: at("running late", 7), keyDowns: 7, now: t0 + 5) == "")
    // No cursor to check: a key pressed since (a send, typing) or too long ago.
    #expect(last.period(before: "See you", into: "slack", context: empty, keyDowns: 8, now: t0 + 5) == "")
    #expect(last.period(before: "See you", into: "slack", context: empty, keyDowns: 7, now: t0 + 60) == "")
    #expect(last.period(before: "See you", into: "mail", context: empty, keyDowns: 7, now: t0 + 5) == "")
    #expect(last.period(before: "", into: "slack", context: empty, keyDowns: 7, now: t0 + 5) == "")
    #expect(last.period(before: "? Really", into: "slack", context: empty, keyDowns: 7, now: t0 + 5) == "")
    var kept = last
    kept.droppedPeriod = false  // the cleanup gave it none, or the style kept it
    #expect(kept.period(before: "See you", into: "slack", context: empty, keyDowns: 7, now: t0 + 5) == "")
    var deleted = last
    deleted.deletedAt = t0 + 3
    #expect(deleted.period(before: "See you", into: "slack", context: empty, keyDowns: 7, now: t0 + 5) == "")
}

// Beeper reports the cursor at 0 whatever the field holds: go by the last insert, as without a cursor.
@Test func anUnsureCursorCountsAsNone() {
    var c = at("Send a message", 0)
    #expect(chat("running late").period(before: "See you", into: "slack", context: c, keyDowns: 7, now: t0 + 5) == "")
    c.cursorUnsure = CapturePolicy.doubtsCursor(bundleID: "com.automattic.beeper.desktop", offset: 0, fieldLength: 14)
    #expect(chat("running late").period(before: "See you", into: "slack", context: c, keyDowns: 7, now: t0 + 5) == ". ")
    #expect(chat("running late").period(before: "See you", into: "slack", context: c, keyDowns: 8, now: t0 + 5) == "")
    #expect(Pipeline.fitToCursor("running late", c, transcript: "") == "running late")  // no space after it
    #expect(!CapturePolicy.doubtsCursor(bundleID: "com.automattic.beeper.desktop", offset: 3, fieldLength: 14))
    #expect(!CapturePolicy.doubtsCursor(bundleID: "com.automattic.beeper.desktop", offset: 0, fieldLength: 0))
    #expect(!CapturePolicy.doubtsCursor(bundleID: "com.tinyspeck.slackmacgap", offset: 0, fieldLength: 14))
}
