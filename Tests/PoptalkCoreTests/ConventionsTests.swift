import Foundation
import Testing
@testable import PoptalkCore

// #199: matching typed text, the postpass and word pairs. Strings are invented.

private let all = ConventionRuleSet.load()

private func set(_ targets: [String: String], words: [WordPair] = []) -> ConventionSet {
    ConventionSet(rules: all.rules.compactMap { r in targets[r.key].map { (r, $0) } }, words: words)
}

private func apply(_ s: String, _ targets: [String: String], words: [WordPair] = [], keep: [String] = []) -> String {
    Pipeline.applyConventions(s, set(targets, words: words), keep: keep).text
}

private func seen(_ run: String) -> [String] { all.observations(endingAt: run).map { "\($0.key).\($0.form)" } }

@Test func typedRunsYieldTheFormThatEndsThem() {
    #expect(seen("see you at 6pm ") == ["time.ampm.compact_lower"])
    #expect(seen("see you at 6 PM. ") == ["time.ampm.spaced_caps"])
    #expect(seen("at 6:30 p.m., ") == ["time.ampm.dotted"])
    #expect(seen("the rope is 6m ") == ["unit.length.compact"])
    #expect(seen("about 5 kilograms ") == ["unit.length.word"])
    #expect(seen("it costs $5.00 ") == ["money.cents.cents"])
    #expect(seen("it costs $5. ") == ["money.cents.whole"])
    #expect(seen("on Dec 9th ") == ["date.ordinal.ordinal"])
    #expect(seen("ok ") == ["spell.okay.ok"])
    #expect(seen("my favourite ") == ["spell.region.uk"])
    #expect(seen("a v6pm ").isEmpty)
    #expect(seen("6pm then more words ").isEmpty)
}

@Test func thePostpassRewritesTimesUnitsAndSpellings() {
    #expect(apply("Let's meet at 6 PM tomorrow.", ["time.ampm": "compact_lower"]) == "Let's meet at 6pm tomorrow.")
    #expect(apply("Call at 3:30 PM, then leave.", ["time.ampm": "compact_lower"]) == "Call at 3:30pm, then leave.")
    #expect(apply("The board is 6 meters long and 5 kilograms.", ["unit.length": "compact"]) == "The board is 6m long and 5kg.")
    #expect(apply("Took 1 km of tape.", ["unit.length": "word"]) == "Took 1 kilometer of tape.")
    #expect(apply("Okay, that works. Then okay again.", ["spell.okay": "ok"]) == "Ok, that works. Then ok again.")
    #expect(apply("My favorite color.", ["spell.region": "uk"]) == "My favourite colour.")
    #expect(apply("It was $40.00 and 5 percent off.", ["money.cents": "whole", "percent": "sign"]) == "It was $40 and 5% off.")
    #expect(apply("Due Dec 9.", ["date.ordinal": "ordinal"]) == "Due Dec 9th.")
}

@Test func aSentenceEndingPeriodSurvivesAndIsNotDoubled() {
    #expect(apply("We start at 6 p.m. Bring snacks.", ["time.ampm": "compact_lower"]) == "We start at 6pm. Bring snacks.")
    #expect(apply("We start at 6 p.m.", ["time.ampm": "compact_lower"]) == "We start at 6pm.")
    #expect(apply("We start at 6 p.m. sharp.", ["time.ampm": "compact_lower"]) == "We start at 6pm sharp.")
    #expect(apply("We start at 6pm.", ["time.ampm": "dotted"]) == "We start at 6 p.m.")
}

@Test func skipZonesAndKeepTermsAreLeftAlone() {
    let t = ["unit.length": "word", "spell.okay": "okay", "time.ampm": "compact_lower"]
    #expect(apply("See https://example.com/6m and docs/6m and `6m`.", t) == "See https://example.com/6m and docs/6m and `6m`.")
    #expect(apply("Mail ok@example.org now.", t) == "Mail ok@example.org now.")
    #expect(apply("Use the OK Studio app.", ["spell.okay": "ok"], keep: ["OK Studio"]) == "Use the OK Studio app.")
    #expect(apply("Model v6m and 6m2 stay.", t) == "Model v6m and 6m2 stay.")
    #expect(apply("Nothing to change here.", t) == "Nothing to change here.")
    // Bare domains and filenames (review #5); a sentence's final period still lets the word through.
    let w = [WordPair(from: "e-mail", to: "email"), WordPair(from: "github", to: "GitHub")]
    #expect(apply("Open github.com and e-mail.txt, then e-mail.", [:], words: w) == "Open github.com and e-mail.txt, then email.")
    #expect(apply("Version 1.6pm and notes.6pm stay.", t) == "Version 1.6pm and notes.6pm stay.")
}

