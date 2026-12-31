import Foundation
import Testing
@testable import PoptalkCore

private final class Calls: @unchecked Sendable { var models: [String] = []; var json: [Bool] = []; var timeouts: [TimeInterval] = [] }
private struct Boom: Error {}

private func pipeline(reply: String? = nil, store: VocabularyStore = VocabularyStore(url: tmp()),
                      calls: Calls = Calls()) -> Pipeline {
    Pipeline(complete: { model, _, json, timeout in
        calls.models.append(model); calls.json.append(json); calls.timeouts.append(timeout)
        guard let reply else { throw Boom() }
        return reply
    }, vocabulary: store, cleanupModel: "small", editModel: "big")
}

private func tmp() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
}

private func req(_ t: String, selection: String? = nil) -> Request {
    Request(transcript: t, selection: selection, context: ScreenSnapshot())
}

@Test func emptyTranscriptDoesNothing() async {
    let calls = Calls()
    let r = await pipeline(reply: "x", calls: calls).run(req("  \n"))
    #expect(r.outcome == .nothing)
    #expect(calls.models.isEmpty)
}

@Test func dictationUsesCleanupModel() async {
    let calls = Calls()
    let r = await pipeline(reply: "Hello there.", calls: calls).run(req("hello there"))
    #expect(r.outcome == .insert("Hello there.", label: "Dictated"))
    #expect(calls.models == ["small"])
    #expect(calls.json == [false])
}

// #3: 4 s base covers cold starts; long dictations get 20 ms per word on top.
@Test func cleanupTimeoutScalesWithLength() async {
    let calls = Calls()
    _ = await pipeline(reply: "Hi.", calls: calls).run(req("hi"))
    _ = await pipeline(reply: "x", calls: calls).run(req(Array(repeating: "word", count: 150).joined(separator: " ")))
    #expect(zip(calls.timeouts, [4.02, 7.0]).allSatisfy { abs($0 - $1) < 1e-9 } && calls.timeouts.count == 2)
}

// #29: Gemma sometimes returns the <screen> text instead of the cleaned transcript.
private let todoist = "Todoist — Projects: Inbox, Meal Prep, Work. Today: Buy oat milk, Call Priya re: Q3 OKRs"

@Test func echoedContextIsDetected() {
    #expect(Pipeline.echoesContext(todoist, transcript: "Remind me to call Priya about the OKRs.", context: todoist))
    #expect(Pipeline.echoesContext(todoist, transcript: "We went to the store yesterday and bought some milk", context: todoist))
}

@Test func termFixesFromContextAreNotEcho() {
    #expect(!Pipeline.echoesContext("Refer to my Meal Prep project on Todoist.", transcript: "refer to my meal prep project on to do list", context: todoist))
    // A short dictation corrected to one screen term is most of its words, but only one.
    #expect(!Pipeline.echoesContext("Todoist", transcript: "to do list", context: todoist))
    #expect(!Pipeline.echoesContext("Add Buy oat milk to my Todoist Inbox.", transcript: "Add Buy milk to my Todoist Inbox.", context: todoist))
}

@Test func dictationFallsBackToRawWhenModelEchoesScreen() async {
    let r = await pipeline(reply: todoist).run(Request(transcript: "remind me to call priya about the okrs", selection: nil, context: ScreenSnapshot(text: todoist)))
    #expect(r.outcome == .insert("remind me to call priya about the okrs", label: "Dictated (raw)"))
}

@Test func dictationFallsBackToRawWhenLLMFails() async {
    let r = await pipeline(reply: nil).run(req("hello there"))
    #expect(r.outcome == .insert("hello there", label: "Dictated (raw)"))
    #expect(r.rejectedBy == nil)
}

@Test func rawFallbackNamesTheGuard() async {  // for the replay's per-guard counts
    let said = "we need to finish the slides before the client call on friday afternoon"
    let cases: [(String, String, ScreenSnapshot, String?)] = [
        (said, "We need to finish the slides before the client call on Friday afternoon.", ScreenSnapshot(), nil),
        (said, String(repeating: "Sure, here is the cleaned text. ", count: 10), ScreenSnapshot(), "length"),
        (said, String(repeating: "Sure, here is the cleaned text. ", count: 10), ScreenSnapshot(text: todoist), "length"),
        (said, "Friday.", ScreenSnapshot(), "dropsContent"),
        ("she said (not yet) and left", "She said and left.", ScreenSnapshot(), "dropsProtected"),
        ("remind me to call priya about the okrs", todoist, ScreenSnapshot(text: todoist), "echoesContext"),
    ]
    for (t, reply, ctx, guardName) in cases {
        let r = await pipeline(reply: reply).run(Request(transcript: t, selection: nil, context: ctx))
        #expect(r.rejectedBy == guardName, "\(reply.prefix(20))")
    }
}

// #116: echoesContext runs before length, so a long screen echo is named an echo, also when the
// replyLimit early stop (#100) cut it. Over `shortDictationWords`, so the model saw the screen (#143).
@Test func longScreenEchoIsNamedEcho() async {
    let said = "fix the flaky build on main today", screen = String(repeating: todoist + "\n", count: 5)
    let limit = Pipeline.maxCleanupLength(said)
    let cut = (1...screen.count).lazy.map { String(screen.prefix($0)) }.first { Pipeline.pastReplyLimit($0, limit: limit) }!
    for reply in [screen, cut] {
        #expect(reply.count > limit)
        let r = await pipeline(reply: reply).run(Request(transcript: said, selection: nil, context: ScreenSnapshot(text: screen)))
        #expect(r.rejectedBy == "echoesContext")
        #expect(r.outcome == .insert(said, label: "Dictated (raw)"))
    }
}

// #116 step 2: a dictation of at most `shortDictationWords` words gets no screen text in its prompt (it echoed long
// screens). App, window title, domain and vocabulary stay; one word more keeps the screen.
@Test func shortDictationPromptLeavesOutScreenText() async {
    final class Seen: @unchecked Sendable { var user: [String] = [] }
    let seen = Seen(), store = VocabularyStore(url: tmp())
    try? store.add(VocabTerm(text: "Quillmate"))
    let p = Pipeline(complete: { _, messages, _, _ in seen.user.append(messages.last!.content); return "Ok." },
                     vocabulary: store, cleanupModel: "small", editModel: "big")
    let ctx = ScreenSnapshot(appName: "Ghostty", windowTitle: "build", webDomain: "example.com", text: todoist, ocrText: "Inbox zero")
    let n = Pipeline.shortDictationWords
    for words in [1, n, n + 1] {
        _ = await p.run(Request(transcript: Array(repeating: "ship", count: words).joined(separator: " "), selection: nil, context: ctx))
    }
    let empty = #"<screen app="Ghostty" window="build (example.com)">"# + "\n\n</screen>\n<vocabulary>Quillmate</vocabulary>"
    #expect(seen.user[0].hasPrefix(empty) && seen.user[1].hasPrefix(empty))
    #expect(seen.user[2].contains(todoist) && seen.user[2].contains("Inbox zero"))
}

