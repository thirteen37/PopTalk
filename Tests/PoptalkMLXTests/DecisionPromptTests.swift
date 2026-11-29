import Foundation
import MLXHuggingFace
import MLXLMCommon
import Testing
import Tokenizers
import PoptalkCore
@testable import PoptalkMLX

/// E2B's text-only copy (#51): the tokenizer the golden ids were made with.
let e2bDirectory = TextOnlyModel.directory(for: ModelSettings.e2b, appSupport: MLXProvider.appSupport)!
let e2bPresent = FileManager.default.fileExists(atPath: e2bDirectory.appendingPathComponent("config.json").path)

/// PoptalkCoreTests' copy of training/decider_golden.jsonl.
struct DecisionGolden: Decodable {
    struct Request: Decodable { let state: String, questions: [DecisionQuestion] }
    let request: Request, qi: Int, cap: Int?, ids: [Int], answer_ids: [Int]

    static let all: [DecisionGolden] = {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../PoptalkCoreTests/Resources/decider_golden.jsonl")
        return try! String(contentsOf: url, encoding: .utf8).split(separator: "\n")
            .map { try JSONDecoder().decode(DecisionGolden.self, from: Data($0.utf8)) }
    }()
}

/// The loader `MLXProvider` loads models with, on the tokenizer files alone.
func e2bTokenizer() async throws -> any MLXLMCommon.Tokenizer {
    try await #huggingFaceTokenizerLoader().load(from: e2bDirectory)
}

@Test(.enabled(if: e2bPresent, "E2B text-only copy not built"))
func goldenRequestsTokenizeIdentically() async throws {
    let tok = try await e2bTokenizer()
    #expect(DecisionGolden.all.count == 15)
    for (i, g) in DecisionGolden.all.enumerated() {
        let ids = try DecisionPrompt.tokens(tokenizer: tok, state: g.request.state, question: g.request.questions[g.qi],
                                            cap: g.cap ?? DecisionPrompt.stateCap)
        let n = min(ids.count, g.ids.count), first = (0 ..< n).first { ids[$0] != g.ids[$0] } ?? n
        func at(_ a: [Int]) -> String { first < a.count ? tok.convertIdToToken(a[first]) ?? "?" : "end" }
        #expect(ids == g.ids, "row \(i): first difference at \(first): \(at(ids)) vs golden \(at(g.ids))")
    }
}

@Test(.enabled(if: e2bPresent, "E2B text-only copy not built"))
func answerIdsMatchGolden() async throws {
    let tok = try await e2bTokenizer()
    let a = try DecisionPrompt.answerIds(tokenizer: tok)
    #expect(a.codes.count == 20)
    for g in DecisionGolden.all {
        let q = g.request.questions[g.qi]
        #expect((q.kind == .noul ? [a.yes, a.no] : Array(a.codes.prefix(q.options.count))) == g.answer_ids)
    }
}
