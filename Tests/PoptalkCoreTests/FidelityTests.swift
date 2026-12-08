import Foundation
import Testing
@testable import PoptalkCore

// #47: a cleanup that drops most of what was said falls back to the raw transcript.
private func dictate(_ transcript: String, reply: String) async -> Outcome {
    let p = Pipeline(complete: { _, _, _, _ in reply },
                     vocabulary: VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
                     cleanupModel: "s", editModel: "b")
    return await p.run(Request(transcript: transcript, selection: nil, context: ScreenSnapshot())).outcome
}

// A cleanup reply past the length guard is cut off at it: same raw outcome, sooner.
private final class Seen: @unchecked Sendable { var limits: [Int?] = [] }

private func run(_ transcript: String, selection: String? = nil, reply: String) async -> (Outcome, [Int?]) {
    let seen = Seen()
    let p = Pipeline(complete: { _, _, _, _ in seen.limits.append(Pipeline.replyLimit); return reply },
                     vocabulary: VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
                     cleanupModel: "s", editModel: "b")
    return (await p.run(Request(transcript: transcript, selection: selection, context: ScreenSnapshot())).outcome, seen.limits)
}

@Test func longCleanupGetsLimitAndFallsBackToRaw() async {
    let said = "Send the report by Friday."
    let (outcome, limits) = await run(said, reply: String(repeating: "lorem ipsum dolor ", count: 60))
    #expect(outcome == .insert(said, label: "Dictated (raw)"))
    #expect(limits == [Pipeline.maxCleanupLength(said)])
    #expect(Pipeline.maxCleanupLength(said) == 79)  // 26 × 1.5 + 40
}

@Test func editsGetNoReplyLimit() async {
    let (outcome, limits) = await run("make it formal", selection: "hey there",
                                      reply: #"{"action":"edit","text":"Hello there.","vocabulary":null,"remember":false}"#)
    #expect(outcome == .replaceSelection("Hello there.", label: "Edited"))
    #expect(limits == [nil])
}

@Test func cleanupAtTheLimitIsAccepted() async {
    let said = "Send the report by Friday."
    let atLimit = "Send the report by Friday. " + String(repeating: "x", count: 79 - 27)
    #expect(await run(said, reply: atLimit).0 == .insert(atLimit, label: "Dictated"))
    #expect(await run(said, reply: atLimit + "x").0 == .insert(said, label: "Dictated (raw)"))
}

@Test func pastReplyLimitOnlyWhenNoAcceptedReplyCanFollow() {
    let x = { String(repeating: "x", count: $0) }
    #expect(!Pipeline.pastReplyLimit(x(79), limit: 79))
    // Margin: tag fragments and a list marker the guard strips before measuring.
    #expect(!Pipeline.pastReplyLimit(x(79) + "</transcript", limit: 79))
    #expect(!Pipeline.pastReplyLimit("  12. " + x(79), limit: 79))
    // Whitespace can be trimmed or collapsed away, so it never counts.
    #expect(!Pipeline.pastReplyLimit(x(70) + String(repeating: " ", count: 500), limit: 79))
    #expect(Pipeline.pastReplyLimit(x(200), limit: 79))
    // An open reasoning block may still close and be stripped; a closed one is ignored.
    #expect(!Pipeline.pastReplyLimit("<think>" + x(500), limit: 79))
    #expect(!Pipeline.pastReplyLimit("<think>" + x(500) + "</think>Fine.", limit: 79))
    #expect(Pipeline.pastReplyLimit("<think>a</think>" + x(200), limit: 79))
}

@Test func lastSentenceOnlyFallsBackToRaw() async {
    let said = "One of my earlier dictations had quote and unquote, but those weren't translated properly. Whose job is that?"
    // "quote and unquote" is a mention, not a spoken quote (#69).
    #expect(await dictate(said, reply: "Whose job is that?") == .insert(said, label: "Dictated (raw)"))
    let ask = "I pushed the fix to staging this morning. Can you check whether the login bug is gone?"
    #expect(await dictate(ask, reply: "Can you check whether the login bug is gone?") == .insert(ask, label: "Dictated (raw)"))
}

@Test func rawFallbackIsHesitationStripped() async {
    let said = "The delay when closing the overlay and uh also the time given to the user to press escape is a bit too short. Um can we make it configurable"
    #expect(await dictate(said, reply: "Can we make it configurable?") == .insert(
        "The delay when closing the overlay and also the time given to the user to press escape is a bit too short. can we make it configurable",
        label: "Dictated (raw)"))
}

