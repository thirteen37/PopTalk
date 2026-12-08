import Foundation
import Testing
@testable import PoptalkCore

// #182: one table of spoken commands and cues.

@Test func saidFindsWholePhrasesLongestFirst() {
    #expect(Commands.said(in: "Thanks, New  Line, Bob").map(\.phrase) == ["new line"])
    #expect(Commands.said(in: "the newline character and a period piece").map(\.phrase) == ["period"])
    #expect(Commands.said(in: "Tuesday, or rather Thursday. Never mind.").map(\.phrase) == ["or rather", "never mind"])
    #expect(Commands.said(in: "open parenthesis see below close paren").map(\.act) == [.parenOpen, .parenClose])
    #expect(Commands.said(in: "I know nothing about it").isEmpty)
}

@Test func censusCountsTranscriptsNotText() {
    let c = Commands.census([
        "Thanks for the review, new line, Bob",          // layout, executed
        "Draw a new line on the chart.",                 // layout said, not executed
        "Are we on for lunch question mark",             // layout, executed (step 3b)
        "Book it for Tuesday. Scratch that. Book it for Friday.",  // cancel, executed
        "Never mind, I found it.",                       // cancel said, not executed
        "Meet at three, no, four.",                      // correction said
        "The report is done.",
    ])
    #expect(c.dictations == 7)
    #expect(c.withPhrase == [.layout: 3, .cancel: 2, .correction: 1])
    #expect(c.executed == [.layout: 2, .cancel: 1])
    #expect(c.perPhrase == ["new line": 2, "question mark": 1, "scratch that": 1, "never mind": 1, "no": 1])
}

// Step 1: the prepass with its commands tagged; the text is the prepass's own.

private func acts(_ s: String) -> [String] {
    Pipeline.understand(s).tags.map { ($0.executed ? "" : "?") + $0.act.rawValue }
}

@Test func understandTagsExecutedCommandsAndCandidates() {
    #expect(acts("Thanks for the review, new line, Bob") == ["line"])
    #expect(acts("Hi team, new paragraph, the build is green.") == ["paragraph"])
    #expect(acts("She said quote see you soon unquote and left") == ["quoteOpen", "quoteClose"])
    #expect(acts("Draw a new line on the chart.") == ["?line"])
    #expect(acts("Is it open on Mondays question mark I want a cake") == ["?question"])
    #expect(acts("Are we on for lunch question mark").isEmpty)
    #expect(acts("Book it for Tuesday. Scratch that. Book it for Friday.") == ["cancel"])
    #expect(acts("Never mind, I found it.") == ["?cancel"])
    #expect(acts("It will take 6 days, no, months.") == ["correction"])  // step 8 executes it
    #expect(acts("Book it for Tuesday, no, Friday.") == ["?correction"])
    #expect(acts("The report is done.").isEmpty)
    let h = Pipeline.understand("Thanks for the review, new line, Bob")
    #expect(h.text == "Thanks for the review,\nBob" && h.tags[0].range.map { String(h.text[$0]) } == "\n")
}

/// The table says what the executors do, until step 3 makes them read it.
@Test func tableMatchesTheExecutors() throws {
    for c in Commands.table where c.executed {
        let (said, want): (String, String) = switch c.act {
        case .line: ("Thanks, \(c.phrase), Bob", "Thanks,\nBob")
        case .paragraph: ("Thanks, \(c.phrase), Bob", "Thanks,\n\nBob")
        case .quoteOpen: ("she said \(c.phrase) see you soon unquote", "she said “see you soon”")
        case .quoteClose: ("she said quote see you soon \(c.phrase)", "she said “see you soon”")
        case .parenOpen: ("the plan \(c.phrase) see below close paren", "the plan (see below)")
        case .parenClose: ("the plan open paren see below \(c.phrase)", "the plan (see below)")
        case .cancel: ("Book it for Tuesday. \(c.phrase). Book it for Friday.", "Book it for Friday.")
        case .question: ("Is the gate open, \(c.phrase)", "Is the gate open?")
        case .exclamation: ("The gate is open, \(c.phrase)", "The gate is open!")
        case .period: ("The gate is open, \(c.phrase)", "The gate is open.")
        default: ("", "unexpected")
        }
        #expect(Pipeline.dictationPrepass(said) == want, "\(c.phrase)")
    }
    for c in Commands.table where !c.executed && c.kind != .correction {
        let said = "The garden gate, \(c.phrase), is open."
        #expect(Pipeline.dictationPrepass(said) == said, "\(c.phrase)")
    }
    let trained = try Regex("(?i)^(?:" + Pipeline.correctionCues + ")$")
    for c in Commands.table where c.kind == .correction {
        #expect((c.phrase.wholeMatch(of: trained) != nil) == c.trained, "\(c.phrase)")
    }
}

