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

@Test func alignedRepairsDoWhatTheRepairsDo() {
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
    ]
    for c in cases {
        let (legacy, aligned) = Pipeline.repairs.reduce((c.reply, c.reply)) { out, step in
            (step.run(out.0, c.said), (Pipeline.alignedRepairs[step.name] ?? step.run)(out.1, c.said))
        }
        #expect(aligned == c.want, "\(c.said)")
        #expect(legacy == aligned, "\(c.said)")
    }
}

/// Over the invented fidelity pairs, and over each bench and held-out transcript with replies that drop its opener,
/// flatten its breaks or change nothing: the aligned repairs give what the repairs give.
@Test func alignedRepairsMatchOverTheCorpora() throws {
    struct Line: Decodable { var transcript: String?; var reply: String? }
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../..").standardized
    var n = 0
    for file in ["training/fidelity_pairs.jsonl", "training/fidelity_pairs_heldout.jsonl", "bench/cases.jsonl", "training/heldout.jsonl"] {
        for line in try String(contentsOf: repo.appendingPathComponent(file), encoding: .utf8).split(separator: "\n") {
            let l = try JSONDecoder().decode(Line.self, from: Data(line.utf8))
            guard let t = l.transcript else { continue }
            let said = l.reply == nil ? Pipeline.dictationPrepass(Pipeline.stripHesitations(t)) : t
            let replies = l.reply.map { [$0] } ?? [
                said, said.replacing("\n", with: " "), said.replacing(Pipeline.opener, with: "").trimmingCharacters(in: .whitespaces),
            ]
            for reply in replies {
                n += 1
                var out = reply
                for step in Pipeline.repairs {
                    let next = step.run(out, said)
                    if let aligned = Pipeline.alignedRepairs[step.name] { #expect(aligned(out, said) == next, "\(step.name): \(file)") }
                    out = next
                }
            }
        }
    }
    #expect(n > 500)
}

@Test func shadowRecordsWhereTheAlignedRepairsDiffer() async {
    func run(_ said: String, _ reply: String) async -> StageRecord? {
        let p = Pipeline(complete: { _, _, _, _ in reply },
                         vocabulary: VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
                         cleanupModel: "s", editModel: "b")
        return await p.run(Request(transcript: said, selection: nil, context: ScreenSnapshot())).trace.first { $0.name == "alignCheck" }
    }
    #expect(await run("So can you send the notes over?", "Can you send the notes over?") == StageRecord("alignCheck", fired: false))
    // The reply's first word was said after the opener, but out of order: the search puts "So" back, the alignment doesn't.
    #expect(await run("So the notes can you send them over to the team?", "Can the notes you send them over to the team?")
            == StageRecord("alignCheck", fired: true, note: "opener"))
    // A reply that starts inside the opener: the search finds "the" after it and says "By the way" twice.
    #expect(await run("By the way, the spare keys are under the blue flower pot.", "the way, the spare keys are under the blue flower pot.")
            == StageRecord("alignCheck", fired: true, note: "opener"))
}
