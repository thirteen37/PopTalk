import Foundation
import Testing
@testable import PoptalkCore

// #176: an edit that names the misheard word finds it by sound. Cases are invented.

private struct Boom: Error {}

private func run(_ utterance: String, over selection: String, reply: String? = nil) async -> PipelineResult {
    await Pipeline(complete: { _, _, _, _ in
        guard let reply else { throw Boom() }
        return reply
    }, vocabulary: VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")),
       cleanupModel: "small", editModel: "big")
        .run(Request(transcript: utterance, selection: selection, context: ScreenSnapshot()))
}

private func correct(_ text: String) -> String { #"{"action":"correct","text":"\#(text)","vocabulary":null,"remember":false}"# }

// "change X to Y" heard with X as Y, or as a spelling the selection lacks: no model call (no reply would throw).
@Test(arguments: [
    ("change whether to whether", "I don't know weather the shop is open on Sunday.",
     "I don't know whether the shop is open on Sunday."),
    ("change sync to sync", "We need to sink the shared folder before lunch.",
     "We need to sync the shared folder before lunch."),
    ("change there to there", "Leave the box over their by the door.", "Leave the box over there by the door."),
    ("change piece to piece", "Could you save me a peace of the lemon cake?", "Could you save me a piece of the lemon cake?"),
    ("change than to than", "The new route is faster then the old one.", "The new route is faster than the old one."),
    ("Change Sean to Sean.", "Ask Shaun to send the invoice by Friday.", "Ask Sean to send the invoice by Friday."),
    ("change ice cream to ice cream", "We picked up some I scream for the party.", "We picked up some ice cream for the party."),
    ("change Kirsten to Kristin", "Please copy Kristen on the reply to the venue.", "Please copy Kristin on the reply to the venue."),
    ("ceiling should be ceiling", "The sealing fan in the den makes a rattling noise.",
     "The ceiling fan in the den makes a rattling noise."),
    ("change sent to sent", "I send the slides to everyone yesterday.", "I sent the slides to everyone yesterday."),
    ("change grey to grey", "The gray jacket is back in stock in medium.", "The grey jacket is back in stock in medium."),
    ("Change mail to mail.", "Did the male come yet, or should I check again later?", "Did the mail come yet, or should I check again later?"),
    ("Change anyway to anyway.", "I wasn't invited, but I went any way and had a great time.",
     "I wasn't invited, but I went anyway and had a great time."),
    ("change a lot to a lot", "We have alot of leftovers from the party.", "We have a lot of leftovers from the party."),
    ("Change there to they're.", "Their going to be late because of the bridge.", "They're going to be late because of the bridge."),
    ("principal should be principal", "The principle called a meeting with the parents.", "The principal called a meeting with the parents."),
])
func changeFindsTheWordBySound(_ said: String, _ selection: String, _ expected: String) async {
    #expect(await run(said, over: selection).outcome == .replaceSelection(expected, label: "Corrected"))
}

// #218: word boundaries differ between the selection and the spoken X, or X opens with "the" / "where it says".
@Test(arguments: [
    // Same sounds, spelled longer once split ("x" heard as "cks").
    ("change Vexmax to Vexmax", "We moved the logs into vecks macks last week.", "We moved the logs into Vexmax last week."),
    // A name heard as a word and a bit more: not an inflection when the words split differently.
    ("change Rangeto to Rangeto", "The range toe dashboard is slow today.", "The Rangeto dashboard is slow today."),
    // Two spoken words for one heard word, the stop at the join lost ("mode t…" for "mot…").
    ("change mode typist to mode typist", "I think motypus handles the forms well.", "I think mode typist handles the forms well."),
    ("change the Kestrava to Kestrava", "We booked a table at Kestraba for Friday.", "We booked a table at Kestrava for Friday."),
    ("change the Kestrava to the Kestrava", "We booked a table at Kestraba for Friday.", "We booked a table at Kestrava for Friday."),
    ("change where it says Brindlemoor to Brindlemoor", "The brindle more office closes early on Fridays.",
     "The Brindlemoor office closes early on Fridays."),
])
func changeFindsTheWordAcrossWordBoundaries(_ said: String, _ selection: String, _ expected: String) async {
    #expect(await run(said, over: selection).outcome == .replaceSelection(expected, label: "Corrected"))
}

// #218: looser sound-alikes that spell close enough: an uncommon name against the recognizer's try, a plural
// against a near-homophone.
@Test(arguments: [
    ("change Tamsonet to Tamsonet", "Ask Tom sonnet about the schedule.", "Ask Tamsonet about the schedule."),
    ("change Marovenko to Marovenko", "The parcel is from Marrow Venko in the next town.", "The parcel is from Marovenko in the next town."),
    ("change patients to patients", "The clinic sees more patience on Mondays.", "The clinic sees more patients on Mondays."),
    ("change smart lights to smart lights", "The smart lice in the hall keep turning off.", "The smart lights in the hall keep turning off."),
])
func changeFindsALooseSoundAlike(_ said: String, _ selection: String, _ expected: String) async {
    #expect(await run(said, over: selection).outcome == .replaceSelection(expected, label: "Corrected"))
}

// #220: with `followCase`, Y said lowercase takes the matched span's capitals: word by word when the counts match,
// every word when the span's are all capitalized; Y with capitals of its own, or over a lowercase span, as said.
@Test(arguments: [
    ("Dalvena", "dalvenna", "The survey was run by Dalvena last spring.", "The survey was run by Dalvenna last spring."),
    ("Tom Sonet", "tam sonnet", "Ask Tom Sonet about the schedule.", "Ask Tam Sonnet about the schedule."),
    ("Marrow Venko", "marovenko", "The parcel is from Marrow Venko today.", "The parcel is from Marovenko today."),
    ("Ash street", "oak street", "The shop on Ash street is closed.", "The shop on Oak street is closed."),
    ("sink", "sync", "We need to sink the folder.", "We need to sync the folder."),
    ("I scream", "ice cream", "We got some I scream.", "We got some ice cream."),
    ("I'll", "aisle", "Take the I'll seat.", "Take the aisle seat."),
    ("Ipone", "iPhone", "She lost her Ipone again.", "She lost her iPhone again."),
    ("Sequel", "SQL", "The report runs on Sequel queries.", "The report runs on SQL queries."),
    ("Their", "they're", "Their going home. Ask them.", "They're going home. Ask them."),
    // A capital that only opens a sentence is no name's, and a one-word span doesn't capitalize a two-word Y.
    ("Shipped", "ship it", "Shipped to the east depot first.", "Ship it to the east depot first."),
    ("Quorbit", "core bit", "Swap the Quorbit before drilling.", "Swap the core bit before drilling."),
])
func replacingWordFollowsTheSpansCapitals(_ x: String, _ y: String, _ selection: String, _ expected: String) {
    #expect(Pipeline.replacingWord(x, with: y, in: selection, followCase: true) == expected)
}

// #220: a mid-sentence name with Y said lowercase keeps its capital when found by sound. `spliceChange`'s X is
// literal, so its Y goes in as said: "Kestrel should be kestrel" lowercases it.
@Test func changeOfANameSaidLowercaseKeepsItsCapital() {
    let selection = "The survey was run by Dalvena last spring."
    #expect(Pipeline.changeBySound("change dalvenna to dalvenna", selection: selection)
        == "The survey was run by Dalvenna last spring.")
    #expect(Pipeline.spliceChange("kestrel", utterance: "Kestrel should be kestrel", selection: "We walked past the old Kestrel mill at dusk.")
        == "We walked past the old kestrel mill at dusk.")
}

