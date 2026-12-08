import Foundation
import Testing
@testable import PoptalkCore

// #59: spoken numbers → digits (inverse text normalization), house style.
private func n(_ s: String) -> String { Pipeline.correctSmallNumbers(Pipeline.spokenNumbers(s)) }

@Test(arguments: [
    // The report.
    ("Okay to proceed with fifty two. Um and for fifty one let's strip it locally at first launch.",
     "Okay to proceed with 52. Um and for 51 let's strip it locally at first launch."),
    // Compound and large numbers.
    ("one hundred and five", "105"),
    ("two thousand twenty six", "2026"),
    ("Fifty-two cards", "52 cards"),
    ("about seventy five thousand users", "about 75,000 users"),
    ("twenty five hundred words", "2500 words"),
    ("three point five", "3.5"),
    ("pi is three point one four", "pi is 3.14"),
    // Ten and up.
    ("we have ten days", "we have 10 days"),
    ("ten or twenty", "10 or 20"),
    // Small numbers after cue words.
    ("see issue five", "see issue 5"),
    ("Version two ships", "Version 2 ships"),
    ("go to page three, step four", "go to page 3, step 4"),
    ("merge PR seven", "merge PR 7"),
    ("the Q three okrs", "the Q3 okrs"),
    ("ship v two", "ship v2"),
    ("ticket # nine", "ticket #9"),
    ("option one is best", "option 1 is best"),
    // Units.
    ("twenty five percent", "25%"),
    ("five percent of three point five percent", "5% of 3.5%"),
    ("five dollars", "$5"),
    ("it costs fifty dollars", "it costs $50"),
    // Times.
    ("three thirty pm", "3:30 PM"),
    ("nine am tomorrow", "9 AM tomorrow"),
    ("at seven oh five p.m.", "at 7:05 PM"),
    ("twelve fifteen am", "12:15 AM"),
    // Ordinals.
    ("the twenty first century", "the 21st century"),
    ("one hundred and third run", "103rd run"),
    ("thirty third floor", "33rd floor"),
    // "second" is never an ordinal: a fifty second delay is 50 seconds.
    ("a fifty second delay", "a 50 second delay"),
])
func spokenNumbersBecomeDigits(_ said: String, _ written: String) {
    #expect(n(said) == written)
}

@Test(arguments: [
    "one of my",
    "two people",
    "one or two",
    "a hundred times",
    "a hundred and fifty",
    "a thousand thanks",
    "first",
    "the second time, third time",
    "the tenth time",
    "count one two three",
    "one, two, three",
    "at nine",
    "twelve fifty",
    "twelve fifty dollars",
    "nineteen ninety nine",
    "it's already 52 and 3.5%",
    "point five",
    "zero",
    "everyone and nobody",
    "the one's mine",
])
func numbersThatStayWords(_ said: String) {
    #expect(n(said) == said)
}

private func dictate(_ transcript: String, reply: String) async -> Outcome {
    let p = Pipeline(complete: { _, _, _, _ in reply },
                     vocabulary: VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
                     cleanupModel: "s", editModel: "b")
    return await p.run(Request(transcript: transcript, selection: nil, context: ScreenSnapshot())).outcome
}

@Test func modelAndRawFallbackGetDigits() async {
    let said = "seventy five thousand twenty two items over thirty one days, ninety nine percent done"
    let digits = "75,022 items over 31 days, 99% done"
    // The drop guard (#47) compares against the normalized transcript, so words → digits isn't lost content.
    #expect(await dictate(said, reply: "75,022 items over 31 days, 99% done.") == .insert("75,022 items over 31 days, 99% done.", label: "Dictated"))
    #expect(await dictate(said, reply: "") == .insert(digits, label: "Dictated (raw)"))
}

// #66: NeMo's wins, ported.
@Test(arguments: [
    // Cents join a dollar amount; bare cents stay a unit word ("50 cents", not ¢ or $0.50).
    ("five dollars and fifty cents", "$5.50"),
    ("twelve dollars and five cents", "$12.05"),
    ("it was twenty dollars ninety nine cents", "it was $20.99"),
    ("one dollar and one cent", "$1.01"),
    ("fifty cents", "50 cents"),
    // "second" after a tens word is an ordinal, unless it's the unit of a duration.
    ("she finished twenty second", "she finished 22nd"),
    ("the twenty second floor", "the 22nd floor"),
    ("one hundred twenty second", "122nd"),
    ("the thirty second timeout", "the 30 second timeout"),
    ("wait for the forty second mark", "wait for the 40 second mark"),
    ("a twenty second wait", "a 20 second wait"),
    ("give it a twenty second head start", "give it a 20 second head start"),
    ("twenty two second delay", "22 second delay"),
    // Negatives: a sign word before a number, ASCII hyphen-minus.
    ("negative five degrees", "-5 degrees"),
    ("minus five", "-5"),
    ("it dropped to minus twelve point five", "it dropped to -12.5"),
    ("ten minus two", "10 minus two"),
    ("plus or minus fifty", "plus or minus 50"),
    ("20 minus fifteen", "20 minus 15"),
])
func nemoWins(_ said: String, _ written: String) {
    #expect(n(said) == written)
}

