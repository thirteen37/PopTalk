import MLX
import MLXNN

/// The decider's readout (#75 §7): Gemma 4's final-norm output, the tied head's input. Swapped in for the token
/// embedding (as `MappedPLE` swaps PLE), it records `asLinear`'s input while `tapping` and returns a 1-wide stand-in,
/// skipping the 262k-row head; off, it is the stock module (bit-identical logits, HiddenTapTests).
///
/// `tapping` and `captured` are unsynchronised state on the shared resident model, so the contract is:
/// - read only through `read`, inside one `container.perform`, under `GenerationGate.exclusive` (#75 Task 8);
/// - never install or tap while a generation can run: a tapped forward pass returns no real logits.
/// `read` sets `tapping`, clears it and `captured` in a `defer`, and copies the readout row out. Tests alone set
/// `tapping` directly.
final class TapEmbedding: QuantizedEmbedding {
    static let path = "language_model.model.embed_tokens"
    var tapping = false
    /// `[1, tokens, hidden]` of the last forward call while tapping.
    private(set) var captured: MLXArray?

    init(_ o: QuantizedEmbedding) {
        super.init(weight: o.weight, scales: o.scales, biases: o.biases, groupSize: o.groupSize, bits: o.bits,
                   mode: o.mode, globalScale: o.globalScale)
    }

    override func asLinear(_ x: MLXArray) -> MLXArray {
        guard tapping else { return super.asLinear(x) }
        captured = x
        return x[.ellipsis, ..<1]
    }

    /// Runs `body` (the prefill) tapped and returns the last token's hidden state, `[hidden]` as float32 (a lossless
    /// copy of the bf16 row, so the sequence's buffer can go); nil if `body` never reached the head. Leaves the tap off
    /// and empty, even when `body` throws.
    func read(_ body: () throws -> Void) rethrows -> MLXArray? {
        tapping = true
        defer { tapping = false; captured = nil }
        try body()
        guard let h = captured else { return nil }
        let row = h[0, -1].asType(.float32)
        eval(row)
        return row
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