// #218: a run that is no dictionary word (the recognizer's try at a name) needs only half the lead over a dictionary
// word ("mightiest" scores 0.67 against "mode typist", "motypus" 0.8).
@Test func aNameLikeRunNeedsHalfTheLeadOverADictionaryWord() async {
    #expect(await run("change mode typist to mode typist", over: "I think motypus handles the mightiest forms.").outcome
        == .replaceSelection("I think mode typist handles the mightiest forms.", label: "Corrected"))
}

// #218: still half the lead over a dictionary word, a full lead over a run that is no dictionary word either, and a
// full lead for a best run with a dictionary word in it ("motypus is the" scores 0.83).
@Test(arguments: [
    ("change mode typist to mode typist", "I think motypus fills in the midpoint forms."),  // "midpoint" 0.8, a tie
    ("change mode typist to mode typist", "Both motypus and mightypist handle the forms."),
    ("change mode typist to mode typist", "I think motypus is the mightiest of the form tools."),
])
func aNameLikeRunWithACloseRivalSaysSo(_ said: String, _ selection: String) async {
    #expect(await run(said, over: selection, reply: correct(Pipeline.changeParts(said)!.y)).outcome == .error(Pipeline.notFound))
}

// #218: nothing there sounds like the word, X's leftover words are there as said, or the closest run is unrelated.
@Test(arguments: [
    ("change the Kestrava to Kestrava", "We booked a table at the harbor for Friday."),
    ("change Rangeto to Rangeto", "The dashboard is slow today, so try again after lunch."),
    ("change where it says Brindlemoor to Brindlemoor", "The office closes early on Fridays."),
    ("change the cat to dog", "A cat sat by the door all morning."),
    ("change mode typist to mode typist", "The printer jams whenever we print the forms."),
])
func changeAcrossBoundariesWithNoClearSpanSaysSo(_ said: String, _ selection: String) async {
    #expect(await run(said, over: selection, reply: correct(Pipeline.changeParts(said)!.y)).outcome == .error(Pipeline.notFound))
}