@Test func selfCorrectionsAndFillersStillClean() async {
    let cases = [
        ("um so let's meet on tuesday no thursday at uh three", "So let's meet on Thursday at three."),
        ("the meeting is at two pm sorry four pm in the main room", "The meeting is at 4 PM in the main room."),
        ("book the table for four actually make it six", "Book the table for six."),
        ("call me at nine i mean ten tomorrow", "Call me at ten tomorrow."),
        ("so like the thing is we need to uh ship this by next week basically", "So we need to ship this by next week."),
        ("you know i think we should um basically just go with the first option", "I think we should go with the first option."),
        ("remind me to call priya about the q three okrs", "Remind me to call Priya about the Q3 OKRs."),
        ("i'll review the kubernetes pr for fluid audio this afternoon", "I'll review the Kubernetes PR for FluidAudio this afternoon."),
        ("i'll send the questionnaire to tomasz vreshnevski today", "I'll send the questionnaire to Tomasz Wrzesniewski today."),
        ("One of my earlier dictations had quote and unquote, but those weren't translated properly. Whose job is that?",
         "One of my earlier dictations had \"and\", but those weren't translated properly. Whose job is that?"),
    ]
    for (said, clean) in cases {
        #expect(await dictate(said, reply: clean) == .insert(clean, label: "Dictated"), "\(said)")
    }
}

// #102: a spoken cancellation drops what it cancels; only what follows the last cue must stay.
@Test func cancellationsMayDropWhatTheyCancel() {
    let ok = [
        ("pick up the dry cleaning and drop off the parcels at the post office scratch that the post office is closed today",
         "The post office is closed today."),
        ("we should repaint the garden fence this weekend never mind it's going to rain", "It's going to rain."),
        ("bring the camping chairs the cooler and the big umbrella actually Forget the umbrella",
         "Bring the camping chairs and the cooler."),
    ]
    for (said, clean) in ok { #expect(!Pipeline.dropsContent(clean, transcript: said), "\(said)") }
    // Dropping what follows the cue still falls back, and "don't forget the" is no cancellation.
    #expect(Pipeline.dropsContent("The meeting moved to Friday.",
                                  transcript: "the meeting moved to friday scratch that it stays on thursday afternoon with the whole design team"))
    #expect(Pipeline.dropsContent("Snacks for the long drive.",
                                  transcript: "don't forget the passports the tickets the chargers and the snacks for the long drive"))
}

// #148: "forget the/it/that" cancels only as its own unit (after the start, a mark, or a lead-in "actually"/"wait"/"no").
@Test func forgetCancelsOnlyAsItsOwnUnit() {
    let ok = [
        ("Bring the camping chairs, the cooler and the big umbrella. Forget the umbrella.", "Bring the camping chairs and the cooler."),
        ("We could paint the garden fence this weekend, forget it, it's going to rain.", "It's going to rain."),
        ("Pack the tent, sleeping bags and lanterns. No, forget that. We're staying at the lodge.", "We're staying at the lodge."),
    ]
    for (said, clean) in ok { #expect(!Pipeline.dropsContent(clean, transcript: said), "\(said)") }
    // Mid-sentence it is dictation: the whole transcript counts.
    #expect(Pipeline.dropsContent("I always forget the door code.",
                                  transcript: "The lock box by the shed is broken again and I always forget the door code."))
    #expect(Pipeline.dropsContent("Then I forget it.", transcript: "I read the whole manual twice last winter and then I forget it."))
}

