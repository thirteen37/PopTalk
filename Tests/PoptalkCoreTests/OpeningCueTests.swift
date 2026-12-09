import Foundation
import Testing
@testable import PoptalkCore

// #105: E2B v6 deletes a "No"/"Sorry" that opens the dictation, as if it were a self-correction.
private func dictate(_ transcript: String, selection: String? = nil, reply: String) async -> Outcome {
    let p = Pipeline(complete: { _, _, _, _ in reply },
                     vocabulary: VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
                     cleanupModel: "s", editModel: "b")
    return await p.run(Request(transcript: transcript, selection: selection, context: ScreenSnapshot())).outcome
}

@Test func heldOutNoIsPutBack() async {
    #expect(await dictate("no the review is still on for today", reply: "The review is still on for today.")
            == .insert("No, the review is still on for today.", label: "Dictated"))
}

@Test func openingCueCasing() {
    func fix(_ out: String, _ said: String) -> String { Pipeline.restoreOpeningCue(out, transcript: said) }
    #expect(fix("The review is on.", "no the review is on") == "No, the review is on.")
    #expect(fix("Tuesday works.", "No, Tuesday works.") == "No, Tuesday works.")
    #expect(fix("Tuesday works.", "no Tuesday works") == "No, Tuesday works.")
    #expect(fix("I didn't catch your name.", "sorry i didn't catch your name") == "Sorry, I didn't catch your name.")
    #expect(fix("I'm on my way.", "wait I'm on my way") == "Wait, I'm on my way.")
    #expect(fix("The old one was faster.", "actually the old one was faster") == "Actually, the old one was faster.")
    // A capital that only starts a sentence in the transcript isn't a name.
    #expect(fix("The review is on.", "No. The review is on.") == "No, the review is on.")
    // Acronyms keep their case.
    #expect(fix("API is down.", "no api is down") == "No, API is down.")
    // #148: "forget the" mid-sentence is no cancel, so the opener still goes back.
    #expect(fix("I always forget the door code.", "no I always forget the door code") == "No, I always forget the door code.")
}

@Test func openingCueAfterFiller() {
    #expect(Pipeline.restoreOpeningCue("The review is on.", transcript: "um, no the review is on") == "No, the review is on.")
    #expect(Pipeline.restoreOpeningCue("The review is on.", transcript: "uh no the review is on") == "No, the review is on.")
}

@Test func openingCueLeftAlone() async {
    func fix(_ out: String, _ said: String) -> String { Pipeline.restoreOpeningCue(out, transcript: said) }
    // Already there, or a phrase starting with the word.
    #expect(fix("No problem, I'll send it.", "no problem i'll send it") == "No problem, I'll send it.")
    #expect(fix("No, the review is on.", "no the review is on") == "No, the review is on.")
    #expect(fix("Sorry, I'm late.", "sorry i'm late") == "Sorry, I'm late.")
    // Not opening the transcript; a word only starting with a cue.
    #expect(fix("The review is Thursday.", "the review is tuesday no thursday") == "The review is Thursday.")
    #expect(fix("Nothing changed.", "nothing changed") == "Nothing changed.")
    #expect(fix("Notes are ready.", "notes are ready") == "Notes are ready.")
    // Empty output.
    #expect(fix("", "no the review is on") == "")
    // A spoken cancel later on may take the opener with it.
    #expect(fix("It's off.", "no the review is on. never mind, it's off") == "It's off.")
    #expect(fix("It's off.", "no the review is on. Forget it, it's off") == "It's off.")
    // Raw fallback: the guards rejected the reply, so the raw transcript goes in unchanged.
    #expect(await dictate("no the review is still on for today", reply: "")
            == .insert("no the review is still on for today", label: "Dictated (raw)"))
    // Whole-dictation cancel: nothing is inserted.
    #expect(await dictate("no the review is still on. scratch that.", reply: "The review is still on.") == .nothing)
    // Edits never get it.
    #expect(await dictate("no make it formal", selection: "hey there",
                          reply: #"{"action":"edit","text":"Hello there.","vocabulary":null,"remember":false}"#)
            == .replaceSelection("Hello there.", label: "Edited"))
}