// #124: `PoptalkDatagen render` builds its dictation prompts with `Pipeline.dictationMessages`, so training prompts
// match the app's, short dictations without screen text included.
@Test func renderedDictationPromptMatchesPipeline() async {
    final class Seen: @unchecked Sendable { var messages: [[ChatMessage]] = [] }
    let seen = Seen(), store = VocabularyStore(url: tmp())
    try? store.add(VocabTerm(text: "Quillmate"))
    let p = Pipeline(complete: { _, m, _, _ in seen.messages.append(m); return "Ok." },
                     vocabulary: store, cleanupModel: ModelSettings.e2b, editModel: "big")
    let ctx = ScreenSnapshot(appName: "Ghostty", windowTitle: "build", text: todoist, cursorOffset: 3, ocrText: "Inbox zero")
    let short = "um send the draft tonight", long = "send the draft to the team tonight"
    for said in [short, long] { _ = await p.run(Request(transcript: said, selection: nil, context: ctx)) }
    let rendered = [short, long].map {
        Pipeline.dictationMessages(model: ModelSettings.e2b, transcript: Pipeline.dictationPrepass(Pipeline.stripHesitations($0)),
                                   context: ctx, vocabulary: store.terms)
    }
    #expect(seen.messages == rendered)
    #expect(!rendered[0][1].content.contains(todoist) && !rendered[0][1].content.contains("Inbox zero"))
    #expect(rendered[1][1].content.contains(todoist))
}

// The rule changes the prompt, and since #143 what echoesContext checks: the casing fix still sees the whole screen.
@Test func shortDictationKeepsScreenForCasingNotEchoCheck() async {
    let r = await Pipeline(complete: { _, _, _, _ in "Ship it to Priya." }, vocabulary: VocabularyStore(url: tmp()),
                           cleanupModel: "adapters/gemma-4-e2b-poptalk-v7", editModel: "big")
        .run(Request(transcript: "ship it to priya", selection: nil, context: ScreenSnapshot(text: todoist)))
    #expect(r.recased == ["Priya"])
    let echo = await pipeline(reply: todoist).run(Request(transcript: "fix it", selection: nil, context: ScreenSnapshot(text: todoist)))
    #expect(echo.rejectedBy == "length")
}

// #149: the app works out a press's terms once and passes them in; `run` recases with them, not its own scan.
@Test func runUsesTheRequestsTerms() async {
    var request = Request(transcript: "ship it to zorvex", selection: nil, context: ScreenSnapshot())
    request.terms = [VocabTerm(text: "Zorvex")]
    let r = await Pipeline(complete: { _, _, _, _ in "Ok." }, vocabulary: VocabularyStore(url: tmp()),
                           cleanupModel: "adapters/gemma-4-e2b-poptalk-v7", editModel: "big").run(request)
    #expect(r.recased == ["Zorvex"])
}

@Test func literallyBypassesLLM() async {
    let calls = Calls()
    let r = await pipeline(reply: "x", calls: calls).run(req("Literally: make it shorter", selection: "Heading"))
    #expect(r.outcome == .replaceSelection("Make it shorter", label: "Replaced"))
    #expect(calls.models.isEmpty)
}

// #14: an empty replacement must not delete the selection.
@Test func bareLiterallyDoesNothing() async {
    let r = await pipeline(reply: "x").run(req("Literally.", selection: "Heading"))
    #expect(r.outcome == .nothing)
}

// #53: "replace this with X" replaces the selection with X, without the model.
@Test(arguments: [
    ("Replaced this with Clippy.", "flippy", "Clippy"),
    ("replace it with Q4 roadmap", "Q3 plan", "Q4 roadmap"),
    ("Um, swap that for the blue one", "red one", "the blue one"),
    ("Replace with Final draft.", "Draft one.", "Final draft."),
    ("replace this with see you Thursday", "see you Tuesday", "see you Thursday"),
    ("replace this with the quarterly report", "the monthly report", "the quarterly report"),
])
func replaceThisWithBypassesLLM(utterance: String, selection: String, expected: String) async {
    let calls = Calls()
    let r = await pipeline(reply: "x", calls: calls).run(req(utterance, selection: selection))
    #expect(r.outcome == .replaceSelection(expected, label: "Replaced"))
    #expect(calls.models.isEmpty)
}

// #230: a replacement takes the selection's leading case; names (capitalized mid-utterance or on screen), "I" and
// acronyms keep theirs.
@Test(arguments: [
    ("literally a", "The", "A"),
    ("replace this with a", "The", "A"),
    ("replace this with Oslo", "there", "Oslo"),
    ("replace this with I think", "we think", "I think"),
    ("replace this with NASA", "the agency", "NASA"),
    ("replace this with the agency", "NASA", "the agency"),  // an acronym's capital is no sentence start
    ("literally 3 apples", "two apples", "3 apples"),
])
func replacementMatchesSelectionCase(utterance: String, selection: String, expected: String) async {
    let r = await pipeline(reply: "x").run(req(utterance, selection: selection))
    #expect(r.outcome == .replaceSelection(expected, label: "Replaced"))
}

// Text said over a highlight has a final period only if the highlight had one, and keeps the spaces around it.
@Test(arguments: [
    ("replace", "Blue.", "Blue.", "red", "blue"),
    ("replace", "Blue.", "blue", "red.", "blue."),
    ("correct", "The blue one.", "The blue one.", "the red one ", "The blue one "),
    ("replace", "After lunch.", "After lunch.", "Before noon, ", "After lunch "),
    ("replace", "Is it open?", "Is it open?", "It is open", "Is it open?"),
    ("replace", "It is open.", "It is open.", "Is it open?", "It is open."),
    ("replace", "Blue period", "Blue.", "red", "blue."),  // said aloud
    ("replace", "At 9 a.m.", "At 9 a.m.", "at noon", "at 9 a.m."),
    ("replace", "See you. Bring cake.", "See you. Bring cake.", "see you there", "see you. Bring cake"),
])
func newTextTakesTheHighlightsEnding(action: String, said: String, reply: String, selection: String, expected: String) async {
    let r = await pipeline(reply: edit(action, reply)).run(req(said, selection: selection))
    #expect(r.outcome == .replaceSelection(expected, label: action == "correct" ? "Corrected" : "Replaced"))
}

@Test func modelReplaceMatchesSelectionCase() async {
    let reply = #"{"action":"replace","text":"Speedy","vocabulary":null,"remember":false}"#
    let r = await pipeline(reply: reply).run(Request(transcript: "Speedy", selection: "quick",
                                                     context: ScreenSnapshot(text: "the quick fox")))
    #expect(r.outcome == .replaceSelection("speedy", label: "Replaced"))
    let name = #"{"action":"replace","text":"Oslo","vocabulary":null,"remember":false}"#
    let kept = await pipeline(reply: name).run(Request(transcript: "Oslo", selection: "there",
                                                       context: ScreenSnapshot(text: "we flew there and to Oslo")))
    #expect(kept.outcome == .replaceSelection("Oslo", label: "Replaced"))
    let store = VocabularyStore(url: tmp())
    _ = try? store.add(VocabTerm(text: "Ajay"))
    let term = #"{"action":"replace","text":"Ajay.","vocabulary":null,"remember":false}"#
    #expect(await pipeline(reply: term, store: store).run(req("Ajay.", selection: "a jay")).outcome == .replaceSelection("Ajay", label: "Replaced"))
    let opening = #"{"action":"replace","text":"a","vocabulary":null,"remember":false}"#
    #expect(await pipeline(reply: opening).run(req("a", selection: "The")).outcome == .replaceSelection("A", label: "Replaced"))
}

@Test(arguments: ["replace the commas with semicolons", "change the tone to formal", "change this to Wednesday",
                  "change this to French", "replace this with something shorter",
                  // #157: a style or format ask after "replace/swap this with/to" is an edit, not new text.
                  "swap this to a casual tone", "replace this with a bulleted list", "replace it with something more formal",
                  "swap it to Japanese", "replace this with title case"])