// #106: a 0–9 word corrected to a number written as digits goes to digits too, so the model never sees a mixed
// "three actually 20" (v6 wrote "two" for it). Upward only: "30 actually three" already comes out right.
@Test(arguments: [
    ("we need three actually twenty extra chairs", "we need 3 actually 20 extra chairs"),
    ("we need three actually 20 extra chairs", "we need 3 actually 20 extra chairs"),
    ("save us two make that thirty seats", "save us 2 make that 30 seats"),
    ("save us two make it thirty seats", "save us 2 make it 30 seats"),
    ("five no wait fifty", "5 no wait 50"),
    ("five no fifty", "5 no 50"),
    ("five wait fifty", "5 wait 50"),
    ("nine i mean ninety spaces", "9 i mean 90 spaces"),
    ("seven sorry seventy tags", "7 sorry 70 tags"),
    ("Seven, sorry, I mean seventy", "7, sorry, I mean 70"),
    ("three actually fifteen percent", "3 actually 15%"),
    ("four actually forty five dollars", "4 actually $45"),
])
func correctedSmallNumberGetsDigits(_ said: String, _ written: String) {
    #expect(n(said) == written)
}

@Test(arguments: [
    "60 no wait 16",
    "three people actually 20 came",
    "I have two, actually",
    "one, sorry",
    "actually two of them",
    "wait three minutes",
    "no one came",
    "two make that six",
])
func correctionLookalikesUnchanged(_ said: String) {
    #expect(n(said) == said)
}

@Test func correctionDownKeepsSmallWord() {
    #expect(n("thirty actually three") == "30 actually three")
}

@Test(arguments: [
    "five cents",
    "five minus two",
    "negative feedback",
    "the second floor",
    "two second delay",
    "minus the fifth one",
])
func nemoWinsThatStayWords(_ said: String) {
    #expect(n(said) == said)
}

// #125: a number run next to number words it can't absorb backs off, so the model never sees a half-converted mix
// ("20 oh five", "$12 50", "ten twelve and 14"): the whole phrase stays words and the model writes it.
@Test(arguments: [
    "the old footbridge was repainted in twenty oh five",
    "the meeting room is eleven oh five",
    "the parking meter takes twelve dollars fifty for the afternoon",
    "the shop only had sizes ten twelve and fourteen in stock",
    "sizes eight, ten and twelve",
    "between five and ten",
    "do step one and two",
])
func groupedNumbersBackOff(_ said: String) {
    #expect(n(said) == said)
}

@Test(arguments: [
    ("ten and twenty", "10 and 20"),
    ("issue twelve and thirteen", "issue 12 and 13"),
    ("ten, twenty and thirty", "10, 20 and 30"),
    ("ten percent and twenty percent", "10% and 20%"),
    ("it was five dollars, twenty people came", "it was $5, 20 people came"),
    ("the first ten people", "the first 10 people"),
    ("the twenty first and twenty second", "the 21st and 22nd"),
])
func numberListsThatAllConvertStay(_ said: String, _ written: String) {
    #expect(n(said) == written)
}

// #136: "am" before "I" is the verb, not a time, when no minutes say otherwise.
@Test(arguments: [
    "Which one am I supposed to use?",
    "one am I",
    "two am I right",
    "what time am I",
    "we land at 1 am",
])
func amBeforeIStaysAVerb(_ said: String) {
    #expect(n(said) == said)
}

@Test(arguments: [
    ("meet at one am", "meet at 1 AM"),
    ("ten am tomorrow", "10 AM tomorrow"),
    ("seven thirty am", "7:30 AM"),
    ("one a.m.", "1 AM"),
    ("the alarm went off at one am.", "the alarm went off at 1 AM."),
    ("seven thirty am I think", "7:30 AM I think"),
    ("one a.m. I think", "1 AM I think"),
])
func spokenTimesStillBecomeDigits(_ said: String, _ written: String) {
    #expect(n(said) == written)
}

// #182 step 8: a unit corrected to another of its kind keeps the number ("6 days, no, months" is 6 months).
@Test(arguments: [
    ("It will take 6 days, no, months to rebuild the fence.", "It will take 6 months to rebuild the fence."),
    ("The renovation will take 12 weeks, no, months.", "The renovation will take 12 months."),
    ("The sauce needs to simmer for 20 seconds, I mean minutes.", "The sauce needs to simmer for 20 minutes."),
    ("We ordered 15 grams, sorry, kilos of flour for the bake sale.", "We ordered 15 kilos of flour for the bake sale."),
    ("The trail is nine miles. No, kilometers long.", "The trail is nine kilometers long."),
    ("Give it 2 hours no wait days", "Give it 2 days"),
    ("It weighs 1.5 pounds, make that kilos.", "It weighs 1.5 kilos."),
])
func correctedUnitKeepsTheNumber(_ said: String, _ written: String) {
    #expect(Pipeline.correctUnits(said) == written)
}

@Test(arguments: [
    "We have 3 weeks, no days off, and a deadline.",   // "no" without its own pause negates what follows
    "It takes 20 minutes, actually hours if you count traffic.",  // a weak cue: left to the model
    "I waited 6 days, not months.",
    "She ran 5 miles, no, minutes after lunch.",  // not the same kind of unit
    "It took 6 days, no, 8 months.",  // a number of its own: the model's kind of correction
    "Wait a few days, no, months.",  // no number to keep
    "It lasted 6 days, no, days.",
])
func otherUnitPhrasesStay(_ said: String) {
    #expect(Pipeline.correctUnits(said) == said)
}

@Test func verbatimKeepsAUnitCorrection() {
    let said = "It will take 6 days, no, months to rebuild the fence."
    #expect(Pipeline.dictationPrepass(said, cleanup: .verbatim) == said)
    #expect(Pipeline.dictationPrepass("It will take twelve weeks, no, months.") == "It will take 12 months.")
}
