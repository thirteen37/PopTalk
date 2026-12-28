import Foundation
import Testing
@testable import PoptalkCore

private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../..")

// The adapter was trained on this text exactly.
@Test func instructionPromptIsTheTrainedOne() throws {
    let py = try String(contentsOf: root.appendingPathComponent("training/meta_data.py"), encoding: .utf8)
    let start = try #require(py.range(of: "PROMPT = (")), end = try #require(py.range(of: "')", range: start.upperBound..<py.endIndex))
    let text = py[start.upperBound..<end.lowerBound].split(separator: "\n")
        .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " ")).trimmingCharacters(in: CharacterSet(charactersIn: "'")) }.joined()
    #expect(text == Pipeline.instructionPrompt)
}

@Test(arguments: [
    ("things to pack colon tent and stove", "pack colon => pack:", "things to pack: tent and stove"),
    ("use docs slash api for that", "docs slash api => docs/api", "use docs/api for that"),
    ("we slash prices every january", "NONE", "we slash prices every january"),
    // Left to right: the second line changes the second "slash".
    ("a slash b then c slash d", "a slash b => a/b\nc slash d => c/d", "a/b then c/d"),
    ("see you soon new line lena", #"soon new line lena => soon\nlena"#, "see you soon\nlena"),
    ("write to joan that's j o a n", "joan that's j o a n => joan", "write to joan"),
    ("she said open quote come back close quote and left", "said open quote come => said \"come\nback close quote => back\"", "she said “come back” and left"),
    // An edit that only drops words is left out; the one beside it stays.
    ("the the red slash blue one", "the the => the\nred slash blue => red/blue", "the the red/blue one"),
])
func repliesAreCarriedOut(_ said: String, _ reply: String, _ want: String) {
    #expect(Pipeline.carryOut(reply, in: said)?.text == want)
}

@Test(arguments: ["pack comma => pack,", "red slash blue", "", "blue => blue:\nred => red:"])
func repliesThatDoNotFitAreVoid(_ reply: String) {
    #expect(Pipeline.carryOut(reply, in: "red slash blue") == nil)
}

@Test(arguments: [
    ("slash", "/", true), ("winter sun put that in quotes", "\"winter sun\"", true), ("fragile in capital letters", "FRAGILE", true),
    ("data base one word", "database", true), ("soon new line lena", "soon\nlena", true), ("soon comma lena", "soon, lena", true),
    ("k a t e", "kate", true),
    ("the the", "the", false), ("data base", "database", false), ("red blue", "red-blue", false), ("“red”", "\"red\"", false), ("nine or ten", "ten", false), ("red blue", "red green", false), ("red blue", "blue: red", false),
])
func onlyAnInstructionsFormPasses(_ x: String, _ y: String, _ want: Bool) {
    #expect(Pipeline.showsInstruction(x, y) == want)
}

private actor Seen { var said: [String] = []; func add(_ s: String) { said.append(s) } }

/// A pipeline whose instruction pass answers from `replies` (NONE otherwise) and whose cleanup echoes `reply` or fails.
private func pipeline(_ replies: [String: String], reply: String? = nil, seen: Seen = Seen()) -> Pipeline {
    var p = Pipeline(complete: { _, _, _, _ in
        guard let reply else { throw URLError(.timedOut) }
        return reply
    }, vocabulary: VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
                     cleanupModel: "s", editModel: "b")
    p.instructionComplete = { model, messages, _, _ in
        #expect(model == "s" && messages.first?.content == Pipeline.instructionPrompt)
        let said = messages.last!.content
        await seen.add(said)
        return replies[said] ?? "NONE"
    }
    return p
}

@Test func dictationIsReadAsWritten() async {
    let said = "use docs slash api for that"
    // The cleanup reply is checked against the text as written; a failed cleanup inserts it.
    let r = await pipeline([said: "docs slash api => docs/api"], reply: "Use docs/api for that.").run(Request(transcript: said, selection: nil, context: ScreenSnapshot()))
    #expect(r.outcome == .insert("Use docs/api for that.", label: "Dictated"))
    #expect(r.trace.first { $0.name == "spokenInstructions" }?.fired == true)
    let raw = await pipeline([said: "docs slash api => docs/api"]).run(Request(transcript: said, selection: nil, context: ScreenSnapshot()))
    #expect(raw.outcome == .insert("use docs/api for that", label: "Dictated (raw)"))
}

@Test func aFailedOrVoidPassLeavesTheTextAsSaid() async {
    let request = Request(transcript: "red slash blue", selection: nil, context: ScreenSnapshot())
    var p = pipeline([:])
    p.instructionComplete = { _, _, _, _ in throw URLError(.timedOut) }
    let failed = await p.run(request)
    #expect(failed.outcome == .insert("red slash blue", label: "Dictated (raw)"))
    #expect(failed.trace.first { $0.name == "spokenInstructions" }?.note == "failed")
    let void = await pipeline(["red slash blue": "green => green:"]).run(request)
    #expect(void.trace.first { $0.name == "spokenInstructions" }?.note == "void")
}

// The prepass writes the quotes and breaks it is sure of; the pass reads the result.
@Test func thePassRunsAfterThePrepass() async {
    let seen = Seen()
    _ = await pipeline([:], seen: seen).run(Request(transcript: "she said quote come back unquote, new line, then left", selection: nil, context: ScreenSnapshot()))
    let said = await seen.said
    #expect(said.count == 1 && said[0].contains("“come back”") && said[0].contains("\n"))
}

@Test func verbatimSkipsThePass() async {
    let seen = Seen()
    var r = Request(transcript: "red slash blue", selection: nil, context: ScreenSnapshot())
    r.cleanup = .verbatim
    _ = await pipeline(["red slash blue": "red slash blue => red/blue"], seen: seen).run(r)
    #expect(await seen.said.isEmpty)
}

// No edit model answers here: each is done in code around the pass.
@Test(arguments: [
    ("change dash to slash", "The red-blue scarf is mine.", "The red/blue scarf is mine."),
    ("change slash to forward slash", "Use red slash blue.", "Use red / blue."),
    ("change then to colon", "Bring then milk and eggs.", "Bring: milk and eggs."),
    ("change at to colon slash slash", "It is https at example.com today.", "It is https://example.com today."),
    ("change guides to docs slash api", "Look under guides first.", "Look under docs/api first."),
    ("replace this with slash", "-", "/"),
    ("literally slash", "-", "slash"),
    ("change Tuesday to Thursday", "Let's meet on Tuesday.", "Let's meet on Thursday."),
])
func editsWriteWhatWasSaid(_ said: String, _ selection: String, _ want: String) async {
    let p = pipeline(["dash": "dash => —", "slash": "slash => /", "forward slash": "forward slash => /", "colon": "colon => :",
                      "colon slash slash": "colon slash slash => ://", "docs slash api": "docs slash api => docs/api"])
    guard case .replaceSelection(let text, _) = await p.run(Request(transcript: said, selection: selection, context: ScreenSnapshot())).outcome else {
        Issue.record("\(said): not replaced"); return
    }
    #expect(text == want, "\(said)")
}

// The edit writes a spelled word itself, with X's casing: the pass doesn't see it.
@Test func aSpelledChangeSkipsThePass() async {
    let seen = Seen()
    _ = await pipeline([:], seen: seen).run(Request(transcript: "change cough car to K A F K A", selection: "Events go through cough car first.", context: ScreenSnapshot()))
    #expect(await seen.said.isEmpty)
}

@Test func aWordIsNotAnEmojiUnlessAskedFor() {
    #expect(!Pipeline.showsInstruction("heart", "❤️"))
    #expect(!Pipeline.showsInstruction("fire", "🔥"))
    #expect(Pipeline.showsInstruction("heart emoji", "❤️"))
    #expect(Pipeline.showsInstruction("slash", "/"))
    #expect(Pipeline.showsInstruction("trademark", "™"))
}
