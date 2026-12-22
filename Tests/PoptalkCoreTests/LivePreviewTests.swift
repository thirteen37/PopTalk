import Foundation
import Testing
@testable import PoptalkCore

// #131 follow-up: once Shift is seen, the recording footer says the hold goes in raw, ahead of the edit note; it
// replaces the degraded mode's own "raw — …" note rather than repeating it.
@Test func rawNoteLeadsTheFooter() {
    #expect(LivePreview.rawNote(nil) == "Raw — no cleanup")
    #expect(LivePreview.rawNote("Editing the last insert") == "Raw — no cleanup · Editing the last insert")
    #expect(LivePreview.rawNote("raw — model loading") == "Raw — no cleanup")
    #expect(LivePreview.rawNote(LivePreview.rawNote(nil)) == "Raw — no cleanup")
}

// The "⇧ hold for raw" hint until three raw dictations; Shift swaps it for the cue, even past the limit.
@Test func rawHintUntilThreeUsesThenOnlyTheCue() {
    let cue = { LivePreview.rawCue(shifted: $0, uses: $1, degraded: $2, always: false) }
    #expect([0, 2, 3, 9].map { cue(false, $0, false) } == [.hint, .hint, .none, .none])
    #expect([0, 3].map { cue(true, $0, false) } == [.cue, .cue])
    #expect(cue(false, 0, true) == .none)  // degraded: raw already
    #expect(cue(true, 0, true) == .cue)
}

// #223: "Always show key hints" keeps the ⇧ keycap past the limit; degraded and Shift still win.
@Test func alwaysShowKeyHintsIgnoresTheRawLimit() {
    let cue = { LivePreview.rawCue(shifted: $0, uses: $1, degraded: $2, always: true) }
    #expect([0, 3, 9].map { cue(false, $0, false) } == [.hint, .hint, .hint])
    #expect(cue(false, 9, true) == .none)
    #expect(cue(true, 9, false) == .cue)
}

// #223: the "⌘ say it again" keycap while the hold has a target and Command isn't down, until three re-says;
// "Always show key hints" ignores the count.
@Test func resayHintWithATargetUntilThreeUses() {
    let hint = { LivePreview.resayHint(target: $0, commanded: $1, uses: $2, always: $3) }
    #expect([0, 2, 3, 9].map { hint(true, false, $0, false) } == [true, true, false, false])
    #expect(hint(false, false, 0, false) == false)  // no target: Command does nothing
    #expect(hint(true, true, 0, false) == false)  // Command down: the note says it
    #expect(hint(true, false, 9, true) == true)
    #expect(hint(false, false, 9, true) == false)
    #expect(hint(true, true, 9, true) == false)
}

// #43: speculative cleanup while the key is held.

private func words(_ s: String, _ ranges: [Range<String.Index>]) -> [String] { ranges.map { String(s[$0]) } }

@Test func wordDiffMarksRemovedAndAddedWords() {
    let raw = "um so the fluid audio build is uh ready"
    let clean = "So the FluidAudio build is ready."
    let d = WordDiff.changes(raw, clean)
    #expect(words(raw, d.removed) == ["um", "fluid", "audio", "uh"])
    #expect(words(clean, d.added) == ["FluidAudio"])
}

@Test func wordDiffIgnoresPunctuationAndSentenceCapitals() {
    let raw = "hello world. and then we go"
    let clean = "Hello world, and then we go."
    let d = WordDiff.changes(raw, clean)
    #expect(d.removed.isEmpty)
    #expect(d.added.isEmpty)
}

@Test func wordDiffMarksRecasingAndSelfCorrections() {
    // Mid-sentence recasing counts; a self-correction strikes the old words and marks the new one.
    let raw = "meet me at github on tuesday no wednesday"
    let clean = "Meet me at GitHub on Wednesday."
    let d = WordDiff.changes(raw, clean)
    #expect(words(raw, d.removed) == ["github", "tuesday", "no", "wednesday"])
    #expect(words(clean, d.added) == ["GitHub", "Wednesday."])
}

@Test func shownDictationTrimsSpacingAndMarksChanges() {
    let r = PipelineResult(outcome: .insert(" So the FluidAudio build.", label: "Dictated"))
    let s = LivePreview.shown(r, input: "um so the fluid audio build", selection: nil)!
    #expect(s.act == nil)
    #expect(s.text == "So the FluidAudio build.")
    #expect(words(s.text, s.marks) == ["FluidAudio"])
    #expect(s.struck.isEmpty)
}

