import Foundation
import Testing
@testable import PoptalkCore

// #199: conventions.json, thresholds, pins and wipes.

private let day: TimeInterval = 86_400
private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

private func tempStore() -> (ConventionStore, URL) {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("conventions-\(UUID()).json")
    return (ConventionStore(url: url, now: t0), url)
}

private let time = ConventionObservation(.rule(version: 1), key: "time.ampm", form: "compact_lower")
private let timeOther = ConventionObservation(.rule(version: 1), key: "time.ampm", form: "spaced_caps")

@Test func aFormAppliesAfterEnoughEvidenceOnEnoughDays() {
    let (s, _) = tempStore()
    for i in 0..<5 { s.observe(time, at: t0 + Double(i) * 60) }
    #expect(s.status(rule: "time.ampm", at: t0 + 3600) == .learning)  // weight 5, one day
    s.observe(time, at: t0 + day)
    s.observe(time, at: t0 + 2 * day)
    #expect(s.status(rule: "time.ampm", at: t0 + 2 * day) == .applied("compact_lower"))
}

@Test func mixedHabitsApplyNothing() {
    let (s, _) = tempStore()
    for i in 0..<4 { s.observe(time, at: t0 + Double(i) * day); s.observe(timeOther, at: t0 + Double(i) * day + 60) }
    #expect(s.status(rule: "time.ampm", at: t0 + 4 * day) == .mixed)
    #expect(s.conventions(ConventionRuleSet.load(), learning: true, at: t0 + 4 * day).rules.isEmpty)
}

@Test func aFixWeighsThreeTypedUses() {
    let (s, _) = tempStore()
    s.observe(time, fixed: true, at: t0)
    s.observe(time, at: t0 + day)
    s.observe(time, at: t0 + 2 * day)
    #expect(s.file.rules["time.ampm"]?.forms["compact_lower"]?.fixed == 1)
    #expect(s.status(rule: "time.ampm", at: t0 + 2 * day) == .applied("compact_lower"))
}

@Test func evidenceDecaysWithAHalfLife() {
    var e = ConventionEvidence()
    e.weight = 8
    e.last = t0
    #expect(abs(e.weight(at: t0 + ConventionStore.halfLife) - 4) < 0.001)
}

@Test func pinsWinAndWorkWithLearningOff() {
    let (s, _) = tempStore()
    let rules = ConventionRuleSet.load()
    s.pin(rule: "unit.length", "compact")
    let c = s.conventions(rules, learning: false)
    #expect(c.rules.contains { $0.rule.key == "unit.length" && $0.target == "compact" })
    for i in 0..<6 { s.observe(time, at: Date() - Double(i) * day) }
    #expect(!s.conventions(rules, learning: false).rules.contains { $0.rule.key == "time.ampm" })
    #expect(s.conventions(rules, learning: true).rules.contains { $0.rule.key == "time.ampm" })
    s.pin(rule: "time.ampm", "off")
    #expect(!s.conventions(rules, learning: true).rules.contains { $0.rule.key == "time.ampm" })
}

@Test func wordPairsNeedADifferentSpellingToStart() {
    let (s, _) = tempStore()
    s.observe(ConventionObservation(.word(wrote: "e-mail"), key: "email", form: "e-mail"))
    #expect(s.file.words.isEmpty)
    for i in 0..<5 { s.observe(ConventionObservation(.word(wrote: "e-mail"), key: "email", form: "email"), at: Date() - Double(4 - i) * day) }
    s.observe(ConventionObservation(.word(wrote: "e-mail"), key: "email", form: "e-mail"))
    #expect(s.file.words["email"]?.forms.count == 2)
    #expect(s.conventions(ConventionRuleSet(rules: [], problems: []), learning: true).words == [WordPair(from: "e-mail", to: "email")])
}

@Test func forgetKeepsPinsAndForgetAllDeletesTheFile() throws {
    let (s, url) = tempStore()
    s.observe(time)
    s.pin(rule: "unit.length", "word")
    s.observe(ConventionObservation(.word(wrote: "Github"), key: "github", form: "GitHub"))
    #expect(FileManager.default.fileExists(atPath: url.path))
    let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    #expect(mode == 0o600)
    s.forget(rule: "time.ampm")
    #expect(s.file.rules["time.ampm"] == nil)
    s.forgetAll(keepPins: true)
    #expect(s.file.rules["unit.length"]?.pinned == "word" && s.file.words.isEmpty)
    s.forgetAll()
    #expect(!FileManager.default.fileExists(atPath: url.path))
    #expect(s.file.rules.isEmpty)
}

@Test func theFileRoundTripsAndANewRuleVersionStartsOver() {
    let (s, url) = tempStore()
    s.observe(time, at: t0)
    #expect(ConventionStore(url: url).file == s.file)
    s.observe(ConventionObservation(.rule(version: 2), key: "time.ampm", form: "dotted"))
    #expect(s.file.rules["time.ampm"]?.forms.keys.sorted() == ["dotted"])
    s.prune(known: ["unit.length"])
    #expect(s.file.rules.isEmpty)
}

@Test func wordPairsAreCappedAndOldOnesGo() {
    let (s, _) = tempStore()
    let now = Date()
    s.observe(ConventionObservation(.word(wrote: "oldword"), key: "oldword", form: "OldWord"), at: now - 200 * day)
    for i in 0..<(ConventionStore.maxWords + 5) {
        s.observe(ConventionObservation(.word(wrote: "w\(i)x"), key: "w\(i)x", form: "W\(i)x"), at: now + Double(i))
    }
    #expect(s.file.words.count == ConventionStore.maxWords)
    #expect(s.file.words["oldword"] == nil && s.file.words["w0x"] == nil)
}
