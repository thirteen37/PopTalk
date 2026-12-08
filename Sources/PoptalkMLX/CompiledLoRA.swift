import Foundation
import MLX
import MLXLMCommon
import MLXNN

/// mlx-swift-lm's `QLoRALinear` with its LoRA branch compiled (#192): the same ops in the same dtypes, so the same
/// bits out, but the branch's scale, cast and add run as one fused kernel and the layer makes one Swift call to MLX
/// instead of six. An unfused adapter's ~80 branches per token cost ~45% per token on E2B, mostly per-op overhead
/// (the adapters are small). The LoRA arrays are arguments of the compiled function, not captured, so
/// `update(parameters:)` (the format adapter swap, #170) needs no recompile; `lora_a`/`lora_b` keep their keys.
final class CompiledQLoRALinear: QuantizedLinear, LoRALayer {
    var loraEnabled = true
    private let scale: MLXArray
    @ParameterInfo(key: "lora_a") var loraA: MLXArray
    @ParameterInfo(key: "lora_b") var loraB: MLXArray

    /// On unless `POPTALK_LORA_COMPILE=0` or the `mlxCompiledLoRA` default is false, for A/B runs.
    static var enabled: Bool {
        ProcessInfo.processInfo.environment["POPTALK_LORA_COMPILE"] != "0"
            && (UserDefaults.standard.object(forKey: "mlxCompiledLoRA") as? Bool ?? true)
    }

    /// `QLoRALinear.callAsFunction`'s branch: `y + (scale * (x @ a) @ b).asType(y.dtype)`.
    private static let branch = compile(shapeless: true) { (v: [MLXArray]) -> [MLXArray] in
        let (y, x, a, b, scale) = (v[0], v[1], v[2], v[3], v[4])
        return [y + (scale * matmul(matmul(x, a), b)).asType(y.dtype)]
    }

    /// `layer`'s arrays (the same objects) with its `scale`, which `QLoRALinear` keeps internal: the adapter config's.
    init?(_ layer: QLoRALinear, scale: Float) {
        let p = Dictionary(uniqueKeysWithValues: layer.parameters().flattened())
        guard let a = p["lora_a"], let b = p["lora_b"] else { return nil }
        self.scale = MLXArray(scale)
        _loraA.wrappedValue = a
        _loraB.wrappedValue = b
        super.init(weight: layer.weight, bias: layer.bias, scales: layer.scales, biases: layer.biases,
                   groupSize: layer.groupSize, bits: layer.bits, mode: layer.mode, globalScale: layer.globalScale)
        freeze()
    }

    override func callAsFunction(_ x: MLXArray) -> MLXArray {
        let y = super.callAsFunction(scales.dtype.isFloatingPoint ? x.asType(scales.dtype) : x)
        if !loraEnabled { return y }
        return Self.branch([y, x, loraA, loraB, scale])[0]
    }

    /// Never: requantizing a fused 4-bit weight rounds the adapter away (#103).
    func fused() -> Module { preconditionFailure("never fuse a LoRA into a 4-bit base (#103)") }

    /// `model.load(adapter:)`, then `install` unless disabled: how PopTalk loads an adapter.
    static func load(_ adapter: LoRAContainer, into model: some LanguageModel) throws {
        try model.load(adapter: adapter)
        if enabled { install(in: model, scale: adapter.configuration.loraParameters.scale) }
    }

    /// Replaces every `QLoRALinear` in `model` (dropout off: inference) with a `CompiledQLoRALinear` over the same
    /// arrays. `scale`: the adapter's (`LoRAConfiguration.loraParameters.scale`). Returns how many it replaced.
    @discardableResult
    static func install(in model: Module, scale: Float) -> Int {
        let swaps = model.namedModules().compactMap { path, m -> (String, Module)? in
            guard let q = m as? QLoRALinear, let c = CompiledQLoRALinear(q, scale: scale) else { return nil }
            c.loraEnabled = q.loraEnabled
            return (path, c)
        }
        guard !swaps.isEmpty else { return 0 }
        model.update(modules: ModuleChildren.unflattened(swaps))
        model.invalidateCompiledTraces()
        return swaps.count
    }
}