@Test func shownEditNamesThePlannedAction() {
    let r = PipelineResult(outcome: .replaceSelection("Todoist", label: "Corrected"))
    let s = LivePreview.shown(r, input: "correct to todoist", selection: "todo list")!
    #expect(s.act == "Correct →")
    #expect(s.text == "Todoist")
    #expect(s.marks.isEmpty && s.struck.isEmpty)  // nothing kept from the selection: no marks
    // Most words kept (#184): the old words struck through in place, the new ones marked.
    let e = LivePreview.shown(PipelineResult(outcome: .replaceSelection("Ship it on Friday.", label: "Edited")),
                              input: "make it friday", selection: "Ship it on Monday.")!
    #expect(e.act == "Edit →")
    #expect(e.text == "Ship it on Monday. Friday.")
    #expect(words(e.text, e.struck) == ["Monday."] && words(e.text, e.marks) == ["Friday."])
    let a = LivePreview.shown(PipelineResult(outcome: .insertAfter(" Thanks.")), input: "add thanks", selection: "Hi there.")!
    #expect(a.act == "Insert after →")
    #expect(a.text == "Hi there. Thanks." && words(a.text, a.marks) == ["Thanks."] && a.struck.isEmpty)
    #expect(LivePreview.shown(PipelineResult(outcome: .nothing), input: "hmm", selection: "Hi.")?.act == "No change")
    #expect(LivePreview.shown(PipelineResult(outcome: .error("Model took too long")), input: "x", selection: "Hi.") == nil)
}

@Test func runsOnAPauseWithNewWordsOnly() {
    // New words and a quiet tail (or no change since the last tick): run.
    #expect(LivePreview.shouldRun("hello there", lastRun: "hello", previous: "hello", paused: true, edit: false))
    #expect(LivePreview.shouldRun("hello there", lastRun: "hello", previous: "hello there", paused: false, edit: false))
    // Still talking.
    #expect(!LivePreview.shouldRun("hello there", lastRun: "hello", previous: "hello", paused: false, edit: false))
    // Already ran on this text.
    #expect(!LivePreview.shouldRun("hello there", lastRun: "hello there", previous: "hello there", paused: true, edit: false))
    // Edits wait for a few words.
    #expect(!LivePreview.shouldRun("make this", lastRun: nil, previous: nil, paused: true, edit: true))
    #expect(LivePreview.shouldRun("make it formal", lastRun: nil, previous: nil, paused: true, edit: true))
}

@Test func pauseIsAQuietTail() {
    let speech = (0 ..< 16_000).map { Float(sin(Double($0) / 5)) * 0.1 }
    let quiet = [Float](repeating: 0.001, count: 6_000)
    #expect(LivePreview.paused(speech + quiet))
    #expect(!LivePreview.paused(quiet + speech))
    #expect(!LivePreview.paused([Float](repeating: 0, count: 1_000)))  // shorter than the window
}

@Test func reusesOnlyAMatchingCleanResult() {
    let ctx = ScreenSnapshot(appName: "Notes", text: "hi")
    let ran = Request(transcript: "hello there", selection: nil, context: ctx)
    #expect(LivePreview.sameInput(ran, Request(transcript: "hello there", selection: nil, context: ctx)))
    #expect(!LivePreview.sameInput(ran, Request(transcript: "hello there friend", selection: nil, context: ctx)))
    #expect(!LivePreview.sameInput(ran, Request(transcript: "hello there", selection: "x", context: ctx)))
    #expect(!LivePreview.sameInput(ran, Request(transcript: "hello there", selection: nil, context: ScreenSnapshot())))

    let ok = PipelineResult(outcome: .insert("Hello there.", label: "Dictated"))
    #expect(LivePreview.reusable(ok) == ok)
    #expect(LivePreview.reusable(nil) == nil)  // cancelled
    #expect(LivePreview.reusable(PipelineResult(outcome: .insert("hello there", label: "Dictated (raw)"), degraded: true)) == nil)
    #expect(LivePreview.reusable(PipelineResult(outcome: .error("Model took too long"))) == nil)
    #expect(LivePreview.reusable(PipelineResult(outcome: .insert("hello there", label: "Dictated (raw)"))) == nil)
    // #147: a guard's reject is the raw fallback again at temperature 0: insert it rather than run it again.
    var rejected = PipelineResult(outcome: .insert("hello there", label: "Dictated (raw)"))
    rejected.rejectedBy = "length"
    #expect(LivePreview.reusable(rejected) == rejected)
    // Only the final run saves vocabulary, so a "remember" edit runs again.
    #expect(LivePreview.reusable(PipelineResult(outcome: .replaceSelection("Todoist", label: "Corrected"),
                                                remembered: VocabTerm(text: "Todoist"))) == nil)
}