// Review #7: "6m", "5g", "3h" may be millions, minutes or 5G: counted when typed, never rewritten from. Nothing after
// a currency sign is rewritten either.
@Test func ambiguousCompactUnitsAndAmountsAreNotRewritten() {
    let words = ["unit.length": "word", "unit.time": "word"]
    #expect(apply("Raised $6m, 6m left, a 5g phone, 3h ago.", words) == "Raised $6m, 6m left, a 5g phone, 3h ago.")
    #expect(apply("Ran 6 km in 2 hours with 5kg.", words) == "Ran 6 kilometers in 2 hours with 5 kilograms.")
    #expect(apply("It was $40 kilograms.", ["unit.length": "compact"]) == "It was $40 kilograms.")
    #expect(seen("the rope is 6m ") == ["unit.length.compact"])
}

// Review #3: past the deadline the postpass gives up and leaves the text as it was.
@Test func thePostpassGivesUpPastItsDeadline() {
    let r = Pipeline.applyConventions("At 6 PM.", set(["time.ampm": "compact_lower"]), deadline: 0)
    #expect(r.text == "At 6 PM." && r.count == -1)
}

@Test func earlierRulesWinAndNothingIsRewrittenTwice() {
    let (text, n) = Pipeline.applyConventions("At 6 PM and 7 PM.", set(["time.ampm": "compact_lower"]))
    #expect(text == "At 6pm and 7pm." && n == 2)
    // Idempotent: running again changes nothing.
    #expect(Pipeline.applyConventions(text, set(["time.ampm": "compact_lower"])).count == 0)
}

@Test func wordPairsRewriteWholeWordsAndCapitalizedSentenceStarts() {
    let w = [WordPair(from: "e-mail", to: "email"), WordPair(from: "Github", to: "GitHub")]
    #expect(apply("E-mail me the Github link, e-mail is fine.", [:], words: w) == "Email me the GitHub link, email is fine.")
    #expect(apply("Re-e-mail nothing; e-mails stay.", [:], words: w) == "Re-e-mail nothing; e-mails stay.")
    #expect(apply("Please set up the room.", [:], words: [WordPair(from: "set up", to: "setup")]) == "Please setup the room.")
}

@Test func writtenWordsGiveEvidenceForDifferentlySpelledTypedWords() {
    var w = WrittenWords()
    w.add("I sent the e-mail to the Github team. Okay then.")
    #expect(w.observe("email", atStart: false) == ConventionObservation(.word(wrote: "e-mail"), key: "email", form: "email"))
    #expect(w.observe("GitHub", atStart: false)?.form == "GitHub")
    // Agreement is reported too; the store counts it only for a known pair.
    #expect(w.observe("e-mail", atStart: false)?.form == "e-mail")
    // A capital at a sentence start, or all caps, isn't a spelling.
    #expect(w.observe("E-mail", atStart: true) == nil)
    #expect(w.observe("EMAIL", atStart: false) == nil)
    #expect(w.observe("unseen", atStart: false) == nil)
    #expect(w.observe("42", atStart: false) == nil)
    w.add("We set up the demo.")
    #expect(w.observations(endingAt: "I will setup ").map(\.form) == ["setup"])
    #expect(w.observations(endingAt: "I will set up ").map(\.form).contains("set up"))
}

@Test func writtenWordsKeepTheNewestKeysOnly() {
    var w = WrittenWords()
    for i in 0..<(WrittenWords.capacity + 10) { w.add("word\(String(UnicodeScalar(97 + i % 26)!))x\(String(repeating: "q", count: i / 26 + 1))") }
    #expect(w.entries.count <= WrittenWords.capacity)
}

private struct NoModel: Error {}

private func pipeline(reply: String?) -> Pipeline {
    Pipeline(complete: { _, _, _, _ in guard let reply else { throw NoModel() }; return reply },
             vocabulary: VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")),
             cleanupModel: "small", editModel: "big")
}

