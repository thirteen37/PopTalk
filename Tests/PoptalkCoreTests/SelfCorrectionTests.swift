import Foundation
import Testing
@testable import PoptalkCore

// #173: a spoken self-correction inside a dictation ("Send an email to Tom, no, make that Mike") must come out
// corrected ("Send an email to Mike.").

/// Runs a Clean dictation through `Pipeline` with `model` standing in for the cleanup model: it gets the
/// `<transcript>` the model would see and returns its reply.
private func dictate(_ transcript: String, model: @escaping @Sendable (String) -> String) async -> PipelineResult {
    let p = Pipeline(complete: { _, messages, _, _ in
                         let user = messages.last?.content ?? ""
                         return model(user.firstMatch(of: /<transcript>([\s\S]*)<\/transcript>/).map { String($0.1) } ?? user)
                     },
                     vocabulary: VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
                     cleanupModel: "s", editModel: "b")
    return await p.run(Request(transcript: transcript, selection: nil, context: ScreenSnapshot()))
}

private func inserted(_ r: PipelineResult) -> String? {
    if case .insert(let s, _) = r.outcome { return s }
    return nil
}

// The prepass leaves a mid-dictation correction for the model, and no guard rejects the corrected reply: a model
// that applies it gets it inserted.
@Test(arguments: [
    ("Send an email to Tom, no, make that Mike.", "Send an email to Mike."),
    ("Ask Priya, I mean Daniel, to review the slides.", "Ask Daniel to review the slides."),
    ("Push the deadline to Tuesday, actually make it Wednesday.", "Push the deadline to Wednesday."),
    ("Drop the package at the front desk, no, at the mailroom.", "Drop the package at the mailroom."),
    ("Please send the report to Hannah, no, make that Victor, by Thursday.", "Please send the report to Victor by Thursday."),
])
func correctedReplyIsInserted(said: String, fixed: String) async {
    #expect(Pipeline.dictationPrepass(said) == said)
    #expect(Pipeline.rejectedBy(reply: fixed, transcript: said) == nil)
    let r = await dictate(said) { _ in fixed }
    #expect(inserted(r) == fixed)
    #expect(r.rejectedBy == nil)
}

// What E2B v7 did in real use: it kept the replaced name and dropped the cue and the fix ("Send an email to Tom.").
// `dropsContent` lets that through (one lost word, under its 3); `dropsCorrection` makes it a raw fallback, so the
// fix is there to see, not silently lost. The stand-in model cuts the transcript at the cue, as v7 did.
@Test func revertedCorrectionFallsBackToRaw() async {
    let said = "Send an email to Tom, no, make that Mike."
    #expect(!Pipeline.dropsContent("Send an email to Tom.", transcript: said))
    let r = await dictate(said) { t in
        String(t.split(separator: ", no,").first ?? Substring(t)).trimmingCharacters(in: .punctuationCharacters) + "."
    }
    #expect(r.rejectedBy == "dropsCorrection")
    #expect(r.outcome == .insert(said, label: "Dictated (raw)"))
    // Off by name, like every reject (#108).
    #expect(Pipeline.rejectedBy(reply: "Send an email to Tom.", transcript: said, off: ["dropsCorrection"]) == nil)
}

// A reply with none of the content words said after the last correction cue reverted it.
@Test(arguments: [
    ("Send an email to Tom, no, make that Mike.", "Send an email to Tom."),
    ("Order 12 bagels, no, make that 18.", "Order 12 bagels."),
    ("Can you loop in Grace on the budget thread? Actually, make that Owen.", "Can you loop in Grace on the budget thread?"),
    ("Ask Lena to review the slides, I mean Marcus.", "Ask Lena to review the slides."),
])
func dropsCorrectionHolds(said: String, reply: String) {
    #expect(Pipeline.dropsCorrection(reply, transcript: said))
}

// A spoken cancel is `dropsContent`'s, which already counts only the words after it: a reply cut off at an
// undelimited cancel (the prepass's `spokenCancel` takes only one said as its own sentence) goes raw there.
@Test(arguments: [
    ("i can drive everyone to the airport never mind that part we'll book a shuttle", "I can drive everyone to the airport."),
    ("we could rent a cabin by the lake scratch that let's look at hotels in town", "We could rent a cabin by the lake."),
])
func truncatedCancelIsDropsContent(said: String, reply: String) {
    #expect(!Pipeline.dropsCorrection(reply, transcript: said))
    #expect(Pipeline.rejectedBy(reply: reply, transcript: said) == "dropsContent")
}

@Test(arguments: [
    // The correction applied.
    ("Send an email to Tom, no, make that Mike.", "Send an email to Mike."),
    ("set a timer for 10 minutes no wait 15", "Set a timer for 15 minutes."),
    ("Order 12 bagels, no, make that 18.", "Order 18 bagels."),
    ("the bakery opened in nineteen eighty four no wait nineteen eighty five", "The bakery opened in 1985."),
    ("Drop the package at the front desk, no, at the mailroom.", "Drop the package at the mailroom."),
    // A cancel applied, and a cancel whose words after the cue name what it cancels, or with nothing after it:
    // nothing there must survive.
    ("i can drive everyone to the airport never mind that part we'll book a shuttle", "We'll book a shuttle."),
    ("we could rent a cabin by the lake scratch that let's look at hotels in town", "Let's look at hotels in town."),
    ("please pack snacks for the trip and the blue blanket actually forget the blanket", "Please pack snacks for the trip."),
    ("tell the neighbors we'll be loud on saturday actually forget that part just invite them", "Invite the neighbors."),
    ("Let's paint the hallway yellow. Never mind.", "Let's paint the hallway yellow. Never mind."),
    ("Never mind.", "Never mind."),
    // The cue word is content: what follows it stays.
    ("No, I don't think so. Let's keep the current plan.", "No, I don't think so. Let's keep the current plan."),
    ("I tried the new build and it actually works now.", "I tried the new build and it actually works now."),
    ("I'd rather walk than take the bus tonight.", "I'd rather walk than take the bus tonight."),
    ("Sorry I missed your call, I was driving.", "Sorry I missed your call, I was driving."),
    ("We can still change the venue, no?", "We can still change the venue, no?"),
    // Only words of 3+ letters that aren't fillers count: nothing to keep after this cue.
    ("Send it to Ana, no, to me", "Send it to me."),
])
func dropsCorrectionPasses(said: String, reply: String) {
    #expect(!Pipeline.dropsCorrection(reply, transcript: said))
}
