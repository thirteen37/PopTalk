import Foundation
import Testing
@testable import PoptalkCore

@Test(arguments: [
    ("The address is https colon slash slash example dot com slash docs.", "The address is https://example.com/docs."),
    ("Open HTTPS colon, slash, slash example.com slash docs slash.", "Open https://example.com/docs/."),
    ("It's at http colon forward slash forward slash localhost colon 8080 slash health", "It's at http://localhost:8080/health"),
    ("Go to file colon slash slash slash tmp slash notes.", "Go to file:///tmp/notes."),
    ("Links start with https colon slash slash.", "Links start with https://."),
    ("Look in C colon slash Users slash Bo.", "Look in C:/Users/Bo."),
    ("The schedule is at riverfest dot org slash schedule.", "The schedule is at riverfest.org/schedule."),
    ("The schedule is at riverfest.org slash schedule, I think.", "The schedule is at riverfest.org/schedule, I think."),
    ("The log is in slash var slash log slash kiln.", "The log is in /var/log/kiln."),
    ("It lives in src slash lib slash main.swift now", "It lives in src/lib/main.swift now"),
    ("Bring tea and slash or coffee.", "Bring tea and/or coffee."),
    ("Ask what he slash she wants.", "Ask what he/she wants."),
    ("Use docs slash api for that.", "Use docs/api for that."),
    ("Bring a pen slash pencil.", "Bring a pen/pencil."),
    ("Then type slash help in the box.", "Then type /help in the box."),
    ("Note colon buy milk.", "Note: buy milk."),
    ("Here is the list, colon, tea and rice.", "Here is the list: tea and rice."),
    ("These are the things we need colon", "These are the things we need:"),
    ("Write it like this colon first the date.", "Write it like this: first the date."),
    ("Set the ratio to 3 colon 2.", "Set the ratio to 3:2."),
])
func spokenSymbolsAreWrittenWhereClear(_ said: String, _ want: String) {
    #expect(Pipeline.spokenSymbols(said) == want)
    #expect(Pipeline.dictationPrepass(said) == want)
}

@Test(arguments: [
    "PopTalk didn't handle my punctuation correctly recently: colon slash.",
    "Type colon slash to show the sad face.", "The separator is colon slash.", "Add a colon, slash, and then the name.",
    "He wrote colon slash after the message.", "We slash prices every January.", "They slash prices and slash costs.",
    "Put a slash then slash again.", "The colon is part of the gut.", "Companies slash prices in May.", "They want to slash the budget.", "Add colon after the name.", "She had colon cancer.",
    "Colon goes here.", "The bus leaves at seven colon 40.", "The bus leaves at seven colon five.", "Type slash to open the menu.", "Email billing at thistlelabs dot dev.",
    "There's a slash and another slash here.",
])
func unclearSymbolNamesStayWords(_ said: String) {
    #expect(Pipeline.spokenSymbols(said) == said)
}

private func edit(_ said: String, over selection: String) async -> PipelineResult {
    let p = Pipeline(complete: { _, _, _, _ in throw URLError(.timedOut) },
                     vocabulary: VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
                     cleanupModel: "s", editModel: "b")
    return await p.run(Request(transcript: said, selection: selection, context: ScreenSnapshot()))
}

// No model answers here: each is done in code.
@Test(arguments: [
    ("change dash to slash", "The red-blue scarf is mine.", "The red/blue scarf is mine."),
    ("Change the dash to a slash.", "The red-blue scarf is mine.", "The red/blue scarf is mine."),
    ("change slash to forward slash", "Use red slash blue.", "Use red / blue."),
    ("change slash to colon", "Meet at 3/30.", "Meet at 3:30."),
    ("change then to colon", "Bring then milk and eggs.", "Bring: milk and eggs."),
    ("change at to colon slash slash", "It is https at example.com today.", "It is https://example.com today."),
    ("change guides to docs slash api", "Look under guides first.", "Look under docs/api first."),
    ("change list to list colon tea", "The list is short.", "The list: tea is short."),
    ("change site to https colon slash slash example dot com", "The site is up.", "The https://example.com is up."),
    ("replace this with slash", "-", "/"),
    ("change cut to we slash prices", "In May cut again.", "In May we slash prices again."),
    ("literally slash", "-", "slash"),
])
func editsWriteSymbols(_ said: String, _ selection: String, _ want: String) async {
    guard case .replaceSelection(let text, _) = await edit(said, over: selection).outcome else { Issue.record("\(said): not replaced"); return }
    #expect(text == want, "\(said)")
}

@Test func spokenSymbolsTurnsOff() {
    let said = "It's at riverfest dot org slash schedule."
    #expect(Pipeline.dictationPrepass(said, off: ["spokenSymbols"]) == said)
}
