import Foundation
import Testing
@testable import PoptalkCore

// #170: the formatting step after cleanup. Every string here is invented.

// MARK: word check (§5.3)

@Test func wordCheckPassesLayoutOnlyChanges() {
    let input = "Hi Morgan, the venue is booked. We still need chairs, tables, and a projector. Thanks, Riley"
    let output = "Hi Morgan,\n\nThe venue is booked. We still need:\n- chairs\n- tables\n- a projector\n\nThanks,\nRiley"
    #expect(Pipeline.formatKeepsWords(input, output, style: .email))
    // Casing and punctuation are free; numbered markers are not words.
    #expect(Pipeline.formatKeepsWords("Steps: open the file, save it", "Steps:\n1. Open the file\n2) save it.", style: .prompt))
    #expect(Pipeline.formatKeepsWords("Done.", "done", style: .chat))
}

@Test func wordCheckFailsAddedDroppedOrReorderedWords() {
    let input = "Please check the build logs before lunch."
    #expect(!Pipeline.formatKeepsWords(input, "Please check the build logs before lunch today.", style: .prompt))
    #expect(!Pipeline.formatKeepsWords(input, "Please check the logs before lunch.", style: .prompt))
    #expect(!Pipeline.formatKeepsWords(input, "Before lunch, please check the build logs.", style: .prompt))
    #expect(!Pipeline.formatKeepsWords(input, "Hi,\n\nPlease check the build logs before lunch.", style: .email))
    #expect(!Pipeline.formatKeepsWords(input, "", style: .email))
}

@Test func wordCheckLetsAListDropItsJoiningAndOr() {
    // "a, b, and c" as a list loses the "and" before the last item; nowhere else.
    #expect(Pipeline.formatKeepsWords("Bring tents, stoves, and maps.", "Bring:\n- tents\n- stoves\n- maps", style: .email))
    #expect(Pipeline.formatKeepsWords("Pick red, blue or green.", "Pick:\n- red\n- blue\n- green", style: .prompt))
    #expect(!Pipeline.formatKeepsWords("Bring tents and maps.", "Bring tents maps.", style: .email))
    #expect(!Pipeline.formatKeepsWords("Bring tents, stoves, and maps.", "Bring tents, stoves, and maps.\n- and", style: .email))
    // Chat never makes lists.
    #expect(!Pipeline.formatKeepsWords("I need eggs, milk and bread", "I need:\n- eggs\n- milk\n- bread", style: .chat))
}

@Test func wordCheckKeepsEveryInputBreakAndList() {
    let input = "First line\nsecond line\n\nNew paragraph here"
    #expect(Pipeline.formatKeepsWords(input, "First line\nsecond line\n\nNew paragraph here", style: .prompt))
    #expect(!Pipeline.formatKeepsWords(input, "First line second line\n\nNew paragraph here", style: .prompt))
    // A paragraph break may not shrink to a line break.
    #expect(!Pipeline.formatKeepsWords(input, "First line\nsecond line\nNew paragraph here", style: .prompt))
    // A spoken list stays a list.
    #expect(!Pipeline.formatKeepsWords("Todo:\n- sweep\n- mop", "Todo:\nsweep\nmop", style: .email))
}

@Test func chatAllowsNoNewBreaks() {
    #expect(!Pipeline.formatKeepsWords("see you soon. bring snacks", "see you soon.\nbring snacks", style: .chat))
    #expect(Pipeline.formatKeepsWords("see you soon.\nbring snacks", "see you soon.\nbring snacks", style: .chat))
    #expect(Pipeline.formatKeepsWords("see you soon. bring snacks", "see you soon.\nbring snacks", style: .prompt))
}

// MARK: Chat code rules (§5.2)

@Test func chatLowercasesTheFirstDictionaryWordAndDropsOneFinalPeriod() {
    #expect(Pipeline.chatRules("Sounds good.", keep: []) == "sounds good")
    #expect(Pipeline.chatRules("Are you coming tonight?", keep: []) == "are you coming tonight?")
    #expect(Pipeline.chatRules("Nice work!", keep: []) == "nice work!")
    #expect(Pipeline.chatRules("Well, maybe later…", keep: []) == "well, maybe later…")
    #expect(Pipeline.chatRules("Okay, wait...", keep: []) == "okay, wait...")
    // Punctuation inside the message stays.
    #expect(Pipeline.chatRules("Got it. Running late, see you at noon.", keep: []) == "got it. Running late, see you at noon")
    #expect(Pipeline.chatRules("Sure.\nHeading out.", keep: []) == "sure.\nHeading out")
    #expect(Pipeline.chatRules("", keep: []) == "")
}