func replaceEditsStillReachModel(utterance: String) async {
    let calls = Calls()
    _ = await pipeline(reply: #"{"action":"edit","text":"y"}"#, calls: calls).run(req(utterance, selection: "a, b, c"))
    #expect(calls.models == ["big"])
}

@Test func emptyReplaceDoesNothing() async {
    let reply = #"{"action":"replace","text":"  ","vocabulary":null,"remember":false}"#
    let r = await pipeline(reply: reply).run(req("replace with", selection: "Heading"))
    #expect(r.outcome == .nothing)
}

@Test func correctionOffersVocabularyWithoutSaving() async {
    let store = VocabularyStore(url: tmp())
    let calls = Calls()
    let reply = #"{"action":"correct","text":"Todoist","vocabulary":{"text":"Todoist","aliases":["todo list"]},"remember":false}"#
    let r = await pipeline(reply: reply, store: store, calls: calls)
        .run(req("This is Todoist", selection: "todo list"))  // a spelled form takes the #50 fast path
    #expect(r.outcome == .replaceSelection("Todoist", label: "Corrected"))
    #expect(r.vocabularyOffer == VocabTerm(text: "Todoist", aliases: ["todo list"]))
    #expect(r.remembered == nil)
    #expect(store.terms.isEmpty)
    #expect(calls.models == ["big"])
    #expect(calls.json == [true])
}

@Test func rememberSavesVocabulary() async {
    let store = VocabularyStore(url: tmp())
    let reply = #"{"action":"correct","text":"Todoist","vocabulary":{"text":"Todoist","aliases":["todo list"]},"remember":true}"#
    let r = await pipeline(reply: reply, store: store).run(req("Todoist, remember this", selection: "todo list"))
    #expect(r.remembered == VocabTerm(text: "Todoist", aliases: ["todo list"]))
    #expect(r.vocabularyOffer == nil)
    #expect(store.terms == [VocabTerm(text: "Todoist", aliases: ["todo list"])])
}

@Test func insertAfterMapsOutcome() async {
    let reply = #"{"action":"insertAfter","text":" See you Thursday.","vocabulary":null,"remember":false}"#
    let r = await pipeline(reply: reply).run(req("add after this: see you Thursday", selection: "Thanks."))
    #expect(r.outcome == .insertAfter(" See you Thursday."))
}

// A bare phrase over a selection replaces it; inserting needs an explicit ask ("add", "after"…).
@Test func insertWithoutAskReplaces() async {
    let reply = #"{"action":"insertAfter","text":" Debounce period.","vocabulary":null,"remember":false}"#
    let r = await pipeline(reply: reply).run(req("Debounce period.", selection: "time limit"))
    #expect(r.outcome == .replaceSelection("debounce period", label: "Replaced"))
    let before = #"{"action":"insertBefore","text":"Note: ","vocabulary":null,"remember":false}"#
    #expect(await pipeline(reply: before).run(req("Note.", selection: "x")).outcome == .replaceSelection("note:", label: "Replaced"))
}

@Test func insertCuesKeepInsert() {
    for u in ["add after this: see you Thursday", "Append thanks", "insert a greeting before it", "put hi at the start",
              "and then at the end say thanks", "prepend Note"] {
        #expect(Pipeline.asksToInsert(u), "\(u)")
    }
    for u in ["Debounce period.", "Quarterly Review", "Afternoon tea", "Addison Lee"] {
        #expect(!Pipeline.asksToInsert(u), "\(u)")
    }
}

// #2: a model that repeats the selection inside an insert must not duplicate it.
@Test func insertAfterStripsRepeatedSelection() async {
    let reply = #"{"action":"insertAfter","text":"Thanks for the update. See you Thursday.","vocabulary":null,"remember":false}"#
    let r = await pipeline(reply: reply).run(req("add see you Thursday", selection: "Thanks for the update."))
    #expect(r.outcome == .insertAfter(" See you Thursday."))
}

@Test func insertBeforeStripsRepeatedSelection() async {
    let reply = #"{"action":"insertBefore","text":"Hi Sam, Thanks for the update.","vocabulary":null,"remember":false}"#
    let r = await pipeline(reply: reply).run(req("add hi Sam before", selection: "Thanks for the update."))
    #expect(r.outcome == .insertBefore("Hi Sam, "))
}

@Test func editMapsOutcome() async {
    let reply = #"{"action":"edit","text":"Could you send it?","vocabulary":null,"remember":false}"#
    let r = await pipeline(reply: reply).run(req("more formal", selection: "send it"))
    #expect(r.outcome == .replaceSelection("Could you send it?", label: "Edited"))
}

@Test func editFailureLeavesSelectionUntouched() async {
    let r = await pipeline(reply: nil).run(req("make it formal", selection: "hey"))
    #expect(r.outcome == .error("Couldn't reach the language model"))
}

// #11: a slow model is not an unreachable one.
@Test func editTimeoutSaysTooLong() async {
    let p = Pipeline(complete: { _, _, _, _ in throw URLError(.timedOut) },
                     vocabulary: VocabularyStore(url: tmp()), cleanupModel: "s", editModel: "b")
    let r = await p.run(req("make it formal", selection: "hey"))
    #expect(r.outcome == .error("Model took too long"))
}

@Test func malformedEditReplyIsError() async {
    let r = await pipeline(reply: "Sure, here you go: Hey.").run(req("make it formal", selection: "hey"))
    guard case .error = r.outcome else { Issue.record("expected error, got \(r.outcome)"); return }
}

// A vocabulary offer only makes sense for a term the edit actually produced.
@Test func bogusVocabularyOfferIsDropped() async {
    let reply = #"{"action":"correct","text":"Quarterly Review","vocabulary":{"text":"Q3 Notes","aliases":["q3 notes"]},"remember":false}"#
    let r = await pipeline(reply: reply).run(req("Quarterly Review", selection: "Q3 Notes"))
    #expect(r.outcome == .replaceSelection("Quarterly Review", label: "Corrected"))
    #expect(r.vocabularyOffer == nil)
}

// #54: the model's own action, before guards, for the bench.
@Test func modelActionIsTheParsedActionBeforeGuards() async {
    let reply = #"{"action":"insertAfter","text":" Debounce period.","vocabulary":null,"remember":false}"#
    let r = await pipeline(reply: reply).run(req("Debounce period.", selection: "time limit"))
    #expect(r.outcome == .replaceSelection("debounce period", label: "Replaced"))
    #expect(r.modelAction == "insertAfter")
    let blank = #"{"action":"replace","text":"  ","vocabulary":null,"remember":false}"#
    #expect(await pipeline(reply: blank).run(req("x", selection: "y")).modelAction == "replace")
    let vocab = #"{"action":"correct","text":"Todoist","vocabulary":{"text":"Todoist","aliases":[]},"remember":false}"#
    #expect(await pipeline(reply: vocab).run(req("Todoist", selection: "todo list")).modelAction == "correct")
}

@Test func modelActionIsNilWithoutAnEditModelCall() async {
    #expect(await pipeline(reply: "x").run(req("literally hi", selection: "y")).modelAction == nil)
    #expect(await pipeline(reply: "Hi.").run(req("hi")).modelAction == nil)
    #expect(await pipeline(reply: nil).run(req("fix", selection: "y")).modelAction == nil)
}

// #131: Shift inserts the transcript as heard: no prepass, no model; a selection is replaced, not edited.
@Test func asHeardSkipsCleanup() {
    let ctx = ScreenSnapshot(appName: "Notes", windowTitle: "", text: "Hi", cursorOffset: 2, ocrText: "")
    let said = "um new line two dogs scratch that"
    let r = Pipeline.asHeard(Request(transcript: said, selection: nil, context: ctx))
    #expect(r.outcome == .insert(" " + said, label: "Raw") && r.asHeard)
    #expect(Pipeline.asHeard(Request(transcript: said, selection: "cats", context: ctx)).outcome
            == .replaceSelection(said, label: "Raw"))
    #expect(Pipeline.asHeard(Request(transcript: " ", selection: nil, context: ctx)).outcome == .nothing)
}

