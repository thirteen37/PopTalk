import Foundation
import Testing
@testable import PoptalkCore

// Separate runs in the same minute (e.g. `--filter 'd-*'` then `'e-*'`) overwrote each other.
@Test func resultFileNamesHaveSecondsAndFilterSlug() {
    #expect(BenchReport.fileName(date: "2026-11-19-230801", provider: "mlx", model: "google/gemma-4-e4b-audio", filter: "s-*")
        == "2026-11-19-230801-mlx-google_gemma-4-e4b-audio-s.json")
    #expect(BenchReport.fileName(date: "d", provider: "raw", model: "default", filter: "s-fluid*") == "d-raw-default-s-fluid.json")
    #expect(BenchReport.fileName(date: "d", provider: "raw", model: "default", filter: nil) == "d-raw-default.json")
    #expect(BenchReport.fileName(date: "d", provider: "raw", model: "default", filter: "*") == "d-raw-default.json")
    #expect(BenchReport.dateFormat.hasSuffix("HHmmss"))
}

// #30: Parakeet hears "fluid audio" for FluidAudio and "Q3" as "q three"; aliases give the rescorer that form.
@Test func spokenAliasSplitsCamelCaseAndSpellsDigits() {
    #expect(Pipeline.spokenAlias("FluidAudio") == "fluid audio")
    #expect(Pipeline.spokenAlias("TestFlight") == "test flight")
    #expect(Pipeline.spokenAlias("Q3") == "q three")
    #expect(Pipeline.spokenAlias("Q3 OKRs") == "q three okrs")
    #expect(Pipeline.spokenAlias("gpt-4o") == "gpt four o")
    #expect(Pipeline.spokenAlias("iOS 27") == "i os twenty seven")
    #expect(Pipeline.spokenAlias("snake_case") == "snake case")
    for plain in ["Kubernetes", "Meal Prep", "OKRs", "PR"] { #expect(Pipeline.spokenAlias(plain) == nil) }
}

// #30: Parakeet heard "Q3OKRs"; the rescorer's spotter rescue then swapped the whole word for "OKRs".
// A span equal to another term's alias is left alone, so multi-word terms get their fused form too.
@Test func boostAliasesAddFusedFormOfPhrases() {
    #expect(Pipeline.boostAliases("Q3 OKRs") == ["q three okrs", "q3okrs"])
    #expect(Pipeline.boostAliases("Meal Prep") == ["mealprep"])
    #expect(Pipeline.boostAliases("FluidAudio") == ["fluid audio"])
    #expect(Pipeline.boostAliases("Kubernetes") == [])
}

// The fused alias keeps "Q3OKRs" whole, but the rescorer won't respace it when the acoustic scores tie.
@Test func splitFusedRespacesPhraseTermsHeardAsOneWord() {
    let terms = [VocabTerm(text: "Q3 OKRs"), VocabTerm(text: "OKRs"), VocabTerm(text: "Meal Prep")]
    #expect(Pipeline.splitFused("about the Q3OKRs.", terms: terms) == "about the Q3 OKRs.")
    #expect(Pipeline.splitFused("my mealprep and xq3okrs", terms: terms) == "my Meal Prep and xq3okrs")
}

@Test func boostTermsGetSpokenAliases() {
    let terms = Pipeline.boostTerms(saved: [VocabTerm(text: "FluidVoice", aliases: ["fluid voice"]), VocabTerm(text: "TestFlight")],
                                    context: ScreenSnapshot(text: "the Kubernetes PR for FluidAudio"))
    #expect(terms[0] == VocabTerm(text: "FluidVoice", aliases: ["fluid voice"]))  // no duplicate alias
    #expect(terms[1] == VocabTerm(text: "TestFlight", aliases: ["test flight"]))
    #expect(terms.first { $0.text == "FluidAudio" }?.aliases == ["fluid audio"])
    #expect(terms.first { $0.text == "Kubernetes" }?.aliases == [])
}

// #132: a term made only of dictionary words never replaces correctly heard words with different ones ("installed" →
// "Install", "project" → "Projects", "the requests" → "Pull Requests"); it may still repair a misheard span, and names
// may still replace a word.
@Test func applyBoostsRefusesRealWordSwapsByDictionaryWordTerms() {
    func boost(_ raw: String, _ span: String, _ term: VocabTerm) -> String {
        Pipeline.applyBoosts(raw, [(span: span, term: term.text)], terms: [term])
    }
    #expect(boost("I installed the app.", "installed", VocabTerm(text: "Install")) == "I installed the app.")
    #expect(boost("Refer to my project on it.", "project", VocabTerm(text: "Projects")) == "Refer to my project on it.")
    #expect(boost("send the requests now", "requests", VocabTerm(text: "Pull Requests")) == "send the requests now")
    #expect(boost("Add milk to my stin box.", "stin box", VocabTerm(text: "Inbox")) == "Add milk to my Inbox.")
    #expect(boost("Add milk to my in box.", "in box", VocabTerm(text: "Inbox")) == "Add milk to my Inbox.")  // spells it
    #expect(boost("ask prayer about it", "prayer", VocabTerm(text: "Priya")) == "ask Priya about it")
    #expect(boost("Open motion now.", "motion", VocabTerm(text: "Notion")) == "Open motion now.")
    #expect(boost("Open motion now.", "motion", VocabTerm(text: "Notion", aliases: ["motion"])) == "Open Notion now.")  // heard as
}

// #169: an identifier from the screen (camelCase, PascalCase, snake_case) swapped ordinary speech that only sounded like
// it. It no longer replaces a run of dictionary words, but still fixes a misheard non-word; saved terms are unchanged.
@Test func applyBoostsKeepsScreenIdentifiersOffDictionaryWords() {
    func boost(_ raw: String, _ span: String, _ term: String, saved: Bool) -> String {
        let terms = saved ? Pipeline.boostTerms(saved: [VocabTerm(text: term)], context: ScreenSnapshot(), fromScreen: false)
            : Pipeline.boostTerms(saved: [], context: ScreenSnapshot(text: "Set \(term) in the panel."))
        #expect(terms.map(\.text) == [term])
        return Pipeline.applyBoosts(raw, [(span: span, term: term)], terms: terms)
    }
    #expect(boost("raise the sink worker count", "sink worker", "syncWorker", saved: false) == "raise the sink worker count")
    #expect(boost("raise the cube worker count", "cube worker", "kube_worker", saved: false) == "raise the cube worker count")
    #expect(boost("raise the synk worker count", "synk worker", "syncWorker", saved: false) == "raise the syncWorker count")
    #expect(boost("raise the sync worker count", "sync worker", "syncWorker", saved: false) == "raise the syncWorker count")  // spells it
    #expect(boost("raise the sink worker count", "sink worker", "syncWorker", saved: true) == "raise the syncWorker count")
}

// #130: a learned or screen "Install" turned a heard "installed" into "Install". A single dictionary word from the
// screen or the learned list isn't boosted (the casing fix skips them too); saved terms and phrases still are.
@Test func boostTermsSkipDictionaryWordsFromScreenAndLearned() {
    let terms = Pipeline.boostTerms(saved: [VocabTerm(text: "Inbox")],
                                    learned: [VocabTerm(text: "Install"), VocabTerm(text: "Quillmate")],
                                    context: ScreenSnapshot(text: "## Setup\nthen Yarrowly builds Meal Prep.")).map(\.text)
    #expect(terms.contains("Inbox"))  // saved: the user's choice
    #expect(!terms.contains("Install") && !terms.contains("Setup"))
    #expect(terms.contains("Quillmate") && terms.contains("Yarrowly"))
}

// #138: nor is a phrase of only dictionary words ("Meal Prep", "New Message"): the boost would only recase it.
@Test func boostTermsSkipDictionaryPhrasesFromScreenAndLearned() {
    let terms = Pipeline.boostTerms(saved: [VocabTerm(text: "Pull Requests")], learned: [VocabTerm(text: "Recent Files")],
                                    context: ScreenSnapshot(text: "New Message\nTo: Zorvex Quintara\nMeal Prep")).map(\.text)
    #expect(terms.contains("Pull Requests") && terms.contains("Zorvex Quintara"))
    #expect(!terms.contains("Recent Files") && !terms.contains("New Message") && !terms.contains("Meal Prep"))
}

// #30: "Q3" is too short to boost alone (FluidAudio skips terms under 3 characters), so
// "Q3OKRs" was rescored to the only nearby term, "OKRs". Short numbers join their neighbour.
@Test func shortNumbersJoinAdjacentTerms() {
    let terms = TermExtractor.terms(from: "Call Priya re: Q3 OKRs. Update to iOS 27 and gpt-4o").map(\.text)
    #expect(terms.contains("Q3 OKRs"))
    #expect(terms.contains("OKRs"))
    #expect(terms.contains("iOS 27"))
    #expect(terms.contains("gpt-4o"))
    #expect(!terms.contains { $0.hasPrefix("re") || $0.hasPrefix("to ") })
}

@Test func termsLostAreHeardRawButGoneAfterBoosting() {
    // Raw "Q3OKRs" holds "Q3"; boosting to "OKRs" lost it. "Priya" was only gained, never lost.
    #expect(SpeechMetrics.termsLost(["Priya", "Q3", "OKRs"], raw: "call Pria about the Q3OKRs.", boosted: "call Priya about the OKRs.") == ["Q3"])
    #expect(SpeechMetrics.termsLost(["FluidAudio"], raw: "the fluid audio PR", boosted: "the FluidAudio PR") == [])
    let run = SpeechRun(reference: "about the Q3 OKRs", terms: ["Q3", "OKRs"], raw: "about the Q3OKRs", boosted: "about the OKRs",
                        final: "about the OKRs", boostTerms: 2, asrSeconds: 0, rescoreSeconds: 0)
    #expect(run.termsLost == ["Q3"])
}

@Test func termsLostShowInTableAndCompare() throws {
    func rep(lost: [String]?) -> BenchReport {
        var r = BenchRun(output: "o", action: "insert", vocabOffer: nil, seconds: 0.5, failures: [])
        r.speech = SpeechRun(raw: "r", boosted: "b", boostTerms: 2, asrSeconds: 0, rescoreSeconds: 0, werRaw: 0, werBoosted: 0, werFinal: 0,
                             recallRaw: nil, recallBoosted: nil, recallFinal: nil, boostFixed: 0, boostBroken: 0)
        r.speech!.termsLost = lost
        return BenchReport(date: "d", provider: [:], cases: [BenchCaseResult(id: "s1", kind: .dictation, runs: [r])])
    }
    #expect(rep(lost: ["Q3"]).speechSummary()?.termsLost == 1)
    #expect(rep(lost: ["Q3"]).table().contains("lost 1"))
    #expect(rep(lost: nil).speechSummary()?.termsLost == nil)  // results from before the metric
    #expect(BenchReport.compare(rep(lost: ["Q3"]), rep(lost: [])).contains("speech termsLost 1 → 0"))
    #expect(BenchReport.compare(rep(lost: nil), rep(lost: [])).contains("speech termsLost - → 0"))
    // Old results files decode without the field.
    let old = try JSONEncoder().encode(rep(lost: nil))
    #expect(try JSONDecoder().decode(BenchReport.self, from: old).cases[0].runs[0].speech?.termsLost == nil)
}

// #70: the rescorer's spotter rescue ignores minSimilarity: it swapped "Pop Talk build" (every word under the
// detection) and "3.30pm" (sim ~0) for "PopTalk". Only the span that sounds like the term is replaced.
@Test func applyBoostsKeepsOnlyPlausibleSpans() {
    let terms = Pipeline.boostTerms(saved: [VocabTerm(text: "PopTalk")], context: ScreenSnapshot(), fromScreen: false)
    #expect(Pipeline.applyBoosts("Send the Pop Talk build to Pria at 3.30pm",
                                 [(span: "Pop Talk build", term: "PopTalk"), (span: "3.30pm", term: "PopTalk")], terms: terms)
        == "Send the PopTalk build to Pria at 3.30pm")
    // Neighbours on both sides survive; a dissimilar span is left alone.
    #expect(Pipeline.applyBoosts("ask the pop talk team", [(span: "the pop talk team", term: "PopTalk")], terms: terms)
        == "ask the PopTalk team")
    #expect(Pipeline.applyBoosts("send it to Pria", [(span: "Pria", term: "PopTalk")], terms: terms) == "send it to Pria")
    // Once per heard occurrence: two spans, two replacements; whole words only.
    #expect(Pipeline.applyBoosts("pop talk talking, then pop talk",
                                 [(span: "pop talk", term: "PopTalk"), (span: "pop talk", term: "PopTalk")], terms: terms)
        == "PopTalk talking, then PopTalk")
    // Punctuation kept; misspellings within the similarity floor still fixed (raw or consonant skeleton).
    let priya = [VocabTerm(text: "Priya")]
    #expect(Pipeline.applyBoosts("call Pria, then", [(span: "Pria,", term: "Priya")], terms: priya) == "call Priya, then")
}

