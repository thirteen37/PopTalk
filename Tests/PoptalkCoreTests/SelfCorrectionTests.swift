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
// No guard catches that: `dropsContent` loses one content word (the fix), under its 3, and the fidelity probe
// accepted it. Known failing until a fix lands; the stand-in model cuts the transcript at the cue, as v7 did.
@Test func revertedCorrectionIsNotInserted() async {
    let r = await dictate("Send an email to Tom, no, make that Mike.") { t in
        String(t.split(separator: ", no,").first ?? Substring(t)).trimmingCharacters(in: .punctuationCharacters) + "."
    }
    withKnownIssue("#173: a reply that reverts the correction is accepted") {
        let text = inserted(r) ?? ""
        #expect(text.contains("Mike"))
        #expect(!text.contains("Tom"))
    }
}
