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
        "Are we on for lunch question mark",             // layout said, not executed
        "Book it for Tuesday. Scratch that. Book it for Friday.",  // cancel, executed
        "Never mind, I found it.",                       // cancel said, not executed
        "Meet at three, no, four.",                      // correction said
        "The report is done.",
    ])
    #expect(c.dictations == 7)
    #expect(c.withPhrase == [.layout: 3, .cancel: 2, .correction: 1])
    #expect(c.executed == [.layout: 1, .cancel: 1])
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
    #expect(acts("Are we on for lunch question mark") == ["?question"])
    #expect(acts("Book it for Tuesday. Scratch that. Book it for Friday.") == ["cancel"])
    #expect(acts("Never mind, I found it.") == ["?cancel"])
    #expect(acts("It will take 6 days, no, months.") == ["?correction"])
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

// Step 3, shadow: candidate phrases get a yes/no score; nothing acts on it.

private final class Asked: @unchecked Sendable { var prompts: [String] = [] }

@Test func spanScoreAsksAboutEachCandidateAndChangesNothing() async {
    func run(_ said: String, score: Double?) async -> (PipelineResult, [String]) {
        let asked = Asked()
        var p = Pipeline(complete: { _, m, _, _ in m.last!.content.contains("lunch") ? "Are we on for lunch question mark" : "x" },
                         vocabulary: VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
                         cleanupModel: "s", editModel: "b")
        if let score { p.spanScore = { _, m in asked.prompts.append(m.last!.content); return score } }
        return (await p.run(Request(transcript: said, selection: nil, context: ScreenSnapshot())), asked.prompts)
    }
    let said = "Are we on for lunch question mark"
    let (off, _) = await run(said, score: nil)
    let (on, prompts) = await run(said, score: 3.25)
    #expect(prompts == ["<said>Are we on for lunch «question mark»</said>\nIs the phrase between « and » a command to the dictation tool?"])
    #expect(on.outcome == off.outcome && !off.trace.contains { $0.name == "spanScore" })
    #expect(on.trace.first { $0.name == "spanScore" } == StageRecord("spanScore", fired: true, note: "question:3.2"))
    #expect((await run(said, score: -4)).0.trace.first { $0.name == "spanScore" } == StageRecord("spanScore", fired: false, note: "question:-4.0"))
    // Executed commands, correction cues and plain dictation are not asked about.
    for plain in ["Thanks for the review, new line, Bob", "Meet at three, no, four.", "The report is done."] {
        let (r, asked) = await run(plain, score: 9)
        #expect(asked.isEmpty && !r.trace.contains { $0.name == "spanScore" }, "\(plain)")
    }
    #expect((await run("quote one unquote two never mind three period four question mark five full stop", score: 1)).1.count == 4)
}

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
            // The prepass leaves the row as it is, and the first place the phrase is said is a candidate (the one scored).
            let h = Pipeline.understand(r.text)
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
