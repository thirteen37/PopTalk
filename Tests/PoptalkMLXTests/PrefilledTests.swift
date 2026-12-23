import Foundation
import MLX
import MLXHuggingFace
import MLXLMCommon
import PoptalkCore
import Testing
import Tokenizers
@testable import PoptalkMLX

/// #259: `prefilled(through:)` runs all but the last token cache-only, so the last token's logits come from a
/// one-token forward. On real E2B they must pick the same token as one whole-prompt forward, with the same distribution,
/// and a snapshot on the way must still store exactly its token prefix.
@Test(.enabled(if: e2bPresent, "E2B text-only copy not built"))
func prefilledThroughMatchesAWholeForward() async throws {
    let container = try await loadModelContainer(from: e2bDirectory, using: #huggingFaceTokenizerLoader())
    let ids = DecisionGolden.all[0].ids
    let r = try await container.perform { ctx -> [String: Bool] in
        let lm = LMInput(tokens: MLXArray(ids.map(Int32.init)))
        let whole = ctx.model(lm.text[.newAxis, 0...], cache: try ctx.model.newCache(parameters: nil), state: nil).logits[0, -1]
            .asType(.float32)
        var out: [String: Bool] = [:]
        for snapshot in [nil, ids.count / 2] {
            let prefixes = PrefixCache(minReuse: 1, minGain: 1)
            let plan = PrefixPlan(entry: nil, keep: 0, snapshot: snapshot)
            let (cache, from) = try MLXProvider.prefilled(lm, ids, plan, nil, prefixes, nil, ctx, "test", through: ids.count - 1)
            let last = ctx.model(lm.text[.newAxis, from...], cache: cache, state: nil).logits[0, -1].asType(.float32)
            let tag = snapshot == nil ? "plain" : "snapshot"
            out["\(tag) from"] = from == ids.count - 1
            out["\(tag) argmax"] = argMax(last).item(Int.self) == argMax(whole).item(Int.self)
            // Another split runs other kernel shapes on the 4-bit model: raw logits move up to ~1 (0.75–0.94 seen),
            // the next-token distribution by ~1e-7.
            out["\(tag) close"] = abs(softmax(last) - softmax(whole)).max().item(Float.self) < 1e-4
            if let snapshot { out["stored"] = prefixes.plan(ids, enabled: true).plan.keep == snapshot }
        }
        return out
    }
    #expect(r == ["plain from": true, "plain argmax": true, "plain close": true,
                  "snapshot from": true, "snapshot argmax": true, "snapshot close": true, "stored": true])
}
