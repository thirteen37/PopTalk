import Foundation
import Testing
@testable import PoptalkCore

// Review #3: extraction must be linear and only see the capped context.
// Compares 10x the input against its time (best of 3), so machine load doesn't matter:
// linear scales ~10x, the old quadratic look-back scaled ~100x.
@Test func extractionIsFastOnLongSingleLine() {
    func best(_ n: Int) -> Double {
        let line = (0..<n).map { "word Name\($0)x" }.joined(separator: " ")
        return (0..<3).map { _ in
            let start = Date()
            _ = TermExtractor.terms(from: line)
            return Date().timeIntervalSince(start)
        }.min()!
    }
    let small = best(2_000), large = best(20_000)
    #expect(large / small < 40, "10x input took \(large / small)x the time")
}

@Test func boostTermsUseCappedContext() {
    let far = "Farawayterm " + String(repeating: "a ", count: 5_000) + " near Todoist"
    let snap = ScreenSnapshot(text: far)  // no cursor → tail kept
    let terms = Pipeline.boostTerms(saved: [VocabTerm(text: "FluidVoice")], context: snap).map(\.text)
    #expect(terms.first == "FluidVoice")
    #expect(terms.contains("Todoist"))
    #expect(!terms.contains("Farawayterm"))
}

@Test func boostTermsSkipSavedDuplicates() {
    let terms = Pipeline.boostTerms(saved: [VocabTerm(text: "Todoist", aliases: ["todo list"])],
                                    context: ScreenSnapshot(text: "open Todoist")).map(\.text)
    #expect(terms == ["Todoist"])
}

// Review #1: accidental taps and silence do nothing.
@Test func audioGateRejectsShortAudio() {
    #expect(!AudioGate.hasSpeech([Float](repeating: 0.2, count: 16_000 / 4)))
}

@Test func audioGateRejectsSilence() {
    #expect(!AudioGate.hasSpeech([Float](repeating: 0.0005, count: 16_000)))
}

@Test func audioGateAcceptsSpeechLevelAudio() {
    let tone = (0..<16_000).map { Float(sin(Double($0) * 0.1) * 0.1) }
    #expect(AudioGate.hasSpeech(tone))
}

// #167: no voice-activity chunk at 0.7 or above is a silent recording; no chunks at all (VAD failed) is not.
@Test func voiceActivityGate() {
    #expect(AudioGate.isSilent([0.24, 0.51, 0.1]))
    #expect(AudioGate.isSilent([0.69]))
    #expect(!AudioGate.isSilent([0.1, 0.7, 0.2]))
    #expect(!AudioGate.isSilent([0.99]))
    #expect(!AudioGate.isSilent([]))
}

// Review #7 + thinking models: never paste model chatter.
private func dictate(_ reply: String, transcript: String = "send me the report", context: ScreenSnapshot = ScreenSnapshot()) async -> Outcome {
    let p = Pipeline(complete: { _, _, _, _ in reply },
                     vocabulary: VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
                     cleanupModel: "s", editModel: "b")
    return await p.run(Request(transcript: transcript, selection: nil, context: context)).outcome
}

@Test func cleanupStripsThinkBlocksAndTags() async {
    #expect(await dictate("<think>user wants…</think>\n<transcript>Send me the report.</transcript>")
        == .insert("Send me the report.", label: "Dictated"))
    // Qwen3 with thinking off (#68): an empty block if the model re-emits it.
    #expect(await dictate("<think>\n\n</think>\n\nSend me the report.") == .insert("Send me the report.", label: "Dictated"))
}

@Test func cleanupChatterFallsBackToRaw() async {
    let chatter = "Sure! Here is the report you asked for. I have attached the quarterly figures and a summary of the key findings below."
    #expect(await dictate(chatter) == .insert("send me the report", label: "Dictated (raw)"))
}

@Test func editParserSkipsThinkBlock() throws {
    let raw = #"<think>maybe {"action":"edit"}?</think>{"action":"correct","text":"Todoist","vocabulary":null,"remember":false}"#
    #expect(try EditResult.parse(raw).text == "Todoist")
}

