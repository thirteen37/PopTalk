import Foundation
import MLX
import MLXLMCommon
import PoptalkCore

/// A decision's answer (#75): noul `[P(yes)]`; choice one probability per option; score one per level (lowest first)
/// and `expected`, the mean 1-based level; rank the softmax of the option scores and `order`, option indices best first
/// (ties by index).
public struct DecisionResult: Sendable, Equatable {
    public let probabilities: [Double]
    public let expected: Double?
    public let order: [Int]?
}

/// The code readout (#75 §7) as training/decider_heads.py `export` writes it: `R` [22, H] and `b` [22] over the codes
/// A–T (rows 0–19), yes (20) and no (21), with a temperature per kind.
final class DecisionHeads: @unchecked Sendable {
    let weight: MLXArray, bias: MLXArray, softcap: Float, temperature: [DecisionKind: Double]
    /// The token per row (codes, yes, no), checked against the tokenizer's before use.
    let answerIds: [Int]

    init(weight: MLXArray, bias: MLXArray, softcap: Float = 30, temperature: [DecisionKind: Double], answerIds: [Int]) {
        (self.weight, self.bias, self.softcap, self.temperature, self.answerIds) = (weight, bias, softcap, temperature, answerIds)
    }

    convenience init(directory: URL) throws {
        struct Config: Decodable {
            struct Ids: Decodable { let codes: [Int], yes: Int, no: Int }
            let promptVersion: String, answerIds: Ids, softcap: Float, temperature: [String: Double]
        }
        let c = try JSONDecoder().decode(Config.self, from: Data(contentsOf: directory.appendingPathComponent("config.json")))
        let w = try loadArrays(url: directory.appendingPathComponent("heads.safetensors"))
        guard c.promptVersion == DecisionRequest.promptVersion, let r = w["readout.weight"], let b = w["readout.bias"],
              r.ndim == 2, r.dim(0) == 22, b.shape == [22], c.answerIds.codes.count == 20 else {
            throw LLMError(description: "decider: \(directory.lastPathComponent) is not \(DecisionRequest.promptVersion) heads")
        }
        var t: [DecisionKind: Double] = [:]
        for (k, v) in c.temperature { if let kind = DecisionKind(rawValue: k) { t[kind] = v } }
        guard t.count == 4 else { throw LLMError(description: "decider: \(directory.lastPathComponent) lacks a temperature") }
        self.init(weight: r.asType(.float32), bias: b.asType(.float32), softcap: c.softcap, temperature: t,
                  answerIds: c.answerIds.codes + [c.answerIds.yes, c.answerIds.no])
    }

    /// `softcap(R·h) + b` for the last token's final-norm state `h` [H], as decider_heads.CodeReadout; `h` is rounded
    /// through fp16 first, as the training shards store it.
    func logits(_ h: MLXArray) -> [Double] {
        let h = h.asType(.float16).asType(.float32)
        return (tanh(matmul(weight, h) / softcap) * softcap + bias).asArray(Float.self).map(Double.init)
    }

    func result(_ h: MLXArray, _ q: DecisionQuestion) -> DecisionResult {
        Self.result(logits(h), q, temperature: temperature[q.kind]!)
    }

    /// decider_eval's `build_scorer` and `golden_scores` on the 22 logits: noul `sigmoid((yes − no) / T)`, the rest a
    /// softmax over the question's first K codes `/ T`.
    static func result(_ l: [Double], _ q: DecisionQuestion, temperature t: Double) -> DecisionResult {
        if q.kind == .noul { return DecisionResult(probabilities: [1 / (1 + exp(-(l[20] - l[21]) / t))], expected: nil, order: nil) }
        let s = l.prefix(q.options.count).map { $0 / t }, m = s.max()!
        let e = s.map { exp($0 - m) }, z = e.reduce(0, +)
        let p = e.map { $0 / z }
        return DecisionResult(
            probabilities: p,
            expected: q.kind == .score ? zip(1..., p).reduce(0) { $0 + Double($1.0) * $1.1 } : nil,
            order: q.kind == .rank ? p.indices.sorted { p[$0] != p[$1] ? p[$0] > p[$1] : $0 < $1 } : nil)
    }

