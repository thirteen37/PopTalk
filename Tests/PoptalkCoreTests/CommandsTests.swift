import Foundation
import Testing
@testable import PoptalkCore

// #182: one table of spoken commands and cues.

@Test func saidFindsWholePhrasesLongestFirst() {
    #expect(Commands.said(in: "Thanks, New  Line, Bob").map(\.phrase) == ["new line"])
    #expect(Commands.said(in: "the newline character and a period piece").map(\.phrase) == ["period"])
    #expect(Commands.said(in: "Tuesday, or rather Thursday. Never mind.").map(\.phrase) == ["or rather", "never mind"])
    #expect(Commands.said(in: "open parenthesis see below close paren").map(\.act) == [.parenOpen, .parenClose])
    #expect(Commands.said(in: "I know nothing about it").isEmpty)
}

@Test func censusCountsTranscriptsNotText() {
    let c = Commands.census([
        "Thanks for the review, new line, Bob",          // layout, executed
        "Draw a new line on the chart.",                 // layout said, not executed
        "Are we on for lunch question mark",             // layout said, not executed
        "Book it for Tuesday. Scratch that. Book it for Friday.",  // cancel, executed
        "Never mind, I found it.",                       // cancel said, not executed
        "Meet at three, no, four.",                      // correction said
        "The report is done.",
    ])
    #expect(c.dictations == 7)
    #expect(c.withPhrase == [.layout: 3, .cancel: 2, .correction: 1])
    #expect(c.executed == [.layout: 1, .cancel: 1])
    #expect(c.perPhrase == ["new line": 2, "question mark": 1, "scratch that": 1, "never mind": 1, "no": 1])
}