// Review #8: consecutive dictations get a separating space.
@Test func dictationAddsSpaceAfterText() async {
    let ctx = ScreenSnapshot(text: "Hello world.", cursorOffset: 12)
    #expect(await dictate("How are you?", transcript: "how are you", context: ctx) == .insert(" How are you?", label: "Dictated"))
}

@Test func dictationNoSpaceAfterWhitespaceOrBracket() async {
    #expect(await dictate("Hi.", transcript: "hi", context: ScreenSnapshot(text: "Hello. ", cursorOffset: 7)) == .insert("Hi.", label: "Dictated"))
    #expect(await dictate("Hi.", transcript: "hi", context: ScreenSnapshot(text: "(", cursorOffset: 1)) == .insert("Hi.", label: "Dictated"))
    #expect(await dictate("Hi.", transcript: "hi", context: ScreenSnapshot(text: "Hello")) == .insert("Hi.", label: "Dictated"))
}

@Test func rawFallbackAlsoGetsSpace() async {
    let p = Pipeline(complete: { _, _, _, _ in throw LLMError(description: "down") },
                     vocabulary: VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
                     cleanupModel: "s", editModel: "b")
    let r = await p.run(Request(transcript: "hi", selection: nil, context: ScreenSnapshot(text: "Hello.", cursorOffset: 6)))
    #expect(r.outcome == .insert(" hi", label: "Dictated (raw)"))
}

// #140: an insert mid-sentence continues it; text after the cursor stays a word apart.
private func fit(_ s: String, _ text: String, at: Int? = nil, field: Int? = nil, said: String = "") -> String {
    Pipeline.fitToCursor(s, ScreenSnapshot(text: text, cursorOffset: at ?? text.utf16.count,
                                           fieldLength: field ?? text.utf16.count), transcript: said)
}

@Test func insertLowercasesAfterLetterOrComma() {
    #expect(fit("The team said yes.", "We talked to ") == "the team said yes.")
    #expect(fit("The team said yes.", "We talked to") == " the team said yes.")
    #expect(fit("Then we left.", "After lunch, ") == "then we left.")
    #expect(fit("Then we left.", "After lunch,") == " then we left.")
}

@Test func insertKeepsCapitalAfterSentenceEnd() {
    #expect(fit("Then we left.", "Lunch was late. ") == "Then we left.")
    #expect(fit("Then we left.", "Lunch was late?") == " Then we left.")
    #expect(fit("Then we left.", "Notes:\n") == "Then we left.")
    #expect(fit("Then we left.", "") == "Then we left.")
    #expect(fit("Then we left.", "reception", at: 2) == " Then we left. ")
    #expect(Pipeline.fitToCursor("Then we left.", ScreenSnapshot(text: "We talked to "), transcript: "") == "Then we left.")
}

@Test func insertKeepsCapitalOfIAcronymOrName() {
    #expect(fit("I think so.", "Well, ") == "I think so.")
    #expect(fit("I'm in.", "Well, ") == "I'm in.")
    #expect(fit("NASA called.", "and then ") == "NASA called.")
    #expect(fit("Marta called.", "and then ", said: "Marta called and Marta left") == "Marta called.")
    #expect(fit("Marta called.", "Ask Marta and then ") == "Marta called.")
    #expect(fit("42 people came.", "and then ") == "42 people came.")
}

@Test func insertAddsSpaceBeforeFollowingText() {
    #expect(fit("Hello there.", "Existing text", at: 0) == "Hello there. ")
    #expect(fit("Maybe", "Call 5", at: 5) == "maybe ")
    #expect(fit("Hello there. ", "Existing text", at: 0) == "Hello there. ")
    #expect(fit("Hello there.", " Existing text", at: 0) == "Hello there.")
    #expect(fit("Hello there", ". Existing", at: 0) == "Hello there")
    #expect(fit("Hello 👋", "Wave 👋 back", at: 5) == "hello 👋")
}

@Test func insertAddsNoSpaceWithoutFollowingFieldText() {
    #expect(fit("Hello there.", "Existing text.") == " Hello there.")
    // Nearby text after an empty field isn't the field's.
    #expect(fit("Hello there.", "Nearby text", at: 0, field: 0) == "Hello there.")
    #expect(Pipeline.fitToCursor("Hello there.", ScreenSnapshot(text: "Existing text", cursorOffset: 0), transcript: "")
        == "Hello there.")
}