// #139: the hold prefills the prompt two long dictations on this screen share, up to the transcript; a real long
// dictation's prompt starts with exactly that part, at the press's level too.
@Test func dictationPrefixIsTheLongDictationPromptUpToTheTranscript() async {
    final class Seen: @unchecked Sendable { var messages: [[ChatMessage]] = [] }
    let seen = Seen(), store = VocabularyStore(url: tmp())
    try? store.add(VocabTerm(text: "Quillmate"))
    var p = Pipeline(complete: { _, m, _, _ in seen.messages.append(m); return "Ok." },
                     vocabulary: store, cleanupModel: ModelSettings.e2b, editModel: "big")
    let ctx = ScreenSnapshot(appName: "Ghostty", windowTitle: "build", text: todoist, cursorOffset: 3, ocrText: "Inbox zero")
    for (levels, level) in [(false, CleanupLevel.clean), (true, .polished)] {
        p.levels = levels
        let (a, b) = p.dictationPrefix(context: ctx, cleanup: level)
        #expect(a.count == b.count && a.dropLast() == b.dropLast() && a.last != b.last)
        let head = String(zip(a.last!.content, b.last!.content).prefix { $0 == $1 }.map(\.0))
        #expect(head.hasSuffix("<transcript>") && head.contains(todoist))
        _ = await p.run(Request(transcript: "send the draft to the team tonight", selection: nil, context: ctx, cleanup: level))
        #expect(seen.messages.last!.dropLast() == a.dropLast() && seen.messages.last!.last!.content.hasPrefix(head))
    }
}

// #145: the prompt escapes &, <, > (and " in attributes), so a reply that copies a term from it is unescaped.
// &amp; goes last: "&amp;lt;" was a literal "&lt;".
@Test func repliesAreUnescaped() async {
    #expect(Pipeline.stripChatter("<think>x</think>R&amp;D sent &lt;b&gt; and &quot;ok&quot;, not &amp;lt;") == #"R&D sent <b> and "ok", not &lt;"#)
    #expect(Pipeline.stripChatter(Prompts.attr("&lt; R&D <tag> \"q\"")) == "&lt; R&D <tag> \"q\"")
    let r = await pipeline(reply: "Ask R&amp;D for the Q&amp;A notes.").run(req("ask r and d for the q and a notes"))
    #expect(r.outcome == .insert("Ask R&D for the Q&A notes.", label: "Dictated"))
    let edit = await pipeline(reply: #"{"action":"edit","text":"Fish &amp; chips &lt;3","vocabulary":null,"remember":false}"#)
        .run(req("make it fancier", selection: "fish and chips"))
    #expect(edit.outcome == .replaceSelection("Fish & chips <3", label: "Edited"))
}

// #143: a word close (`similarity` ≥ 0.7) to a run of 1–3 said words is a misheard term the model fixed, not an echo.
@Test func misheardTermFixesAreNotEcho() {
    let team = "Team: Korvanta, Gravlynx, Toivonen. Standup at ten in the north room."
    #expect(!Pipeline.echoesContext("Add Korvanta, Gravlynx and Toivonen.", transcript: "add core vanta, grav links and toy vonen", context: team))
    #expect(Pipeline.echoesContext("Standup at ten in the north room.", transcript: "add core vanta, grav links and toy vonen", context: team))
}

// #143: a short dictation's prompt has no screen text (#116), so only what it had (title and domain) can be echoed.
@Test func shortDictationEchoChecksOnlyWhatTheModelSaw() async {
    let ctx = ScreenSnapshot(windowTitle: "Quarterly planning notes draft", text: todoist)
    let unseen = await pipeline(reply: "Buy oat milk, call Priya.").run(Request(transcript: "ship the oat milk", selection: nil, context: ctx))
    #expect(unseen.rejectedBy == nil)
    let title = await pipeline(reply: "Quarterly planning notes draft").run(Request(transcript: "okay", selection: nil, context: ctx))
    #expect(title.rejectedBy == "echoesContext")
}

// #155: "change X to Y" over a passage; the model returns only the new span as the whole selection.
private func edit(_ action: String, _ text: String) -> String {
    #"{"action":"\#(action)","text":"\#(text)","vocabulary":null,"remember":false}"#
}

private let passage = "The review is on Tuesday at noon. Bring the draft and your notes."

@Test func changeSplicesAShortCorrectIntoTheSelection() async {
    let r = await pipeline(reply: edit("correct", "Thursday.")).run(req("change Tuesday to Thursday", selection: passage))
    #expect(r.outcome == .replaceSelection("The review is on Thursday at noon. Bring the draft and your notes.", label: "Corrected"))
    #expect(r.modelAction == nil)  // #233: X there once is spliced without the model
}

@Test func replaceWithSplicesAShortReplace() async {
    let r = await pipeline(reply: edit("replace", "the outline")).run(req("Replace the draft with the outline.", selection: passage))
    #expect(r.outcome == .replaceSelection("The review is on Tuesday at noon. Bring the outline and your notes.", label: "Corrected"))
}

@Test func shouldBeSplicesAShortCorrect() async {
    let r = await pipeline(reply: edit("correct", "one")).run(req("noon should be one", selection: passage))
    #expect(r.outcome == .replaceSelection("The review is on Tuesday at one. Bring the draft and your notes.", label: "Corrected"))
}

// #222: a short reply that is X's whole clause, or repeats a word next to X, goes in once, aligned to the selection.
@Test func shortReplyWithXsNeighboursIsAlignedToTheSelection() async {
    let sel = "It failed twice. The job is being retried from the nightly queue."
    let said = "Change retried to restarted."
    // X's clause with X unchanged: the model changed nothing.
    #expect(Pipeline.spliceChange("The job is being retried from the nightly queue", utterance: said, selection: sel) == nil)
    // #233: in the pipeline, X there once never reaches the model.
    let same = await pipeline(reply: edit("correct", "The job is being retried from the nightly queue"))
        .run(req(said, selection: sel))
    #expect(same.outcome == .replaceSelection("It failed twice. The job is being restarted from the nightly queue.", label: "Corrected"))
    // With X changed: spliced once, the rest byte for byte.
    #expect(Pipeline.spliceChange("The job is being restarted from the nightly queue", utterance: said, selection: sel)
        == "It failed twice. The job is being restarted from the nightly queue.")
    // One neighbouring word repeated.
    let r = await pipeline(reply: edit("correct", "on Thursday")).run(req("change Tuesday to Thursday", selection: passage))
    #expect(r.outcome == .replaceSelection("The review is on Thursday at noon. Bring the draft and your notes.", label: "Corrected"))
    #expect(Pipeline.spliceChange("Thursday at", utterance: "change Tuesday to Thursday", selection: passage)
        == "The review is on Thursday at noon. Bring the draft and your notes.")
}