// #218: X said twice and there as said, after "the": that word is the target, so no sound match elsewhere.
@Test(arguments: [
    ("change Zorvex to Zorvex", "Run the Zorvex sync before you leave."),
    ("Zorvex should be Zorvex", "Did the Zorvex test pass this morning?"),
    ("change the Zorvex to the Zorvex", "Run the Zorvex sync before you leave."),
])
func changeWithXThereAsSaidLeavesItToTheModel(_ said: String, _ selection: String) async {
    #expect(Pipeline.changeBySound(said, selection: selection) == nil)
    #expect(await run(said, over: selection, reply: correct(Pipeline.changeParts(said)!.y)).outcome == .error(Pipeline.notFound))
}

// #218: a run that is X with an article put in front ("the Zorvex") isn't X split differently.
@Test(arguments: [
    ("Zorvex", "Run the Zorvex sync before you leave."),
    ("there", "Leave the box by the door."),
])
func aRunGainingALeadingArticleIsNoTarget(_ x: String, _ selection: String) {
    #expect(Pipeline.soundSpan(x, x, in: selection) == nil)
}

// #218: other short words can be half of a split name ("Cal is" for "Calvis").
@Test func aSplitNameEndingInAFunctionWordIsFound() async {
    #expect(await run("change calvus to Calvis", over: "Cal is runs the nightly backup for us.").outcome
        == .replaceSelection("Calvis runs the nightly backup for us.", label: "Corrected"))
}

// No span clearly wins: the model gets it, and a short reply it can't place is reported, not pasted.
@Test(arguments: [
    ("change their to their", "They're sure the box is over there."),       // "They're" and "there" tie
    ("change the date to Friday", "The review is on Tuesday at noon."),     // a description, not a word
    ("change bear to bare", "Walk barefoot along the beach at dawn."),
    ("change cite to site", "Check the sight lines and the side door before the event."),  // "side" and "sight" close
    ("change Monday to Friday", "The review is on Tuesday at noon. Bring the draft and your notes."),
    ("change there to there", "Their car is parked over there by the gate."),  // the "there" heard may be the wrong one
    ("hear should be hear", "Did you hear that the band is playing here tonight?"),
    ("change Tim to Tom", "Tom's team won the trivia night again."),  // X spelled its own way: "team" is too far
    ("change Sean to Sean", "The package was left at the front door this afternoon."),
])
func changeWithNoClearSpanSaysSo(_ said: String, _ selection: String) async {
    #expect(await run(said, over: selection, reply: correct(Pipeline.changeParts(said)!.y)).outcome == .error(Pipeline.notFound))
}

@Test func changeWithTheWordThereStillSplices() async {
    let r = await run("change Tuesday to Thursday", over: "The review is on Tuesday at noon.", reply: correct("Thursday"))
    #expect(r.outcome == .replaceSelection("The review is on Thursday at noon.", label: "Corrected"))
}

@Test func changeTheModelLeavesUnchangedSaysSo() async {
    let selection = "The review is on Tuesday at noon."
    #expect(await run("change Wednesday to Wednesday", over: selection, reply: correct(selection)).outcome == .error(Pipeline.notFound))
}

// A bare correction the model answers with a short `correct`: the span that sounds like it, when one clearly does.
@Test(arguments: [
    ("whether", "whether", "I don't know weather the shop is open on Sunday.", "I don't know whether the shop is open on Sunday."),
    ("It should be sync.", "sync", "We need to sink the shared folder before lunch.", "We need to sync the shared folder before lunch."),
    ("ice cream", "ice cream", "We picked up some I scream for the party.", "We picked up some ice cream for the party."),
])
func bareCorrectionReplacesTheSoundAlike(_ said: String, _ reply: String, _ selection: String, _ expected: String) async {
    #expect(await run(said, over: selection, reply: correct(reply)).outcome == .replaceSelection(expected, label: "Corrected"))
}

