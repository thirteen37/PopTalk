import MLX
import MLXLMCommon
import MLXNN
import Testing
@testable import PoptalkMLX

/// A 4-bit bf16 base with an F32 adapter, as v7 on E2B: rank 16, scale 2, random A and B.
private func layers(seed: UInt64) -> (QLoRALinear, CompiledQLoRALinear) {
    let key = MLXRandom.key(seed)
    let (k1, k2, k3) = { let k = MLXRandom.split(key: key, into: 3); return (k[0], k[1], k[2]) }()
    let base = QuantizedLinear(weight: MLXRandom.normal([256, 128], key: k1).asType(.bfloat16), bias: nil)
    let q = QLoRALinear(128, 256, rank: 16, scale: 2.0, dropout: 0, linear: base)
    q.train(false)
    q.update(parameters: ModuleParameters.unflattened(["lora_a": MLXRandom.normal([128, 16], key: k2) * 0.1,
                                                       "lora_b": MLXRandom.normal([16, 256], key: k3) * 0.1]))
    return (q, CompiledQLoRALinear(q, scale: 2.0)!)
}

private func same(_ a: MLXArray, _ b: MLXArray) -> Bool {
    a.dtype == b.dtype && a.shape == b.shape && MLX.arrayEqual(a, b).item(Bool.self)
}

// Byte-identical to QLoRALinear (#192): decode (one token) and prefill shapes, after a weight swap, LoRA off.
@Test func compiledLoRAMatchesQLoRALinear() {
    let (q, c) = layers(seed: 1)
    for n in [1, 7, 300] {
        let x = MLXRandom.normal([1, n, 128], key: MLXRandom.key(UInt64(n))).asType(.bfloat16)
        #expect(same(q(x), c(x)), "\(n) tokens")
    }
    // The format adapter swap (#170): new arrays through update(parameters:) reach the compiled branch.
    let (other, _) = layers(seed: 2)
    let swapped = ModuleParameters.unflattened(other.parameters().flattened().filter { $0.0.hasPrefix("lora_") })
    try! q.update(parameters: swapped, verify: [.noUnusedKeys, .shapeMismatch])
    try! c.update(parameters: swapped, verify: [.noUnusedKeys, .shapeMismatch])
    let x = MLXRandom.normal([1, 1, 128], key: MLXRandom.key(9)).asType(.bfloat16)
    #expect(same(q(x), c(x)))
    #expect(!same(c(x), layers(seed: 1).1(x)))
    q.loraEnabled = false
    c.loraEnabled = false
    #expect(same(q(x), c(x)))
}

@Test func installReplacesEveryQLoRALinear() {
    let (q, _) = layers(seed: 3)
    let model = Sequential(layers: q, q)
    #expect(CompiledQLoRALinear.install(in: model, scale: 2.0) == 2)
    #expect(model.namedModules().allSatisfy { !($0.1 is QLoRALinear) })
    #expect(model.namedModules().contains { $0.1 is CompiledQLoRALinear })
}