@Test func changeOfWordNotInSelectionLeavesItAlone() async {
    let r = await pipeline(reply: edit("correct", "Friday")).run(req("change Monday to Friday", selection: passage))
    #expect(r.outcome == .error(Pipeline.notFound))  // #176
    #expect(r.modelAction == "correct")
}

@Test func changeEchoedByTheModelSplicesY() async {
    let r = await pipeline(reply: edit("replace", "change Tuesday to Thursday")).run(req("change Tuesday to Thursday", selection: passage))
    #expect(r.outcome == .replaceSelection("The review is on Thursday at noon. Bring the draft and your notes.", label: "Corrected"))
}

// #155: the reply is often the instruction, cleaned up; even as long as a short selection, it's never a result.
@Test func echoedChangeOverAShortSelectionSplicesTheUtterancesY() async {
    let r = await pipeline(reply: edit("correct", "Change Tuesday to Thursday."))
        .run(req("change Tuesday to Thursday.", selection: "See you on Tuesday after lunch"))
    #expect(r.outcome == .replaceSelection("See you on Thursday after lunch", label: "Corrected"))
}

@Test func echoedChangeOfWordNotInSelectionPastesNothing() async {
    let r = await pipeline(reply: edit("edit", "Change Monday to Friday."))
        .run(req("change Monday to Friday", selection: "See you on Tuesday after lunch"))
    #expect(r.outcome == .error(Pipeline.notFound))
}

@Test func rewordedEchoOfWordNotInSelectionPastesNothing() async {
    let r = await pipeline(reply: edit("correct", "Change big meeting to lunch."))
        .run(req("change the big meeting to lunch", selection: "See you on Tuesday after lunch"))
    #expect(r.outcome == .error(Pipeline.notFound))
}

@Test func echoedShouldBeSplicesTheUtterancesY() async {
    let r = await pipeline(reply: edit("replace", "Noon should be one."))
        .run(req("noon should be one", selection: "Lunch is at noon in the hall"))
    #expect(r.outcome == .replaceSelection("Lunch is at one in the hall", label: "Corrected"))
}

@Test func fullReplyWithItsOwnShouldBeIsNotAnEcho() async {
    let full = "The report should be done by Thursday."
    let r = await pipeline(reply: edit("correct", full)).run(req("change Tuesday to Thursday", selection: "The report should be done by Tuesday."))
    #expect(r.outcome == .replaceSelection(full, label: "Corrected"))
}

@Test func fullLengthCorrectPassesThrough() async {
    let full = "The review is on Thursday at noon. Bring the draft and your notes."
    let r = await pipeline(reply: edit("correct", full)).run(req("change Tuesday to Thursday", selection: passage))
    #expect(r.outcome == .replaceSelection(full, label: "Corrected"))
}

@Test func replaceWithNewTextPassesThrough() async {
    let r = await pipeline(reply: edit("replace", "See you soon.")).run(req("See you soon.", selection: passage))
    #expect(r.outcome == .replaceSelection("See you soon.", label: "Replaced"))
}

@Test func changeThisToKeepsTheWholeReplacement() async {
    let r = await pipeline(reply: edit("replace", "Hola")).run(req("change this to Hola", selection: "Hello there, my friend"))
    #expect(r.outcome == .replaceSelection("Hola", label: "Replaced"))
}

@Test func shortSelectionCorrectPassesThrough() async {
    let r = await pipeline(reply: edit("correct", "Todoist")).run(req("change todo list to Todoist", selection: "todo list"))
    #expect(r.outcome == .replaceSelection("Todoist", label: "Corrected"))
}

@Test func changeSpliceKeepsNonASCIIBytes() async {
    let sel = "Café “Nord” opens at 9 — bring the menu and the keys."
    let r = await pipeline(reply: edit("correct", "list")).run(req("change menu to list", selection: sel))
    #expect(r.outcome == .replaceSelection("Café “Nord” opens at 9 — bring the list and the keys.", label: "Corrected"))
}

// #163: the reply is the whole selection, then a second copy with the "change" made up; keep the selection.
private let ferry = "The ferry leaves the pier at a quarter to nine. Tickets are sold on board."
private let ferryTwice = ferry + " The ferry leaves the pier at a quarter to nine on Sunday. Tickets are sold on board."

@Test func selectionPlusEditedCopyPastesNothing() async {
    let r = await pipeline(reply: edit("edit", ferryTwice)).run(req("Change Monday to Sunday.", selection: ferry))
    #expect(r.outcome == .nothing)
    #expect(r.modelAction == "edit")
    let replaced = await pipeline(reply: edit("replace", ferryTwice)).run(req("Change Monday to Sunday.", selection: ferry))
    #expect(replaced.outcome == .nothing)
}

@Test func selectionPlusNewSentenceIsKept() async {
    let more = ferry + " Bikes ride free on weekday mornings."
    let r = await pipeline(reply: edit("edit", more)).run(req("Add a sentence saying bikes ride free on weekday mornings.", selection: ferry))
    #expect(r.outcome == .replaceSelection(more, label: "Edited"))
}

@Test func shortSelectionRepeatedIsKept() async {
    let r = await pipeline(reply: edit("edit", "Sounds good. Sounds good!")).run(req("Say it twice.", selection: "Sounds good."))
    #expect(r.outcome == .replaceSelection("Sounds good. Sounds good!", label: "Edited"))
}

@Test func doublesSelectionNeedsTheWholeSelectionAndANearCopy() {
    #expect(Pipeline.doublesSelection(ferryTwice, selection: ferry))
    #expect(Pipeline.doublesSelection(ferry + "\n\n" + ferry.uppercased(), selection: ferry))
    #expect(!Pipeline.doublesSelection(ferry, selection: ferry))
    // A copy that lost a word isn't the whole selection: nothing doubled.
    #expect(!Pipeline.doublesSelection(ferryTwice.replacingOccurrences(of: "Tickets are sold", with: "Tickets sold"), selection: ferry))
    // Extending with a sentence that reuses a few of the selection's words.
    #expect(!Pipeline.doublesSelection(ferry + " The pier is closed on board days.", selection: ferry))
}

// #188: an instruction the model answered by pasting it back, word for word, leaves the selection as it was.
private let harbor = "The harbor tour is roughly two hours and leaves from the north pier."

@Test func instructionPastedBackLeavesTheSelection() async {
    let r = await pipeline(reply: edit("replace", "Remove roughly")).run(req("Remove roughly.", selection: harbor))
    #expect(r.outcome == .nothing)
    #expect(r.modelAction == "replace")
    // Carried out, it goes in.
    let done = await pipeline(reply: edit("edit", "The harbor tour is two hours and leaves from the north pier."))
        .run(req("Remove roughly.", selection: harbor))
    #expect(done.outcome == .replaceSelection("The harbor tour is two hours and leaves from the north pier.", label: "Edited"))
}

@Test func echoesInstructionNeedsAnEditVerbTheSelectionLacksAndAWordItHas() {
    #expect(Pipeline.echoesInstruction("Remove roughly", utterance: "Remove roughly.", selection: harbor))
    #expect(Pipeline.echoesInstruction("Please delete the north pier.", utterance: "please delete the north pier", selection: harbor))
    // Carried out, or only part of it: not an echo.
    #expect(!Pipeline.echoesInstruction("roughly", utterance: "Remove roughly.", selection: harbor))
    #expect(!Pipeline.echoesInstruction("Lowercase", utterance: "Lowercase that.", selection: "Lowercase"))
    // New text that opens with an edit verb: it names nothing in the selection (short words like "the" don't count),
    // or the selection has the verb too.
    #expect(!Pipeline.echoesInstruction("Add sunscreen to the packing list.", utterance: "add sunscreen to the packing list", selection: harbor))
    #expect(!Pipeline.echoesInstruction("Make the harbor tour shorter.", utterance: "make the harbor tour shorter",
                                        selection: "Make the harbor tour longer."))
    // New text the edit intent reads as dictation.
    #expect(!Pipeline.echoesInstruction("The tour leaves from the north pier.", utterance: "the tour leaves from the north pier", selection: harbor))
}

