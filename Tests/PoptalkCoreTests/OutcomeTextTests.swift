import Testing
@testable import PoptalkCore

@Test func outcomeTruncatesLongTextInTheMiddle() {
    let long = String(repeating: "a", count: 50) + String(repeating: "b", count: 50)
    #expect(OutcomeText.middle(long, limit: 21) == String(repeating: "a", count: 10) + "…" + String(repeating: "b", count: 10))
    #expect(OutcomeText.middle("short", limit: 21) == "short")
}

// #82: the overlay caps the outcome's height; `fit` cuts the middle until it fits, keeping start and end.
@Test func outcomeFitKeepsStartAndEnd() {
    #expect(OutcomeText.fit("short") { $0.count <= 11 } == "short")
    #expect(OutcomeText.fit("abcdefghijklmnopqrstuvwxyz") { $0.count <= 11 } == "abcde…vwxyz")
    let lines = (1...8).map(String.init).joined(separator: "\n")
    #expect(OutcomeText.fit(lines) { $0.split(separator: "\n").count <= 4 } == "1\n2…\n7\n8")
}

@Test func outcomeCutsTheMiddleBetweenWords() {
    #expect(OutcomeText.middle("one two three four five six", limit: 12) == "one… six")
}

private let four = "One two. Three four! Five six?\nSeven eight"

@Test func outcomeSentencesSplitAtStopsAndLineBreaks() {
    #expect(OutcomeText.sentences(four).map { String(four[$0]) } == ["One two.", "Three four!", "Five six?", "Seven eight"])
    // A stop inside a word (a version, a URL) doesn't end a sentence; a closing quote after one does.
    let s = "Use v1.2 at example.com now. He said \"done.\" Then  left.  "
    #expect(OutcomeText.sentences(s).map { String(s[$0]) } == ["Use v1.2 at example.com now.", "He said \"done.\"", "Then  left."])
    #expect(OutcomeText.sentences("  ").isEmpty)
}

/// Words in the kept pieces: a stand-in for the overlay's height check.
private func count(_ pieces: [Range<String.Index>?]) -> Int {
    pieces.compactMap { $0 }.reduce(0) { $0 + four[$1].split(whereSeparator: \.isWhitespace).count }
}

// #184: an outcome over the cap keeps whole sentences, the gaps shown as "···".
@Test func outcomeFoldKeepsTheChangedSentencesOnly() {
    let five = four.range(of: "Five")!
    func fold(_ marks: [Range<String.Index>], _ n: Int) -> String? {
        OutcomeText.fold(four, keeping: marks) { count($0) <= n }.map { OutcomeText.joined(four, $0) }
    }
    #expect(fold([five], 8) == four)  // fits whole
    #expect(fold([five], 2) == "··· Five six? ···")  // only the sentence with a change
    #expect(fold([four.range(of: "Three")!, five], 4) == "··· Three four! Five six? ···")  // side by side: one piece
    #expect(fold([four.range(of: "Three")!, five], 3) == nil)  // the changed sentences alone don't fit
}

@Test func outcomeFoldWithoutChangesKeepsTheStartAndEnd() {
    func fold(_ n: Int) -> String? { OutcomeText.fold(four, keeping: []) { count($0) <= n }.map { OutcomeText.joined(four, $0) } }
    #expect(fold(4) == "One two. ··· Seven eight")
    #expect(fold(6) == "One two. Three four! ··· Seven eight")
    #expect(fold(1) == nil)  // not even one sentence
    #expect(OutcomeText.fold("one long sentence", keeping: []) { _ in false } == nil)
}