    /// `adapters/decider-<e2b|e4b>-v2` under `roots` for `model`'s base (an adapter id resolves to its base).
    static func directory(for model: String, roots: [URL]) throws -> URL {
        let base = ModelSettings.adapter(model, roots: roots)?.base ?? model
        guard let alias = [ModelSettings.e2b: "e2b", ModelSettings.e4b: "e4b"][base] else {
            throw LLMError(description: "decider: no heads for \(base): only base E2B and E4B have them")
        }
        let name = "adapters/decider-\(alias)-v2"
        guard let dir = roots.map({ $0.appendingPathComponent(name) })
            .first(where: { FileManager.default.fileExists(atPath: $0.appendingPathComponent("heads.safetensors").path) }) else {
            throw LLMError(description: "decider: no heads for \(base): \(name) not found")
        }
        return dir
    }
}

/// One per loaded model (#75): the decisions' state on that load. Touched only under its `GenerationGate.exclusive`
/// (`run` also inside one `container.perform`), which is what makes the unsynchronised vars safe.
final class Decider: @unchecked Sendable {
    /// Its own snapshots, on base weights: v7's would be wrong under the bypass, and the reverse.
    let prefixes = PrefixCache(minReuse: 64, minGain: 8)
    /// Both set on the first decision: the readout tap, and the adapter's LoRA layers (none on a base model), listed
    /// once because flipping `loraEnabled` on the list takes ~1 µs (Task 0: a tree walk 1.9 ms, unload + load 25.6 ms).
    private(set) var tap: TapEmbedding?
    private(set) var lora: [any LoRALayer] = []
    private var heads: (dir: URL, heads: DecisionHeads)?
    /// The tokenizer's readout tokens (codes, yes, no), each decision's heads checked against them.
    private var answerIds: [Int]?
    /// Tokens the last decision's last question didn't prefill itself (shared prefix or stored entry), for tests.
    private(set) var lastReused = 0

    func heads(_ dir: URL) throws -> DecisionHeads {
        if let h = heads, h.dir == dir { return h.heads }
        let h = try DecisionHeads(directory: dir)
        heads = (dir, h)
        return h
    }