// #171: E2B v7 drops a word that opens the dictation ("So", "And", "Oops,"), often with waffle after it.
@Test func openerIsPutBack() async {
    func fix(_ out: String, _ said: String) -> String { Pipeline.restoreOpener(out, transcript: said) }
    #expect(fix("Are the volunteers still meeting?", "So are the volunteers still meeting?") == "So are the volunteers still meeting?")
    #expect(fix("The plumber can come back.", "and the plumber can come back") == "And the plumber can come back.")
    // With waffle after it: only the opener goes back, the false start stays out.
    #expect(fix("The bakery closes early.", "So we, the bakery closes early.") == "So the bakery closes early.")
    #expect(fix("The rehearsal moved.", "Okay, so, the rehearsal moved.") == "Okay, so, the rehearsal moved.")
    #expect(fix("The rehearsal moved.", "okay so the rehearsal moved") == "Okay so the rehearsal moved.")
    #expect(fix("I think the garden needs shade.", "Well, I, I think the garden needs shade.") == "Well, I think the garden needs shade.")
    // An interjection keeps the transcript's mark after it; a sentence of its own keeps the next capital.
    #expect(fix("I sent it to the old address.", "Oops, I sent it to the old address.") == "Oops, I sent it to the old address.")
    #expect(fix("Can you book the table?", "Great. Can you book the table?") == "Great. Can you book the table?")
    #expect(fix("The keys are under the pot.", "By the way, the keys are under the pot.") == "By the way, the keys are under the pot.")
    // Names keep their capital.
    #expect(fix("Priya can come back.", "and Priya can come back") == "And Priya can come back.")
    // #208: an opening "like" with no pause after it is a word ("like the blue one"), not filler.
    #expect(fix("The blue one.", "Like the blue one") == "Like the blue one.")
    #expect(fix("GPS.", "Like G P S") == "Like GPS.")
    // In the pipeline, after the hesitation strip.
    #expect(await dictate("But, uh, the ferry only runs twice a day.", reply: "The ferry only runs twice a day.")
            == .insert("But, the ferry only runs twice a day.", label: "Dictated"))
    #expect(await dictate("Like G P S", reply: "GPS.") == .insert("Like GPS.", label: "Dictated"))
}

@Test func openerLeftAlone() {
    func fix(_ out: String, _ said: String) -> String { Pipeline.restoreOpener(out, transcript: said) }
    // Already there, in any case or spelling.
    #expect(fix("So, the bakery closes early.", "so the bakery closes early") == "So, the bakery closes early.")
    #expect(fix("Okay, the rehearsal moved.", "ok the rehearsal moved") == "Okay, the rehearsal moved.")
    // ponytail: a later opener kept and an earlier one dropped stays so ("Okay, so" → "So").
    #expect(fix("So the rehearsal moved.", "Okay, so, the rehearsal moved.") == "So the rehearsal moved.")
    // The output starts with a word not in the rest of the transcript: a misheard name ("and I" for a name), not a drop.
    #expect(fix("Marisol said the build broke.", "and I said the build broke") == "Marisol said the build broke.")
    // An interjection without a mark after it is part of the sentence ("great news").
    #expect(fix("The deck shipped.", "great news the deck shipped") == "The deck shipped.")
    // #208: a "like" with a pause or hesitation after it, or after another opener, is filler.
    #expect(fix("The bus was late.", "Like, the bus was late.") == "The bus was late.")
    #expect(fix("The bus was late.", "like um the bus was late") == "The bus was late.")
    #expect(fix("The bus was late.", "so like the bus was late") == "So the bus was late.")
    #expect(fix("Likewise the bus was late.", "likewise the bus was late") == "Likewise the bus was late.")
    // Not opening the transcript; a word only starting with an opener; empty output; a spoken cancel.
    #expect(fix("The review is on.", "the review is on so we're fine") == "The review is on.")
    #expect(fix("Sometimes it rains.", "sometimes it rains") == "Sometimes it rains.")
    #expect(fix("", "so the review is on") == "")
    #expect(fix("It's off.", "so the review is on. never mind, it's off") == "It's off.")
}