// #99: tuned on real-voice and synthetic s-* (flat region minSimilarity 0.7–0.75, cbw 0.75–1.25; cbw ≥ 1.5 breaks words).
@Test func boostThresholdDefaults() {
    #expect(Pipeline.boostCbw == 1 && Pipeline.boostMinSimilarity == 0.7)
}

// #228: the rescorer proposes a term only for a span this close by plain edit distance. At 0.7 it never proposed a
// model name for a heard "-er" form ("velter" for "Velta", 0.67), though the CTC scores favoured the term by far and
// `applyBoosts`' own check (consonant skeleton, still at 0.7) takes it.
@Test func boostCandidateGateAdmitsSoundAlikes() {
    let plain = 1 - Double(Pipeline.levenshtein(Array("velter"), Array("velta"))) / 6
    #expect(plain >= Double(Pipeline.boostCandidateSimilarity))
    #expect(Pipeline.applyBoosts("I have a ZOOK velter too", [(span: "velter", term: "Velta")],
                                 terms: [VocabTerm(text: "ZOOK"), VocabTerm(text: "ZOOK's"), VocabTerm(text: "Velta")])
        == "I have a ZOOK Velta too")
}

// #99: with cbw > 0 the rescorer proposes part of a split term ("fluid" for FluidAudio), which left
// "FluidAudio audio". Neighbouring words that complete the term go too, not across punctuation.
@Test func applyBoostsAbsorbsNeighboursThatCompleteTheTerm() {
    let fa = Pipeline.boostTerms(saved: [VocabTerm(text: "FluidAudio")], context: ScreenSnapshot(), fromScreen: false)
    #expect(Pipeline.applyBoosts("review the PR for fluid audio this afternoon", [(span: "fluid", term: "FluidAudio")], terms: fa)
        == "review the PR for FluidAudio this afternoon")
    #expect(Pipeline.applyBoosts("the fluid audio.", [(span: "audio.", term: "FluidAudio")], terms: fa) == "the FluidAudio.")
    #expect(Pipeline.applyBoosts("it's fluid. Audio next", [(span: "fluid.", term: "FluidAudio")], terms: fa)
        == "it's FluidAudio. Audio next")
    // An unrelated neighbour stays.
    let priya = [VocabTerm(text: "Priya")]
    #expect(Pipeline.applyBoosts("call Pria about it", [(span: "Pria", term: "Priya")], terms: priya) == "call Priya about it")
}