@Test func chatKeepsICapsNamesAndTerms() {
    #expect(Pipeline.chatRules("I think so.", keep: []) == "I think so")
    #expect(Pipeline.chatRules("I'll be there.", keep: []) == "I'll be there")
    #expect(Pipeline.chatRules("NASA posted the launch window.", keep: []) == "NASA posted the launch window")
    #expect(Pipeline.chatRules("Zorvex is down again.", keep: []) == "Zorvex is down again")  // not a dictionary word
    #expect(Pipeline.chatRules("Bridge is down again.", keep: ["Bridge"]) == "Bridge is down again")  // a vocabulary term
    #expect(Pipeline.chatRules("Bridge Street is closed.", keep: ["Bridge Street"]) == "Bridge Street is closed")
}

// MARK: styles per app (§5.4)

@Test func automaticStyleByApp() {
    func auto(_ b: String?, host: String? = nil, terminal: Bool = false) -> AppFormat {
        AppFormat.automatic(bundleID: b, host: host, terminal: terminal)
    }
    #expect(auto("com.example.AnyTerm", terminal: true) == .prompt)
    #expect(auto("com.anthropic.claudefordesktop") == .prompt)
    #expect(auto("com.tinyspeck.slackmacgap") == .chat)
    #expect(auto("com.apple.MobileSMS") == .chat)
    #expect(auto("com.hnc.Discord") == .chat)
    #expect(auto("com.apple.mail") == .email)
    #expect(auto("com.microsoft.Outlook") == .email)
    #expect(auto("com.example.Browser", host: "mail.google.com") == .email)
    #expect(auto("com.example.Browser", host: "outlook.office.com") == .email)
    #expect(auto("com.example.Browser", host: "docs.google.com") == .plain)
    #expect(auto("com.example.Notes") == .plain)
    #expect(auto(nil) == .plain)
}

@Test func resolveGivesTheProfileFormatElseAutomatic() {
    let slack = "com.tinyspeck.slackmacgap"
    func resolve(_ b: String, _ profiles: [AppProfile], terminal: Bool = false, host: String? = nil) -> AppFormat {
        AppProfiles.resolve(bundleID: b, domain: host, isPrivate: false, profiles: profiles, defaults: ContextSources(),
                            terminal: terminal).format
    }
    #expect(resolve(slack, []) == .chat)
    #expect(resolve(slack, [AppProfile(bundleID: slack, off: [.ocr])]) == .chat)
    #expect(resolve(slack, [AppProfile(bundleID: slack, format: AppFormat.plain)]) == .plain)
    #expect(resolve("com.example.Notes", [AppProfile(bundleID: "com.example.Notes", format: .email)]) == .email)
    #expect(resolve("com.example.AnyTerm", [], terminal: true) == .prompt)
    #expect(resolve("com.example.Browser", [], host: "mail.google.com") == .email)
}

@Test func profilesSavedBeforeFormatStillDecode() throws {
    let old = #"[{"id":"7D1C2B9E-3F0A-4C55-9E21-0B7A1D2C3E4F","bundleID":"com.example.Mail","domain":"","off":["ocr"]}]"#
    let p = try JSONDecoder().decode([AppProfile].self, from: Data(old.utf8))
    #expect(p.first?.format == nil)
    var profiles = [AppProfile(bundleID: "com.example.Mail", format: .email)]
    AppProfiles.setScreenOff(false, bundleID: "com.example.Mail", in: &profiles)
    #expect(profiles.count == 1)  // still sets a format
}

@Test func formatSwitchIsOffByDefault() {
    let d = UserDefaults(suiteName: "format-\(UUID())")!
    #expect(!AppFormat.enabled(d))
    d.set(true, forKey: AppFormat.key)
    #expect(AppFormat.enabled(d))
}

// MARK: prompts

@Test func formatPromptsAreSeparateFromCleanup() {
    let text = "Hi Morgan, the venue is booked & paid."
    let email = Prompts.format(.email, text: text), prompt = Prompts.format(.prompt, text: text)
    #expect(email.first?.role == "system" && email.first?.content != prompt.first?.content)
    #expect(email.last?.content == "<transcript>Hi Morgan, the venue is booked &amp; paid.</transcript>")
    #expect(!email.contains { $0.content == Prompts.dictationSystem })
    // One worked example before the text, the same for every call of a style (cached prefix).
    #expect(email.map(\.role) == ["system", "user", "assistant", "user"])
    #expect(Array(Prompts.format(.email, text: "x").prefix(3)) == Array(email.prefix(3)))
}

@Test func formatExamplesPassTheirOwnWordCheck() {
    for style in [AppFormat.email, .prompt] {
        let (input, output) = Prompts.formatExamples[style]!
        #expect(Pipeline.formatKeepsWords(input, output, style: style), "\(style)")
    }
}

// MARK: the step in the pipeline (§5.1)

private final class Seen: @unchecked Sendable { var cleanup = 0; var format: [[ChatMessage]] = []; var models: [String] = [] }
private struct Boom: Error {}

