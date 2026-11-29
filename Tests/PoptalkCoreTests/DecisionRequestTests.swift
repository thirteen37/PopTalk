import Foundation
import Testing
@testable import PoptalkCore

/// training/decider_golden.jsonl, rendered by training/decider_request.py: the contract the Swift text must match.
private struct Golden: Decodable {
    struct Request: Decodable { let state: String, questions: [DecisionQuestion] }
    let request: Request, qi: Int, cap: Int?, messages: [ChatMessage]
}

private let golden: [Golden] = {
    let url = Bundle.module.url(forResource: "decider_golden", withExtension: "jsonl")!
    return try! String(contentsOf: url, encoding: .utf8).split(separator: "\n")
        .map { try JSONDecoder().decode(Golden.self, from: Data($0.utf8)) }
}()

@Test func goldenRequestsRenderIdentically() throws {
    #expect(golden.count == 15)
    for g in golden {
        let q = g.request.questions[g.qi]
        try DecisionRequest.validate(q)
        // A capped row's state was truncated in token space (PoptalkMLX's job): take it from the golden text.
        let state: String
        if g.cap == nil {
            state = DecisionRequest.escape(g.request.state)
        } else {
            let c = g.messages[0].content
            state = String(c[c.range(of: "<state>")!.upperBound ..< c.range(of: "</state>\n<question>")!.lowerBound])
        }
        #expect(DecisionRequest.messages(state: state, question: q) == g.messages)
    }
}

/// The resource is a copy of training/'s golden file; a regenerated original must be copied again.
private let trainingGolden = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("../../training/decider_golden.jsonl")

@Test(.enabled(if: FileManager.default.fileExists(atPath: trainingGolden.path), "training/decider_golden.jsonl absent"))
func goldenCopyMatchesTraining() throws {
    let copy = try Data(contentsOf: Bundle.module.url(forResource: "decider_golden", withExtension: "jsonl")!)
    #expect(try Data(contentsOf: trainingGolden) == copy)
}

@Test func validateRejectsBadShapes() {
    func q(_ k: DecisionKind, _ n: Int) -> DecisionQuestion { .init(kind: k, question: "q", options: (0 ..< n).map { "o\($0)" }) }
    for ok in [q(.noul, 0), q(.choice, 2), q(.choice, 20), q(.rank, 20), q(.score, 2), q(.score, 11)] {
        #expect(throws: Never.self) { try DecisionRequest.validate(ok) }
    }
    for bad in [q(.noul, 1), q(.choice, 1), q(.choice, 21), q(.rank, 1), q(.rank, 21), q(.score, 1), q(.score, 12)] {
        #expect(throws: LLMError.self) { try DecisionRequest.validate(bad) }
    }
}

@Test func escapeNeutralisesMarkerAndTags() {
    #expect(DecisionRequest.escape("a <state>b</state> <question>c</question> <option>") == "a < state>b< /state> < question>c< /question> <option>")
    // Codes at a line start only in option text, only A–T followed by ". ", and only after "\n" (Python's re.M).
    #expect(DecisionRequest.escape("B. x\nC. y\nU. z\n b. w", option: true) == "B) x\nC) y\nU. z\n b. w")
    #expect(DecisionRequest.escape("B. x", option: false) == "B. x")
    #expect(DecisionRequest.escape("x\rB. y\u{2028}C. z", option: true) == "x\rB. y\u{2028}C. z")
    #expect(DecisionRequest.escape("x\r\nB. y", option: true) == "x\r\nB) y")
}

@Test func codesAndAnswers() {
    #expect(DecisionRequest.promptVersion == "decider-v2")
    #expect(DecisionRequest.codes.count == 20 && DecisionRequest.codes.first == "A" && DecisionRequest.codes.last == "T")
    #expect(DecisionRequest.answer[.noul] == "Answer yes or no.")
    #expect(DecisionRequest.answer[.rank] == DecisionRequest.answer[.choice])
}