@Test func dictationContinuesSentenceAtCursor() async {
    let ctx = ScreenSnapshot(text: "We talked to  and left.", cursorOffset: 13, fieldLength: 23)
    #expect(await dictate("The team.", transcript: "the team", context: ctx) == .insert("the team.", label: "Dictated"))
    let mid = ScreenSnapshot(text: "We talked to,later", cursorOffset: 13, fieldLength: 18)
    #expect(await dictate("The team.", transcript: "the team", context: mid) == .insert(" the team. ", label: "Dictated"))
}

// Hesitation sounds are never content: strip them even when the LLM is unavailable.
@Test func rawFallbackStripsHesitations() async {
    let p = Pipeline(complete: { _, _, _, _ in throw LLMError(description: "down") },
                     vocabulary: VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
                     cleanupModel: "s", editModel: "b")
    let r = await p.run(Request(transcript: "Um, so we need to uh ship this, er, by Friday. Hmm.", selection: nil, context: ScreenSnapshot()))
    #expect(r.outcome == .insert("So we need to ship this, by Friday.", label: "Dictated (raw)"))
}

@Test func hesitationStripKeepsRealWords() {
    #expect(Pipeline.stripHesitations("I like the umbrella and the Uhuru park") == "I like the umbrella and the Uhuru park")
    #expect(Pipeline.stripHesitations("uh") == "")
}

// #135: all-caps acronyms and "err" are words; a trailing % or # is content.
@Test(arguments: [
    "We took him to the ER last night.",
    "I'd rather err on the side of caution.",
    "She studied at UM for two years.",
    "Revenue is up 25%",
    "I wrote it in C#",
])
func hesitationStripKeepsWordsAndMarks(_ said: String) {
    #expect(Pipeline.stripHesitations(said) == said)
}

@Test(arguments: ["er", "erm", "errr", "um", "umm", "uh"])
func hesitationStripDropsLowercaseSounds(_ h: String) {
    #expect(Pipeline.stripHesitations("\(h), we should ship it.") == "we should ship it.")
    #expect(Pipeline.stripHesitations("we should \(h) ship it today.") == "we should ship it today.")
}

// A trailing ellipsis survives the trim (#135) and closes up like other end marks.
@Test func hesitationStripClosesUpEllipsis() {
    #expect(Pipeline.stripHesitations("and then um…") == "and then…")
}

// Parakeet Ultra writes a texter's "u" for "you".
@Test(arguments: [
    ("are u coming tonight?", "are you coming tonight?"), ("I'll call u.", "I'll call you."), ("u'll love it, u know", "you'll love it, you know"),
    ("I asked u a question", "I asked you a question"), ("Can I call u I wonder", "Can I call you I wonder"),
])
func textersUIsYou(_ said: String, _ want: String) { #expect(Pipeline.spelledYou(said) == want) }

@Test(arguments: [
    "Press U to undo.", "the letter u", "it's a u", "p u b", "a, e, i, o, u", "a u-shaped desk", "the u.s. team", "u/someone", "q u e u e", "guru", "u's",
])
func theLetterUStays(_ said: String) { #expect(Pipeline.spelledYou(said) == said) }

@Test func dictationSpellsYouAndEditsKeepTheLetter() async {
    #expect(await dictate("Are you coming tonight?", transcript: "are u coming tonight", context: ScreenSnapshot())
        == .insert("Are you coming tonight?", label: "Dictated"))
    let p = Pipeline(complete: { _, _, _, _ in throw LLMError(description: "down") },
                     vocabulary: VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
                     cleanupModel: "s", editModel: "b")
    #expect(await p.run(Request(transcript: "are u coming tonight", selection: nil, context: ScreenSnapshot())).outcome
        == .insert("are you coming tonight", label: "Dictated (raw)"))
    #expect(await p.run(Request(transcript: "literally u", selection: "you", context: ScreenSnapshot())).outcome == .replaceSelection("u", label: "Replaced"))
}