// The postpass runs last on a dictation, on the model's reply and on a raw fallback, and is traced.
@Test func conventionsRewriteADictationAndAreTraced() async {
    var r = Request(transcript: "lets meet at six pm", selection: nil, context: ScreenSnapshot())
    r.conventions = set(["time.ampm": "compact_lower"])
    let used = await pipeline(reply: "Let's meet at 6 PM.").run(r)
    #expect(used.outcome == .insert("Let's meet at 6pm.", label: "Dictated"))
    #expect(used.trace.contains { $0.name == "conventions" && $0.fired && $0.note == "1" })
    let raw = await pipeline(reply: nil).run(r)
    if case .insert(let text, _) = raw.outcome { #expect(!text.contains("PM")) } else { Issue.record("expected an insert") }
    let none = await pipeline(reply: "Let's meet at 6 PM.").run(Request(transcript: "lets meet at six pm", selection: nil, context: ScreenSnapshot()))
    #expect(none.outcome == .insert("Let's meet at 6 PM.", label: "Dictated"))
    #expect(!none.trace.contains { $0.name == "conventions" })
}

// The replay's fixture (scripts/replay.zsh conventions:bench/conventions-fixture.json) pins a form for every pool.
@Test func theReplayFixtureLoadsAndPinsEveryBuiltInKey() {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("bench/conventions-fixture.json")
    let c = ConventionStore(url: url).conventions(all, learning: true)
    #expect(Set(c.rules.map(\.rule.key)) == all.keys)
    #expect(c.words.count == 4)
}

@Test func typedFixesGiveRuleAndWordEvidence() {
    #expect(all.fixObservations(old: "6 PM", new: "6pm") == [ConventionObservation(.rule(version: 1), key: "time.ampm", form: "compact_lower")])
    #expect(all.fixObservations(old: "Github", new: "GitHub") == [ConventionObservation(.word(wrote: "Github"), key: "github", form: "GitHub")])
    #expect(all.fixObservations(old: "the cat", new: "a dog").isEmpty)
}

// Where typing is never learned from, and the per-app switch, which isn't a screen source.
@Test func typingIsNotLearnedInTerminalsEditorsOrPasswordManagers() {
    #expect(CapturePolicy.learnsTyping(bundleID: "com.example.Notes", terminal: false))
    #expect(!CapturePolicy.learnsTyping(bundleID: "com.example.Notes", terminal: true))
    #expect(!CapturePolicy.learnsTyping(bundleID: nil, terminal: false))
    #expect(!CapturePolicy.learnsTyping(bundleID: "com.microsoft.VSCode", terminal: false))
    #expect(!CapturePolicy.learnsTyping(bundleID: "com.jetbrains.pycharm", terminal: false))
    #expect(!CapturePolicy.learnsTyping(bundleID: "com.bitwarden.desktop", terminal: false))
    #expect(!ContextSource.screen.contains(.conventions))
    #expect(ContextSources().conventions)
    let r = AppProfiles.resolve(bundleID: "com.example.Notes", domain: nil, isPrivate: false,
                                profiles: [AppProfile(bundleID: "com.example.Notes", off: [.conventions])], defaults: ContextSources())
    #expect(!r.sources.conventions && r.sources.focusedText)
}

// A code editor's app profile can opt in; a terminal or password manager can't.
@Test func codeEditorsLearnOnlyWhenTheirProfileOptsIn() {
    let vsc = "com.microsoft.VSCode"
    #expect(CapturePolicy.isCodeEditor(vsc) && CapturePolicy.isCodeEditor("com.jetbrains.goland") && !CapturePolicy.isCodeEditor("com.example.Notes"))
    #expect(!AppProfiles.learnsTyping(bundleID: vsc, terminal: false, profiles: []))
    #expect(AppProfiles.learnsTyping(bundleID: vsc, terminal: false, profiles: [AppProfile(bundleID: vsc, learnTyping: true)]))
    #expect(!AppProfiles.learnsTyping(bundleID: vsc, terminal: false, profiles: [AppProfile(bundleID: vsc, off: [.conventions], learnTyping: true)]))
    #expect(!AppProfiles.learnsTyping(bundleID: vsc, terminal: false, profiles: [AppProfile(bundleID: vsc, domain: "example.com", learnTyping: true)]))
    #expect(!AppProfiles.learnsTyping(bundleID: "com.example.Term", terminal: true, profiles: [AppProfile(bundleID: "com.example.Term", learnTyping: true)]))
    #expect(!AppProfiles.learnsTyping(bundleID: "com.bitwarden.desktop", terminal: false, profiles: [AppProfile(bundleID: "com.bitwarden.desktop", learnTyping: true)]))
    #expect(AppProfiles.learnsTyping(bundleID: "com.example.Notes", terminal: false, profiles: []))
    #expect(!AppProfiles.learnsTyping(bundleID: "com.example.Notes", terminal: false, profiles: [AppProfile(bundleID: "com.example.Notes", off: [.conventions])]))
    // Profiles saved before the field decode.
    let old = try? JSONDecoder().decode(AppProfile.self, from: Data(#"{"id": "\#(UUID())", "bundleID": "a.b", "domain": "", "off": []}"#.utf8))
    #expect(old?.learnTyping == nil)
}

@Test func aTypingRunEndsWordsAtWhitespaceAndKeepsTheLastCharacters() {
    var r = TypingRun()
    #expect(r.type("6") == nil && r.type("p") == nil && r.type("m") == nil)
    #expect(r.type(" ") == "6pm ")
    #expect(r.type(" ") == nil)  // a second space ends nothing
    r.backspace(); r.backspace(); r.backspace()
    #expect(r.text == "6p")
    #expect(r.type("\n") == "6p\n")
    #expect(r.type("\u{F702}") == nil && r.text.isEmpty)  // an arrow key's character: the caret moved
    for _ in 0..<100 { _ = r.type("a") }
    #expect(r.text.count == TypingRun.limit)
}