/// #175: a tap-then-hold edit held on after the words ends in silence; release hears the whole clip again and may
/// decode the same words a little differently. Nothing was said after the previewed run, so release applies it.
@Test func reusesThePreviewWhenNothingWasSaidSince() {
    let ctx = ScreenSnapshot(appName: "Ghostty")
    let selection = "Ship the parser fix before the demo."
    let ran = Request(transcript: "Change parser to lexer.", selection: selection, context: ctx)
    let reheard = Request(transcript: "Change parser to Lexer", selection: selection, context: ctx)
    let speech = (0 ..< 32_000).map { Float(sin(Double($0) / 5)) * 0.1 }
    let quiet = [Float](repeating: 0.001, count: 48_000)
    // The run saw the words and a pause; the rest of the hold was quiet.
    let heard = speech.count + 8_000
    #expect(LivePreview.sameInput(ran, reheard, heard: heard, of: speech + quiet))
    // Words after the run: release runs again.
    #expect(!LivePreview.sameInput(ran, reheard, heard: heard, of: speech + quiet + speech))
    // Without the run's audio position, only an exact match is reused (as before).
    #expect(!LivePreview.sameInput(ran, reheard))
    // Another selection or screen is never the same input, however quiet.
    #expect(!LivePreview.sameInput(ran, Request(transcript: reheard.transcript, selection: "x", context: ctx),
                                   heard: heard, of: speech + quiet))
}

/// Best-of (#164, #172): the preview hears with the default recognizer only. When release's pick keeps the default's
/// hearing, a re-decode is still the same words; when it picks another recognizer's, that is a different hearing chosen
/// on purpose, and release runs on it.
@Test func bestOfReusesThePreviewOnlyWhenThePickKeptTheDefault() {
    let ctx = ScreenSnapshot(appName: "Notes")
    let ran = Request(transcript: "Book the room for Thursday", selection: nil, context: ctx)
    let kept = Request(transcript: "Book the room for Thursday.", selection: nil, context: ctx)
    let speech = (0 ..< 32_000).map { Float(sin(Double($0) / 5)) * 0.1 }
    let samples = speech + [Float](repeating: 0.001, count: 48_000)
    let heard = speech.count + 8_000
    #expect(LivePreview.sameInput(ran, kept, heard: heard, of: samples, picked: false))
    let other = Request(transcript: "Book the Rheem for Thursday.", selection: nil, context: ctx)
    #expect(!LivePreview.sameInput(ran, other, heard: heard, of: samples, picked: true))
    // A pick that lands on the previewed words is the same input anyway.
    #expect(LivePreview.sameInput(ran, ran, heard: heard, of: samples, picked: true))
}

@Test func speculativeEditNeverSavesVocabulary() async {
    let store = VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json"))
    let reply = #"{"action":"correct","text":"Todoist","vocabulary":{"text":"Todoist","aliases":["todo list"]},"remember":true}"#
    var p = Pipeline(complete: { _, _, _, _ in reply }, vocabulary: store, cleanupModel: "s", editModel: "b")
    p.remembers = false
    let r = await p.run(Request(transcript: "Todoist, remember this", selection: "todo list", context: ScreenSnapshot()))
    #expect(r.remembered?.text == "Todoist")
    #expect(store.terms.isEmpty)
}

@Test func livePreviewSettingDefaultsOn() {
    let d = UserDefaults(suiteName: UUID().uuidString)!
    #expect(LivePreview.enabled(d))
    d.set(false, forKey: LivePreview.key)
    #expect(!LivePreview.enabled(d))
}