/// Over every transcript in the bench, the held-out set and the fidelity pairs: the text is the prepass's, byte for
/// byte, and each tag sits on what it names.
@Test func understandRendersThePrepassOverTheCorpora() throws {
    struct Line: Decodable { var transcript: String? }
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../..").standardized
    var n = 0
    for file in ["bench/cases.jsonl", "training/heldout.jsonl", "training/fidelity_pairs.jsonl", "training/fidelity_pairs_heldout.jsonl"] {
        let text = try String(contentsOf: repo.appendingPathComponent(file), encoding: .utf8)
        for line in text.split(separator: "\n") {
            guard let said = try JSONDecoder().decode(Line.self, from: Data(line.utf8)).transcript else { continue }
            n += 1
            for level in [CleanupLevel.clean, .verbatim] {
                let h = Pipeline.understand(said, cleanup: level)
                #expect(h.text == Pipeline.dictationPrepass(said, cleanup: level))
                var last = h.text.startIndex
                for t in h.tags {
                    guard let r = t.range else { #expect(t.executed); continue }
                    #expect(r.lowerBound >= last, "tags overlap: \(file)")
                    last = r.upperBound
                    let on = h.text[r]
                    if t.executed { #expect(on.allSatisfy { "\n“”()".contains($0) }) }
                    else { #expect(Commands.said(in: String(on)).map(\.act) == [t.act]) }
                }
            }
        }
    }
    #expect(n > 400)
}

// Step 3b: the layout commands the cue reads as commands are executed; the rest stay words.

@Test(arguments: [
    ("Are we still on for the hike on Sunday, question mark", "Are we still on for the hike on Sunday?"),
    ("Did the plumber say when he can come back question mark", "Did the plumber say when he can come back?"),
    ("Is it open, question mark, because I need to order a cake.", "Is it open? Because I need to order a cake."),
    ("Is it open question mark. i want to order a cake.", "Is it open? I want to order a cake."),
    ("That is fantastic news exclamation mark", "That is fantastic news!"),
    ("What a great goal exclamation point Sam scored from there", "What a great goal! Sam scored from there"),
    ("The parcel arrived, period. I will open it tonight", "The parcel arrived. I will open it tonight"),
    ("Please water the plants, full stop", "Please water the plants."),
    ("Thanks for the quick review new line Bob", "Thanks for the quick review\nBob"),
    ("That covers the budget. New paragraph next is the schedule", "That covers the budget.\n\nNext is the schedule"),
    // Unclear or a mention: words, as before.
    ("Is the bakery open on Mondays question mark I want to order a cake.", "Is the bakery open on Mondays question mark I want to order a cake."),
    ("Put a question mark after the second heading.", "Put a question mark after the second heading."),
    ("There is still a big question mark over the venue.", "There is still a big question mark over the venue."),
    ("We have maths in third period", "We have maths in third period"),
    ("The parcel arrived this morning period I will open it", "The parcel arrived this morning period I will open it"),
    ("The shop has a new line of winter coats.", "The shop has a new line of winter coats."),
    ("Hi team new paragraph the build is green", "Hi team new paragraph the build is green"),
    ("Question mark", "Question mark"),
    // Cancels are never executed from a cue.
    ("Let's meet at the station, never mind, let's meet at the cafe", "Let's meet at the station, never mind, let's meet at the cafe"),
])
func spokenMarksExecutesWhatReadsAsACommand(said: String, want: String) {
    #expect(Pipeline.spokenMarks(said) == want)
    #expect(Pipeline.dictationPrepass(said) == want)
}

@Test func commandCueIsTracedAndTheStepTurnsOff() async {
    func run(_ said: String, off: Set<String> = []) async -> (sent: String, trace: [StageRecord]) {
        let sent = Asked()
        var features = DictationFeatures()
        features.guardsOff = off
        let p = Pipeline(complete: { _, m, _, _ in sent.prompts.append(m.last!.content); return "x" },
                         vocabulary: VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
                         cleanupModel: "s", editModel: "b", features: features)
        let r = await p.run(Request(transcript: said, selection: nil, context: ScreenSnapshot()))
        return (sent.prompts.last ?? "", r.trace)
    }
    let said = "Are we on for lunch on Sunday question mark"
    let on = await run(said)
    #expect(on.sent.contains("<transcript>Are we on for lunch on Sunday?</transcript>"))
    #expect(on.trace.first { $0.name == "commandCue" } == StageRecord("commandCue", fired: true, note: "question:command"))
    #expect(on.trace.first { $0.name == "spokenMarks" }?.fired == true)
    let off = await run(said, off: ["spokenMarks"])
    #expect(off.sent.contains("<transcript>Are we on for lunch on Sunday question mark</transcript>"))
    #expect(off.trace.first { $0.name == "commandCue" }?.note == "question:command")
    #expect((await run("Put a question mark after it and draw a new line under it.")).trace.first { $0.name == "commandCue" }
            == StageRecord("commandCue", fired: false, note: "question:mention,line:mention"))
    #expect(!(await run("The report is done and ready to send.")).trace.contains { $0.name == "commandCue" })
}

private final class Asked: @unchecked Sendable { var prompts: [String] = [] }

/// The invented span pairs: every row's phrase is a table phrase and a candidate in its text.
@Test func spanPairsAreWellFormed() throws {
    struct Row: Decodable { var id, text, phrase: String; var command: Bool }
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../..").standardized
    var ids: Set<String> = []
    for file in ["training/span_pairs.jsonl", "training/span_pairs_heldout.jsonl"] {
        let rows = try String(contentsOf: repo.appendingPathComponent(file), encoding: .utf8).split(separator: "\n")
            .map { try JSONDecoder().decode(Row.self, from: Data($0.utf8)) }
        #expect(rows.count >= 40 && rows.filter(\.command).count * 5 >= rows.count * 2, "\(file)")
        for r in rows {
            #expect(ids.insert(r.id).inserted, "\(r.id)")
            #expect(Commands.table.contains { $0.phrase == r.phrase.lowercased() && $0.kind != .correction }, "\(r.id)")
            // Without `spokenMarks` the prepass leaves the row as it is, and the first place the phrase is said is a candidate (the one scored).
            let h = Pipeline.understand(r.text, off: ["spokenMarks"])
            #expect(h.text == r.text, "\(r.id)")
            #expect(Pipeline.spanCandidates(h).contains { $0.range == r.text.range(of: r.phrase, options: .caseInsensitive) }, "\(r.id)")
        }
    }
}

// Step 3: command or mention from the words around the phrase.

@Test func cueReadsTheWordsAroundThePhrase() {
    func cue(_ text: String, _ phrase: String) -> Commands.Cue {
        Commands.cue(in: text, at: text.range(of: phrase)!, kind: Commands.table.first { $0.phrase == phrase }!.kind)
    }
    #expect(cue("Are we on for lunch question mark", "question mark") == .command)
    #expect(cue("Did he call back, question mark, because I need to know", "question mark") == .command)
    #expect(cue("Thanks for the quick review new line Bob", "new line") == .command)
    #expect(cue("Put a question mark after the heading.", "question mark") == .mention)
    #expect(cue("There is a big question mark over the venue.", "question mark") == .mention)
    #expect(cue("You forgot to close paren on the last line.", "close paren") == .mention)
    #expect(cue("Please don't delete that folder.", "delete that") == .mention)
    #expect(cue("never mind the mess, come in", "never mind") == .mention)
    #expect(cue("I'll bring the dessert delete that I'll bring the salad", "delete that") == .unclear)
    #expect(cue("Hi team new paragraph the build is green", "new paragraph") == .unclear)
    // A determiner two words back can't tell "the address" from "a big": read as a mention, so no command is invented.
    #expect(cue("Can you send me the address question mark", "question mark") == .mention)
}

@Test func spanQuestionsShowThePhraseAndWhatItWouldDo() {
    let text = "Are we on for lunch question mark thanks"
    let span = text.range(of: "question mark")!
    let purpose = Pipeline.spanQuestion("purpose", text: text, span: span, act: .question)
    #expect(purpose.messages[0].content.contains("did the speaker say \"question mark\" to put a \"?\", or as part of the sentence?"))
    #expect((purpose.yes, purpose.no) == ("A", "B"))
    #expect(Pipeline.spanQuestion("effect", text: text, span: span, act: .question).messages[0].content.contains("lunch «question mark» thanks"))
    #expect(Pipeline.spanQuestion("render", text: text, span: span, act: .question).messages[0].content
        .contains("A: Are we on for lunch? thanks\nB: Are we on for lunch question mark thanks"))
    let cancel = "Book it for Tuesday scratch that book it for Friday"
    #expect(Pipeline.spanQuestion("render", text: cancel, span: cancel.range(of: "scratch that")!, act: .cancel).messages[0].content
        .contains("A: Book it for Friday\nB: Book it"))
}