@Test func applyBoostsRejectsDigitSpansUnlessTheTermHasDigits() {
    #expect(Pipeline.applyBoosts("at 3.30 p.m.", [(span: "3.30", term: "Pop")], terms: []) == "at 3.30 p.m.")
    #expect(Pipeline.applyBoosts("meet at 10", [(span: "10", term: "Tenn")], terms: []) == "meet at 10")
    let q3 = Pipeline.boostTerms(saved: [VocabTerm(text: "Q3 OKRs")], context: ScreenSnapshot(), fromScreen: false)
    #expect(Pipeline.applyBoosts("about the Q3 okrs", [(span: "Q3 okrs", term: "Q3 OKRs")], terms: q3) == "about the Q3 OKRs")
}

// #70: "3.30pm" → "PopTalk" was invisible to boost broken: raw "3 30pm" never matched "three thirty pm", so a
// wrong word turned into a different wrong word counted as neither fixed nor broken.
@Test func boostChangesCountWrongWordsBoostingMadeDifferentlyWrong() {
    let ref = "Send the PopTalk build to Priya at three thirty pm", raw = "Send the Pop Talk build to Pria at 3.30pm"
    let c = SpeechMetrics.boostChanges(reference: ref, raw: raw, boosted: "Send the PopTalk to Pria at PopTalk")
    #expect(c.fixed == 1 && c.broken == 2)  // fixed poptalk; broke build and the time
    let ok = SpeechMetrics.boostChanges(reference: ref, raw: raw, boosted: "Send the PopTalk build to Pria at 3.30pm")
    #expect(ok.fixed == 1 && ok.broken == 0)
}