private let longEmail = "Hi Jordan, thanks for sending the draft over so quickly. I read it on the train this morning and it looks solid. Could you add the budget table and the timeline before Friday? Thanks, Casey"
private let formattedEmail = "Hi Jordan,\n\nThanks for sending the draft over so quickly. I read it on the train this morning and it looks solid. Could you add the budget table and the timeline before Friday?\n\nThanks,\nCasey"

private func pipeline(cleanup: String?, format: String? = nil, seen: Seen = Seen()) -> Pipeline {
    var p = Pipeline(complete: { _, _, _, _ in
        seen.cleanup += 1
        guard let cleanup else { throw Boom() }
        return cleanup
    }, vocabulary: VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")),
       cleanupModel: "small", editModel: "big")
    p.formatComplete = { model, messages, json, _ in
        seen.format.append(messages); seen.models.append(model)
        #expect(!json)
        guard let format else { throw Boom() }
        return format
    }
    return p
}

private func dictate(_ t: String, _ style: AppFormat, cleanup: CleanupLevel = .clean) -> Request {
    var r = Request(transcript: t, selection: nil, context: ScreenSnapshot(), cleanup: cleanup)
    r.format = style
    return r
}

@Test func noStyleLeavesTheResultAsBefore() async {
    let seen = Seen()
    let r = await pipeline(cleanup: longEmail, format: formattedEmail, seen: seen).run(dictate(longEmail.lowercased(), .plain))
    #expect(r.outcome == .insert(longEmail, label: "Dictated"))
    #expect(r.format == nil && seen.format.isEmpty && seen.cleanup == 1)
}

@Test func emailFormatsACleanupReplyWithTheModel() async {
    let seen = Seen()
    let r = await pipeline(cleanup: longEmail, format: formattedEmail, seen: seen).run(dictate(longEmail.lowercased(), .email))
    #expect(r.outcome == .insert(formattedEmail, label: "Dictated"))
    #expect(seen.models == ["small"] && seen.cleanup == 1)
    #expect(seen.format.first?.last?.content == "<transcript>\(longEmail)</transcript>")
    #expect(r.format?.style == .email && r.format?.passed == true && r.format?.reply == formattedEmail && r.format?.seconds != nil)
}

@Test func aRewordedFormatGoesInAsCleanedUp() async {
    let reworded = formattedEmail.replacingOccurrences(of: "solid", with: "great")
    let r = await pipeline(cleanup: longEmail, format: reworded).run(dictate(longEmail.lowercased(), .email))
    #expect(r.outcome == .insert(longEmail, label: "Dictated"))
    #expect(r.format?.passed == false && r.format?.reply == reworded)
}

@Test func aFailedFormatCallGoesInAsCleanedUp() async {
    let r = await pipeline(cleanup: longEmail, format: nil).run(dictate(longEmail.lowercased(), .prompt))
    #expect(r.outcome == .insert(longEmail, label: "Dictated"))
    #expect(r.format?.messages != nil && r.format?.reply == nil && r.format?.passed == nil && r.format?.seconds != nil)
    #expect(r.format?.failed == true)
}

@Test func shortDictationsSkipTheFormatModel() async {
    let seen = Seen()
    let r = await pipeline(cleanup: "Can you check the build?", format: "x", seen: seen).run(dictate("can you check the build", .prompt))
    #expect(r.outcome == .insert("Can you check the build?", label: "Dictated"))
    #expect(seen.format.isEmpty && r.format?.messages == nil)
}

@Test func chatRunsCodeRulesOnlyEvenOnRawInserts() async {
    let seen = Seen()
    var r = await pipeline(cleanup: "Sounds good, see you then.", seen: seen).run(dictate("sounds good see you then", .chat))
    #expect(r.outcome == .insert("sounds good, see you then", label: "Dictated"))
    #expect(seen.format.isEmpty && r.format?.style == .chat)
    // The model failed: the raw transcript gets the code rules too.
    r = await pipeline(cleanup: nil, seen: seen).run(dictate("Sounds good, see you then.", .chat))
    #expect(r.outcome == .insert("sounds good, see you then", label: "Dictated (raw)"))
    // Verbatim skips the cleanup model, not the code rules.
    r = await pipeline(cleanup: "x", seen: seen).run(dictate("Sounds good, see you then.", .chat, cleanup: .verbatim))
    #expect(r.outcome == .insert("sounds good, see you then", label: "Dictated"))
}

@Test func rawFallbacksSkipTheFormatModel() async {
    let seen = Seen()
    let r = await pipeline(cleanup: nil, format: formattedEmail, seen: seen).run(dictate(longEmail, .email))
    #expect(r.outcome == .insert(longEmail, label: "Dictated (raw)"))
    #expect(seen.format.isEmpty)
}

