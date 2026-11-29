import MLX
import MLXNN

/// The decider's readout (#75 §7): Gemma 4's final-norm output, the tied head's input. Swapped in for the token
/// embedding (as `MappedPLE` swaps PLE), it records `asLinear`'s input while `tapping` and returns a 1-wide stand-in,
/// skipping the 262k-row head; off, it is the stock module (bit-identical logits, HiddenTapTests).
final class TapEmbedding: QuantizedEmbedding {
    static let path = "language_model.model.embed_tokens"
    var tapping = false
    /// `[1, tokens, hidden]` of the last forward call while tapping; the readout is its last row.
    private(set) var captured: MLXArray?

    private init(_ o: QuantizedEmbedding) {
        super.init(weight: o.weight, scales: o.scales, biases: o.biases, groupSize: o.groupSize, bits: o.bits,
                   mode: o.mode, globalScale: o.globalScale)
    }

    override func asLinear(_ x: MLXArray) -> MLXArray {
        guard tapping else { return super.asLinear(x) }
        captured = x
        return x[.ellipsis, ..<1]
    }

    /// Swaps the tap in (once; later calls return it). Nil, changing nothing, for models without a quantized Gemma
    /// embedding or with an untied `lm_head`, where `asLinear` never sees the hidden state.
    static func install(in model: Module) -> TapEmbedding? {
        let modules = model.namedModules()
        guard let old = modules.first(where: { $0.0 == path })?.1 as? QuantizedEmbedding,
              !modules.contains(where: { $0.0 == "language_model.lm_head" }) else { return nil }
        if let tap = old as? TapEmbedding { return tap }
        let tap = TapEmbedding(old)
        model.update(modules: ModuleChildren.unflattened([(path, tap)]))
        return tap
    }
}