/// No expected edit in the bench or the held-out set reads as an echoed instruction.
@Test func echoesInstructionPassesEveryExpectedBenchEdit() throws {
    struct Line: Decodable { var kind: String?, transcript: String?, selection: String?, expectExact: String? }
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../..").standardized
    var checked = 0
    for file in ["bench/cases.jsonl", "training/heldout.jsonl"] {
        for line in try String(contentsOf: repo.appendingPathComponent(file), encoding: .utf8).split(separator: "\n") {
            let c = try JSONDecoder().decode(Line.self, from: Data(line.utf8))
            guard c.kind == "edit", let said = c.transcript, let sel = c.selection, let want = c.expectExact else { continue }
            checked += 1
            #expect(!Pipeline.echoesInstruction(want, utterance: said, selection: sel), "\(said)")
        }
    }
    #expect(checked > 30)
}

@Test func echoedChangeToASpellingJoinsTheLetters() async {
    // A spelling unlike the word it replaces, so `spelledWord` leaves it to the model.
    let sel = "The events go through cafe before they reach the warehouse."
    let r = await pipeline(reply: edit("replace", "Change cafe to Kafka")).run(req("Change cafe to K A F K A", selection: sel))
    #expect(r.outcome == .replaceSelection("The events go through Kafka before they reach the warehouse.", label: "Replaced"))
    #expect(Pipeline.spliceChange("Change cafe to K-A-F-K-A.", utterance: "change cafe to K-A-F-K-A.", selection: sel)
        == "The events go through Kafka before they reach the warehouse.")
    let billing = "The billing service was rewritten in elastic last year."
    let elixir = await pipeline(reply: edit("replace", "Change elastic to Elixir.")).run(req("Change elastic to E L I X I R.", selection: billing))
    #expect(elixir.outcome == .replaceSelection("The billing service was rewritten in Elixir last year.", label: "Replaced"))
    // Two letters aren't a spelling.
    #expect(Pipeline.spliceChange("Change cafe to A B", utterance: "Change cafe to A B", selection: sel)
        == "The events go through A B before they reach the warehouse.")
}

@Test func changeToASpellingUsesTheSpelledWordsCasing() async {
    // The model carries the change out but cases the word its own way: the spelling's casing wins, as `spelledWord`'s.
    let sel = "The events go through cafe before they reach the warehouse."
    let shouted = await pipeline(reply: edit("correct", "The events go through KAFKA before they reach the warehouse."))
        .run(req("Change cafe to K A F K A", selection: sel))
    #expect(shouted.outcome == .replaceSelection("The events go through Kafka before they reach the warehouse.", label: "Corrected"))
    let billing = "The billing service was rewritten in elastic last year."
    let lower = await pipeline(reply: edit("correct", "The billing service was rewritten in elixir last year."))
        .run(req("Change elastic to E L I X I R.", selection: billing))
    #expect(lower.outcome == .replaceSelection("The billing service was rewritten in Elixir last year.", label: "Corrected"))
    #expect(Pipeline.spliceChange("Kafka", utterance: "change cafe to all caps K A F K A", selection: sel)
        == "The events go through KAFKA before they reach the warehouse.")
    #expect(Pipeline.spliceChange("Kafka", utterance: "change cafe to capital K capital A F K A", selection: sel)
        == "The events go through KAfka before they reach the warehouse.")
    // X not in the text: the reply decides, as before.
    #expect(Pipeline.spliceChange("The bus leaves at noon.", utterance: "change tram to K A F K A", selection: "The bus leaves at noon.")
        == "The bus leaves at noon.")
}

// #211: "change X to <spelling>" takes every letter, and over a passage swaps only X; no model call.
@Test func spelledChangeJoinsAllLettersAndSwapsOnlyX() async {
    let calls = Calls()
    #expect(Pipeline.spelledWord("change jango to D J A N G O", selection: "jango") == "Django")
    #expect(Pipeline.spelledWord("Change rafana to G R A F A N A.", selection: "rafana") == "Grafana")
    #expect(Pipeline.spelledWord("change llama to O L L A M A", selection: "We run models with llama.") == "Ollama")
    let alone = await pipeline(calls: calls).run(req("change jango to D J A N G O", selection: "jango"))
    #expect(alone.outcome == .replaceSelection("Django", label: "Corrected"))
    #expect(alone.vocabularyOffer == VocabTerm(text: "Django", aliases: ["jango"]))
    let sel = "We rebuilt the admin pages in jango last spring, and jango still runs the API."
    let passage = await pipeline(calls: calls).run(req("change jango to D J A N G O", selection: sel))
    #expect(passage.outcome == .replaceSelection("We rebuilt the admin pages in Django last spring, and Django still runs the API.",
                                                 label: "Corrected"))
    #expect(passage.vocabularyOffer == VocabTerm(text: "Django", aliases: ["jango"]))
    #expect(calls.models.isEmpty)
}

// A spelled change over a passage without X as said swaps the run that sounds like it, never the whole passage.
@Test(arguments: [
    ("change jinja to J I N J A", "Please ask the ginja team about it.", "Please ask the Jinja team about it."),
    ("change dalvena to D A L V E N N A", "The survey was run by Dalvenah last spring.", "The survey was run by Dalvenna last spring."),
    ("change ferrence to Ferenc, F E R E N C", "The tour is led by Ferrens on Mondays.", "The tour is led by Ferenc on Mondays."),
    ("it's Priya, P R I Y A", "Please ask pria about the rollout.", "Please ask Priya about the rollout."),
    ("it's Priya, P R I Y A", "Please ask priya about the rollout.", "Please ask Priya about the rollout."),
    ("change the jinjer to J I N J A", "We render it with jinjer on the server.", "We render it with Jinja on the server."),
    ("change ab C to capital A capital B capital C", "Send the abc file today.", "Send the ABC file today."),
])
func spelledChangeOfAWordNotThereAsSaidSwapsItsSoundAlike(_ said: String, _ selection: String, _ expected: String) async {
    let calls = Calls()
    #expect(await pipeline(calls: calls).run(req(said, selection: selection)).outcome == .replaceSelection(expected, label: "Corrected"))
    #expect(calls.models.isEmpty)
}

@Test(arguments: [
    ("change jinja to J I N J A", "The bus leaves at noon from the north pier."),
    ("it's Priya, P R I Y A", "The bus leaves at noon from the north pier."),
])
func spelledChangeWithNoSoundAlikeLeavesThePassage(_ said: String, _ selection: String) async {
    #expect(await pipeline().run(req(said, selection: selection)).outcome == .error(Pipeline.notFound))
}

