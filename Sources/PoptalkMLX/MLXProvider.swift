import Darwin
import Foundation
import os
import HuggingFace
import MLX
import MLXHuggingFace
import MLXLLM
import MLXLMCommon
import PoptalkCore
import Tokenizers

/// The `mlx` provider: runs MLX models in-process. A model is a Hugging Face id (downloaded to the
/// standard HF cache on first use) or a local directory, loaded once and kept resident.
public enum MLXProvider {
    actor Models {
        typealias Load = (task: Task<ModelContainer, Error>, prefixes: PrefixCache, scores: PrefixCache, gate: GenerationGate, decider: Decider,
                          side: SideCaches)
        /// Each load gets its own prefix caches (#42), so a reload starts empty and a request still running on an
        /// unloaded model only fills a cache nothing reads. `scores`: the yes/no checks' (`yesNoScore`), apart so their
        /// prompts never push a dictation's out of the recent ones its snapshots are found from. `gate`: keeps decisions off
        /// its generations (#75). `decider`: the decisions' own state, on base weights (#75). `side`: the format step's
        /// (#170), one cache per weights it runs with (LoRA off, or a format adapter), whose KV must never meet another's.
        var loaded: [String: Load] = [:]
        /// `download` (fraction done) only reaches the first caller for `id`; later callers share its load.
        func get(_ id: String, download: (@Sendable (Double) -> Void)? = nil) -> Load {
            if let l = loaded[id] { return l }
            var progress = LoadProgressHandlers()
            if let download { progress.download = { @Sendable (p: Progress) in download(p.fractionCompleted) } }
            let t = Task {
                let container: ModelContainer
                if let (base, dir) = ModelSettings.adapter(id, roots: MLXProvider.roots) {
                    // Base + LoRA adapter as separate low-rank layers, not fused: requantizing a fused 4-bit
                    // weight (QLoRALinear.fused(), as mlx_lm.fuse) rounds most of the adapter away (#103: v6 kept
                    // 28/32 of its own training targets unfused, 3/32 fused).
                    container = try await load(base, progress)
                    let adapter = try LoRAContainer.from(directory: dir)
                    try await container.perform { try FastQLoRALinear.load(adapter, into: $0.model) }
                } else {
                    container = try await load(id, progress)
                }
                if MappedPLE.enabled {
                    let dir = try await container.modelDirectory
                    let mapped = try await container.perform { try MappedPLE.install(in: $0.model, directory: dir) }
                    timing.info("llm \((id as NSString).lastPathComponent, privacy: .public) PLE mapped from disk: \(mapped)")
                }
                return container
            }
            loaded[id] = (t, PrefixCache(), PrefixCache(minReuse: 64, minGain: 8), GenerationGate(), Decider(), SideCaches())
            return loaded[id]!
        }
        /// A failed load is forgotten so the next request retries it.
        func container(_ id: String, download: (@Sendable (Double) -> Void)? = nil) async throws
            -> (ModelContainer, PrefixCache, scores: PrefixCache, gate: GenerationGate, decider: Decider, side: SideCaches) {
            let l = get(id, download: download)
            do { return (try await l.task.value, l.prefixes, l.scores, l.gate, l.decider, l.side) } catch { loaded[id] = nil; throw error }
        }
        func keepOnly(_ ids: Set<String>) {
            for (id, l) in loaded where !ids.contains(id) { l.task.cancel(); loaded[id] = nil }
        }
    }
    /// A local model directory or a Hugging Face id.
    private static func load(_ id: String, _ progress: LoadProgressHandlers) async throws -> ModelContainer {
        let local = URL(fileURLWithPath: (id as NSString).expandingTildeInPath)
        if FileManager.default.fileExists(atPath: local.appendingPathComponent("config.json").path) {
            return try await loadModelContainer(from: local, using: #huggingFaceTokenizerLoader(), progress: progress)
        }
        if let dir = TextOnlyModel.directory(for: id, appSupport: appSupport) {
            try? TextOnlyModel.excludeFromBackup(appSupport: appSupport)  // every load, so existing installs get it too
            try await textOnly.make(id, dir, progress.download)
            // The registry's settings for `id`'s family (e.g. Gemma's extra `<turn|>` EOS; it lists only the 4-bit
            // ids, #161), with the weights from `dir`.
            var config = LLMModelFactory.shared.configuration(id: ModelSettings.family(id) ?? id)
            config.id = .directory(dir)
            return try await loadModelContainer(from: #hubDownloader(), using: #huggingFaceTokenizerLoader(), configuration: config, progress: progress)
        }
        return try await loadModelContainer(from: #hubDownloader(), using: #huggingFaceTokenizerLoader(), id: id, progress: progress)
    }

    static let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    private static let textOnly = TextOnly()
    /// Builds the text-only copy of a model on first use (#51), once per process however many loads ask.
    // ponytail: no cross-process lock; the app and PoptalkBench both stripping on their first run could clash.
    private actor TextOnly {
        var running: [URL: Task<Void, Error>] = [:]
        func make(_ id: String, _ dir: URL, _ download: (@Sendable (Progress) -> Void)?) async throws {
            if TextOnlyModel.isComplete(dir) { return }
            let t = running[dir] ?? Task { try await build(id, dir, download) }
            running[dir] = t
            defer { running[dir] = nil }
            try await t.value
        }
        /// Strips the full model from the shared HF cache when it's already there (read only: other tools may use
        /// it), else downloads it into PopTalk's own cache and deletes that after a verified strip.
        private nonisolated func build(_ id: String, _ dir: URL, _ download: (@Sendable (Progress) -> Void)?) async throws {
            guard let repo = Repo.ID(rawValue: id) else { throw LLMError(description: "mlx: bad model id \(id)") }
            let patterns = ["*.safetensors", "*.json", "*.jinja"]
            let start = Date()
            if let shared = try? await HubClient.default.downloadSnapshot(of: repo, matching: patterns, localFilesOnly: true),
               TextOnlyModel.shards(in: shared) != nil {
                try TextOnlyModel.make(from: shared, to: dir)
                timing.info("text-only \(dir.lastPathComponent, privacy: .public) from shared HF cache in \(Date().timeIntervalSince(start), format: .fixed(precision: 1))s")
                return
            }
            let staging = TextOnlyModel.download(appSupport: appSupport)
            let full = try await HubClient(cache: HubCache(cacheDirectory: staging)).downloadSnapshot(
                of: repo, matching: patterns, progressHandler: { p in download?(p) })
            try TextOnlyModel.make(from: full, to: dir)
            try? FileManager.default.removeItem(at: staging)
            timing.info("text-only \(dir.lastPathComponent, privacy: .public) downloaded and stripped in \(Date().timeIntervalSince(start), format: .fixed(precision: 1))s")
        }
    }
    /// Where relative adapter ids live: the app bundle's Resources, else the working directory (the repo, for
    /// `swift run` and `training/bench.zsh`).
    static let roots = [Bundle.main.resourceURL, URL(fileURLWithPath: FileManager.default.currentDirectoryPath)].compactMap { $0 }
    static let models = Models()
    static let timing = Logger(subsystem: "io.lyx.poptalk", category: "timing")

    /// Loads `id` (downloading it into the HF cache on first use, reporting the download fraction) and runs
    /// a dictation and an edit at full context length, so the first real request pays neither the ~3 s Metal
    /// warm-up nor the first long (>512-token, chunked) prefill, which a short warm-up prompt never reaches (#33).
    public static func prepare(_ id: String, download: @escaping @Sendable (Double) -> Void) async throws {
        _ = try await models.container(id, download: download)
        for messages in Prompts.warmup { _ = try await complete(id, messages, false, 60) }
    }

    /// #156's two-adapter check (PoptalkBench --adapter-swap); the app never calls it. Makes the LoRA adapter in `dir`
    /// the active one on `id`, a loaded adapter model, in place of the one it has (same rank, keys and layers). Each
    /// `dir` is read once and stays resident. Drops `id`'s prefix caches: their KV may come from the other adapter.
    /// Returns the seconds the swap took.
    public static func activateAdapter(_ id: String, dir: URL) async throws -> Double {
        let (container, prefixes, scores, _, _, _) = try await models.container(id)
        let adapter = try await adapters.get(dir)
        let start = Date()
        try await container.perform {
            $0.model.unload(adapter: adapter)
            try FastQLoRALinear.load(adapter, into: $0.model)
        }
        prefixes.clear()
        scores.clear()
        return Date().timeIntervalSince(start)
    }
    private static let adapters = Adapters()
    private actor Adapters {
        var loaded: [URL: LoRAContainer] = [:]
        func get(_ dir: URL) throws -> LoRAContainer {
            if let a = loaded[dir] { return a }
            let a = try LoRAContainer.from(directory: dir)
            loaded[dir] = a
            return a
        }
    }

    /// Unloads every model not in `ids`; memory returns once in-flight requests release theirs.
    public static func keepOnly(_ ids: [String]) async { await models.keepOnly(Set(ids)) }

    /// Generous for edits that rewrite a selection; the caller's timeout bounds runaways.
    static let maxTokens = 1024

    /// Loads and prewarms `preload`, like the app, so neither is charged to the first request. Returns
    /// the completion function plus metadata: load + warm-up time and memory after loading.
    public static func make(preload: [String]) async throws -> (Pipeline.Complete, [String: String]) {
        let start = Date()
        for id in Set(preload) { try await prepare(id) { _ in } }
        let meta = ["loadSeconds": String(format: "%.2f", Date().timeIntervalSince(start)),
                    "footprintMB": "\(footprintMB())",
                    "promptCache": PrefixCache.enabled ? "on" : "off", "promptCacheMinReuse": "\(PrefixCache.minReuse)",
                    "promptCacheBudgetMB": "\(PrefixCache.budgetBytes >> 20)"]
        return (complete, meta)
    }

    static let complete: Pipeline.Complete = { model, messages, _, timeout in
        let (container, prefixes, _, gate, _, _) = try await models.container(model)
        let name = (model as NSString).lastPathComponent
        return try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                let lm = try await container.prepare(input: input(messages))
                let tokens = lm.text.tokens.asArray(Int.self)
                let enabled = PrefixCache.enabled
                let (plan, entry, shared) = prefixes.plan(tokens, enabled: enabled, speculative: LivePreview.speculative)
                ModelCallRecorder.current?.prompt(tokens: tokens.count, shared: shared)
                timing.info("llm \(name, privacy: .public) prefix-shared \(shared)/\(tokens.count) tok")
                let parameters = GenerateParameters(maxTokens: maxTokens, temperature: 0)
                // Registered from before the prefill to after the token loop (#75); a decision cancels a live preview's.
                let cancel = LateCancel()
                let id = await gate.begin(speculative: LivePreview.speculative, cancel: cancel.cancel)
                defer { await gate.end(id) }
                let (stream, generation) = try await container.perform(nonSendable: lm) { context, lm in
                    try MLXProvider.generate(lm, tokens, plan, entry, prefixes, parameters, context, name)
                }
                cancel.set(generation)
                var out = "", chunks = 0
                let limit = Pipeline.replyLimit
                reply: for await g in stream {
                    switch g {
                    case .chunk(let s):
                        out += s
                        chunks += 1
                        if chunks == 1 { ModelCallRecorder.current?.firstToken() }
                        if let limit, Pipeline.pastReplyLimit(out, limit: limit) {
                            timing.info("llm \(name, privacy: .public) stopped at reply limit \(limit) chars after \(chunks) chunks")
                            break reply
                        }
                    // Timing only (no text), for diagnosing latency: `log stream --predicate 'subsystem == "io.lyx.poptalk"'`.
                    case .info(let i):
                        timing.info("llm \(name, privacy: .public) prompt \(i.promptTokenCount) tok \(i.promptTime, format: .fixed(precision: 2))s, gen \(i.generationTokenCount) tok \(i.generateTime, format: .fixed(precision: 2))s")
                    default: break
                    }
                }
                // Left early (reply limit, or cancelled on timeout), the generation task still runs its current
                // step on the model and the KV cache. Stop it and wait, so nothing uses MLX after this returns: a
                // process exiting right after tore MLX down under it (#119), and the next request would share the GPU.
                generation.cancel()
                await generation.value
                // Cut short for a decision: a partial reply must not pass as a preview's result.
                if cancel.cancelled { throw CancellationError() }
                try Task.checkCancellation()
                return out
            }
            group.addTask {
                try await Task.sleep(for: .seconds(timeout))
                throw LLMError(description: "mlx: timed out after \(timeout)s")
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    /// The format step's call (#170, `Pipeline.formatComplete`) with `model`'s LoRA layers off, so an adapter model runs
    /// as its base: `formatComplete(adapter: nil)`.
    public static let baseComplete = formatComplete(adapter: nil)

    /// The format step's call (#170, `Pipeline.formatComplete`), on `model` (the cleanup model): with `adapter` nil, a
    /// generation with its LoRA layers off; with a format LoRA adapter's id (`ModelSettings.formatFineTune`, looked up
    /// like a model id), one with that adapter in place of `model`'s own (same base, rank, keys and layers:
    /// `swapAdapters`), put back after; with LoRA off, as for nil, when the adapter is missing or doesn't fit `model`
    /// (logged). The whole generation runs
    /// inside one `container.perform` under the gate's `exclusive` (#75): no token loop of `complete` overlaps it, and no
    /// other model work sees the layers off or swapped, so the cleanup prefix caches stay valid. Its prompt prefix
    /// comes from and goes to its own `side` cache only. Stops at `timeout` (throws), at `Pipeline.replyLimit`, or when
    /// the calling task is cancelled (throws).
    public static func formatComplete(adapter: String?) -> Pipeline.Complete { sideComplete(adapter: adapter, required: false) }

    /// `formatComplete`; `required`: throws instead of running with LoRA off, for a prompt only the adapter knows.
    private static func sideComplete(adapter: String?, required: Bool) -> Pipeline.Complete {
        { model, messages, _, timeout in
        let deadline = Date().addingTimeInterval(timeout)
        let (container, _, _, gate, _, side) = try await models.container(model)
        let swap: AdapterSwap? = if let adapter { await swapAdapters(model, to: adapter) } else { nil }
        if required, swap == nil { throw LLMError(description: "mlx: \(adapter ?? "no adapter") doesn't fit \(model)") }
        let base = side(swap == nil ? "base" : adapter!)
        let name = (model as NSString).lastPathComponent
        let tokens = try await container.prepare(input: input(messages)).text.tokens.asArray(Int.self)
        let (plan, entry, shared) = base.plan(tokens, enabled: PrefixCache.enabled, speculative: LivePreview.speculative)
        ModelCallRecorder.current?.prompt(tokens: tokens.count, shared: shared)
        let limit = Pipeline.replyLimit
        let start = Date()
        let (reply, generated, stop) = try await gate.exclusive {
            try await container.perform { context in
                var swapped = 0.0
                let lora = swap == nil ? context.model.namedModules().compactMap { $0.1 as? any LoRALayer } : []
                for l in lora { l.loraEnabled = false }
                if let swap { swapped = try swap.apply(context.model) }
                defer {
                    for l in lora { l.loraEnabled = true }
                    if let swap { swapped += swap.restore(context.model) }
                    if swap != nil { timing.info("llm format adapter swaps \(Int(swapped * 1000)) ms") }
                }
                let parameters = GenerateParameters(maxTokens: maxTokens, temperature: 0)
                let lm = LMInput(tokens: MLXArray(tokens.map(Int32.init)))
                let (cache, from) = try prefilled(lm, tokens, plan, entry, base, parameters, context, name, through: tokens.count - 1)
                var iterator = try TokenIterator(input: LMInput(text: lm.text[from...]), model: context.model, cache: cache, parameters: parameters)
                var eos = context.configuration.eosTokenIds
                for t in [context.tokenizer.eosToken, context.tokenizer.unknownToken].compactMap({ $0 }) + Array(context.configuration.extraEOSTokens) {
                    if let id = context.tokenizer.convertTokenToId(t) { eos.insert(id) }
                }
                var ids: [Int] = [], stop = "eos"
                while let t = iterator.next() {
                    if eos.contains(t) { break }
                    ids.append(t)
                    if Task.isCancelled { stop = "cancelled"; break }
                    if Date() > deadline { stop = "timeout"; break }
                    if let limit, ids.count % 16 == 0, Pipeline.pastReplyLimit(context.tokenizer.decode(tokenIds: ids), limit: limit) {
                        stop = "limit"; break
                    }
                }
                // As MLXLMCommon's own loop: the iterator evaluates ahead; nothing may still run on MLX after this.
                Stream.defaultStream.synchronize()
                return (context.tokenizer.decode(tokenIds: ids, skipSpecialTokens: true), ids.count, stop)
            }
        }
        timing.info("llm \(name, privacy: .public) \(swap == nil ? "base" : "adapter", privacy: .public) format prompt \(tokens.count) tok, \(plan.keep) reused, gen \(generated) tok, \(Int(Date().timeIntervalSince(start) * 1000)) ms, stop \(stop, privacy: .public)")
        if stop == "timeout" { throw LLMError(description: "mlx: timed out after \(timeout)s") }
        if stop == "cancelled" { throw CancellationError() }
        return reply
        }
    }

    /// The spoken-instruction pass's call (`Pipeline.instructionComplete`), on `model` (the cleanup model).
    public static func instructionComplete(adapter: String = ModelSettings.instructionFineTune) -> Pipeline.Complete {
        sideComplete(adapter: adapter, required: true)
    }

    /// The edit-steps pass's call (`Pipeline.stepsComplete`), the same way.
    public static func stepsComplete(adapter: String = ModelSettings.stepsFineTune) -> Pipeline.Complete {
        sideComplete(adapter: adapter, required: true)
    }

    /// A format adapter in place of a model's own LoRA adapter, and back (#170). Both stay resident (`adapters`).
    /// On an adapter model only the LoRA weights change: `update(parameters:)` points the model's LoRA layers at the
    /// other adapter's `lora_a`/`lora_b` arrays, with no module replaced (`swapAdapters` checks both have one shape).
    /// mlx-swift-lm's `load`/`unload(adapter:)` rebuild every adapted layer instead (new modules, each drawing fresh
    /// random LoRA arrays from the global key, back in training mode), twice per call; the format bench ran slower and
    /// slower with that.
    /// On a plain base the format adapter's layers are added for the call and taken out after.
    struct AdapterSwap: @unchecked Sendable {
        let own: LoRAContainer?, format: LoRAContainer
        /// Seconds taken.
        func apply(_ model: some LanguageModel) throws -> Double {
            let t = Date()
            if own != nil { try model.update(parameters: format.parameters, verify: [.noUnusedKeys, .shapeMismatch]) }
            else { try FastQLoRALinear.load(format, into: model) }
            return Date().timeIntervalSince(t)
        }
        func restore(_ model: some LanguageModel) -> Double {
            let t = Date()
            if let own {
                do { try model.update(parameters: own.parameters, verify: [.noUnusedKeys, .shapeMismatch]) }
                catch { timing.error("llm format: own adapter not restored: \(error)") }
            } else {
                model.unload(adapter: format)
            }
            return Date().timeIntervalSince(t)
        }
    }

    /// The swap for `model` (an adapter model, or a plain base) to the format adapter `id`; nil, logged, when `id`
    /// isn't an adapter here, its base isn't `model`'s, or (on an adapter model) its layers, rank, scale or keys differ
    /// from `model`'s adapter: the caller runs `model` with LoRA off instead.
    static func swapAdapters(_ model: String, to id: String) async -> AdapterSwap? {
        do {
            guard let (formatBase, dir) = ModelSettings.adapter(id, roots: roots) else { throw LLMError(description: "not found") }
            let own = ModelSettings.adapter(model, roots: roots)
            let base = own?.base ?? model
            guard (ModelSettings.family(formatBase) ?? formatBase) == (ModelSettings.family(base) ?? base) else {
                throw LLMError(description: "its base \(formatBase) isn't \(base)")
            }
            let format = try await adapters.get(dir)
            guard let own else { return AdapterSwap(own: nil, format: format) }
            let ownAdapter = try await adapters.get(own.dir)
            let (a, b) = (ownAdapter.configuration, format.configuration)
            guard a.numLayers == b.numLayers, a.fineTuneType == b.fineTuneType, a.loraParameters.rank == b.loraParameters.rank,
                  a.loraParameters.scale == b.loraParameters.scale, a.loraParameters.keys == b.loraParameters.keys else {
                throw LLMError(description: "its layers, rank, scale or keys differ")
            }
            return AdapterSwap(own: ownAdapter, format: format)
        } catch {
            timing.error("llm format adapter \(id, privacy: .public) not used on \(model, privacy: .public): \(String(describing: error), privacy: .public); LoRA off")
            return nil
        }
    }

    /// The hold's prefill (#139): prefills and stores the prefix the chats `a` and `b` share (`Pipeline.dictationPrefix`:
    /// system prompt and screen) while the key is held, so release prefills only the transcript and the tail. Generates
    /// nothing. Wasted on a press whose prompt turns out different (a short dictation, an edit). Call only with
    /// `model` loaded, or it loads it; await it before the request it is for, which plans before it can see the entry.
    public static func prefill(_ model: String, _ a: [ChatMessage], _ b: [ChatMessage]) async throws {
        let (container, prefixes, _, _, _, _) = try await models.container(model)
        let name = (model as NSString).lastPathComponent
        let start = Date()
        let la = try await container.prepare(input: input(a)), lb = try await container.prepare(input: input(b))
        let tokens = la.text.tokens.asArray(Int.self)
        guard let (plan, entry) = prefixes.prefillPlan(tokens, lb.text.tokens.asArray(Int.self), enabled: PrefixCache.enabled) else { return }
        try Task.checkCancellation()
        let parameters = GenerateParameters(maxTokens: maxTokens, temperature: 0)
        try await container.perform(nonSendable: la) { context, lm in
            _ = try prefilled(lm, tokens, plan, entry, prefixes, parameters, context, name)
        }
        timing.info("llm \(name, privacy: .public) hold prefill \(plan.keep)→\(plan.snapshot ?? 0) tok \(Int(Date().timeIntervalSince(start) * 1000)) ms")
    }

    /// Thinking off for templates that support the flag; Pipeline strips any <think> that slips through.
    private static func input(_ messages: [ChatMessage]) -> UserInput {
        UserInput(messages: messages.map { ["role": $0.role, "content": $0.content] }, additionalContext: ["enable_thinking": false])
    }

    /// `Pipeline.TermScore` (#75 step 2): one prefill of `Pipeline.termCheck`, log P(yes) − log P(no) at the first
    /// reply token over the first token of each spelling ("yes", " Yes", …). Never prefix-cached: the shared head is
    /// ~10 tokens, under the `scores` cache's 64 (it saved ~1 ms per pair in `training/term_probe.py --cache`).
    public static let termScore: Pipeline.TermScore = { model, heard, term in
        try await yesNoScore(model, Pipeline.termCheck(heard: heard, term: term))
    }

    /// #192's micro-benchmark (PoptalkBench --lora-speed): `messages` on `id` at temperature 0 with no prefix cache,
    /// exactly `tokens` tokens (stop tokens ignored), LoRA layers on or off. Returns the prefill's ms (with the first
    /// token), the ms per token after it, and the token ids. `promptTokens`: only the prompt's first that many tokens.
    public static func loraSpeed(_ id: String, _ messages: [ChatMessage], tokens: Int, lora: Bool, promptTokens: Int? = nil) async throws
        -> (prefillMs: Double, msPerToken: Double, ids: [Int], promptTokens: Int) {
        let (container, _, _, gate, _, _) = try await models.container(id)
        let prompt = Array(try await container.prepare(input: input(messages)).text.tokens.asArray(Int.self).prefix(promptTokens ?? .max))
        return try await gate.exclusive {
            try await container.perform { context in
                let off = lora ? [] : context.model.namedModules().compactMap { $0.1 as? any LoRALayer }
                for l in off { l.loraEnabled = false }
                defer { for l in off { l.loraEnabled = true } }
                let start = Date()
                let lm = LMInput(tokens: MLXArray(prompt.map(Int32.init)))
                let parameters = GenerateParameters(maxTokens: tokens, temperature: 0)
                // As the app's calls: through `prefilled` (no stored prefix), then the last token.
                let (cache, from) = try prefilled(lm, prompt, PrefixPlan(entry: nil, keep: 0), nil, PrefixCache(), parameters, context, "",
                                                  through: prompt.count - 1)
                var it = try TokenIterator(input: LMInput(text: lm.text[from...]), model: context.model, cache: cache, parameters: parameters)
                var ids = [it.next()!]
                let first = Date()
                while let t = it.next() { ids.append(t) }
                let end = Date()
                return (first.timeIntervalSince(start) * 1000, end.timeIntervalSince(first) * 1000 / Double(max(ids.count - 1, 1)), ids, prompt.count)
            }
        }
    }

    /// `Pipeline.YesNoScore`: the term check's scoring for any question; the fidelity probe (#75 step 2) uses it too.
    /// Its shared head (system message and level text, ~100 tokens) comes from the load's `scores` prefix cache (#42),
    /// stored once a second check repeats it; the term check's is too short to store.
    public static let yesNoScore: Pipeline.YesNoScore = { model, messages in try await answerScore(model, messages) }

    /// The same with the LoRA layers off (`EditCheck`): the base model judges a question it wasn't trained on better. Its
    /// stored prefix is its own, as no other question opens alike.
    public static let baseYesNoScore: Pipeline.YesNoScore = { model, messages in try await answerScore(model, messages, base: true) }

    private static func answerScore(_ model: String, _ messages: [ChatMessage], base: Bool = false) async throws -> Double {
        let (container, _, scores, _, _, _) = try await models.container(model)
        let name = (model as NSString).lastPathComponent
        let lm = try await container.prepare(input: input(messages))
        let start = Date()
        let tokens = lm.text.tokens.asArray(Int.self)
        let (plan, entry, _) = scores.plan(tokens, enabled: PrefixCache.enabled)
        let score = try await container.perform(nonSendable: lm) { context, lm in
            let off = base ? context.model.namedModules().compactMap { $0.1 as? any LoRALayer } : []
            for l in off { l.loraEnabled = false }
            defer { for l in off { l.loraEnabled = true } }
            func ids(_ w: String) -> [Int32] {
                Array(Set(["", " "].flatMap { p in [w, w.capitalized, w.uppercased()].compactMap {
                    context.tokenizer.encode(text: p + $0, addSpecialTokens: false).first.map(Int32.init)
                } }))
            }
            let (cache, from) = try prefilled(lm, tokens, plan, entry, scores, nil, context, name, through: tokens.count - 1)
            let logits = context.model(lm.text[.newAxis, from...], cache: cache, state: nil).logits[0, -1].asType(.float32)
            let yes = logits[MLXArray(ids("yes"))].logSumExp(), no = logits[MLXArray(ids("no"))].logSumExp()
            return (yes - no).item(Float.self)
        }
        timing.info("yes-no score \(Int(Date().timeIntervalSince(start) * 1000)) ms, \(tokens.count) tok, \(plan.keep) reused")
        return Double(score)
    }

    /// `Pipeline.HypScore` (#164), on the model as loaded (with its adapter).
    public static let hypScore: Pipeline.HypScore = { model, chats in try await hypScores(model, chats).scores }

    /// The hypothesis pick's scores (#164): per chat, log P(its tokens from where the chats first differ up to the end
    /// of the user message), the template's turn end and model turn start left out. The chats are one dictation
    /// prompt with different transcripts, so the tokens before that point are run once: from the stored prefix that
    /// starts the cleanup call too (system prompt and screen: the hold's prefill or an earlier dictation stored it),
    /// then each chat's own tokens on a copy. Reads the prefix cache only: nothing is stored and the chats don't
    /// count as recent prompts. `base`: scored with the LoRA layers off and no stored prefix (its KV is the
    /// adapter's), so the whole prefix is prefilled; the app and PoptalkBench `--pick-scorer base`. `reused`: the stored
    /// prefix tokens it started from. `splitAt` (`--pick-selfcheck` only): a prefill without a stored prefix breaks
    /// there, as one from a prefix stored at that length does. The same breaks give the same scores to the last bit;
    /// other breaks move a score by a few tenths of a nat on the 4-bit model.
    public static func hypScores(_ model: String, _ chats: [[ChatMessage]], base: Bool = false, splitAt: Int? = nil) async throws
        -> (scores: [Double], reused: Int) {
        let called = Date()
        let (container, prefixes, _, gate, _, _) = try await models.container(model)
        let name = (model as NSString).lastPathComponent
        func tokens(_ chat: [ChatMessage]) async throws -> [Int] { try await container.prepare(input: input(chat)).text.tokens.asArray(Int.self) }
        var each: [[Int]] = []
        for c in chats { each.append(try await tokens(c)) }
        let all = each
        // What the template puts after the user message: what two chats with different messages end alike.
        let (a, b) = (try await tokens([ChatMessage(role: "user", content: "a")]), try await tokens([ChatMessage(role: "user", content: "b")]))
        let tail = sharedPrefix(a.reversed(), b.reversed())
        let ends = all.map { $0.count - tail }
        guard all.count > 1, let short = ends.min(), short > 1 else { throw LLMError(description: "mlx: nothing to score") }
        // all[n][k - 1] is the last token every chat shares before they differ, and the first one run per chat.
        let k = max(1, min(all.dropFirst().map { sharedPrefix(all[0], $0) }.min()!, short - 1))
        let start = Date()
        let run = { @Sendable () async throws -> ([Double], Int) in
            let (plan, entry) = base ? (PrefixPlan(entry: nil, keep: 0), nil)
                : { let p = prefixes.plan(Array(all[0][..<k]), enabled: PrefixCache.enabled, speculative: true); return (p.plan, p.entry) }()
            return try await container.perform { context in
                let lora = base ? context.model.namedModules().compactMap { $0.1 as? any LoRALayer } : []
                for l in lora { l.loraEnabled = false }
                defer { for l in lora { l.loraEnabled = true } }
                let texts = all.map { LMInput(tokens: MLXArray($0.map(Int32.init))).text }
                let (cache, from) = try prefilled(LMInput(text: texts[0]), all[0], plan, entry, prefixes, nil, context, name)
                let step = PrefillParameters.defaultStepSize
                let cuts = [from] + (splitAt.map { [$0] } ?? []).filter { $0 > from && $0 < k - 1 } + [k - 1]
                for (lo, hi) in zip(cuts, cuts.dropFirst()) {
                    for s in stride(from: lo, to: hi, by: step) {
                        _ = context.model(texts[0][.newAxis, s ..< min(s + step, hi)], cache: cache, state: nil)
                        eval(cache)
                    }
                }
                // ponytail: one forward per chat with full-vocabulary logits for every scored token (~1 MB each);
                // chunk it if dictations of several hundred words show up in the footprint.
                let scores = all.indices.map { n -> Double in
                    let logits = context.model(texts[n][.newAxis, (k - 1) ..< (ends[n] - 1)], cache: cache.map { $0.copy() }, state: nil)
                        .logits[0].asType(.float32)
                    let next = MLXArray(all[n][k ..< ends[n]].map(Int32.init)).expandedDimensions(axis: -1)
                    return Double((takeAlong(logits, next, axis: -1).squeezed(axis: -1) - logSumExp(logits, axis: -1)).sum().item(Float.self))
                }
                return (scores, plan.keep)
            }
        }
        // LoRA off must not overlap a generation on the model (#75), as for a decision.
        let (scores, reused) = base ? try await gate.exclusive(run) : try await run()
        timing.info("pick score \(all.count) candidates \(Int(Date().timeIntervalSince(start) * 1000)) ms after \(Int(start.timeIntervalSince(called) * 1000)) ms tokenizing, \(ends.reduce(0, +) - all.count * k) own tok, \(k - 1) shared, \(reused) reused")
        return (scores, reused)
    }

    /// PoptalkBench `--margin` (#214): per reply, the mean log P per token of its tokens after `messages`' prompt
    /// (generation prompt included), teacher-forced on the model as loaded, without the prefix cache. The prompt is
    /// prefilled once; each reply runs on a copy of its cache.
    /// ponytail: the turn-end token isn't scored, so a reply that should stop early isn't penalised for running on;
    /// fine for edits' JSON, which both replies end with "}".
    public static func replyLogProbs(_ model: String, _ messages: [ChatMessage], _ replies: [String]) async throws -> [Double] {
        let (container, _, _, _, _, _) = try await models.container(model)
        let prompt = try await container.prepare(input: input(messages)).text.tokens.asArray(Int.self)
        guard prompt.count > 1 else { throw LLMError(description: "mlx: empty prompt") }
        return try await container.perform { context in
            let cache = try context.model.newCache(parameters: nil)
            let text = LMInput(tokens: MLXArray(prompt.map(Int32.init))).text
            let step = PrefillParameters.defaultStepSize
            for s in stride(from: 0, to: prompt.count - 1, by: step) {
                _ = context.model(text[.newAxis, s ..< min(s + step, prompt.count - 1)], cache: cache, state: nil)
                eval(cache)
            }
            return try replies.map { reply in
                let ids = context.tokenizer.encode(text: reply, addSpecialTokens: false)
                guard !ids.isEmpty else { throw LLMError(description: "mlx: empty reply") }
                let input = LMInput(tokens: MLXArray(([prompt.last!] + ids.dropLast()).map(Int32.init))).text
                let logits = context.model(input[.newAxis, 0...], cache: cache.map { $0.copy() }, state: nil).logits[0].asType(.float32)
                let next = MLXArray(ids.map(Int32.init)).expandedDimensions(axis: -1)
                return Double((takeAlong(logits, next, axis: -1).squeezed(axis: -1) - logSumExp(logits, axis: -1)).mean().item(Float.self))
            }
        }
    }

    /// Generation on top of a stored prompt prefix (#42): a copy of `entry`'s cache, cut back to the shared prefix,
    /// is prefilled up to `plan.snapshot` and stored again there; `generate` prefills the rest as usual. Stored
    /// caches are only ever copied, never generated into. With the cache off, `plan` is empty: a plain generation.
    /// Returns the generation task with the stream, to await once the stream is left early (#119).
    private static func generate(_ lm: LMInput, _ tokens: [Int], _ plan: PrefixPlan, _ entry: PrefixCache.Entry?, _ prefixes: PrefixCache,
                                 _ parameters: GenerateParameters, _ context: ModelContext, _ name: String) throws
        -> (AsyncStream<Generation>, Task<Void, Never>) {
        let t = Date()
        let (cache, start) = try prefilled(lm, tokens, plan, entry, prefixes, parameters, context, name, through: tokens.count - 1)
        timing.info("llm \(name, privacy: .public) prefix-reused \(plan.keep)/\(tokens.count) tok, prefill \(Int(Date().timeIntervalSince(t) * 1000)) ms")
        // As `MLXLMCommon.generate(input:cache:parameters:context:)`, which drops the task. Whether the prompt ends
        // inside a reasoning block is read from the whole prompt, not the part left to prefill.
        let iterator = try TokenIterator(input: LMInput(text: lm.text[start...]), model: context.model, cache: cache, parameters: parameters)
        let primed = context.configuration.reasoningConfig.map {
            ReasoningEventEmitter.promptEndsInsideReasoning(promptTokens: tokens, config: $0, tokenizer: context.tokenizer)
        } ?? false
        return generateTask(promptTokenCount: tokens.count - start, modelConfiguration: context.configuration, tokenizer: context.tokenizer,
                            iterator: iterator, toolCallPolicy: parameters.toolCallPolicy, reasoningPrimedInside: primed)
    }

    /// `plan`'s cache (#42): a copy of `entry`'s cut back to the shared prefix (else a new one), prefilled up to
    /// `plan.snapshot` and stored in `prefixes` there, then, with `through`, on up to that token (the prompt's last,
    /// for a call that needs only its logits). Returns it with where the rest of the prompt starts.
    /// Every prefill here evaluates only the cache, so no logits are computed (#259): handed the rest whole, `TokenIterator`
    /// (`LLMModel.prepare` keeps a prompt of up to 512 tokens unchunked) computed full-vocabulary logits for each token
    /// and kept the last, up to ~1 GB on a long format prompt.
    static func prefilled(_ lm: LMInput, _ tokens: [Int], _ plan: PrefixPlan, _ entry: PrefixCache.Entry?, _ prefixes: PrefixCache,
                          _ parameters: GenerateParameters?, _ context: ModelContext, _ name: String, through: Int? = nil) throws
        -> ([KVCache], Int) {
        let cache = try entry?.cache.map { $0.copy() } ?? context.model.newCache(parameters: parameters)
        if let entry { for c in cache { c.trim(entry.tokens.count - plan.keep) } }
        func run(_ lo: Int, _ hi: Int, step: Int) {
            for s in stride(from: lo, to: hi, by: step) {
                _ = context.model(lm.text[.newAxis, s ..< min(s + step, hi)], cache: cache, state: nil)
                eval(cache)
            }
        }
        var start = plan.keep
        if let end = plan.snapshot {
            run(start, end, step: PrefillParameters.defaultStepSize)
            let copy = cache.map { $0.copy() }
            eval(copy)
            let bytes = copy.flatMap(\.state).reduce(0) { $0 + $1.nbytes }
            let total = prefixes.insert(.init(tokens: Array(tokens[..<end]), cache: copy, maxTrim: copy.map(\.maxTrimCount).min() ?? 0),
                                        bytes: bytes)
            timing.info("llm \(name, privacy: .public) prefix-cache stored \(end) tok \(bytes >> 20) MB, total \(total) MB")
            start = end
        }
        if let through, through > start {
            // The chunks `LLMModel.prepare` would make of it (balanced, at most 512 tokens; one up to 512).
            let n = through - start
            run(start, through, step: (parameters?.prefill ?? PrefillParameters()).chunkLength(forChunking: n) ?? n)
            start = through
        }
        return (cache, start)
    }

    /// #257 (PoptalkBench --memory-probe): bytes held by `id`'s prompt-prefix caches, the yes/no checks' and the format
    /// step's; zeros when it isn't loaded.
    public static func prefixCacheBytes(_ id: String) async -> (prompts: Int, scores: Int, format: Int) {
        guard let l = await models.loaded[id] else { return (0, 0, 0) }
        return (l.prefixes.bytes, l.scores.bytes, l.side.bytes)
    }

    /// Physical memory footprint of this process (what Activity Monitor shows), including MLX's Metal buffers.
    public static func footprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? Int(info.phys_footprint) / 1_048_576 : -1
    }
}

/// Prompt-prefix KV snapshots for one loaded model (#42): caches each holding exactly a token prefix that recent
/// prompts repeat (a kind's system prompt, unchanged screen context), so a prompt starting with it skips that much
/// prefill. One per load: unloading or reloading the model drops them.
/// The format step's prefix caches (#170), one per weights a format call runs with ("base": LoRA off; else a format
/// adapter's path), so KV from one never starts a call on another.
final class SideCaches: @unchecked Sendable {
    private let lock = NSLock()
    private var caches: [String: PrefixCache] = [:]
    func callAsFunction(_ key: String) -> PrefixCache {
        lock.withLock {
            if let c = caches[key] { return c }
            let c = PrefixCache(minReuse: 64, minGain: 8)
            caches[key] = c
            return c
        }
    }
    var bytes: Int { lock.withLock { caches.values.reduce(0) { $0 + $1.bytes } } }
}

final class PrefixCache: @unchecked Sendable {
    /// `maxTrim`: how many trailing tokens every layer can drop exactly (a sliding window that has wrapped can't).
    struct Entry: @unchecked Sendable { let tokens: [Int]; let cache: [KVCache]; let maxTrim: Int }

    /// On unless `POPTALK_PROMPT_CACHE=0` or the `mlxPromptCache` default is false, for A/B runs.
    static var enabled: Bool {
        ProcessInfo.processInfo.environment["POPTALK_PROMPT_CACHE"] != "0"
            && (UserDefaults.standard.object(forKey: "mlxPromptCache") as? Bool ?? true)
    }
    /// Shorter prefixes are prefilled as usual. 256 keeps v3's 258-token dictation system prompt cached: at 512 its
    /// dictation saw no reuse (0.26 s median either way), at 256 it went 0.32 → 0.20 s. Revisit if that prompt
    /// shrinks below it. `POPTALK_PROMPT_CACHE_MIN` overrides it for bench sweeps.
    static let minReuse = ProcessInfo.processInfo.environment["POPTALK_PROMPT_CACHE_MIN"].flatMap(Int.init) ?? 256
    /// Per model. Holds E4B with the long GEPA prompts' dictation (~30 MB) and edit (~80 MB) system-prompt entries plus
    /// a screen-context one; v3's entries are 5–20 MB.
    static let budgetBytes = 200 << 20
    /// Prompts the next one is compared with for a snapshot point: both kinds, a few presses back.
    static let maxRecent = 8

    /// This cache's floors for `prefixPlan`: the dictation's by default.
    let minReuse: Int, minGain: Int
    init(minReuse: Int = PrefixCache.minReuse, minGain: Int = 32) { (self.minReuse, self.minGain) = (minReuse, minGain) }

    private let lock = NSLock()
    private var entries: [(item: Entry, bytes: Int)] = []  // most recently used first
    private var recent: [[Int]] = []  // prompts, newest first

    /// Plans `tokens` against the entries (marking the one it uses as most recent) and records it as the newest
    /// prompt. `shared`: tokens shared with the previous prompt, for history. Disabled: drops the entries, plans none.
    /// `speculative` (#43, a live preview's growing transcript): reuses entries only, with no snapshot and no recent
    /// prompt, so the cache ends as if it never ran. It still starts from the stored system prompt and screen, which
    /// the hold's prefill stores (#139).
    func plan(_ tokens: [Int], enabled: Bool, speculative: Bool = false) -> (plan: PrefixPlan, entry: Entry?, shared: Int) {
        lock.withLock {
            if !enabled { entries = [] }
            var plan = enabled ? prefixPlan(tokens, entries: entries.map { ($0.item.tokens, $0.item.maxTrim) }, recent: recent,
                                            minReuse: minReuse, minGain: minGain) : PrefixPlan(entry: nil, keep: 0)
            if speculative { plan.snapshot = nil }
            let entry = use(plan)
            let shared = recent.first.map { sharedPrefix($0, tokens) } ?? 0
            if !speculative { recent = Array(([tokens] + recent).prefix(Self.maxRecent)) }
            return (plan, entry, shared)
        }
    }

    /// The hold's prefill (#139): `a` planned with `b` as its only recent prompt, so it snapshots at what they share
    /// (system prompt and screen, for two prompts differing only in the transcript). Nil when there's nothing to store
    /// (an entry covers it, or the cache is off). Neither counts as a recent prompt.
    func prefillPlan(_ a: [Int], _ b: [Int], enabled: Bool) -> (plan: PrefixPlan, entry: Entry?)? {
        guard enabled else { return nil }
        return lock.withLock {
            let plan = prefixPlan(a, entries: entries.map { ($0.item.tokens, $0.item.maxTrim) }, recent: [b],
                                  minReuse: minReuse, minGain: minGain)
            return plan.snapshot == nil ? nil : (plan, use(plan))
        }
    }

    /// `plan`'s entry, moved to most recently used. Call with the lock held.
    private func use(_ plan: PrefixPlan) -> Entry? {
        guard let i = plan.entry else { return nil }
        let e = entries.remove(at: i)
        entries.insert(e, at: 0)
        return e.item
    }

    var bytes: Int { lock.withLock { entries.reduce(0) { $0 + $1.bytes } } }

    /// Drops every entry and recent prompt, as a new load starts.
    func clear() { lock.withLock { (entries, recent) = ([], []) } }

    /// Stores `entry` unless it alone exceeds the budget, evicting the least recently used to fit. Returns the total MB.
    func insert(_ entry: Entry, bytes: Int) -> Int {
        lock.withLock {
            entries = lruInsert(entry, bytes: bytes, into: entries, budget: Self.budgetBytes)
            return entries.reduce(0) { $0 + $1.bytes } >> 20
        }
    }
}
