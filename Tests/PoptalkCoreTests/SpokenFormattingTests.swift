import Foundation
import Testing
@testable import PoptalkCore

// #48: spoken formatting commands, applied in code before the cleanup model.
private let f = Pipeline.spokenFormatting

@Test func quoteUnquoteBecomesCurlyQuotes() {
    #expect(f("I wanted to replace text and I said quote replace this with unquote and it was just put verbatim")
        == "I wanted to replace text and I said “replace this with” and it was just put verbatim")
    // Parakeet punctuates around the commands; the commas belong to the commands, not the quote.
    #expect(f("I said, quote, replace this with, unquote, and it was just put verbatim.")
        == "I said, “replace this with”, and it was just put verbatim.")
    #expect(f("Quote hello world end quote is the classic first program.") == "“hello world” is the classic first program.")
    #expect(f("she said quote yes unquote then quote no unquote") == "she said “yes” then “no”")
}

@Test func loneQuoteStaysLiteral() {
    #expect(f("the final quote from the printer") == "the final quote from the printer")
    #expect(f("Can you send me a quote by Friday?") == "Can you send me a quote by Friday?")
    #expect(f("end quote") == "end quote")
}

// #69: "quote and unquote" names the words; a body that is only a conjunction is a mention, not a command.
@Test func mentionedQuoteWordsStayLiteral() {
    #expect(f("one of my dictations had quote and unquote, but it got mangled")
        == "one of my dictations had quote and unquote, but it got mangled")
    #expect(f("I said the words quote and unquote.") == "I said the words quote and unquote.")
    #expect(f("Say quote, or end quote, to close it.") == "Say quote, or end quote, to close it.")
    #expect(f("Quote and unquote work, so quote hi unquote becomes curly.")
        == "Quote and unquote work, so “hi” becomes curly.")
    #expect(f("type open paren and close paren") == "type open paren and close paren")
    // A real body that happens to start or end with a conjunction is still a command.
    #expect(f("she said quote and then he left unquote") == "she said “and then he left”")
}

@Test func parensBecomeBrackets() {
    #expect(f("the deadline open paren tentative close paren is Friday") == "the deadline (tentative) is Friday")
    #expect(f("Ship it, open parenthesis, finally, close parenthesis.") == "Ship it, (finally).")
    #expect(f("open the paren file") == "open the paren file")
}

// Rule: "new line" / "new paragraph" is a command only as its own punctuation-delimited unit:
// right after the start, a newline or . ! ? , ; : and right before the end or one of those marks.
// The marks after it are dropped and the next letter is capitalized. Anything else is the noun.
@Test func lineBreaksAsStandaloneUnits() {
    #expect(f("Hi team. New paragraph. The build is green.") == "Hi team.\n\nThe build is green.")
    #expect(f("Thanks for the update, new line, Bob") == "Thanks for the update,\nBob")
    #expect(f("First point. New line. New line. Second point.") == "First point.\n\nSecond point.")
    #expect(f("New paragraph. Hello.") == "\n\nHello.")
    #expect(f("See you soon. New line") == "See you soon.\n")
    #expect(f("hi team, new paragraph, the build is green") == "hi team,\n\nThe build is green")
}

@Test func lineBreakNounsStayLiteral() {
    #expect(f("draw a new line on the chart") == "draw a new line on the chart")
    #expect(f("start a new paragraph in the doc") == "start a new paragraph in the doc")
    #expect(f("New line charts are better.") == "New line charts are better.")
    #expect(f("Add the new lines, then save.") == "Add the new lines, then save.")
    #expect(f("hi team new paragraph the build is green") == "hi team new paragraph the build is green")
}

// #181: a spoken end mark as its own delimited unit (the "new line" rule) after a word replaces the punctuation
// before it; the next letter is capitalized. Undelimited, or with no word before it, it is the noun.
// #182: `spokenMarks` does it now, from the command table; the same expectations, through both steps.
@Test func endMarksAsStandaloneUnits() {
    func f(_ s: String) -> String { Pipeline.spokenMarks(Pipeline.spokenFormatting(s)) }
    #expect(f("Are we still on for lunch, question mark") == "Are we still on for lunch?")
    #expect(f("Are we still on for lunch, question mark.") == "Are we still on for lunch?")
    #expect(f("We shipped it. Exclamation mark.") == "We shipped it!")
    #expect(f("We shipped it, exclamation point") == "We shipped it!")
    #expect(f("That is the plan, period, nothing else changes.") == "That is the plan. Nothing else changes.")
    #expect(f("Send it today, full stop. Then call me.") == "Send it today. Then call me.")
    #expect(f("Can you join, question mark, we start at noon.") == "Can you join? We start at noon.")
    #expect(f("Is it ready, question mark, new line, Bob") == "Is it ready?\nBob")
    #expect(f("Is it ready, question mark\nThanks") == "Is it ready?\nThanks")
}