// The letters said go in, whatever X was heard as; the model, which made up a word of its own, isn't asked.
@Test(arguments: [
    ("Change Jutiet to Jo O space C H I A T", "Juchiat", "Joo Chiat"),
    ("Change Jutiet to Jo O space C H I A T.", "Juchiat.", "Joo Chiat."),
    ("Change Jutiet to Jo O space C H I A T", "We had lunch in Juchiat today.", "We had lunch in Joo Chiat today."),
    ("it's J O O space C H I A T", "Juchiat", "Joo Chiat"),
    ("it's J O O space C H I A T", "We had lunch in Juchiat today.", "We had lunch in Joo Chiat today."),
    ("change Marlow to K A F K A", "Cafka", "Kafka"),
])
func spelledWordsGoInAsSpelled(_ said: String, _ selection: String, _ expected: String) async {
    let calls = Calls()
    #expect(await pipeline(calls: calls).run(req(said, selection: selection)).outcome == .replaceSelection(expected, label: "Corrected"))
    #expect(calls.models.isEmpty)
}

// A homophone spelled out keeps the case of the word it replaces; any other spelling is cased as a name.
@Test(arguments: [
    ("change no to K N O W", "I no the way.", "I know the way."),
    ("change no to know, K N O W", "I no the way.", "I know the way."),
    ("it's P I E C E", "peace", "piece"),
    ("change peace to P I E C E", "Peace of cake.", "Piece of cake."),
    ("change cafe to K A F K A", "It goes through cafe first.", "It goes through Kafka first."),
])
func aSpelledHomophoneKeepsTheCase(_ said: String, _ selection: String, _ want: String) async {
    let r = await pipeline(reply: edit("correct", want)).run(req(said, selection: selection))
    #expect(r.outcome == .replaceSelection(want, label: "Corrected"))
}

@Test func aSpelledWordKeepsACapitalAskedForOrPossiblyAName() {
    func lower(_ said: String, _ was: String, _ now: String) -> String? {
        Pipeline.spelledInLowercase("Ask \(now) today.", utterance: said, selection: "Ask \(was) today.")
    }
    #expect(lower("change rows to R O S E", "rows", "Rose") == "Ask rose today.")
    #expect(lower("change rows to Rose, R O S E", "rows", "Rose") == nil)
    #expect(lower("change rows to capital R O S E", "rows", "Rose") == nil)
    #expect(lower("change grays to G R A C E", "grays", "Grace") == nil)
}

@Test func aModelReplyWithoutTheSpelledLettersIsTurnedDown() async {
    // Word and spelling disagree, so the model is asked.
    let said = "change ginger to bumble, J I N J A", sel = "Templates are rendered with ginger."
    let wrong = await pipeline(reply: edit("correct", "Templates are rendered with jumbla.")).run(req(said, selection: sel))
    #expect(wrong.outcome == .error(Pipeline.notFound))
    let right = await pipeline(reply: edit("correct", "Templates are rendered with Jinja.")).run(req(said, selection: sel))
    #expect(right.outcome == .replaceSelection("Templates are rendered with Jinja.", label: "Corrected"))
    #expect(Pipeline.keepsSpelling("Ask Ajay.", utterance: "change Arjee to R J A J A Y"))
}

@Test func spellingForTheWholeSelectionStillReplacesIt() async {
    let r = await pipeline().run(req("Replace this with R J A J A Y.", selection: "The name on the badge"))
    #expect(r.outcome == .replaceSelection("Ajay", label: "Corrected"))
}

// A Y spelled unlike anything said (so not `spelledWord`'s) goes in by sound as the word, not letter by letter.
@Test func changeBySoundJoinsASpelledY() {
    let sel = "The survey was run by Dalvena last spring."
    #expect(Pipeline.changeBySound("change dalvenna to K A F K A", selection: sel) == "The survey was run by Kafka last spring.")
    #expect(Pipeline.changeBySound("change dalvenna to K A I space L E E", selection: sel) == "The survey was run by Kai Lee last spring.")
    #expect(Pipeline.changeBySound("change dalvenna to capital S capital Q capital L", selection: sel) == "The survey was run by SQL last spring.")
    #expect(Pipeline.changeBySound("change dalvenna to vitamin C", selection: sel) == "The survey was run by vitamin C last spring.")
}

// An instruction on the selection as a whole, pasted back, shares no word with it.
@Test func instructionOnTheWholeSelectionPastedBackIsAnEcho() async {
    let r = await pipeline(reply: edit("replace", "Rewrite this as a haiku.")).run(req("Rewrite this as a haiku.", selection: harbor))
    #expect(r.outcome == .nothing)
    #expect(Pipeline.echoesInstruction("Change that into French", utterance: "change that into French", selection: harbor))
    // A short "change X Y" whose "to" wasn't heard.
    #expect(Pipeline.echoesInstruction("Change ginger jinja team", utterance: "Change ginger jinja team.", selection: harbor))
    // New text that only opens with such a verb.
    for text in ["Change of plans for lunch.", "Change management is hard but worth doing.", "Put it in the fridge.", "Format specs are due Friday."] {
        #expect(!Pipeline.echoesInstruction(text, utterance: text, selection: harbor), "\(text)")
    }
}

// #233: "change X to Y" with X once in the selection, as whole words, is spliced without the model, which can change
// the wrong word ("is there any rough final left?") and still pass the guards since Y is in its reply.
@Test(arguments: [
    ("change rough to final", "is there any rough draft left?", "is there any final draft left?"),
    ("change is to was", "is there any rough draft left?", "was there any rough draft left?"),
    ("change butter to olive oil", "The recipe calls for butter and flour.", "The recipe calls for olive oil and flour."),
    ("Change third floor to fifth floor.", "Our office is on the third floor, by the lifts.", "Our office is on the fifth floor, by the lifts."),
    ("Change the lake to the coast.", "We drove out to the lake on Saturday.", "We drove out to the coast on Saturday."),
    ("swap theo for greta", "Theo will stamp the cards in the foyer.", "Greta will stamp the cards in the foyer."),
    ("change dalvena to marlow", "The survey was run by Dalvena last spring.", "The survey was run by Marlow last spring."),
    ("Eight should be nine.", "The library closes at eight on weekdays.", "The library closes at nine on weekdays."),
])
func changeOfAWordThereOnceSplicesWithoutTheModel(_ said: String, _ selection: String, _ expected: String) async {
    let calls = Calls()
    let wrong = edit("correct", "is there any rough final left?")
    let r = await pipeline(reply: wrong, calls: calls).run(req(said, selection: selection))
    #expect(r.outcome == .replaceSelection(expected, label: "Corrected"))
    #expect(calls.models.isEmpty)
}

// #233: X more than once goes to the model; a reply that keeps every X and changes another word says so.
@Test func changeOfARepeatedWordRejectsAReplyThatKeepsEveryX() async {
    let sel = "Send the rough draft and the rough notes to Ana."
    let wrong = await pipeline(reply: edit("correct", "Send the rough final and the rough notes to Ana."))
        .run(req("change rough to final", selection: sel))
    #expect(wrong.outcome == .error(Pipeline.notFound))
    #expect(wrong.modelAction == "correct")
    let done = await pipeline(reply: edit("correct", "Send the final draft and the rough notes to Ana."))
        .run(req("change rough to final", selection: sel))
    #expect(done.outcome == .replaceSelection("Send the final draft and the rough notes to Ana.", label: "Corrected"))
    // Y holding X keeps every X when done right.
    let folder = "Put the draft in the draft folder."
    let held = await pipeline(reply: edit("correct", "Put the final draft in the final draft folder."))
        .run(req("change draft to final draft", selection: folder))
    #expect(held.outcome == .replaceSelection("Put the final draft in the final draft folder.", label: "Corrected"))
}

