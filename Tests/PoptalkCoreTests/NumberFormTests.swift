import Testing
@testable import PoptalkCore

@Test(arguments: [
    // Said twice: the other form, whichever way the recognizer wrote it.
    ("change 20 to 20", "We need twenty chairs.", "We need 20 chairs."),
    ("change twenty to twenty", "We need 20 chairs.", "We need twenty chairs."),
    ("change 20 to 20", "We need 20 chairs.", "We need twenty chairs."),
    ("Change the 20 to 20.", "We need twenty chairs.", "We need 20 chairs."),
    ("change 20 to twenty", "We need 20 chairs.", "We need twenty chairs."),
    ("change 45 to 45", "Order twenty chairs and forty-five plates.", "Order twenty chairs and 45 plates."),
    ("change 45 to 45", "Order 45 plates.", "Order forty-five plates."),
    ("change third to third", "It's on the 3rd floor.", "It's on the third floor."),
    ("change 20 to 20", "20 chairs came.", "Twenty chairs came."),
    ("change 3 to 3", "Order three tables.", "Order 3 tables."),
    // X as the text has it.
    ("change 20 to 30", "We need twenty chairs.", "We need 30 chairs."),
    ("change 20 chairs to 20 tables", "We need twenty chairs.", "We need 20 tables."),
])
func aNumberSaidIsTheOneWritten(said: String, selection: String, expected: String) {
    #expect(Pipeline.changeAsSaid(Pipeline.editSaid(said, selection: selection), selection: selection) == expected)
}

@Test(arguments: [
    ("change two to two", "I want two go."),  // "to"
    ("change 1984 to 1984", "In 1984 it rained."),  // a year
    ("change 20 to 20", "We need chairs."),
    ("change red to blue", "Twenty red chairs."),
    ("change the third red to blue", "Red on the 3rd floor, red and red."),
    ("spell out the abbreviations", "20 PRs."),
    ("spell out 30", "We need 20 chairs."),
    ("make this shorter by 20 words", "We need twenty chairs."),
])
func otherwiseNumbersStayAsSaid(said: String, selection: String) {
    #expect(Pipeline.editSaid(said, selection: selection) == said)
}

@Test func aNumberInAnInstructionIsAsWritten() {
    #expect(Pipeline.editSaid("change the 20 to a numeral", selection: "We need twenty chairs.") == "change the twenty to a numeral")
    #expect(Pipeline.editSaid("Spell out the numbers.", selection: "20 chairs, 3 tables.") == "write the numbers as words")
    #expect(Pipeline.editSaid("Spell out twenty.", selection: "20 chairs, 3 tables.") == "change 20 to twenty")
}

@Test func numbersAreFoundInBothForms() {
    let found = Pipeline.writtenNumbers("Order 20 chairs, forty-five plates, the 3rd cup, $15, 2:30, twelve fifty and one hundred and five forks.")
    #expect(found.map(\.text) == ["20", "forty-five", "3rd", "one hundred and five"])
    #expect(found.map(\.value) == [20, 45, 3, 105])
    #expect(Pipeline.writtenNumbers("112 121st 300 7").map(Pipeline.otherForm) == ["one hundred twelve", "one hundred twenty-first", "three hundred", "seven"])
    #expect(Pipeline.writtenNumbers("twenty-first, twelfth, two thousand").map(Pipeline.otherForm) == ["21st", "12th", "2000"])
}

@Test(arguments: [
    ("change noted os to note os", "Open noted OS now.", "Open note OS now."),
    ("change pdf to csv", "Send the PDF today.", "Send the CSV today."),
    ("change pdf to file", "Send the PDF today.", "Send the file today."),
    // Capitals the recognizer added on its own.
    ("Change I Wanna to You Wanna", "Now I wanna see the end.", "Now you wanna see the end."),
    ("Change I Wanna to You Wanna", "I wanna see the end.", "You wanna see the end."),
    ("Change Grays to Greys", "Look at the grays today.", "Look at the greys today."),
    ("Change Noted Os to Note Os", "Open noted OS now.", "Open note OS now."),
    // Capitals that were meant.
    ("change tolly to Dolly", "Ask tolly about it.", "Ask Dolly about it."),
    ("Change new york to New York", "I love new york.", "I love New York."),
])
func anAbbreviationKeepsItsCapitals(said: String, selection: String, expected: String) {
    #expect(Pipeline.changeAsSaid(said, selection: selection) == expected)
}