@Test func endMarkNounsStayLiteral() {
    func f(_ s: String) -> String { Pipeline.spokenMarks(Pipeline.spokenFormatting(s)) }
    for s in ["it failed to add question mark punctuation", "put a question mark after it",
              "the period ended", "Question mark", "question mark.", "Period.",
              "Over the last period, sales grew.", "I came to a full stop at the light.",
              "Add an exclamation point, please."] {
        #expect(f(s) == s, "\(s)")
    }
}

private func dictate(_ transcript: String, reply: @escaping @Sendable ([ChatMessage]) -> String) async -> Outcome {
    let p = Pipeline(complete: { _, m, _, _ in reply(m) },
                     vocabulary: VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
                     cleanupModel: "s", editModel: "b")
    return await p.run(Request(transcript: transcript, selection: nil, context: ScreenSnapshot())).outcome
}

@Test func modelSeesFormattedTranscriptAndGuardsKeepIt() async {
    let said = "I said, quote, replace this with, unquote, and it was just put verbatim. New paragraph. Thanks"
    let formatted = "I said, “replace this with”, and it was just put verbatim.\n\nThanks"
    // The model is handed the formatted text; echoing it back passes the length, echo and drop guards.
    let echo = await dictate(said) { m in
        m.last!.content.components(separatedBy: "<transcript>")[1].components(separatedBy: "</transcript>")[0]
    }
    #expect(echo == .insert(formatted, label: "Dictated"))
    // Straight quotes from the model pass the guards and get the curly ones back (#75).
    let straight = "I said \"replace this with\" and it was just put verbatim.\n\nThanks."
    #expect(await dictate(said) { _ in straight } == .insert("I said “replace this with” and it was just put verbatim.\n\nThanks.", label: "Dictated"))
    // The raw fallback is formatted as well.
    #expect(await dictate(said) { _ in "" } == .insert(formatted, label: "Dictated (raw)"))
}

// #98: "scratch that" / "delete that" as its own delimited unit (the "new line" rule) drops the sentence before
// it with the command. With nothing before it to drop it stays literal (#85); undelimited it is dictation.
private let c = Pipeline.spokenCancel

@Test func cancelDropsThePreviousSentence() {
    #expect(c("Tell them the price is fixed. Scratch that. Ask them what budget they have.") == "Ask them what budget they have.")
    #expect(c("The demo is at ten. Bring the slides. Scratch that. Bring the handouts.") == "The demo is at ten. Bring the handouts.")
    #expect(c("Order the blue chairs. Delete that. Order the green ones.") == "Order the green ones.")
    #expect(c("we could rent a cabin, scratch that, let's look at hotels in town") == "Let's look at hotels in town")
    #expect(c("Can you call the plumber? Scratch that! I'll call him myself.") == "I'll call him myself.")
    #expect(c("The meeting is at noon. Lunch is on me. Scratch that.") == "The meeting is at noon.")
    #expect(c("Hi team,\n\nThe build is red. Scratch that. The build is green.") == "Hi team,\n\nThe build is green.")
    #expect(c("Call at one. Scratch that. Call at two. Scratch that. Call at three.") == "Call at three.")
    #expect(c("Scratch that. Ship it Monday. Scratch that. Ship it Friday.") == "Scratch that. Ship it Friday.")
    // A lead-in "actually" / "wait" / "no" belongs to the command, not the sentence it cancels.
    #expect(c("We could rent a cabin. Actually, scratch that. Let's look at hotels.") == "Let's look at hotels.")
    #expect(c("Paint it red. Wait, scratch that. Paint it blue.") == "Paint it blue.")
    #expect(c("Paint it red, no, delete that, paint it blue") == "Paint it blue")
    // Everything was cancelled.
    #expect(c("The price is fixed. Scratch that.") == "")
}

@Test func cancelLookAlikesStayLiteral() {
    for s in ["Scratch that.", "scratch that", "Delete that", "Scratch that. Make it blue.",
              "I'll scratch that idea off the list.", "Scratch that off the list.",
              "we could rent a cabin by the lake scratch that let's look at hotels in town",
              "Please delete that file. Then restart the server.", "Did you delete that?",
              "I asked them to scratch that."] {
        #expect(c(s) == s, "\(s)")
    }
}

@Test func cancelRunsBeforeTheModelAndInTheRawFallback() async {
    let said = "Tell them the price is fixed. Scratch that. Ask them what budget they have."
    let left = "Ask them what budget they have."
    let echo = await dictate(said) { m in
        m.last!.content.components(separatedBy: "<transcript>")[1].components(separatedBy: "</transcript>")[0]
    }
    #expect(echo == .insert(left, label: "Dictated"))
    #expect(await dictate(said) { _ in "" } == .insert(left, label: "Dictated (raw)"))
    // A fully cancelled dictation inserts nothing and never calls the model.
    #expect(await dictate("The price is fixed. Scratch that.") { _ in Issue.record("model called"); return "x" } == .nothing)
}
