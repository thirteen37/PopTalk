import MLX
import MLXLMCommon
import MLXNN
import Testing
@testable import PoptalkMLX

/// A 4-bit bf16 base with an F32 adapter, as v7 on E2B: rank 16, scale 2, random A and B.
private func layers(seed: UInt64) -> (QLoRALinear, FastQLoRALinear) {
    let key = MLXRandom.key(seed)
    let (k1, k2, k3) = { let k = MLXRandom.split(key: key, into: 3); return (k[0], k[1], k[2]) }()
    let base = QuantizedLinear(weight: MLXRandom.normal([256, 128], key: k1).asType(.bfloat16), bias: nil)
    let q = QLoRALinear(128, 256, rank: 16, scale: 2.0, dropout: 0, linear: base)
    q.train(false)
    q.update(parameters: ModuleParameters.unflattened(["lora_a": MLXRandom.normal([128, 16], key: k2) * 0.1,
                                                       "lora_b": MLXRandom.normal([16, 256], key: k3) * 0.1]))
    return (q, FastQLoRALinear(q, scale: 2.0)!)
}

private func same(_ a: MLXArray, _ b: MLXArray) -> Bool {
    a.dtype == b.dtype && a.shape == b.shape && MLX.arrayEqual(a, b).item(Bool.self)
}

/// Equal but for the last bits of the bf16 output (split-K adds the same F32 products in another order).
private func close(_ a: MLXArray, _ b: MLXArray) -> Bool {
    a.dtype == b.dtype && a.shape == b.shape && MLX.allClose(a.asType(.float32), b.asType(.float32), rtol: 1e-2, atol: 1e-2).item(Bool.self)
}

// As QLoRALinear (#192): prefill op for op; a decode step (one token, split-K) to the last bits; after a weight swap;
// LoRA off.
@Test func fastLoRAMatchesQLoRALinear() {
    let (q, f) = layers(seed: 1)
    for n in [7, 300] {
        let x = MLXRandom.normal([1, n, 128], key: MLXRandom.key(UInt64(n))).asType(.bfloat16)
        #expect(same(q(x), f(x)), "\(n) tokens")
    }
    let x = MLXRandom.normal([1, 1, 128], key: MLXRandom.key(9)).asType(.bfloat16)
    #expect(close(q(x), f(x)))
    // The format adapter swap (#170): new arrays through update(parameters:) reach the next call.
    let (other, _) = layers(seed: 2)
    let swapped = ModuleParameters.unflattened(other.parameters().flattened().filter { $0.0.hasPrefix("lora_") })
    try! q.update(parameters: swapped, verify: [.noUnusedKeys, .shapeMismatch])
    try! f.update(parameters: swapped, verify: [.noUnusedKeys, .shapeMismatch])
    #expect(close(q(x), f(x)))
    #expect(!close(f(x), layers(seed: 1).1(x)))
    q.loraEnabled = false
    f.loraEnabled = false
    #expect(same(q(x), f(x)))
}

/// A decoder stack's shape: adapted projections as named children of modules in an array.
private final class Block: Module {
    @ModuleInfo(key: "q_proj") var q: Linear
    @ModuleInfo(key: "o_proj") var o: Linear
    init(_ q: Linear, _ o: Linear) { _q.wrappedValue = q; _o.wrappedValue = o }
}
private final class Stack: Module {
    let layers: [Block]
    init(_ layers: [Block]) { self.layers = layers }
}

@Test func installReplacesEveryQLoRALinear() {
    let model = Stack([Block(layers(seed: 3).0, layers(seed: 4).0), Block(layers(seed: 5).0, Linear(4, 4))])
    #expect(FastQLoRALinear.install(in: model, scale: 2.0) == 3)
    #expect(model.namedModules().allSatisfy { !($0.1 is QLoRALinear) })
    #expect(model.namedModules().contains { $0.1 is FastQLoRALinear })
}
