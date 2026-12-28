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

@Test func wordCheckTakesSpellingsOfOneNumberDateOrTimeAsEqual() {
    func same(_ a: String, _ b: String, _ style: AppFormat = .email) -> Bool { Pipeline.formatKeepsWords(a, b, style: style) }
    #expect(same("See you on December third.", "See you on Dec 3rd."))
    #expect(same("See you on Dec. 3rd.", "See you on December third."))
    #expect(same("We need six chairs.", "We need 6 chairs."))
    #expect(same("Twenty one people came.", "21 people came."))
    #expect(same("The twenty first is a Sunday.", "The 21st is a Sun."))
    #expect(same("It's on Tuesday.", "It's on Tue."))
    #expect(same("It's on Tuesday.", "It's on Tues."))
    #expect(same("Dinner at seven pm.", "Dinner at 7 pm."))
    #expect(same("Dinner at seven pm.", "Dinner at 7pm."))
    #expect(same("Dinner at 7 p.m.", "Dinner at 7PM."))
    #expect(same("The call is at seven thirty pm.", "The call is at 7:30 pm."))
    #expect(same("Order 05", "Order 5"))
    #expect(same("see you at seven pm", "see you at 7pm", .chat))
    // Minutes added to a whole hour, cents to whole dollars (#191); "6 00" reads as "6:00", punctuation not being words.
    #expect(same("at 6 PM", "at 6:00 pm"))
    #expect(same("at 6 PM", "at 6:00pm"))
    #expect(same("$5", "$5.00"))
    #expect(same("at 6", "at 6 00"))
    // A day after a month may drop its ordinal mark; "second" after a tens word is part of the ordinal.
    #expect(same("on February 28th", "on Feb 28"))
    #expect(same("on December 24th", "on Dec. 24"))
    #expect(same("on December twenty fourth", "on Dec 24"))
    #expect(same("on the 22nd", "on the twenty-second"))
    #expect(same("on December twenty-second", "on Dec 22"))
    #expect(same("a thirty second clip", "a 30-second clip"))
    #expect(same("It's about five percent of it.", "It's about 5% of it."))
    #expect(same("The joint is 280 dollars.", "The joint is $280."))
    #expect(same("The fee is five dollars.", "The fee is $5.00."))  // #170's sign with #191's zeros
    #expect(same("It's 280 dollars.", "It's 280.00 dollars."))
    #expect(same("Up five percent.", "Up 5.00%."))
    // Everything else stays strict: another number, date or day, an ordinal for a cardinal, a dropped or added word.
    #expect(!same("We need six chairs.", "We need 7 chairs."))
    #expect(!same("We need six chairs.", "We need several chairs."))
    #expect(!same("See you on December third.", "See you on December 4th."))
    #expect(!same("See you on December third.", "See you on November third."))
    #expect(!same("The third one.", "The 3 one."))
    #expect(!same("It's on Tuesday.", "It's on Wednesday."))
    #expect(!same("Dinner at seven pm.", "Dinner at seven."))
    #expect(!same("Dinner at seven.", "Dinner at 7 pm."))
    #expect(!same("Twenty one people came.", "20 people came."))
    // #191's nearest false positives: another hour, an added digit, an ordinal outside a date, "a second" (the unit).
    #expect(!same("at 6 PM", "at 7:00 pm"))
    #expect(!same("$5", "$500"))
    #expect(!same("at 6 PM", "at 6:30 pm"))
    #expect(!same("came 3rd", "came 3"))
    #expect(!same("the third of December", "the 3 of December"))
    #expect(!same("on December third", "on Dec 4"))
    #expect(!same("wait a second", "wait a 2nd"))
    #expect(!same("wait thirty seconds", "wait 32nd"))
    #expect(!same("a thirty second clip", "a 32nd clip"))
    #expect(!same("on the 22nd", "on the twenty"))
    #expect(!same("It's five percent.", "It's 6%."))
    #expect(!same("Percent of what?", "Of what?"))  // only after a number
    #expect(!same("The fee is five dollars.", "The fee is $500."))
    #expect(!same("Up five percent.", "Up 5.5%."))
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
    #expect(auto("com.automattic.beeper.desktop") == .chat)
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

// MARK: styles: built-in, edited and the owner's own

@Test func builtInStylesComeFirstWithTheirDefaultPrompts() {
    let d = UserDefaults(suiteName: "styles-\(UUID())")!
    #expect(AppFormatStyle.all(d) == AppFormatStyle.builtIn)
    #expect(AppFormatStyle.builtIn.map(\.id) == [.chat, .email, .prompt])
    #expect(AppFormatStyle.builtIn.map(\.name) == ["Chat", "Email", "Prompt"])
    #expect(AppFormatStyle.builtIn.allSatisfy { !$0.prompt.isEmpty && !$0.isEdited && $0.isBuiltIn })
    #expect(AppFormatStyle.find(.plain, in: AppFormatStyle.builtIn) == nil)
}

@Test func editedAndOwnStylesAreSavedAndResetGoesBackToTheDefault() {
    let d = UserDefaults(suiteName: "styles-\(UUID())")!
    var styles = AppFormatStyle.all(d)
    styles[1].prompt += "\nWrite months short: Dec, not December."
    styles[1].name = "Renamed"  // a built-in keeps its name
    let mine = AppFormatStyle.new(name: "Lowercase chat", prompt: "Never use capital letters.")
    #expect(!mine.isBuiltIn && mine.isEdited && mine.id != .plain && !AppFormatStyle.builtIn.contains { $0.id == mine.id })
    AppFormatStyle.save(styles + [mine], to: d)
    var back = AppFormatStyle.all(d)
    #expect(back.count == 4 && back[1].prompt.hasSuffix("not December.") && back[1].name == "Email" && back[1].isEdited)
    #expect(back[0] == AppFormatStyle.builtIn[0] && back[3] == mine)
    // Reset to default: an unedited built-in isn't stored, so a later default reaches it.
    back[1] = back[1].reset
    AppFormatStyle.save(back, to: d)
    #expect(AppFormatStyle.all(d) == AppFormatStyle.builtIn + [mine])
    // Deleting your own style.
    AppFormatStyle.save(Array(back.prefix(3)), to: d)
    #expect(AppFormatStyle.all(d) == AppFormatStyle.builtIn)
}

@Test func theModelRunsOnShortTextOnlyForEditedOrOwnStyles() {
    let (chat, email, prompt) = (AppFormatStyle.builtIn[0], AppFormatStyle.builtIn[1], AppFormatStyle.builtIn[2])
    #expect(chat.minWords == nil)  // code rules only, as shipped
    #expect(email.minWords == Pipeline.formatWords && prompt.minWords == Pipeline.formatWords)
    var edited = chat
    edited.prompt += " Use digits for numbers."
    #expect(edited.minWords == 0)
    #expect(AppFormatStyle.new(name: "Mine", prompt: "x").minWords == 0)
}

@Test func formatPromptsAreSeparateFromCleanup() {
    let text = "Hi Morgan, the venue is booked & paid."
    let email = Prompts.format(AppFormatStyle.builtIn[1], text: text), prompt = Prompts.format(AppFormatStyle.builtIn[2], text: text)
    #expect(email.map(\.role) == ["system", "user"])
    #expect(email[0].content != prompt[0].content)
    #expect(email[0].content.hasPrefix(Prompts.formatRules) && email[0].content.hasSuffix(AppFormatStyle.builtIn[1].prompt))
    #expect(email.last?.content == "<transcript>Hi Morgan, the venue is booked &amp; paid.</transcript>")
    #expect(!email.contains { $0.content == Prompts.dictationSystem })
    // The same system message for every call of a style (cached prefix); an edited prompt goes in as written.
    #expect(Prompts.format(AppFormatStyle.builtIn[1], text: "x")[0] == email[0])
    #expect(Prompts.format(AppFormatStyle.new(name: "Mine", prompt: "Use Dec."), text: "x")[0].content.hasSuffix("\n\nUse Dec."))
}

@Test func formatExamplesPassTheirOwnWordCheckAndAreInTheDefaultPrompts() {
    for (style, examples) in zip(AppFormatStyle.builtIn, Prompts.formatExamples) {
        #expect(examples.count >= 2, "\(style.id)")
        for (input, output) in examples {
            #expect(Pipeline.formatKeepsWords(input, output, style: style.id), "\(style.id): \(input)")
            #expect(style.prompt.contains(input) && style.prompt.contains(output), "\(style.id)")
        }
    }
    // Chat's examples are what its code rules make, so the shipped Chat and an edited one agree.
    for (input, output) in Prompts.formatExamples[0] { #expect(Pipeline.chatRules(input, keep: []) == output) }
}

@Test func formatSwitchIsOffByDefaultAndStylesDecodeFromTheirIDs() throws {
    let d = UserDefaults(suiteName: "format-\(UUID())")!
    #expect(!AppFormat.enabled(d))
    let p = try JSONDecoder().decode(AppProfile.self, from: Data(#"{"id":"7D1C2B9E-3F0A-4C55-9E21-0B7A1D2C3E4F","bundleID":"a","domain":"","off":[],"format":"email"}"#.utf8))
    #expect(p.format == .email)
    #expect(String(decoding: try JSONEncoder().encode(AppFormat.chat), as: UTF8.self) == #""chat""#)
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
    dictate(t, AppFormatStyle.find(style, in: AppFormatStyle.builtIn), cleanup: cleanup)
}

private func dictate(_ t: String, _ style: AppFormatStyle?, cleanup: CleanupLevel = .clean) -> Request {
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

@Test func chatKeepsWhatASentenceAfterADroppedPeriodNeeds() async {
    var r = await pipeline(cleanup: "Running late.").run(dictate("running late", .chat))
    #expect(r.outcome == .insert("running late", label: "Dictated"))
    #expect(r.droppedPeriod && r.asSentence == "Running late")
    // Mid-field, the fit lowercases it and adds a space: neither after a period.
    var next = dictate("see you at noon", .chat)
    next.context = ScreenSnapshot(text: "running late", cursorOffset: 12, fieldLength: 12)
    r = await pipeline(cleanup: "See you at noon.").run(next)
    #expect(r.outcome == .insert(" see you at noon", label: "Dictated"))
    #expect(r.droppedPeriod && r.asSentence == "See you at noon")
    r = await pipeline(cleanup: "Are you coming?").run(dictate("are you coming", .chat))
    #expect(!r.droppedPeriod && r.asSentence == "Are you coming?")
    r = await pipeline(cleanup: "Running late.").run(dictate("running late", .plain))
    #expect(!r.droppedPeriod)
}

@Test func droppedPeriodsAndSentenceStarts() {
    #expect(Pipeline.dropsPeriod("See you at 7 p.m.", "see you at 7 p.m"))
    #expect(!Pipeline.dropsPeriod("Okay, wait...", "okay, wait...") && !Pipeline.dropsPeriod("Done.", "done!"))
    #expect(!Pipeline.dropsPeriod("Done.", "done.") && !Pipeline.dropsPeriod("Done", "done"))
    #expect(Pipeline.startingSentence("got it", as: "Got it.") == "Got it")
    #expect(Pipeline.startingSentence("iPhone is dead", as: "iPhone is dead.") == "iPhone is dead")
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

@Test func editedAndOwnStylesCallTheModelOnShortDictations() async {
    let seen = Seen()
    var email = AppFormatStyle.builtIn[1]
    email.prompt += "\nWrite dates short: Dec 3rd."
    var r = await pipeline(cleanup: "See you on December third.", format: "See you on Dec 3rd.", seen: seen)
        .run(dictate("see you on december third", email))
    #expect(r.outcome == .insert("See you on Dec 3rd.", label: "Dictated"))
    #expect(seen.format.count == 1 && seen.format[0][0].content.hasSuffix("Write dates short: Dec 3rd."))
    // An edited Chat uses its prompt, not the code rules; a rejected reply falls back to the code rules.
    var chat = AppFormatStyle.builtIn[0]
    chat.prompt += "\nUse digits."
    r = await pipeline(cleanup: "Sure, six works.", format: "Sure, 6 works.", seen: seen).run(dictate("sure six works", chat))
    #expect(r.outcome == .insert("Sure, 6 works.", label: "Dictated") && seen.format.count == 2)
    r = await pipeline(cleanup: "Sure, six works.", format: "Sure, seven works.", seen: seen).run(dictate("sure six works", chat))
    #expect(r.outcome == .insert("sure, six works", label: "Dictated") && r.format?.passed == false)
    // The owner's own style, with its own id in the run.
    let mine = AppFormatStyle.new(name: "Quiet", prompt: "Never use capital letters.")
    r = await pipeline(cleanup: "Sure, six works.", format: "sure, six works.", seen: seen).run(dictate("sure six works", mine))
    #expect(r.outcome == .insert("sure, six works.", label: "Dictated") && r.format?.style == mine.id)
}

@Test func theFormatModelCanDifferFromTheCleanupModel() async {
    let seen = Seen()
    var p = pipeline(cleanup: longEmail, format: formattedEmail, seen: seen)
    p.formatModel = "e4b"
    _ = await p.run(dictate(longEmail.lowercased(), .email))
    #expect(seen.models == ["e4b"])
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
    b.format = AppFormatStyle.builtIn[0]
    #expect(!LivePreview.sameInput(a, b))
    a.format = AppFormatStyle.builtIn[0]
    #expect(LivePreview.sameInput(a, b))
    b.format?.prompt += " Edited."  // an edited prompt isn't the same input
    #expect(!LivePreview.sameInput(a, b))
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

@Test func benchScoresHowWordsAreWritten() {
    let input = "Hi Ana, the review is on December third at seven pm. Thanks, Bo"
    let expected = "Hi Ana,\n\nThe review is on Dec 3rd at 7pm.\n\nThanks,\nBo"
    func score(_ out: String) -> FormatFailure? {
        FormatCase.score(input: input, expected: expected, output: out, style: .email,
                         run: FormatRun(style: .email, messages: [], reply: out, passed: Pipeline.formatKeepsWords(input, out, style: .email)))
    }
    #expect(score(expected) == nil)
    #expect(score("Hi Ana,\n\nThe review is on Dec. 3rd at 7pm.\n\nThanks,\nBo") == nil)  // punctuation isn't scored
    #expect(score("Hi Ana,\n\nThe review is on December 3rd at 7pm.\n\nThanks,\nBo") == .tone)
    #expect(score("Hi Ana,\n\nThe review is on Dec 3rd at 7 pm.\n\nThanks,\nBo") == .tone)
    #expect(score("Hi Ana,\n\nthe review is on Dec 3rd at 7pm.\n\nThanks,\nBo") == .tone)  // lowercase after a greeting
    // A list item's first letter may go either way.
    let list = "Bring:\n- tents\n- stoves\n- maps"
    #expect(FormatCase.score(input: "Bring tents, stoves and maps.", expected: list, output: "Bring:\n- Tents\n- Stoves\n- Maps",
                             style: .email, run: FormatRun(style: .email, messages: [], reply: "", passed: true)) == nil)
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
    #expect(cases.contains { $0.prompt != nil && AppFormatStyle.find($0.style, in: AppFormatStyle.builtIn) == nil })  // an own style
    #expect(cases.contains { $0.rejects != nil })
    for c in cases {
        let style = try #require(c.formatStyle, "\(c.id)")
        if let bad = c.rejects { #expect(!Pipeline.formatKeepsWords(c.input, bad, style: c.style), "\(c.id)") }
        #expect(Pipeline.formatKeepsWords(c.input, c.expected, style: c.style), "\(c.id)")
        let run = FormatRun(style: c.style, messages: [], reply: c.expected, passed: true)
        #expect(FormatCase.score(input: c.input, expected: c.expected, output: c.expected, style: c.style, run: run) == nil, "\(c.id)")
        if style == AppFormatStyle.builtIn[0] { #expect(Pipeline.chatRules(c.input, keep: c.keep ?? []) == c.expected, "\(c.id)") }
        // Under the threshold nothing changes.
        if let min = style.minWords, c.input.split(whereSeparator: \.isWhitespace).count <= min {
            #expect(c.input == c.expected, "\(c.id)")
        }
    }
}

@Test func benchCasesLoad() throws {
    let line = #"{"id": "f-x", "style": "email", "input": "Hi.", "expected": "Hi.", "keep": ["Hi"]}"#
    let c = try FormatCase.load(jsonl: line + "\n\n")
    #expect(c.count == 1 && c[0].style == .email && c[0].keep == ["Hi"] && c[0].formatStyle == AppFormatStyle.builtIn[1])
    // A case's prompt replaces the style's; {default} stands for the default prompt. An unknown style needs a prompt.
    let edited = try FormatCase.load(jsonl: #"{"id": "f-y", "style": "email", "input": "a", "expected": "a", "prompt": "{default}\nUse Dec."}"#)
    #expect(edited[0].formatStyle?.prompt == AppFormatStyle.builtIn[1].prompt + "\nUse Dec." && edited[0].formatStyle?.name == "Email")
    let own = try FormatCase.load(jsonl: #"{"id": "f-z", "style": "quiet", "input": "a", "expected": "a", "prompt": "No capitals."}"#)
    #expect(own[0].formatStyle == AppFormatStyle(id: AppFormat(rawValue: "quiet"), name: "quiet", prompt: "No capitals."))
    #expect(try FormatCase.load(jsonl: #"{"id": "f-w", "style": "quiet", "input": "a", "expected": "a"}"#)[0].formatStyle == nil)
}

@Test func theFormatModelLoadsOnlyWithFormatOn() {
    let d = UserDefaults(suiteName: "format-model-\(UUID())")!
    d.set("a", forKey: "mlxCleanupModel"); d.set("a", forKey: "mlxEditModel")
    d.set(ModelSettings.e4b, forKey: ModelSettings.formatModelKey)
    #expect(ModelSettings.selection(d).formatModel == nil && ModelSettings.selection(d).mlxModels == ["a"])
    d.set(true, forKey: AppFormat.key)
    #expect(ModelSettings.selection(d).formatModel == ModelSettings.e4b && ModelSettings.selection(d).mlxModels == ["a", ModelSettings.e4b])
    d.set("", forKey: ModelSettings.formatModelKey)
    #expect(ModelSettings.selection(d).formatModel == nil && ModelSettings.selection(d).formatAdapter == nil)
}

// #170: unset, the format step uses the format fine-tune, swapped in on the cleanup model: nothing more to load.
@Test func theFormatFineTuneIsTheDefaultFormatModel() {
    let d = UserDefaults(suiteName: "format-adapter-\(UUID())")!
    d.set("a", forKey: "mlxCleanupModel"); d.set("a", forKey: "mlxEditModel")
    #expect(ModelSettings.selection(d).formatAdapter == nil)
    d.set(true, forKey: AppFormat.key)
    let s = ModelSettings.selection(d)
    #expect(s.formatAdapter == ModelSettings.formatFineTune && s.formatModel == nil && s.mlxModels == ["a"])
    d.set(ModelSettings.e4b, forKey: ModelSettings.formatModelKey)
    #expect(ModelSettings.selection(d).formatAdapter == nil)
}

// #216: format1, saved by the picker before format2, doesn't fit v9's 22 layers: it reads as the current fine-tune.
@Test func aSavedFormat1ReadsAsTheFormatFineTune() {
    let d = UserDefaults(suiteName: "format1-\(UUID())")!
    d.set(true, forKey: AppFormat.key)
    d.set("adapters/gemma-4-e2b-poptalk-format1", forKey: ModelSettings.formatModelKey)
    let s = ModelSettings.selection(d)
    #expect(s.formatAdapter == ModelSettings.formatFineTune && s.formatModel == nil)
}

/// The held-out format set (training/format_data.py, Claude-written, never trained on) is consistent the same way, and
/// shares no input with the bench cases. Every case runs the model in the bench: no shipped Chat, and shipped Email and
/// Prompt only over their threshold.
@Test func formatHeldOutCasesAreConsistent() throws {
    let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../bench")
    let held = try FormatCase.load(jsonl: String(contentsOf: dir.appendingPathComponent("format-heldout.jsonl"), encoding: .utf8))
    let bench = Set(try FormatCase.load(jsonl: String(contentsOf: dir.appendingPathComponent("format-cases.jsonl"), encoding: .utf8)).map(\.input))
    #expect(held.count >= 40 && Set(held.map(\.id)).count == held.count)
    #expect(held.contains { $0.prompt != nil && !($0.formatStyle?.isBuiltIn ?? true) })  // own styles
    #expect(held.contains { $0.prompt != nil && $0.formatStyle?.isBuiltIn == true })  // edited built-ins
    for c in held {
        let style = try #require(c.formatStyle, "\(c.id)")
        #expect(!bench.contains(c.input), "\(c.id)")
        #expect(Pipeline.formatKeepsWords(c.input, c.expected, style: c.style), "\(c.id)")
        let run = FormatRun(style: c.style, messages: [], reply: c.expected, passed: true)
        #expect(FormatCase.score(input: c.input, expected: c.expected, output: c.expected, style: c.style, run: run) == nil, "\(c.id)")
        let min = try #require(style.minWords, "\(c.id): shipped Chat runs no model")
        #expect(c.input.split(whereSeparator: \.isWhitespace).count > min, "\(c.id)")
    }
}

// #182 step 7: cleanup and the format call share one time budget.
@Test func theFormatCallGetsWhatTheBudgetHasLeft() async {
    final class Timeouts: @unchecked Sendable { var seen: [TimeInterval] = [] }
    func run(cleanupTimeout: TimeInterval) async -> (PipelineResult, [TimeInterval]) {
        let t = Timeouts()
        var p = Pipeline(complete: { _, _, _, _ in longEmail },
                         vocabulary: VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
                         cleanupModel: "small", editModel: "big", cleanupTimeout: cleanupTimeout)
        p.formatComplete = { _, _, _, timeout in t.seen.append(timeout); return formattedEmail }
        return (await p.run(dictate(longEmail.lowercased(), .email)), t.seen)
    }
    let words = Double(longEmail.split(separator: " ").count)
    // Plenty left: the call's own timeout.
    let (_, usual) = await run(cleanupTimeout: 4)
    #expect(usual.count == 1 && abs(usual[0] - (Pipeline.formatTimeout + 0.03 * words)) < 0.01)
    // Less left than its own timeout: what is left.
    let (_, tight) = await run(cleanupTimeout: 0)
    #expect(tight.count == 1 && tight[0] <= 0.05 * words && tight[0] >= Pipeline.formatFloor)
    // Under the floor: no call, the cleaned text goes in unformatted, and the trace says why.
    let (res, none) = await run(cleanupTimeout: -60)
    #expect(none.isEmpty)
    #expect(res.outcome == .insert(longEmail, label: "Dictated"))
    #expect(res.trace.first { $0.name == "format" } == StageRecord("format", fired: false, note: "budget"))
}

// #170: the format fine-tune swaps in place of the cleanup fine-tune's LoRA weights (`MLXProvider.AdapterSwap`), so it
// needs the same base and shape; with another it would run as the base (LoRA off). The spoken-instruction and edit-steps adapters too.
@Test func theSwappedFineTunesAreShapedLikeTheCleanupFineTune() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../..")
    func config(_ id: String) throws -> [String: Any] {
        let (_, dir) = try #require(ModelSettings.adapter(id, roots: [root]), "\(id) missing")
        return try #require(JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("adapter_config.json"))) as? [String: Any])
    }
    let a = try config(ModelSettings.fineTune)
    for id in [ModelSettings.formatFineTune, ModelSettings.instructionFineTune, ModelSettings.stepsFineTune] {
        let b = try config(id)
        for key in ["model", "fine_tune_type", "num_layers"] { #expect("\(a[key] ?? "")" == "\(b[key] ?? "")", "\(id) \(key)") }
        let (pa, pb) = (try #require(a["lora_parameters"] as? [String: Any]), try #require(b["lora_parameters"] as? [String: Any]))
        for key in ["rank", "scale", "keys"] { #expect("\(pa[key] ?? "")" == "\(pb[key] ?? "")", "\(id) \(key)") }
    }
}