// #142: single dictionary words ("Send", "Cancel") are dropped before the 60-term cap, so a label-heavy window
// still keeps a name further up.
@Test func boostTermsDropDictionaryWordsBeforeTheCap() {
    let labels = """
        Send Cancel Reply Forward Archive Delete Move Flag Print Share Edit View Window Help File Format Insert Tools Table
        Search Filter Sort Today Tomorrow Drafts Sent Junk Trash Notes Reminders Calendar Contacts Photos Music Settings
        Profile Account Billing Support Feedback Upload Download Refresh Close Open Save Export Import Copy Paste Undo
        Select Zoom Rotate Crop Resize Rename Duplicate Lock Pin Mute Hide Show Merge Split Group Label Theme Color
        """.split(whereSeparator: \.isWhitespace)
    #expect(labels.count > 60)
    let text = "Zorvex Quintara wrote this." + String(repeating: " and then", count: 60) + "\n" + labels.joined(separator: "\n")
    let terms = Pipeline.boostTerms(saved: [], context: ScreenSnapshot(text: text)).map(\.text)
    #expect(terms.contains("Zorvex Quintara"))
    #expect(!terms.contains("Send"))
}

// #144: the rescorer's replacements carry no position. With the span heard twice, the term goes where the rescorer's
// own text has it, not onto the first match; without that text, or when it doesn't tell them apart, the first.
@Test func applyBoostsPutsATermOnTheOccurrenceTheRescorerChanged() {
    let datta = [VocabTerm(text: "Datta")]
    let raw = "the data is ready, so ask data about it"
    #expect(Pipeline.applyBoosts(raw, [(span: "data", term: "Datta")], terms: datta,
                                 rescored: "the data is ready, so ask Datta about it") == "the data is ready, so ask Datta about it")
    #expect(Pipeline.applyBoosts(raw, [(span: "data", term: "Datta")], terms: datta) == "the Datta is ready, so ask data about it")
    // Both changed: one replacement each, in order.
    #expect(Pipeline.applyBoosts("ask data, then data", [(span: "data", term: "Datta"), (span: "data", term: "Datta")], terms: datta,
                                 rescored: "ask Datta, then Datta") == "ask Datta, then Datta")
    // Punctuation on the span, and an earlier replacement before it.
    #expect(Pipeline.applyBoosts("call pria about data, then data.", [(span: "pria", term: "Priya"), (span: "data.", term: "Datta")],
                                 terms: datta + [VocabTerm(text: "Priya")], rescored: "call Priya about data, then Datta.")
        == "call Priya about data, then Datta.")
}