@Test func editsAreNeverFormatted() async {
    let seen = Seen()
    var req = dictate("make this shorter", .chat)
    req.selection = "Some selected text."
    _ = await pipeline(cleanup: #"{"action":"edit","text":"Short text.","vocabulary":null,"remember":false}"#, format: "x", seen: seen).run(req)
    #expect(seen.format.isEmpty)
}

@Test func aFormatCallIsNotRecordedAsTheCleanupCall() async {
    let calls = ModelCallRecorder()
    var p = Pipeline(complete:calls.wrap { _, _, _, _ in longEmail }, vocabulary: VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
                 cleanupModel: "small", editModel: "big")
    p.formatComplete = { _, _, _, _ in formattedEmail }
    _ = await p.run(dictate(longEmail.lowercased(), .email))
    #expect(calls.call?.reply == longEmail)
}

@Test func aFormatTimeoutIsNotReusedFromAPreview() {
    var r = PipelineResult(outcome: .insert("Text.", label: "Dictated"))
    r.format = FormatRun(style: .email, messages: [], reply: nil)
    #expect(LivePreview.reusable(r) == nil)
    r.format?.reply = "Text."
    #expect(LivePreview.reusable(r) != nil)
    var a = dictate("hello", .email), b = a
    #expect(LivePreview.sameInput(a, b))
    b.format = .chat
    #expect(!LivePreview.sameInput(a, b))
    a.format = .chat
    #expect(LivePreview.sameInput(a, b))
}

// MARK: bench scoring (§6)

@Test func benchScoresLayoutWithParagraphTolerance() {
    let input = "Two things. The tests fail on main. Also the docs link is broken, could you look at both?"
    let expected = "Two things.\n\nThe tests fail on main.\n\nAlso the docs link is broken, could you look at both?"
    func score(_ out: String, passed: Bool = true) -> FormatFailure? {
        FormatCase.score(input: input, expected: expected, output: out, style: .prompt,
                         run: FormatRun(style: .prompt, messages: [], reply: out, passed: passed))
    }
    #expect(score(expected) == nil)
    // A paragraph break at another sentence end, with one paragraph more or less, is tolerated.
    #expect(score("Two things. The tests fail on main.\n\nAlso the docs link is broken, could you look at both?") == nil)
    #expect(score("Two things.\n\nThe tests fail on main.\n\nAlso the docs link is broken,\ncould you look at both?") == .extraBreak)
    #expect(score(input) == .missedBreak)
    #expect(score("Two things.\n- The tests fail on main.\n\nAlso the docs link is broken, could you look at both?") == .wrongList)
    #expect(score("Something else entirely.", passed: false) == .reworded)
    #expect(FormatCase.score(input: input, expected: expected, output: input, style: .prompt,
                             run: FormatRun(style: .prompt, messages: [], reply: nil)) == .timeout)
}

@Test func benchScoresChatExactly() {
    #expect(FormatCase.score(input: "Sure.", expected: "sure", output: "sure", style: .chat, run: FormatRun(style: .chat)) == nil)
    #expect(FormatCase.score(input: "Sure.", expected: "sure", output: "Sure", style: .chat, run: FormatRun(style: .chat)) == .mismatch)
}

/// The committed cases are consistent: every expected layout passes the word check against its input, the
/// expected text scores itself a pass, and Chat's expected is the code rules' output.
@Test func formatBenchCasesAreConsistent() throws {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../bench/format-cases.jsonl")
    let cases = try FormatCase.load(jsonl: String(contentsOf: url, encoding: .utf8))
    #expect(cases.count >= 30 && Set(cases.map(\.id)).count == cases.count)
    for style in [AppFormat.chat, .email, .prompt] { #expect(cases.contains { $0.style == style }) }
    for c in cases {
        #expect(Pipeline.formatKeepsWords(c.input, c.expected, style: c.style), "\(c.id)")
        let run = FormatRun(style: c.style, messages: [], reply: c.expected, passed: true)
        #expect(FormatCase.score(input: c.input, expected: c.expected, output: c.expected, style: c.style, run: run) == nil, "\(c.id)")
        if c.style == .chat { #expect(Pipeline.chatRules(c.input, keep: c.keep ?? []) == c.expected, "\(c.id)") }
        // Under the threshold nothing changes.
        if c.input.split(whereSeparator: \.isWhitespace).count <= Pipeline.formatWords, c.style != .chat {
            #expect(c.input == c.expected, "\(c.id)")
        }
    }
}

@Test func benchCasesLoad() throws {
    let line = #"{"id": "f-x", "style": "email", "input": "Hi.", "expected": "Hi.", "keep": ["Hi"]}"#
    let c = try FormatCase.load(jsonl: line + "\n\n")
    #expect(c.count == 1 && c[0].style == .email && c[0].keep == ["Hi"])
}