@Test func sparklesSweepEachNewWordOncePerPress() {
    func r(_ t: String, _ w: String) -> NSRange { NSRange(t.range(of: w)!, in: t) }
    var s = LivePreview.Sparkles()
    let a = "Meet at GitHub on Wednesday."
    let first = s.sweeping([r(a, "GitHub"), r(a, "Wednesday.")], in: a, now: 10)
    #expect(first.map(\.range) == [r(a, "GitHub"), r(a, "Wednesday.")])
    #expect(first.map(\.start) == [10, 10 + LivePreview.Sparkles.stagger])  // staggered
    // A later partial moves them: they carry on from their start rather than restart.
    let b = "So meet at GitHub on Wednesday. And"
    let mid = s.sweeping([r(b, "GitHub"), r(b, "Wednesday.")], in: b, now: 10.3)
    #expect(mid.map(\.range) == [r(b, "GitHub"), r(b, "Wednesday.")])
    #expect(mid.map(\.start) == first.map(\.start))
    // Once swept, never again this press; a newly marked word starts now.
    let c = b + " TestFlight"
    let late = s.sweeping([r(c, "GitHub"), r(c, "TestFlight")], in: c, now: 11)
    #expect(late.map(\.range) == [r(c, "TestFlight")])
    #expect(late.map(\.start) == [11])
}

// #147: a speculative run whose reply a guard rejected is reused at release: the same raw fallback the final pass gives.
@Test func rejectedSpeculativeRunIsTheFinalRawFallback() async {
    let p = Pipeline(complete: { _, _, _, _ in String(repeating: "Sure, here is a much longer answer. ", count: 5) },
                     vocabulary: VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")),
                     cleanupModel: "s", editModel: "b")
    let request = Request(transcript: "send the notes to the team today", selection: nil, context: ScreenSnapshot())
    let spec = await LivePreview.$speculative.withValue(true) { await p.run(request) }
    #expect(spec.rejectedBy == "length" && spec.outcome == .insert("send the notes to the team today", label: "Dictated (raw)"))
    #expect(LivePreview.reusable(spec) == (await p.run(request)))
}

// #184: an edit's outcome shows the old words struck through next to the new ones.
@Test func inlineDiffPutsRemovedWordsBeforeAddedOnes() {
    let d = WordDiff.inline("Let's meet at the cafe on Tuesday at ten.", "Let's meet at the cafe on Thursday at ten.")
    #expect(d.text == "Let's meet at the cafe on Tuesday Thursday at ten.")
    #expect(words(d.text, d.removed) == ["Tuesday"] && words(d.text, d.added) == ["Thursday"])
    #expect(d.mostlyKept)
    // A run of changes is one mark each way; punctuation and a sentence capital alone are no change.
    let r = WordDiff.inline("send it on the first of may", "Send it on May 1.")
    #expect(r.text == "Send it on the first of may May 1.")
    #expect(words(r.text, r.removed) == ["the first of may"] && words(r.text, r.added) == ["May 1."])
    #expect(WordDiff.inline("hello there", "Hello there.") == InlineDiff(text: "Hello there.", removed: [], added: [], mostlyKept: true))
    // Line breaks between words survive.
    let n = WordDiff.inline("one\ntwo three", "one\ntwo four")
    #expect(n.text == "one\ntwo three four")
}

@Test func inlineDiffOfARewriteIsNotMostlyKept() {
    let old = "Hey, just checking in to see if you had a chance to look at the draft I sent over last week."
    #expect(!WordDiff.inline(old, "Could you review the draft I sent last week?").mostlyKept)
    #expect(WordDiff.inline("", "New text.").mostlyKept == false)
}

@Test func carryMapsWordsIntoTheCleanedText() {
    let heard = "um ping the sync channel once the build passes"
    let clean = "Ping the sync channel once the build passes."
    let carried = WordDiff.carry([heard.range(of: "sync")!, heard.range(of: "build passes")!], from: heard, to: clean)
    #expect(words(clean, carried) == ["sync", "build", "passes."])
    // A word the cleanup changed isn't carried.
    #expect(WordDiff.carry([heard.range(of: "um")!], from: heard, to: clean).isEmpty)
}

// #238: a long (hands-free) recording previews less often: each preview re-transcribes all of it.
@Test func previewIntervalGrowsWithTheRecording() {
    #expect(LivePreview.interval(seconds: 0) == 0.5)
    #expect(LivePreview.interval(seconds: 30) == 0.5)
    #expect(LivePreview.interval(seconds: 120) == 2)
    #expect(LivePreview.interval(seconds: 600) == 10)
}