// Not a clear enough sound-alike to change unasked: offered, rather than put in place of all the text.
@Test(arguments: [
    ("summarize", "summarized", "I summarized the notes from the call."),
    ("Thursday", "Tuesday", "The review is on Tuesday at noon."),
    ("sync", "sink", "sink the files"),
])
func bareCorrectionWithoutAClearSoundAlikeIsOffered(_ said: String, _ from: String, _ selection: String) async {
    let r = await run(said, over: selection, reply: correct(said))
    #expect(r.outcome == .error(Pipeline.notFound))
    #expect(r.nearest?.from == from && r.nearest?.to == said)
}

// Nothing there sounds like it, or a reply that isn't what was said: as before.
@Test(arguments: [
    ("postpone", "postpone", "Please shorten the summary before Friday."),
    ("sync the folder now", "sync", "We need to sink the shared folder before lunch."),
])
func bareCorrectionWithoutASoundAlikeIsUnchanged(_ said: String, _ reply: String, _ selection: String) async {
    #expect(await run(said, over: selection, reply: correct(reply)).outcome == .replaceSelection(reply, label: "Corrected"))
}

// The bench scores "couldn't find" as the selection left unchanged, which a negative case expects.
@Test func benchScoresNotFoundAsNothing() throws {
    let c = try BenchCase.load(jsonl: #"{"id":"e-x","kind":"edit","transcript":"change sync to sync","selection":"The printer is out of paper.","expectAnyOf":[""]}"#)[0]
    let run = c.score(PipelineResult(outcome: .error(Pipeline.notFound)), seconds: 0)
    #expect(run.passed && run.action == "nothing")
}

// #185: the model calls a bare correction `replace`, its reply mostly the utterance's words: the sound-alike as for
// `correct`.
private func replace(_ text: String) -> String { #"{"action":"replace","text":"\#(text)","vocabulary":null,"remember":false}"# }

@Test(arguments: [
    ("it should be sync", "It should be synced.", "We need to sink the shared folder before lunch.",
     "We need to sync the shared folder before lunch."),
    ("whether", "Whether.", "I don't know weather the shop is open on Sunday.", "I don't know whether the shop is open on Sunday."),
])
func bareCorrectionTheModelCallsReplace(_ said: String, _ reply: String, _ selection: String, _ expected: String) async {
    #expect(await run(said, over: selection, reply: replace(reply)).outcome == .replaceSelection(expected, label: "Corrected"))
}

// A real replace, a reply of the selection's words, or no clear sound-alike: replaced as before.
@Test(arguments: [
    ("rewrite this more formally", "We must synchronise the shared folder prior to lunch.", "We need to sink the shared folder before lunch."),
    ("shorter", "Sink the folder before lunch.", "We need to sink the shared folder before lunch."),
    ("good morning", "Good morning.", "We need to sink the shared folder before lunch."),
])
func replaceThatIsNoBareCorrectionStillReplaces(_ said: String, _ reply: String, _ selection: String) async {
    #expect(await run(said, over: selection, reply: replace(reply)).outcome == .replaceSelection(reply, label: "Replaced"))
}

// #185: a common word isn't offered for the vocabulary; a name still is.
private func offering(_ text: String, _ term: String) -> String {
    #"{"action":"correct","text":"\#(text)","vocabulary":{"text":"\#(term)","aliases":[]},"remember":false}"#
}

@Test func correctionToACommonWordOffersNothing() async {
    let r = await run("whether", over: "I don't know weather the shop is open on Sunday.", reply: offering("whether", "whether"))
    #expect(r.outcome == .replaceSelection("I don't know whether the shop is open on Sunday.", label: "Corrected"))
    #expect(r.vocabularyOffer == nil)
}

@Test func correctionToANameIsStillOffered() async {
    let r = await run("Yarrowly", over: "Send the invoice to Yarrow Lee by Friday.",
                      reply: offering("Send the invoice to Yarrowly by Friday.", "Yarrowly"))
    #expect(r.vocabularyOffer?.text == "Yarrowly")
}


// An edit that finds no word offers the closest one, and changes nothing by itself.
@Test(arguments: [
    ("change tram to bus", "The train leaves at noon.", "bus", "train", "The bus leaves at noon."),
    ("change blanket to towel", "Put the bracket by the door.", "towel", "bracket", "Put the towel by the door."),
])
func notFoundOffersTheNearestWord(_ said: String, _ selection: String, _ reply: String, _ from: String, _ text: String) async {
    let r = await run(said, over: selection, reply: correct(reply))
    #expect(r.outcome == .error(Pipeline.notFound))
    #expect(r.nearest == NearestChange(from: from, to: reply, text: text))
    #expect(r.trace.last?.name == "nearest" && r.trace.last?.fired == true)
}

@Test(arguments: [
    ("change the Kestrava to Kestrel", "We booked a table at the harbor for Friday."),  // nothing close
    ("change Monday to Friday", "See you on Tuesday after lunch."),
    ("change tram to bus", "The tram passes the tram stop."),  // there as said, twice
    ("change lantern to lantern", "Hang the lantern by the door."),  // no neighbour offered with it
    ("change tram to uppercase", "The train leaves at noon."),  // an instruction
    ("make it shorter", "The train leaves at noon."),
])
func nothingCloseOffersNothing(_ said: String, _ selection: String) {
    #expect(Pipeline.nearestChange(said, selection: selection) == nil)
}

// A run with more words than X is offered only when it is X heard split.
@Test func theNearestWordComesWithoutItsNeighbour() {
    let near = Pipeline.nearestChange("change banister to railing", selection: "Paint the ban sister green.")
    #expect(near?.from == "ban sister")
    #expect(Pipeline.nearestChange("change trams to buses", selection: "The train is late.")?.from == "train")
    // One letter in Y is fine to offer, a spelling that can't be read isn't.
    #expect(Pipeline.nearestChange("change tram to vitamin C", selection: "The train is late.")?.to == "vitamin C")
    #expect(Pipeline.nearestChange("change tram to foo B A R", selection: "The train is late.") == nil)
}

@Test func aChangeThatWorksOffersNothing() async {
    let r = await run("change noon to one", over: "The train leaves at noon.")
    #expect(r.outcome == .replaceSelection("The train leaves at one.", label: "Corrected"))
    #expect(r.nearest == nil)
}

// X there once, but the model didn't make the change: offered as said, and an article gives way to Y's own determiner.
@Test(arguments: [
    ("change tram to vitamin C", "The tram leaves at noon.", "The vitamin C leaves at noon."),
    ("change the final draft to this version", "Send the final draft today.", "Send this version today."),
])
func aWordThereAsSaidIsOffered(_ said: String, _ selection: String, _ text: String) {
    #expect(Pipeline.nearestChange(said, selection: selection)?.text == text)
}

@Test func anEditThatChangesNothingSaysSo() async {
    let r = await run("tidy this up", over: "The train leaves at noon.", reply: #"{"action":"edit","text":"The train leaves at noon.","vocabulary":null,"remember":false}"#)
    #expect(r.outcome == .nothing)
    #expect(r.modelAction == "edit")
}

// Homophones are heard alike: the one in the text that isn't the word heard is meant, or else the other spelling is wanted.
@Test(arguments: [
    ("change right to right", "Please write at the lights.", "write", "right", "Please right at the lights."),
    ("change write to left", "Turn right at the lights.", "right", "left", "Turn left at the lights."),
    ("change sync to sync", "The dishes are in the sync.", "sync", "sink", "The dishes are in the sink."),
    ("Change right to right.", "Right a letter to the school.", "right", "write", "Write a letter to the school."),
    ("change write to right", "Please right a letter.", "right", "write", "Please write a letter."),
    ("change there to there", "Their dog is over there.", "their", "there", "There dog is over there."),
    ("change buy to buy", "Stop by some milk.", "by", "buy", "Stop buy some milk."),
])
func aHomophoneIsOffered(_ said: String, _ selection: String, _ from: String, _ to: String, _ text: String) {
    #expect(Pipeline.nearestChange(said, selection: selection) == NearestChange(from: from, to: to, text: text))
}

@Test func theOtherHomophoneIsOfferedWithoutTheModel() async {
    let r = await run("change sync to sync", over: "The dishes are in the sync.")  // a model call would throw
    #expect(r.outcome == .error(Pipeline.notFound))
    #expect(r.nearest?.to == "sink")
}

@Test(arguments: [
    ("change sync to sync", "Sync the sync folder."),  // which one?
    ("change right to right", "Write it down and write it up."),
    ("change lamp to lamp", "The lamp is on."),  // no homophone
])
func noHomophoneToOffer(_ said: String, _ selection: String) {
    #expect(Pipeline.homophoneChange(said, selection: selection) == nil)
}
