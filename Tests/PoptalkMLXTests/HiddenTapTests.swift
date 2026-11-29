import Foundation
import MLX
import MLXHuggingFace
import MLXLMCommon
import MLXNN
import Testing
import Tokenizers
@testable import PoptalkMLX

/// Gemma 4's final logit softcap (30), written as mlx-swift-lm's Gemma4 fusion is, so the rebuild is bit-exact.
private let softcap = compile(shapeless: true) { (l: MLXArray, c: MLXArray) in tanh(l / c) * c }

/// Three prefills of a golden request on real E2B: tap off is the stock model bit for bit, and the captured final-norm
/// output through the stock head (`asLinear`, then the softcap) is the stock logits bit for bit.
@Test(.enabled(if: e2bPresent, "E2B text-only copy not built"))
func tapMatchesStockLogits() async throws {
    let container = try await loadModelContainer(from: e2bDirectory, using: #huggingFaceTokenizerLoader())
    let ids = DecisionGolden.all[0].ids
    let r = try await container.perform { ctx -> [String: Bool] in
        let x = MLXArray(ids.map(Int32.init))[.newAxis]
        func run() throws -> MLXArray {
            let l = ctx.model(LMInput.Text(tokens: x), cache: try ctx.model.newCache(parameters: nil), state: nil).logits
            eval(l)
            return l
        }
        let stock = try run()
        guard let tap = TapEmbedding.install(in: ctx.model) else { return ["installed": false] }
        let off = try run()
        tap.tapping = true
        let tapped = try run()
        tap.tapping = false
        guard let h = tap.captured else { return ["installed": true, "captured": false] }
        let pre = tap.asLinear(h)
        let re = softcap(pre, MLXArray(Float(30)).asType(pre.dtype))
        return ["installed": true, "captured": true,
                "offIdentical": off.shape == stock.shape && off.dtype == stock.dtype && arrayEqual(off, stock).item(Bool.self),
                "capturedShape": h.shape == [1, ids.count, 1536],
                "tappedSkipsHead": tapped.dim(-1) == 1,
                "reIdentical": re.shape == stock.shape && arrayEqual(re, stock).item(Bool.self),
                "idempotent": TapEmbedding.install(in: ctx.model) === tap]
    }
    #expect(r == ["installed": true, "captured": true, "offIdentical": true, "capturedShape": true,
                  "tappedSkipsHead": true, "reIdentical": true, "idempotent": true])
}

@Test func tapIsNilWithoutGemmaEmbedding() {
    #expect(TapEmbedding.install(in: Linear(4, 4)) == nil)
}
