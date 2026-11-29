import Testing
@testable import PoptalkCore

private func reply(_ items: String) -> String { "```json\n{\"items\": [\(items)]}\n```" }
private let noul = #"{"kind":"noul","state":"said: send the deck. cleaned: Send the deck.","question":"Is it faithful?","options":[],"target":[0.9]}"#

@Test func parseKeepsWellFormedItems() {
    let r = reply(noul + #",{"kind":"choice","state":"heard kubb","question":"Which term?","options":["Kube","Cube","none"],"target":[0.7,0.2,0.1]}"#
        + #",{"kind":"score","state":"s","question":"q","options":["1 bad","2","3","4","5 good"],"target":[0,0,0.1,0.6,0.3]}"#
        + #",{"kind":"rank","state":"s","question":"q","options":["a","b","c"],"target":[0.6,0.3,0.1]}"#)
    #expect(DecisionItem.parse(r).map(\.kind) == ["noul", "choice", "score", "rank"])
    #expect(DecisionItem.parseCounted(r).total == 4)
    #expect(DecisionItem.parse("[" + noul + "]").count == 1)  // a bare array
}

@Test func parseDropsBadTargets() {
    let bad = reply(#"{"kind":"choice","state":"s","question":"q","options":["a","b"],"target":[0.5,0.2]}"#
        + #",{"kind":"choice","state":"s","question":"q","options":["a","b"],"target":[1.0]}"#
        + #",{"kind":"noul","state":"s","question":"q","options":[],"target":[1.4]}"#
        + #",{"kind":"noul","state":"s","question":"q","options":["a"],"target":[0.5]}"#
        + #",{"kind":"rank","state":"s","question":"q","options":["a","b","c"],"target":[0.2,0.3,0.5]}"#
        + #",{"kind":"maybe","state":"s","question":"q","options":[],"target":[0.5]}"#)
    #expect(DecisionItem.parse(bad).isEmpty)
    #expect(DecisionItem.parse("not json").isEmpty)
}

@Test func parseDropsOptionCountOutOfRange() {
    let one = reply(#"{"kind":"choice","state":"s","question":"q","options":["a"],"target":[1]}"#)
    let many = (0..<21).map { "\"o\($0)\"" }.joined(separator: ",")
    let t21 = (0..<21).map { _ in "0.047619047619" }.joined(separator: ",")
    let big = reply(#"{"kind":"rank","state":"s","question":"q","options":[\#(many)],"target":[\#(t21)]}"#)
    #expect(DecisionItem.parse(one).isEmpty)
    #expect(DecisionItem.parse(big).isEmpty)
}

@Test func parseDropsScaleOver11() {
    func score(_ n: Int) -> String {
        let o = (0..<n).map { "\"\($0)\"" }.joined(separator: ","), t = (0..<n).map { _ in "\(1.0 / Double(n))" }.joined(separator: ",")
        return reply(#"{"kind":"score","state":"s","question":"q","options":[\#(o)],"target":[\#(t)]}"#)
    }
    #expect(DecisionItem.parse(score(11)).count == 1)
    #expect(DecisionItem.parse(score(12)).isEmpty)
}
