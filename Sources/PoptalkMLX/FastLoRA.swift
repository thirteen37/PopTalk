import Foundation
import MLX
import MLXLMCommon
import MLXNN

/// mlx-swift-lm's `QLoRALinear` with a faster decode step (#192). An unfused adapter cost ~45% per token on E2B (v7:
/// 11.6 ms/token, 7.9 with LoRA off), and most of it was one kernel: `x @ lora_a` for a single token is a
/// vector-matrix product with 16 output columns, which MLX's gemv runs as a long serial reduction over the input
/// (~85 µs for down_proj's 12288 inputs, more than the 4-bit projection itself). Here that product runs as 16
/// partial products over a sixteenth of the input each, summed (split-K). The same F32 numbers, added in another
/// order: outputs can differ in the last bits. Prefill (more than one token) is `QLoRALinear`'s, op for op.
/// `lora_a`/`lora_b` keep their keys and are read at each call, so `update(parameters:)` (the format adapter swap,
/// #170) works as on `QLoRALinear`.
final class FastQLoRALinear: QuantizedLinear, LoRALayer {
    var loraEnabled = true
    private let scale: Float
    @ParameterInfo(key: "lora_a") var loraA: MLXArray
    @ParameterInfo(key: "lora_b") var loraB: MLXArray

    /// On unless `POPTALK_LORA_SPLITK=0` or the `mlxLoRASplitK` default is false, for A/B runs.
    static var enabled: Bool {
        ProcessInfo.processInfo.environment["POPTALK_LORA_SPLITK"] != "0"
            && (UserDefaults.standard.object(forKey: "mlxLoRASplitK") as? Bool ?? true)
    }
    /// Partial products per decode step: 16 measured fastest of 8, 16 and 32 on E2B.
    static let split = 16

    /// `layer`'s arrays (the same objects) with its `scale`, which `QLoRALinear` keeps internal: the adapter config's.
    init?(_ layer: QLoRALinear, scale: Float) {
        let p = Dictionary(uniqueKeysWithValues: layer.parameters().flattened())
        guard let a = p["lora_a"], let b = p["lora_b"] else { return nil }
        self.scale = scale
        _loraA.wrappedValue = a
        _loraB.wrappedValue = b
        super.init(weight: layer.weight, bias: layer.bias, scales: layer.scales, biases: layer.biases,
                   groupSize: layer.groupSize, bits: layer.bits, mode: layer.mode, globalScale: layer.globalScale)
        freeze()
    }

    override func callAsFunction(_ x: MLXArray) -> MLXArray {
        let y = super.callAsFunction(scales.dtype.isFloatingPoint ? x.asType(scales.dtype) : x)
        if !loraEnabled { return y }
        let (k, r, s) = (loraA.dim(0), loraA.dim(1), Self.split)
        let xa = x.size == k && k % s == 0
            ? matmul(x.reshaped(s, 1, k / s), loraA.reshaped(s, k / s, r)).sum(axis: 0).reshaped(x.shape.dropLast() + [r])
            : matmul(x, loraA)
        return y + (scale * matmul(xa, loraB)).asType(y.dtype)
    }

    /// Never: requantizing a fused 4-bit weight rounds the adapter away (#103).
    func fused() -> Module { preconditionFailure("never fuse a LoRA into a 4-bit base (#103)") }

    /// `model.load(adapter:)`, then `install` unless disabled: how PopTalk loads an adapter.
    static func load(_ adapter: LoRAContainer, into model: some LanguageModel) throws {
        try model.load(adapter: adapter)
        guard enabled else { return }
        let n = install(in: model, scale: adapter.configuration.loraParameters.scale)
        MLXProvider.timing.info("LoRA: \(n) layers split-K")
    }

    /// Replaces every `QLoRALinear` in `model` (dropout off: inference) with a `FastQLoRALinear` over the same
    /// arrays. `scale`: the adapter's (`LoRAConfiguration.loraParameters.scale`). Returns how many it replaced.
    @discardableResult
    static func install(in model: Module, scale: Float) -> Int {
        // Per parent, by direct child name, as LoRAContainer does: a path through an array (`layers.3.…`) doesn't
        // unflatten into one `update(modules:)`.
        var count = 0
        for (_, parent) in model.namedModules() {
            let swaps = parent.children().flattened().compactMap { key, m -> (String, Module)? in
                guard !key.contains("."), let q = m as? QLoRALinear, let f = FastQLoRALinear(q, scale: scale) else { return nil }
                f.loraEnabled = q.loraEnabled
                return (key, f)
            }
            guard !swaps.isEmpty else { continue }
            parent.update(modules: ModuleChildren.unflattened(swaps))
            count += swaps.count
        }
        if count > 0 { model.invalidateCompiledTraces() }
        return count
    }
}
