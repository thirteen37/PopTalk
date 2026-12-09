import Foundation
import Testing
@testable import PoptalkCore

// #199: writing conventions as data. Rules, templates and the load checks.

private func rules(_ json: String) -> ConventionRuleSet { ConventionRuleSet.load(builtIn: Data("[]".utf8), user: Data(json.utf8)) }

@Test func builtInRulesAllPassTheLoadChecks() {
    let set = ConventionRuleSet.load()
    #expect(set.problems.isEmpty, "\(set.problems)")
    #expect(set.rules.count >= 20)
    #expect(set.rules.contains { $0.rule.id == "time.ampm" })
    #expect(set.rules.filter { $0.key == "unit.length" }.count >= 6)
    #expect(!set.rules.flatMap(\.forms).contains { ConventionRuleSet.slow($0.regex) })
}

@Test func templatesRenderGroupsFiltersAndOptionalParts() throws {
    let t = try ConventionTemplate("{h}{m?:} {ap|upper}M")
    #expect(t.render(["h": "6", "ap": "p"]) == "6 PM")
    #expect(t.render(["h": "6", "m": "30", "ap": "p"]) == "6:30 PM")
    #expect(try ConventionTemplate("{n} meter{n|s}").render(["n": "1"]) == "1 meter")
    #expect(try ConventionTemplate("{n} meter{n|s}").render(["n": "2.5"]) == "2.5 meters")
    #expect(try ConventionTemplate("{n|nocommas}").render(["n": "12,500"]) == "12500")
    #expect(try ConventionTemplate("{n|commas}").render(["n": "1234567.5"]) == "1,234,567.5")
    #expect(try ConventionTemplate("{d|ordinal}").render(["d": "1"]) == "1st")
    #expect(try ConventionTemplate("{d|ordinal}").render(["d": "12"]) == "12th")
    #expect(try ConventionTemplate("{d|ordinal}").render(["d": "23"]) == "23rd")
    #expect(try ConventionTemplate("{{{w|lower}}}").render(["w": "AB"]) == "{ab}")
    #expect(throws: ConventionTemplate.Problem.self) { try ConventionTemplate("{n|shout}") }
    #expect(throws: ConventionTemplate.Problem.self) { try ConventionTemplate("{n") }
}