// #233: a Y that describes the change rather than being the new words is the model's to carry out.
@Test func changeToADescriptionStillGoesToTheModel() async {
    let calls = Calls()
    let r = await pipeline(reply: edit("correct", "HELLO there, my friend"), calls: calls)
        .run(req("change hello to uppercase", selection: "hello there, my friend"))
    #expect(r.outcome == .replaceSelection("HELLO there, my friend", label: "Corrected"))
    #expect(calls.models == ["big"])
}

// #233: a Y with a spelling, an instruction or a hesitation in it isn't the new words: the model's, as before #233.
@Test(arguments: [
    "change foo to Bar B A R", "change foo to Jinja, J I N J A", "change foo to K A I space L E E",
    "change foo to B-O-O-X", "change foo to Boox or caps", "change foo to bar one word", "change foo to bar two words",
    "change foo to bar with a capital B", "change foo to bar in caps", "change foo to the word bar",
    "change foo to the word uh bar", "change foo to um bar", "change foo to bar uppercase", "change foo to Bar spelled",
    "change foo to bar, the spelling is fine", "change foo to Bar capital",
])
func changeToASpellingOrInstructionIsNoLiteralChange(_ said: String) {
    #expect(Pipeline.literalChange(said) == nil, "\(said)")
    #expect(Pipeline.changeAsSaid(said, selection: "We moved foo to the new rack.") == nil, "\(said)")
}

// #233: "a" and "I" are words, not letters.
@Test(arguments: [("change one to a pair", "Bring one blanket.", "Bring a pair blanket."),
                  ("change me to I", "Then me and the dog left.", "Then I and the dog left.")])
func changeToAOrIIsStillLiteral(_ said: String, _ selection: String, _ expected: String) {
    #expect(Pipeline.changeAsSaid(said, selection: selection) == expected)
}

// #233: a splice that would double the word next to X ("To get" with "to" changed to "get") is the model's.
@Test(arguments: [("change to to get", "To get there, take the ferry."),
                  ("change final to the final", "Send the final draft today.")])
func changeThatDoublesANeighbourIsLeftToTheModel(_ said: String, _ selection: String) {
    #expect(Pipeline.changeAsSaid(said, selection: selection) == nil)
}

// #234: a Y that spells the word after saying it, spells it with "space" between words, or says how to write it
// resolves in code and goes in place of X, there once, without the model.
@Test(arguments: [
    ("change ginger to Jinja, J I N J A", "Templates are rendered with ginger on the server.",
     "Templates are rendered with Jinja on the server."),
    ("Change ginger to jinja J-I-N-J-A.", "Templates are rendered with ginger on the server.",
     "Templates are rendered with jinja on the server."),  // the word as heard, its spelling confirming it
    ("change book to B-O-O-X in caps", "I read it on my book last night.", "I read it on my BOOX last night."),
    ("change lee to K A I space L E E", "Please forward the invoice to lee by Friday.",
     "Please forward the invoice to Kai Lee by Friday."),
    ("change fair price to one word fair price with a capital F", "We picked up bread at fair price on the way home.",
     "We picked up bread at Fairprice on the way home."),
    ("change following up to file F I L E", "Send the following up to the team before noon.",
     "Send the file to the team before noon."),
    ("change Following up to file F I L E", "Following up is due today.", "File is due today."),  // opens a sentence
    ("change bar to bar in caps", "Meet me at the bar after work.", "Meet me at the BAR after work."),
    ("change post code to one word", "Write the post code on the form.", "Write the postcode on the form."),
    ("change tor to Tor, capital T O R", "We route it through tor for privacy.", "We route it through Tor for privacy."),
    // As the recognizer hears them: two letters run together, X said again before its spelling, "or caps" for "all caps".
    ("change following up to file Fi L E", "Send the following up to the team before noon.", "Send the file to the team before noon."),
    ("change lee to K A I space Sh E E", "Please forward the invoice to lee by Friday.", "Please forward the invoice to Kai Shee by Friday."),
    ("change ginger to Ginger, J I N J A", "Templates are rendered with ginger on the server.",
     "Templates are rendered with Jinja on the server."),
    ("change book to B-O-O-X or caps", "I read it on my book last night.", "I read it on my BOOX last night."),
    ("change foo to Bo in caps", "We moved foo to the new rack.", "We moved BO to the new rack."),  // "Bo" alone: a word
])
func changeToASpellingOrHowToWriteResolvesInCode(_ said: String, _ selection: String, _ expected: String) async {
    #expect(Pipeline.changeAsSpelled(said, selection: selection) == expected, "\(said)")
    let calls = Calls()
    let r = await pipeline(calls: calls).run(req(said, selection: selection))
    #expect(r.outcome == .replaceSelection(expected, label: "Corrected"), "\(said)")
    #expect(calls.models.isEmpty, "\(said)")
}

// #234: anything not cleanly one of those shapes is left as before (to the model, or #188/#211's spelled word).
@Test(arguments: [
    ("change ginger to Jinja, J I N J A", "The ginger tea and the ginger cake."),  // X twice
    ("change ginger to Jinja, J I N J A", "Templates are rendered on the server."),  // X absent
    ("change ginger to bumble, J I N J A", "Templates are rendered with ginger."),  // word and spelling disagree
    ("change cafe to K A F K A", "The events go through cafe first."),  // a bare spelling: #188's
    ("change lee to K space L E E", "Ask lee about it."),  // a one-letter word in a spelling: initials or a stray letter
    ("change fair price to one word fair price with a capital Q", "We shopped at fair price."),  // no Q to capitalize
    ("change foo to bar two words", "We moved foo to the new rack."),
    ("change foo to um bar one word", "We moved foo to the new rack."),
    ("change foo to bar uppercase", "We moved foo to the new rack."),
    ("change foo to the word bar in caps", "We moved foo to the new rack."),
    ("change foo to bar, the spelling is B A R", "We moved foo to the new rack."),
    ("change foo to bar", "We moved foo to the new rack."),  // a plain change: #233's
    ("change foo to bar or caps", "We moved foo to the new rack."),  // "or caps" only after a spelling
    ("change foo to go to A B C", "We moved foo to the new rack."),  // "to" isn't letters, and "go" isn't ABC
])
func changeToAnUnclearSpellingIsLeftAsBefore(_ said: String, _ selection: String) {
    #expect(Pipeline.changeAsSpelled(said, selection: selection) == nil, "\(said)")
}

// A number, a time or an amount is never offered or remembered as vocabulary; a name with a digit in it is.
@Test func numbersAreNotVocabulary() async {
    for t in ["425", "4:25", "6pm", "6 PM", "3rd", "twenty-two", "$40", "10%", "1,200",
              "5GB", "10min", "1.5x", "May 5", "at 5", "room 4", "Mon 21", "21 Dec", "five o'clock"] {
        #expect(Pipeline.isNumberPhrase(t), "\(t)")
    }
    for t in ["E4B", "Parakeet v3", "v3", "M3 Max", "Todoist", "Q3 Notes", "Gemma 4", "1Password"] {
        #expect(!Pipeline.isNumberPhrase(t), "\(t)")
    }
    let store = VocabularyStore(url: tmp())
    for remember in [false, true] {
        let reply = #"{"action":"correct","text":"425","vocabulary":{"text":"425","aliases":["four twenty five"]},"remember":\#(remember)}"#
        let r = await pipeline(reply: reply, store: store).run(req("four twenty five", selection: "415"))
        #expect(r.outcome == .replaceSelection("425", label: "Corrected"))
        #expect(r.vocabularyOffer == nil && r.remembered == nil)
    }
    #expect(store.terms.isEmpty)
}
