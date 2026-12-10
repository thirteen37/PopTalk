import Foundation
import Testing
@testable import PoptalkCore

// #182 step 2: the reply aligned to the transcript, and the repairs that read the alignment.

@Test func alignmentPairsKeptWordsInOrder() {
    let a = Alignment(said: "So, um, can you send Priya's notes today", wrote: "Can you send Priya’s notes over today?")
    #expect(a.said.map(\.word) == ["so", "um", "can", "you", "send", "priya's", "notes", "today"])
    #expect(a.to == [nil, nil, 0, 1, 2, 3, 4, 6])
    #expect(a.from == [2, 3, 4, 5, 6, nil, 7])
    let t = "it's a ‘test’"
    #expect(Alignment.tokens(t).map { String(t[$0.range]) } == ["it's", "a", "‘test’"].map { $0.replacingOccurrences(of: "‘", with: "") }
            || Alignment.tokens(t).map(\.word) == ["it's", "a", "test"])
}

@Test func repairsReadTheAlignment() {
    let cases: [(said: String, reply: String, want: String)] = [
        ("Thanks for the review,\nBob", "Thanks for the review, Bob", "Thanks for the review,\nBob"),
        ("Hi team,\n\nThe build is green.\nThanks", "Hi team, the build is green. Thanks", "Hi team,\n\nthe build is green.\nThanks"),
        ("Milk,\neggs", "Eggs and milk", "Eggs and milk"),
        ("No, send the report by Friday.", "Send the report by Friday.", "No, send the report by Friday."),
        ("No, send the report by Friday.", "No, send the report by Friday.", "No, send the report by Friday."),
        ("Sorry, I'll be late.", "I'll be late.", "Sorry, I'll be late."),
        ("No, never mind, send it Monday.", "Send it Monday.", "Send it Monday."),
        ("So can you send the notes?", "Can you send the notes?", "So can you send the notes?"),
        ("Yes, I can pick up the keys on Thursday.", "I can pick up the keys on Thursday.", "Yes, I can pick up the keys on Thursday."),
        ("Great. Can you book the same table?", "Can you book the same table?", "Great. Can you book the same table?"),
        ("And, um, I mean, the vet said Monday.", "The vet said Monday.", "And, the vet said Monday."),
        ("So the plan is set.", "Our plan is set.", "Our plan is set."),
        // The reply's first word must be aligned to a word said after the openers, not just be one of them.
        ("By the way, the spare keys are under the blue flower pot.", "the way, the spare keys are under the blue flower pot.",
         "the way, the spare keys are under the blue flower pot."),
        ("So the notes can you send them over to the team?", "Can the notes you send them over to the team?",
         "Can the notes you send them over to the team?"),
    ]
    for c in cases {
        #expect(Pipeline.repairs.reduce(c.reply) { $1.run($0, c.said, "") } == c.want, "\(c.said)")
    }
}
