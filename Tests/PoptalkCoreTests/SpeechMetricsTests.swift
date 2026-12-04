import Foundation
import Testing
@testable import PoptalkCore

@Test func wordsNormalizeCasePunctuationAndHyphens() {
    #expect(SpeechMetrics.words("Refer to my to-do list, OK? I’ll go.") == ["refer", "to", "my", "to", "do", "list", "ok", "i'll", "go"])
}

@Test func ctcLogLikelihoodSumsEveryAlignment() {
    // Two frames, ids 0 and 1, blank 2. "0" aligns as 00, 0_, _0.
    let f: [[Float]] = [[log(0.6), log(0.1), log(0.3)], [log(0.5), log(0.2), log(0.3)]]
    #expect(abs(SpeechMetrics.ctcLogLikelihood(f, [0], blank: 2) - log(0.6 * 0.5 + 0.6 * 0.3 + 0.3 * 0.5)) < 1e-6)
    #expect(abs(SpeechMetrics.ctcLogLikelihood(f, [0, 1], blank: 2) - log(0.6 * 0.2)) < 1e-6)
    #expect(abs(SpeechMetrics.ctcLogLikelihood(f, [], blank: 2) - log(0.3 * 0.3)) < 1e-6)
    #expect(SpeechMetrics.ctcLogLikelihood(f, [0, 0], blank: 2) == -.infinity)  // a repeat needs a blank between: 3 frames
    #expect(SpeechMetrics.ctcLogLikelihood(f, [0, 1, 0], blank: 2) == -.infinity)
}

@Test func werCountsSubstitutionsDeletionsInsertions() {
    #expect(SpeechMetrics.wer(reference: "Refer to my Meal Prep project on Todoist.", hypothesis: "refer to my meal prep project on todoist") == 0)
    // "todoist" → "to do list": 1 substitution + 2 insertions over 8 words.
    #expect(SpeechMetrics.wer(reference: "refer to my meal prep project on todoist", hypothesis: "refer to my meal prep project on to-do list") == 3.0 / 8)
    #expect(SpeechMetrics.wer(reference: "a b c", hypothesis: "a c") == 1.0 / 3)
    #expect(SpeechMetrics.wer(reference: "", hypothesis: "") == 0)
}

@Test func termRecallMatchesWordSequencesIgnoringCase() {
    #expect(SpeechMetrics.termRecall(["Meal Prep", "Todoist"], in: "refer to my meal prep on to-do list") == 0.5)
    #expect(SpeechMetrics.termRecall(["FluidAudio"], in: "the Fluid Audio PR") == 0)
    #expect(SpeechMetrics.termRecall(["FluidAudio"], in: "the FluidAudio PR.") == 1)
    #expect(SpeechMetrics.termRecall([], in: "anything") == nil)
}

