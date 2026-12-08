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

// Not a sound-alike, an inflection, too long to be a correction, or over a short selection: as before.
@Test(arguments: [
    ("shorter", "shorter", "Please shorten the summary before Friday."),
    ("summarize", "summarize", "I summarized the notes from the call."),
    ("Thursday", "Thursday", "The review is on Tuesday at noon."),
    ("sync the folder now", "sync", "We need to sink the shared folder before lunch."),
    ("sync", "sync", "sink the files"),
])
func bareCorrectionWithoutAClearSoundAlikeIsUnchanged(_ said: String, _ reply: String, _ selection: String) async {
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