    /// One readout per prompt with the adapter bypassed, restored even on a throw. The prompts' longest common prefix
    /// (each keeps its last token) is prefilled once, from a stored entry if one covers part of it, and stored when long
    /// enough; each question runs its suffix on a copy. Returns the results with the tokens prefilled and reused.
    func run(_ ctx: ModelContext, _ prompts: [[Int]], _ questions: [DecisionQuestion], _ heads: DecisionHeads, deadline: Date,
             hook: ((Int) throws -> Void)?) throws -> (results: [DecisionResult], tokens: Int, reused: Int) {
        if tap == nil {
            guard let t = TapEmbedding.install(in: ctx.model) else { throw LLMError(description: "decider: model has no tied Gemma head") }
            tap = t
            lora = ctx.model.namedModules().compactMap { $0.1 as? any LoRALayer }
        }
        let tap = tap!
        if answerIds == nil { let a = try DecisionPrompt.answerIds(tokenizer: ctx.tokenizer); answerIds = a.codes + [a.yes, a.no] }
        guard heads.answerIds == answerIds else { throw LLMError(description: "decider: heads made for another tokenizer") }
        for l in lora { l.loraEnabled = false }
        defer { for l in lora { l.loraEnabled = true } }

        let first = prompts[0]
        let shared = prompts.dropFirst().reduce(first.count - 1) { min($0, sharedPrefix(first, $1), $1.count - 1) }
        var (plan, entry, _) = prefixes.plan(first, enabled: PrefixCache.enabled)
        if prompts.count > 1 {
            // The cache must hold only tokens every question shares: cut the entry back to `shared`, or drop it.
            if plan.keep > shared {
                if let e = entry, e.tokens.count - shared <= e.maxTrim { plan.keep = shared } else { (entry, plan) = (nil, PrefixPlan(entry: nil, keep: 0)) }
            }
            plan.snapshot = shared >= max(prefixes.minReuse, plan.keep + prefixes.minGain) ? shared : nil
        }
        let (cache, start) = try MLXProvider.prefilled(LMInput(tokens: MLXArray(first.map(Int32.init))), first, plan, entry, prefixes,
                                                       nil, ctx, "decider")
        var results: [DecisionResult] = [], reused = 0
        for (i, p) in prompts.enumerated() {
            try Task.checkCancellation()
            if Date() > deadline { throw LLMError(description: "decider: over its time limit") }
            let c = i == prompts.count - 1 ? cache : cache.map { $0.copy() }
            lastReused = i == 0 ? plan.keep : start
            reused += lastReused
            guard let h = try tap.read({
                try hook?(i)
                _ = ctx.model(LMInput.Text(tokens: MLXArray(p[start...].map(Int32.init))[.newAxis]), cache: c, state: nil)
            }) else { throw LLMError(description: "decider: the readout tap saw no hidden state") }
            guard h.dim(0) == heads.weight.dim(1) else {
                throw LLMError(description: "decider: heads are \(heads.weight.dim(1)) wide, the model's hidden size is \(h.dim(0))")
            }
            results.append(heads.result(h, questions[i]))
        }
        return (results, prompts.reduce(0) { $0 + $1.count }, reused)
    }
}

extension MLXProvider {
    /// Answers `questions` about `state` (#75 §7) on `model`'s base weights: with an adapter loaded (v7) it is bypassed
    /// for the decision. Throws for a base without heads (`adapters/decider-<e2b|e4b>-v2`).
    public static func decide(_ model: String, state: String, questions: [DecisionQuestion]) async throws -> [DecisionResult] {
        try await decide(model, state: state, questions: questions, heads: nil)
    }

    /// `heads` overrides the lookup and `hook` runs inside each readout (tests). `limit` bounds how long the decision
    /// holds the gate: a `complete` waiting on it ignores its own caller's timeout.
    // ponytail: checked between questions, so one question's prefill (≤ ~1k state tokens) can overrun it; and the wait
    // for a generation in flight before the gate is unbounded, as every `exclusive`.
    public static func decide(_ model: String, state: String, questions: [DecisionQuestion], heads dir: URL?, limit: TimeInterval = 1,
                       hook: (@Sendable (Int) throws -> Void)? = nil) async throws -> [DecisionResult] {
        guard !questions.isEmpty else { return [] }
        let dir = try dir ?? DecisionHeads.directory(for: model, roots: roots)
        let (container, _, _, gate, decider, _) = try await models.container(model)
        let start = Date()
        // Tokenised before the gate, so the exclusive part is model work only.
        let prompts = try await container.perform { ctx in
            try questions.map { try DecisionPrompt.tokens(tokenizer: ctx.tokenizer, state: state, question: $0) }
        }
        let (results, tokens, reused) = try await gate.exclusive {
            let heads = try decider.heads(dir)
            let deadline = Date().addingTimeInterval(limit)
            return try await container.perform { ctx in try decider.run(ctx, prompts, questions, heads, deadline: deadline, hook: hook) }
        }
        let kinds = questions.map(\.kind.rawValue).joined(separator: ",")
        timing.info("decider \(kinds, privacy: .public) \(Int(Date().timeIntervalSince(start) * 1000)) ms, \(tokens) tok, \(reused) reused")
        return results
    }

    /// The load's container, gate and decider (tests).
    static func loaded(_ model: String) async throws -> (container: ModelContainer, gate: GenerationGate, decider: Decider) {
        let l = try await models.container(model)
        return (l.0, l.gate, l.decider)
    }
}