@Test func speakCasesDefaultTranscriptToSpokenText() throws {
    let c = try BenchCase.load(jsonl: #"{"id":"s","kind":"dictation","speak":"Call Priya.","voice":"Daniel","rate":200}"#)[0]
    #expect(c.transcript == "Call Priya." && c.voice == "Daniel" && c.rate == 200 && c.hasAudio)
    #expect(throws: (any Error).self) { try BenchCase.load(jsonl: #"{"id":"x","kind":"dictation"}"#) }
}

@Test func boostChangesCountFixedAndBrokenReferenceWords() {
    let ref = "call priya about the launch"
    // Boosting fixed "priya" but broke "launch".
    let c = SpeechMetrics.boostChanges(reference: ref, raw: "call pria about the launch", boosted: "call priya about the lunch")
    #expect(c.fixed == 1)
    #expect(c.broken == 1)
    let none = SpeechMetrics.boostChanges(reference: ref, raw: "call pria about the launch", boosted: "call pria about the launch")
    #expect(none.fixed == 0 && none.broken == 0)
}

private func speechRun(raw: Double, boosted: Double, final: Double, recall: Double?, fixed: Int, broken: Int, asr: Double, passed: Bool = true) -> BenchRun {
    var r = BenchRun(output: "o", action: "insert", vocabOffer: nil, seconds: 0.5, failures: passed ? [] : ["bad"])
    r.speech = SpeechRun(raw: "r", boosted: "b", boostTerms: 2, asrSeconds: asr, rescoreSeconds: 0.1,
                         werRaw: raw, werBoosted: boosted, werFinal: final,
                         recallRaw: recall.map { $0 / 2 }, recallBoosted: recall, recallFinal: recall,
                         boostFixed: fixed, boostBroken: broken)
    return r
}

@Test func speechSummaryAveragesAndSeparatesFromLMRows() throws {
    let report = BenchReport(date: "d", provider: [:], cases: [
        BenchCaseResult(id: "d1", kind: .dictation, runs: [BenchRun(output: "o", action: "insert", vocabOffer: nil, seconds: 1, failures: [])]),
        BenchCaseResult(id: "s1", kind: .dictation, runs: [speechRun(raw: 0.4, boosted: 0.2, final: 0.1, recall: 1, fixed: 2, broken: 1, asr: 0.3)]),
        BenchCaseResult(id: "s2", kind: .dictation, runs: [speechRun(raw: 0, boosted: 0, final: 0.3, recall: nil, fixed: 0, broken: 1, asr: 0.1, passed: false)]),
    ])
    #expect(report.summaries().map(\.runs) == [1])  // LM-only rows exclude speech cases
    let s = try #require(report.speechSummary())
    #expect(s.runs == 2 && s.passed == 1)
    #expect(abs(s.werRaw - 0.2) < 1e-9 && abs(s.werBoosted - 0.1) < 1e-9 && abs(s.werFinal - 0.2) < 1e-9)
    #expect(s.recallRaw == 0.5 && s.recallBoosted == 1)  // runs without terms don't count
    #expect(s.boostFixed == 2 && s.boostBroken == 2)
    #expect(s.boostPrecision == 0.5)
    #expect(abs(s.asrMedian - 0.2) < 1e-9 && s.llmMedian == 0.5)
    #expect(report.table().contains("speech"))
}

@Test func compareReportsSpeechChanges() {
    func rep(_ boosted: String, wer: Double, model: String) -> BenchReport {
        var r = speechRun(raw: 0.2, boosted: wer, final: wer, recall: 1, fixed: 0, broken: 0, asr: 0.1)
        r.speech!.boosted = boosted
        return BenchReport(date: "d", provider: ["speechModel": model], cases: [BenchCaseResult(id: "s1", kind: .dictation, runs: [r])])
    }
    let lines = BenchReport.compare(rep("on to-do list", wer: 0.25, model: "v2"), rep("on Todoist", wer: 0, model: "v3"))
    #expect(lines.contains("warning: speechModel differs: v2 vs v3"))
    #expect(lines.contains("changed   s1 boosted: \"on to-do list\" → \"on Todoist\""))
    #expect(lines.contains("speech werBoosted 0.250 → 0.000"))
}

// #164: the pick's summary lines hold counts and milliseconds, and only show for runs with a pick.
@Test func pickTableCountsChangesAndTimings() throws {
    func run(_ picked: HypPicked, boosted: String) -> BenchRun {
        var r = BenchRun(output: "o", action: "insert", vocabOffer: nil, seconds: 0.5, failures: [])
        r.speech = SpeechRun(reference: "ask mara now", terms: ["Mara"], raw: boosted, boosted: boosted, final: "Ask Mara now.",
                             boostTerms: 0, asrSeconds: 0.1, rescoreSeconds: 0)
        r.speech!.pick = PickRun(picked, models: ["v2", "v3", "ultra"], reference: "ask mara now", terms: ["Mara"], asrWallSeconds: 0.25, defaultSeconds: 0.1)
        return r
    }
    let report = BenchReport(date: "d", provider: [:], cases: [
        BenchCaseResult(id: "s1", kind: .dictation, runs: [run(HypPicked(text: "ask Mara now", index: 2, candidates: 3, distinct: 2, seconds: 0.04), boosted: "ask Marah now")]),
        BenchCaseResult(id: "s2", kind: .dictation, runs: [run(HypPicked(text: "ask Mara now", candidates: 3, distinct: 1), boosted: "ask Mara now")]),
    ])
    let p = try #require(report.cases[0].runs[0].speech?.pick)
    #expect((p.picked, p.changed, p.werPicked, p.recallPicked) == ("ultra", true, 0, 1))
    #expect(abs(p.extraAsrSeconds - 0.15) < 1e-9)
    let table = try #require(report.speechTable(audio: nil))
    #expect(table.contains("pick      2 runs: candidates differ in 1, pick changed the transcript in 1 (ultra 1), WER better 1 worse 0"))
    #expect(table.contains("WER boosted 16.7% -> picked 0.0%   recall 50.0% -> 100.0%"))
    #expect(table.contains("ms: score p50 40 p90 40 (runs scored), extra asr p50 150 p90 150, all asr p50 250 p90 250"))
    var plain = report
    plain.cases[0].runs[0].speech!.pick = nil
    plain.cases[1].runs[0].speech!.pick = nil
    #expect(!plain.table().contains("pick"))
}