@Test func aUserRuleThatPassesLoadsFirst() {
    let set = rules(#"""
    [{"id": "my.cheers", "name": "Cheers", "forms": [
      {"id": "short", "example": "thx", "match": "thx", "write": "thx"},
      {"id": "long", "example": "thanks", "match": "thanks", "write": "thanks"}]}]
    """#)
    #expect(set.problems.isEmpty)
    #expect(set.rules.first?.rule.id == "my.cheers" && set.rules.first?.user == true)
}

@Test func anExampleMatchingAnotherFormDisablesTheRule() {
    let set = rules(#"""
    [{"id": "bad", "name": "Bad", "forms": [
      {"id": "a", "example": "6 pm", "match": "(?<n>\\d+) ?pm", "write": "{n} pm"},
      {"id": "b", "example": "6pm", "match": "(?<n>\\d+)pm", "write": "{n}pm"}]}]
    """#)
    #expect(set.rules.isEmpty)
    #expect(set.problems.first?.id == "bad")
    #expect(set.problems.first?.message.contains("also matches form") == true)
}

@Test func aRenderingThatDoesNotRoundTripDisablesTheRule() {
    // "b" writes the number twice, so "a" can't read it back.
    let set = rules(#"""
    [{"id": "trip", "name": "Trip", "forms": [
      {"id": "a", "example": "5 apples", "match": "(?<n>\\d+) apples", "write": "{n} apples"},
      {"id": "b", "example": "5 apple-units", "match": "(?<n>\\d+) apple-units", "write": "{n}{n} apple-units"}]}]
    """#)
    #expect(set.rules.isEmpty)
    #expect(set.problems.first?.message.contains("round") == true)
}

@Test func aNonIdempotentWriteDisablesTheRule() {
    let set = rules(#"""
    [{"id": "grow", "name": "Grow", "forms": [
      {"id": "a", "example": "go", "match": "go+", "write": "goo"},
      {"id": "b", "example": "stop", "match": "stop", "write": "stop"}]}]
    """#)
    #expect(set.rules.isEmpty)
    #expect(set.problems.first?.message.contains("idempotent") == true || set.problems.first?.message.contains("example") == true)
}

@Test func badRegexUnknownGroupStyleKindAndBadJSONAreFlagged() {
    #expect(rules(#"[{"id": "r", "name": "R", "forms": [{"id": "a", "example": "x", "match": "(", "write": "x"}, {"id": "b", "example": "y", "match": "y", "write": "y"}]}]"#)
        .problems.first?.message.contains("regex") == true)
    #expect(rules(#"[{"id": "r", "name": "R", "forms": [{"id": "a", "example": "x", "match": "x", "write": "{nope}"}, {"id": "b", "example": "y", "match": "y", "write": "y"}]}]"#)
        .problems.first?.message.contains("nope") == true)
    #expect(rules(#"[{"id": "r", "name": "R", "kind": "style", "forms": [{"id": "a", "example": "x", "match": "x"}, {"id": "b", "example": "y", "match": "y"}]}]"#)
        .problems.first?.message.contains("style") == true)
    let broken = rules("[{")
    #expect(broken.problems.first?.id == ConventionRuleSet.userFileName && broken.rules.isEmpty)
}

@Test func aUserRuleWithABuiltInsIDReplacesItAndDisabledRulesDrop() {
    let set = ConventionRuleSet.load(user: Data(#"[{"id": "spell.okay", "enabled": false, "name": "Okay", "forms": []}]"#.utf8))
    #expect(!set.rules.contains { $0.rule.id == "spell.okay" })
    #expect(set.problems.isEmpty)
}

@Test func aUserRuleClashingWithABuiltInsExampleDisablesTheBuiltIn() {
    let set = ConventionRuleSet.load(user: Data(#"""
    [{"id": "my.time", "name": "My time", "forms": [
      {"id": "a", "example": "6pm", "match": "(?<h>\\d{1,2})pm", "write": "{h}pm"},
      {"id": "b", "example": "6 in the evening", "match": "(?<h>\\d{1,2}) in the evening", "write": "{h} in the evening"}]}]
    """#.utf8))
    #expect(set.rules.first?.rule.id == "my.time")
    #expect(!set.rules.contains { $0.rule.id == "time.ampm" })
    #expect(set.problems.contains { $0.id == "time.ampm" })
}

@Test func pooledRulesMustShareFormIDs() {
    let set = rules(#"""
    [{"id": "p.a", "name": "P", "pool": "p", "forms": [
       {"id": "x", "example": "1 aa", "match": "(?<n>\\d) aa", "write": "{n} aa"}, {"id": "y", "example": "1aa", "match": "(?<n>\\d)aa", "write": "{n}aa"}]},
     {"id": "p.b", "name": "P", "pool": "p", "forms": [
       {"id": "x", "example": "1 bb", "match": "(?<n>\\d) bb", "write": "{n} bb"}, {"id": "z", "example": "1bb", "match": "(?<n>\\d)bb", "write": "{n}bb"}]}]
    """#)
    #expect(set.rules.map(\.rule.id) == ["p.a"])
    #expect(set.problems.first?.id == "p.b")
}

// A nested quantifier blows up on a long run of digits (a card or tracking number): it must not load.
@Test func aCatastrophicallyBacktrackingRegexIsRejected() {
    let set = rules(#"""
    [{"id": "slow", "forms": [
       {"id": "a", "example": "12x", "match": "(?<n>(\\d+)+)x", "write": "{n}x"},
       {"id": "b", "example": "12 x", "match": "(?<n>(\\d+)+) x", "write": "{n} x"}]}]
    """#)
    #expect(set.rules.isEmpty)
    #expect(set.problems.first?.message.contains("too slow") == true, "\(set.problems)")
}
