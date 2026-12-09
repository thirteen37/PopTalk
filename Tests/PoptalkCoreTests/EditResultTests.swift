import Foundation
import Testing
@testable import PoptalkCore

@Test func parsesJSONWrappedInProseAndFences() throws {
    let raw = "Sure!\n```json\n{\"action\":\"correct\",\"text\":\"Todoist\",\"vocabulary\":{\"text\":\"Todoist\",\"aliases\":[\"todo list\"]},\"remember\":false}\n```"
    let r = try EditResult.parse(raw)
    #expect(r == EditResult(action: .correct, text: "Todoist",
                            vocabulary: VocabTerm(text: "Todoist", aliases: ["todo list"]), remember: false))
}

@Test func parsesBracesInsideStrings() throws {
    let r = try EditResult.parse(#"{"action":"edit","text":"use {x} here","vocabulary":null,"remember":false}"#)
    #expect(r.text == "use {x} here")
}

// Without a JSON schema, models fence the JSON and drop keys that look optional.
@Test func parsesFencedEditResultMissingOptionalKeys() throws {
    let r = try EditResult.parse("```json\n{\n  \"action\": \"edit\",\n  \"text\": \"Could you send the deck?\"\n}\n```")
    #expect(r == EditResult(action: .edit, text: "Could you send the deck?"))
}

@Test func rejectsNonJSON() {
    #expect(throws: (any Error).self) { try EditResult.parse("Todoist") }
}