// Step 4, shadow: a cancel phrase the prepass leaves as words; the trace says how it reads and what the model did.
@Test func cancelPhrasesAreTracedNotExecuted() async {
    func run(_ said: String, reply: String) async -> [StageRecord] {
        let p = Pipeline(complete: { _, _, _, _ in reply },
                         vocabulary: VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
                         cleanupModel: "s", editModel: "b")
        return await p.run(Request(transcript: said, selection: nil, context: ScreenSnapshot())).trace
    }
    let said = "Let's meet at the station, never mind, let's meet at the cafe on Mill Street."
    let dropped = await run(said, reply: "Let's meet at the cafe on Mill Street.")
    #expect(dropped.first { $0.name == "commandCue" }?.note == "cancel:command")
    #expect(dropped.first { $0.name == "cancelShadow" } == StageRecord("cancelShadow", fired: true, note: "dropped"))
    let kept = await run("Never mind, I found the charger in my bag.", reply: "Never mind, I found the charger in my bag.")
    #expect(kept.first { $0.name == "commandCue" }?.note == "cancel:mention")
    #expect(kept.first { $0.name == "cancelShadow" } == StageRecord("cancelShadow", fired: false, note: "kept"))
    // An executed cancel and a plain dictation have no shadow record.
    #expect(!(await run("Book it for Tuesday. Scratch that. Book it for Friday.", reply: "Book it for Friday.")).contains { $0.name == "cancelShadow" })
    #expect(!(await run("The report is done and ready.", reply: "The report is done and ready.")).contains { $0.name == "cancelShadow" })
}