// #150: a self-correction cue replaces the few words before it, and a spoken list cue is no content.
@Test func correctionAndListCuesAreNoLostContent() {
    let ok = [
        ("put the boxes in the blue van oh sorry i meant the truck", "Put the boxes in the truck."),
        ("ask the night shift or rather the weekend crew to restock the shelves", "Ask the weekend crew to restock the shelves."),
        ("set the thermostat to the guest profile make that the eco profile", "Set the thermostat to the eco profile."),
        ("The parcel goes to the side entrance. Correction, it's the loading dock.", "The parcel goes to the loading dock."),
        ("groceries bullet point oat milk bullet point brown bread bullet point green tea", "Groceries:\n- oat milk\n- brown bread\n- green tea"),
        ("Bullet carrots. Bullet onions. Bullet leeks.", "- carrots\n- onions\n- leeks"),
    ]
    for (said, clean) in ok { #expect(!Pipeline.dropsContent(clean, transcript: said), "\(said)") }
    // A dropped clause still falls back: with no cue, further from a cue than its few words, or a dropped list item.
    #expect(Pipeline.dropsContent("The plumber is coming on Monday morning.",
                                  transcript: "the plumber is coming on monday morning to fix the leaking pipe under the kitchen sink"))
    #expect(Pipeline.dropsContent("Please copy the project lead.",
                                  transcript: "please send the signed contract to the legal team and copy the finance lead sorry the project lead"))
    #expect(Pipeline.dropsContent("- oat milk",
                                  transcript: "bullet point oat milk bullet point brown bread bullet point green tea bullet point rice crackers"))
    // The words before a cue are excused only in its sentence, after a word of it that was kept: not a whole sentence
    // before a late correction, nor a reply (an answer) that keeps none of what came before the replaced words.
    #expect(Pipeline.dropsContent("The train leaves on Thursday evening.",
                                  transcript: "The train leaves on Tuesday evening. We reserved two quiet carriages. Sorry, I meant Thursday evening."))
    #expect(Pipeline.dropsContent("Sure, Friday at noon suits me.", transcript: "let's review the budget on monday no friday at noon"))
}

// Hyphenated interjections are words: kept whole, never half-stripped.
@Test func hesitationStripKeepsHyphenatedInterjections() {
    #expect(Pipeline.stripHesitations("Mm-hmm.") == "Mm-hmm.")
    #expect(Pipeline.stripHesitations("uh-huh, sounds good") == "uh-huh, sounds good")
    #expect(Pipeline.stripHesitations("Uh-oh, the build broke") == "Uh-oh, the build broke")
    #expect(Pipeline.stripHesitations("hmm") == "")
    #expect(Pipeline.stripHesitations("um") == "")
    #expect(Pipeline.stripHesitations("hmm, let me think. um ok") == "let me think. ok")
}

// #137: 3 lost content words over 40% is a drop, so half of a short dictation can't vanish; 2 never are (a
// self-correction), and 3 at 40% or less of it aren't either.
@Test func dropsContentThresholds() {
    #expect(Pipeline.dropsContent("Send the invoice tomorrow.", transcript: "send the invoice tomorrow and call the bank first"))
    #expect(!Pipeline.dropsContent("Tuesday afternoon.", transcript: "monday morning no tuesday afternoon"))
    #expect(!Pipeline.dropsContent("Meet at the library on Main Street at noon.",
                                   transcript: "meet at the downtown coffee shop no wait the library on main street at noon"))
}

// #137 follow-up: number words the reply wrote as digits ("nineteen eighty four" → 1984) aren't lost, and "instead"
// is a self-correction marker like "actually", so "X no Y instead" loses only X.
@Test func digitsAndInsteadAreNotLostContent() {
    #expect(!Pipeline.dropsContent("The bakery opened in the summer of 1984.", transcript: "the bakery opened in the summer of nineteen eighty four"))
    #expect(!Pipeline.dropsContent("My seat on the train is 7 3 2.", transcript: "my seat on the train is seven three two"))
    #expect(!Pipeline.dropsContent("Bring the red mugs.", transcript: "bring the blue mugs no the red ones instead"))
    // Without a digit in the reply, number words still count.
    #expect(Pipeline.dropsContent("The bakery opened in the summer.", transcript: "the bakery opened in the summer of nineteen eighty four"))
}
