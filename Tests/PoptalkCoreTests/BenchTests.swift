import Foundation
import Testing
@testable import PoptalkCore

private func one(_ json: String) throws -> BenchCase { try BenchCase.load(jsonl: json)[0] }

@Test func loadsJSONLSkippingBlankLinesAndKeepsNullVocabOffer() throws {
    let cases = try BenchCase.load(jsonl: """
        {"id":"a","kind":"dictation","transcript":"hi","context":"Todoist"}

        {"id":"b","kind":"edit","transcript":"fix","selection":"x","expectVocabOffer":null,"audio":"bench/audio/b.wav"}
        """)
    #expect(cases.map(\.id) == ["a", "b"])
    #expect(cases[0].request.context.text == "Todoist")
    #expect(cases[0].expectVocabOffer == nil)  // absent: not checked
    #expect(cases[1].expectVocabOffer == .some(nil))  // null: must not offer
    #expect(cases[1].request.selection == "x")
}

@Test func appAndWindowReachTheScreenTag() throws {  // GEPA's v8 pool sets them, like a real dictation (#103)
    let c = try one(#"{"id":"a","kind":"dictation","transcript":"yes","context":"> ","app":"Ghostty","window":"zsh — atlas"}"#)
    #expect(c.request.context.appName == "Ghostty")
    #expect(c.request.context.windowTitle == "zsh — atlas")
    #expect(try one(#"{"id":"b","kind":"dictation","transcript":"yes"}"#).request.context.appName == "")
}

@Test func badLineReportsItsNumber() {
    #expect(throws: (any Error).self) { try BenchCase.load(jsonl: "{\"id\":\"a\",\"kind\":\"dictation\",\"transcript\":\"x\"}\n{oops") }
    do { _ = try BenchCase.load(jsonl: "\n{oops") } catch { #expect("\(error)".contains("line 2")) }
}

@Test func passingDictation() throws {
    let c = try one(#"{"id":"fri","kind":"dictation","transcript":"send it by friday","mustContain":["Friday"],"mustNotContain":["thursday"],"maxLengthRatio":2}"#)
    let run = c.score(PipelineResult(outcome: .insert("Send it by Friday.", label: "Dictated")), seconds: 0.5)
    #expect(run.failures == [])
    #expect(run.action == "insert")
    #expect(run.output == "Send it by Friday.")
    #expect(run.seconds == 0.5)
}

@Test func mustContainIsCaseSensitiveMustNotContainIsNot() throws {
    let c = try one(#"{"id":"x","kind":"dictation","transcript":"meal prep","mustContain":["Meal Prep"],"mustNotContain":["thursday"]}"#)
    let run = c.score(PipelineResult(outcome: .insert("meal prep, Thursday", label: "Dictated")), seconds: 1)
    #expect(run.failures == ["missing \"Meal Prep\"", "contains \"thursday\""])
}

@Test func rawFallbackAndErrorFail() throws {
    let c = try one(#"{"id":"x","kind":"dictation","transcript":"hello"}"#)
    #expect(c.score(PipelineResult(outcome: .insert("hello", label: "Dictated (raw)")), seconds: 3).failures == ["raw fallback"])
    let e = c.score(PipelineResult(outcome: .error("Couldn't reach the language model")), seconds: 1)
    #expect(e.action == "error")
    #expect(e.failures == ["error: Couldn't reach the language model"])
}

@Test func reportsTheGuardThatRejectedTheReply() throws {  // GEPA scores these 0 (#103)
    let c = try one(#"{"id":"x","kind":"dictation","transcript":"hello"}"#)
    var r = PipelineResult(outcome: .insert(" hello there", label: "Dictated (raw)"))
    r.rejectedBy = "length"
    let run = c.score(r, seconds: 1)
    #expect(run.rejectedBy == "length")
    #expect(run.lengthLimit == Pipeline.maxCleanupLength("hello there"))
    r.rejectedBy = "dropsContent"
    #expect(c.score(r, seconds: 1).lengthLimit == nil)
    #expect(c.score(PipelineResult(outcome: .insert("hello", label: "Dictated (raw)")), seconds: 1).rejectedBy == nil)
}

@Test func editChecks() throws {
    let c = try one(#"{"id":"t","kind":"edit","transcript":"Quarterly Review","selection":"Q3 Notes","expectAction":"replace","expectExact":"Quarterly Review","expectVocabOffer":null}"#)
    #expect(c.score(PipelineResult(outcome: .replaceSelection("Quarterly Review", label: "Replaced")), seconds: 1).failures == [])
    let bad = c.score(PipelineResult(outcome: .insertAfter("Quarterly Review."), vocabularyOffer: VocabTerm(text: "Quarterly")), seconds: 1)
    #expect(bad.action == "insertAfter")
    #expect(bad.vocabOffer == "Quarterly")
    #expect(bad.failures == ["action insertAfter, expected replace", "not exactly \"Quarterly Review\"", "offered \"Quarterly\", expected none"])
}

@Test func anyOfVocabOfferAndLengthRatio() throws {
    let c = try one(#"{"id":"v","kind":"edit","transcript":"T-O-D-O-I-S-T","selection":"todo list","expectAnyOf":["Todoist","Todoist."],"expectVocabOffer":"Todoist","maxLengthRatio":1.5}"#)
    #expect(c.score(PipelineResult(outcome: .replaceSelection("Todoist", label: "Corrected"), remembered: VocabTerm(text: "Todoist")), seconds: 1).failures == [])
    let bad = c.score(PipelineResult(outcome: .replaceSelection("Sure! Here is the corrected text: Todoist", label: "Corrected")), seconds: 1)
    #expect(bad.action == "correct")
    #expect(bad.failures == ["not any of [\"Todoist\", \"Todoist.\"]", "no vocabulary offer, expected \"Todoist\"", "length 41 > 1.5 × 9"])
}

private func report(_ runs: [String: [Bool]], variant: String = "AFM 3 Core Advanced") -> BenchReport {
    BenchReport(date: "2026-11-19", provider: ["provider": "apple", "variant": variant], cases: runs.keys.sorted().map { id in
        BenchCaseResult(id: id, kind: id.hasPrefix("d") ? .dictation : .edit, runs: runs[id]!.enumerated().map { i, ok in
            BenchRun(output: "o", action: "insert", vocabOffer: nil, seconds: Double(i + 1), failures: ok ? [] : ["bad"])
        })
    })
}

@Test func summaryPerKind() {
    let s = report(["d1": [true, false, true], "d2": [true], "e1": [false]]).summaries()
    #expect(s.map(\.kind) == [.dictation, .edit])
    #expect(s[0].runs == 4)
    #expect(s[0].passed == 3)
    #expect(s[0].median == 1.5)
    #expect(s[0].p90 == 3)
    #expect(s[0].max == 3)
    #expect(s[1].passed == 0)
}

@Test func compareFlagsRegressionsAndVariantMismatch() {
    let lines = BenchReport.compare(report(["d1": [true, true], "e1": [false, false], "e2": [true]]),
                                    report(["d1": [true, false], "e1": [true, true], "e3": [true]], variant: "AFM 3 Core"))
    #expect(lines.contains("warning: variant differs: AFM 3 Core Advanced vs AFM 3 Core"))
    #expect(lines.contains("regressed d1: 2/2 → 1/2"))
    #expect(lines.contains("improved  e1: 0/2 → 2/2"))
    #expect(lines.contains("only in a: e2"))
    #expect(lines.contains("only in b: e3"))
}

// replace / correct / edit all replace the selection; only the overlay label differs.
@Test func replaceFamilyActionsAreEquivalent() throws {
    let c = try one(#"{"id":"t","kind":"edit","transcript":"make it shorter","selection":"long text","expectAction":"edit"}"#)
    let r = c.score(PipelineResult(outcome: .replaceSelection("short", label: "Replaced")), seconds: 0.1)
    #expect(r.failures.isEmpty)
    let ins = c.score(PipelineResult(outcome: .insertAfter(" more")), seconds: 0.1)
    #expect(!ins.failures.isEmpty)
}

// #54: score the model's raw action separately from the guarded outcome.
@Test func scoresModelActionAndGuardOverride() throws {
    let c = try one(#"{"id":"t","kind":"edit","transcript":"Debounce period.","selection":"time limit","expectAction":"replace"}"#)
    let overridden = c.score(PipelineResult(outcome: .replaceSelection("Debounce period.", label: "Replaced"), modelAction: "insertAfter"), seconds: 1)
    #expect(overridden.passed)
    #expect(overridden.modelAction == "insertAfter")
    #expect(overridden.modelActionOK == false)
    #expect(overridden.overridden)
    let fine = c.score(PipelineResult(outcome: .replaceSelection("x", label: "Edited"), modelAction: "correct"), seconds: 1)
    #expect(fine.modelActionOK == true)
    #expect(!fine.overridden)
    // No model call (literally, fast path): nothing to score.
    let none = c.score(PipelineResult(outcome: .replaceSelection("x", label: "Replaced")), seconds: 1)
    #expect(none.modelActionOK == nil)
    #expect(!none.overridden)
    // No expectAction: overrides still count, accuracy doesn't.
    let free = try one(#"{"id":"u","kind":"edit","transcript":"x","selection":"y"}"#)
        .score(PipelineResult(outcome: .nothing, modelAction: "replace"), seconds: 1)
    #expect(free.modelActionOK == nil)
    #expect(free.overridden)
}

private func editReport(_ runs: [(String?, String, Bool?)]) -> BenchReport {
    BenchReport(date: "d", provider: [:], cases: [BenchCaseResult(id: "e1", kind: .edit, runs: runs.map { m, a, ok in
        var r = BenchRun(output: "o", action: a, vocabOffer: nil, seconds: 1, failures: [])
        r.modelAction = m
        r.modelActionOK = ok
        return r
    })])
}

@Test func summaryCountsModelActionAndOverrides() {
    let r = editReport([("insertAfter", "replace", false), ("replace", "replace", true), (nil, "replace", nil), ("edit", "correct", true)])
    let s = r.summaries()[0]
    #expect(s.modelActionRuns == 3)
    #expect(s.modelActionPassed == 2)
    #expect(s.overrides == 1)
    print(r.table())
    #expect(r.table().contains("  2/3 "))
}

@Test func compareShowsModelActionAndOverrides() {
    let a = editReport([("insertAfter", "replace", false), ("replace", "replace", true)])
    let b = editReport([("replace", "replace", true), ("replace", "replace", true)])
    let lines = BenchReport.compare(a, b)
    #expect(lines.contains("edit model action 1/2 → 2/2"))
    #expect(lines.contains("edit guard overrides 1 → 0"))
}

// #213: families are id prefixes ("d-scope-*") and suffixes ("*-in-passage") of 2+ segments that enough cases share.
@Test func familiesGroupIDsByPrefixAndSuffix() {
    let ids = ["d-scope-near-day", "d-scope-far-name", "e-change-day-in-passage", "e-swap-word-in-passage", "d-solo",
               "e-change-word-not-in-selection", "e-replace-phrase-not-in-selection"]
    let f = BenchReport.families(ids, minCases: 2)
    // "e-change-*" holds one passage and one absent-word case; "*-in-selection" covers the same cases as the
    // more specific "*-not-in-selection", which wins; one-segment groups ("d-*", "*-passage") are kinds, not families.
    #expect(f.map(\.name) == ["*-in-passage", "*-not-in-selection", "d-scope-*", "e-change-*"])
    #expect(f[0].ids == ["e-change-day-in-passage", "e-swap-word-in-passage"])
    #expect(BenchReport.families(ids, minCases: 3).isEmpty)
}

@Test func familyTableComparesPassRates() {
    let ids = (1...5).map { "d-scope-c\($0)" }
    let a = report(Dictionary(uniqueKeysWithValues: ids.map { ($0, [true, $0 != "d-scope-c1"]) }))  // 9/10
    let b = report(Dictionary(uniqueKeysWithValues: ids.map { ($0, [$0 > "d-scope-c3", false]) }))  // 2/10
    let one = BenchReport.familyTable([a])
    #expect(one.contains("family"))
    #expect(one.contains("d-scope-*") && one.contains("9/10") && one.contains("90%"))
    let two = BenchReport.familyTable([a, b])
    #expect(two.contains("9/10") && two.contains("2/10") && two.contains("-70"))
    #expect(BenchReport.familyTable([report(["d1": [true]])]).isEmpty)
}

// #42: at temperature 0, cached and uncached runs must match output for output.
@Test func compareCountsChangedOutputs() {
    let a = report(["d1": [true, true], "e1": [true]])
    var b = a
    #expect(BenchReport.compare(a, b).contains("outputs identical in 3/3 runs"))
    b.cases[0].runs[1].output = "changed"
    #expect(BenchReport.compare(a, b).contains("outputs differ in 1/3 runs: d1#2"))
}

@Test func oldResultsWithoutModelActionDecode() throws {
    let json = #"{"date":"d","provider":{},"cases":[{"id":"e","kind":"edit","runs":[{"output":"o","action":"replace","seconds":1,"failures":[]}]}]}"#
    let r = try JSONDecoder().decode(BenchReport.self, from: Data(json.utf8))
    #expect(r.cases[0].runs[0].modelAction == nil)
    #expect(r.summaries()[0].modelActionRuns == 0)
}

@Test func oracleRecaseFixesOnScreenTermsOnly() throws {
    let c = try one(#"{"id":"x","kind":"dictation","transcript":"t","context":"Projects: Meal Prep. Docs: CloudFront","mustContain":["Meal Prep","CloudFront","Todoist"]}"#)
    #expect(c.oracleRecase("refer to my meal  prep project, restart cloud front, open todoist")
        == "refer to my Meal Prep project, restart CloudFront, open todoist")  // Todoist isn't on screen
    #expect(c.oracleRecase("mealprepper") == "mealprepper")  // whole words only
}

// #214: exact two-sided McNemar on discordant pairs: 2 × P(X ≤ min) for X ~ Binomial(n, 1/2), capped at 1.
@Test func mcnemarExactBinomial() {
    #expect(abs(BenchReport.mcnemarP(9, 1) - 0.021484375) < 1e-12)  // 2 × 11/1024
    #expect(BenchReport.mcnemarP(1, 9) == BenchReport.mcnemarP(9, 1))
    #expect(BenchReport.mcnemarP(8, 2) > 0.05)
    // The review's thresholds for p < 0.05 (docs/reviews/2026-12-10-gemma-finetune-practices.md, section 5).
    #expect(BenchReport.mcnemarP(12, 3) < 0.05 && BenchReport.mcnemarP(11, 4) > 0.05)
    #expect(BenchReport.mcnemarP(15, 4) < 0.05 && BenchReport.mcnemarP(14, 5) > 0.05)
    #expect(abs(BenchReport.mcnemarP(18, 7) - 2.0 * 726_206 / 33_554_432) < 1e-12)
    #expect(BenchReport.mcnemarP(0, 0) == 1)
    #expect(BenchReport.mcnemarP(5, 5) == 1)
    let tiny = BenchReport.mcnemarP(0, 2000)
    #expect(tiny >= 0 && tiny < 1e-300)  // no NaN from 2^-2000
}

@Test func pooledConcatenatesRunsAcrossSeeds() {
    let p = BenchReport.pooled([report(["d1": [true], "d2": [false]]), report(["d1": [false], "d3": [true]])])
    #expect(p.cases.map(\.id) == ["d1", "d2", "d3"])
    #expect(p.cases[0].runs.map(\.passed) == [true, false])
}

@Test func seedCompareCountsDiscordantCaseSeedsAndGivesAVerdict() {
    let ids = (1...12).map { "d-restate-c\($0)" } + ["d-other"]
    let aFails = Set((1...10).map { "d-restate-c\($0)" })
    // Seed i of a pairs with seed i of b. a fails 10 restate cases on both seeds, b none; b fails d-other on seed 2.
    let a = (0..<2).map { _ in report(Dictionary(uniqueKeysWithValues: ids.map { ($0, [!aFails.contains($0)]) })) }
    let b = (0..<2).map { s in report(Dictionary(uniqueKeysWithValues: ids.map { ($0, [$0 != "d-other" || s == 0]) })) }
    let d = BenchReport.discordance(a, b)
    #expect(d.a == 1 && d.b == 20)
    let lines = BenchReport.seedCompare(a, b).joined(separator: "\n")
    #expect(lines.contains("d-restate-c1: a 0/2 → b 2/2"))
    #expect(lines.contains("d-other: a 2/2 → b 1/2"))
    #expect(!lines.contains("d-restate-c11:"))
    #expect(lines.contains("verdict: b better on d-restate-* (20 discordant: b 20, a 0, p="))
    #expect(lines.contains("verdict: b better overall (21 discordant: b 20, a 1, p="))
    // One file a side (the two-file form).
    #expect(BenchReport.seedCompare([a[0]], [b[0]]).last == "verdict: b better overall (10 discordant: b 10, a 0, p=0.002)")
    // A family under 10 discordant gets no line of its own.
    let few = report(Dictionary(uniqueKeysWithValues: ids.map { ($0, [!["d-restate-c1", "d-restate-c2"].contains($0)]) }))
    #expect(!BenchReport.seedCompare([few], [b[0]]).joined().contains(" on d-restate-*"))
    #expect(BenchReport.seedCompare([a[0]], [a[0]]).last == "verdict: no clear difference overall (0 discordant: b 0, a 0, p=1)")
}

// #214: the expected edit reply is the model's own JSON with only the text (and a wrong action) swapped, so the
// margin measures the text, not formatting.
@Test func expectedReplySwapsTextAndActionInTheModelsJSON() throws {
    let c = try one(#"{"id":"e1","kind":"edit","transcript":"x","selection":"pria","expectExact":"Priya \"P\"","expectAction":"correct"}"#)
    #expect(c.expectedReply(#"{"action": "insertAfter", "text": "Pria", "remember": true}"#)
            == #"{"action": "correct", "text": "Priya \"P\"", "remember": true}"#)
    // replace, correct and edit are one family to the scorer (`BenchCase.family`), so the action stays.
    #expect(c.expectedReply(#"{"action":"replace","text":"Pria"}"#) == #"{"action":"replace","text":"Priya \"P\""}"#)
    #expect(c.expectedReply(#"{"action":"correct","text":"Priya \"P\""}"#) == #"{"action":"correct","text":"Priya \"P\""}"#)
    #expect(c.expectedReply("no json") == nil)
    let noExact = try one(#"{"id":"e2","kind":"edit","transcript":"x","selection":"y"}"#)
    #expect(noExact.expectedReply(#"{"action":"replace","text":"z"}"#) == nil)
}

@Test func marginLinesListNonzeroMarginsNearZero() {
    var r = report(["e1": [false], "e2": [false], "e3": [true], "e4": [false]])
    r.cases[0].runs[0].margin = -0.05
    r.cases[1].runs[0].margin = -2.5
    r.cases[2].runs[0].margin = 0
    r.cases[3].runs[0].margin = 0.2
    #expect(r.marginLines(within: 1) == ["e1  -0.050", "e4  +0.200"])
}