// Step 5, shadow: how an utterance over a selection reads without the edit model, new text or an instruction.
@Test func editIntentReadsNewTextOrAnInstruction() {
    for said in ["The kitchen will be cleaned on Thursday.", "parking is free after six", "we should revisit this after the holidays",
                 "Thanks again for hosting us last weekend.", "I'll bring the folding chairs and a cooler."] {
        #expect(Pipeline.editIntent(said) == .dictation, "\(said)")
    }
    for said in ["make this more formal", "can you bulletize this", "keep it short", "less wordy please", "translate to Japanese",
                 "Change Tuesday to Wednesday.", "Eight should be nine.", "add this at the end: see you Thursday", "fix the company name please",
                 "no, it's Chidi, spelled C-H-I-D-I", "This is Todoist, capital T-O-D-O-I-S-T", "the name is wrong, fix it",
                 "Please shorten the second paragraph.", "could you remove the last sentence"] {
        #expect(Pipeline.editIntent(said) == .instruction, "\(said)")
    }
    // Too short to tell a new title from a bare correction: the edit model still decides.
    for said in ["Quarterly Review", "whether", "Vendor Shortlist"] { #expect(Pipeline.editIntent(said) == .unclear, "\(said)") }
}

/// Over every edit case in the bench and the held-out set: none whose expected action is an instruction reads as new
/// text, which is the error step 5b could not undo (the instruction pasted over the selection).
@Test func editIntentNeverReadsABenchInstructionAsNewText() throws {
    struct Line: Decodable { var kind: String?, transcript: String?, expectAction: String? }
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../..").standardized
    var (instructions, caught) = (0, 0)
    for file in ["bench/cases.jsonl", "training/heldout.jsonl"] {
        for line in try String(contentsOf: repo.appendingPathComponent(file), encoding: .utf8).split(separator: "\n") {
            let c = try JSONDecoder().decode(Line.self, from: Data(line.utf8))
            guard c.kind == "edit", let said = c.transcript, let action = c.expectAction, action != "replace", action != "nothing" else { continue }
            instructions += 1
            let intent = Pipeline.editIntent(said)
            #expect(intent != .dictation, "\(said)")
            if intent == .instruction { caught += 1 }
        }
    }
    #expect(instructions > 50)
    #expect(caught * 10 >= instructions * 9)  // "unclear" for under a tenth
}

@Test func editTraceComparesTheIntentWithTheModelsAction() async {
    func run(_ said: String, reply: String) async -> StageRecord? {
        let p = Pipeline(complete: { _, _, _, _ in reply },
                         vocabulary: VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
                         cleanupModel: "s", editModel: "b")
        return await p.run(Request(transcript: said, selection: "The bakery closes early on Sundays.", context: ScreenSnapshot())).trace.first { $0.name == "targetShadow" }
    }
    #expect(await run("parking is free after six", reply: #"{"action":"replace","text":"Parking is free after six.","vocabulary":null,"remember":false}"#)
        == StageRecord("targetShadow", fired: true, note: "dictation:replace"))
    #expect(await run("make this more formal", reply: #"{"action":"edit","text":"The bakery closes early each Sunday.","vocabulary":null,"remember":false}"#)
        == StageRecord("targetShadow", fired: false, note: "instruction:edit"))
    // No record when a shortcut answered before the model.
    #expect(await run("literally hello", reply: "") == nil)
}
