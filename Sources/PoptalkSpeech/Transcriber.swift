import CryptoKit
import FluidAudio
import Foundation
import os
import PoptalkCore

/// One recognition pass: the unboosted TDT text, the boosted text, and how long each stage took.
public struct Transcription: Sendable {
    public var raw: String
    public var text: String
    public var asrSeconds: Double
    public var rescoreSeconds: Double
    /// The recognizer's own confidence in `raw`: Parakeet's mean token probability, the mean over Apple's words.
    public var confidence: Double = 0
    /// `raw`'s tokens (Apple's: words) with their audio times and confidences.
    public var tokens: [SpeechToken] = []
    /// Nothing heard: a silent recording, skipped before the recognizers (#167).
    public static let empty = Transcription(raw: "", text: "", asrSeconds: 0, rescoreSeconds: 0)
}

/// Parakeet TDT speech recognition with per-request CTC vocabulary boosting.
public actor Transcriber {
    /// A recognizer: a Parakeet TDT model, or Apple's (`AppleSpeech`, macOS 26+; for the hypothesis pick, #164).
    public enum Engine: Sendable { case parakeet(AsrModelVersion), apple }
    private enum Loaded { case parakeet(AsrManager), apple }
    private let asr: Loaded
    /// The hypothesis pick's extra recognizers (#164), in the order given; none by default.
    private let extras: [Loaded]
    private let ctcModels: CtcModels
    /// Silero VAD for `isSilent` (#167); nil when it couldn't load.
    private let vad: VadManager?
    public private(set) var lastRescoreSeconds: Double = 0

    /// FluidAudio's model for a `ModelSettings.speechModels` id; nil for an unknown one.
    public static func version(_ id: String) -> AsrModelVersion? {
        switch id {
        case "v2": .v2
        case "v3": .v3
        case "ultra": .ultra
        case "bark3": .bark3  // offline pick experiments only (#166); not in ModelSettings.speechModels
        case "bark3Clean": .bark3Clean
        case "phonon2": .phonon2
        default: nil
        }
    }

    /// `version(_:)`'s models, and `apple` where the system has it.
    public static func engine(_ id: String) -> Engine? {
        if id == "apple", #available(macOS 26, *) { return .apple }
        return version(id).map(Engine.parakeet)
    }

    /// Whether a Parakeet model's files are in FluidAudio's cache, ready to load without a download (#172).
    public static func isDownloaded(_ id: String) -> Bool {
        guard let v = version(id) else { return false }
        return AsrModels.modelsExist(at: AsrModels.defaultCacheDirectory(for: v), version: v)
    }

    /// Fetches a Parakeet model's files into the cache without loading it (#172: Best-of's extras, in the background).
    public static func download(_ id: String) async throws {
        guard let v = version(id) else { return }
        try await AsrModels.download(version: v)
    }

    public init(version: AsrModelVersion = .v2, extra: [AsrModelVersion] = [], progress: (@Sendable (Double) -> Void)? = nil) async throws {
        try await self.init(.parakeet(version), extra: extra.map(Engine.parakeet), progress: progress)
    }

    /// - Parameters:
    ///   - engine: The recognizer; see `engine(_:)`. CTC boosting uses its own model whatever this is.
    ///   - extra: More recognizers, for `transcribeAll` (#164). Loaded after the rest, without progress.
    ///   - progress: Download fraction 0…1, called on any queue, only while files are fetched (not when cached).
    ///     The TDT and CTC models download one after the other, each from 0 to 1.
    public init(_ engine: Engine, extra: [Engine] = [], progress: (@Sendable (Double) -> Void)? = nil) async throws {
        Self.quietLogs()
        asr = try await Self.load(engine, progress: Self.downloadOnly(progress, endingAt: 0.5))
        ctcModels = try await CtcModels.downloadAndLoad(
            variant: .ctc110m, progressHandler: Self.downloadOnly(progress, endingAt: 0.25))
        var extras: [Loaded] = []
        for e in extra { extras.append(try await Self.load(e)) }
        self.extras = extras
        // #167: fail open; one chunk compiles the model now, not on the first dictation.
        let vad = try? await VadManager()
        _ = try? await vad?.process([Float](repeating: 0, count: VadManager.chunkSize))
        self.vad = vad
    }

    /// Silero VAD over the whole recording (#167): true when no chunk reaches `AudioGate.voiceThreshold`. False when
    /// the VAD didn't load or failed, so the recording is transcribed as before.
    public func isSilent(_ samples: [Float]) async -> Bool {
        let start = Date()
        guard let probs = try? await vad?.process(samples).map(\.probability) else { return false }
        let silent = AudioGate.isSilent(probs)
        // Timing only (no text).
        Logger(subsystem: "io.lyx.poptalk", category: "timing").info(
            "vad \(Double(samples.count) / 16_000, format: .fixed(precision: 1))s audio: \(Date().timeIntervalSince(start) * 1000, format: .fixed(precision: 0))ms, max \(probs.max() ?? 0, format: .fixed(precision: 2))\(silent ? ", silent: skipped" : "", privacy: .public)")
        return silent
    }

    private static func load(_ engine: Engine, progress: ProgressHandler? = nil) async throws -> Loaded {
        switch engine {
        case .parakeet(let version):
            let m = AsrManager()
            try await m.loadModels(try await AsrModels.downloadAndLoad(version: version, progressHandler: progress))
            return .parakeet(m)
        case .apple:
            if #available(macOS 26, *) { try await AppleSpeech.prepare() }
            return .apple
        }
    }

    /// Reports only the download phase, rescaled to 0…1. FluidAudio 0.18.3 weights a repo load's download as its
    /// first half (compile is the rest) and the first load fetches the whole repo; CtcModels squeezes the first of
    /// its two loads into 0…0.5, so its download ends at 0.25. A cached repo reports 0 total files.
    private static func downloadOnly(_ report: (@Sendable (Double) -> Void)?, endingAt end: Double) -> ProgressHandler? {
        guard let report else { return nil }
        return { p in
            switch p.phase {
            case .listing: report(0)
            case .downloading(_, let total) where total > 0: report(min(p.fractionCompleted / end, 1))
            default: break
            }
        }
    }

    /// Drops FluidAudio's debug and info logs, which include transcripts (the rescorer's
    /// "Final: …" and each replacement), from stderr and the unified log. Warnings and errors stay.
    public static func quietLogs() {
        AppLogger.minimumLevel = .warning
    }

    /// - Parameter samples: 16 kHz mono Float32.
    public func transcribe(_ samples: [Float], boost: [VocabTerm]) async throws -> Transcription {
        let t = try await transcribeDetailed(samples, boost: boost)
        // Timing only (no text).
        Logger(subsystem: "io.lyx.poptalk", category: "timing").info(
            "asr \(Double(samples.count) / 16_000, format: .fixed(precision: 1))s audio: \(t.asrSeconds, format: .fixed(precision: 2))s, rescore \(boost.count) terms \(t.rescoreSeconds, format: .fixed(precision: 2))s")
        return t
    }

    /// Defaults: `Pipeline.boostCbw` and `boostMinSimilarity` (#99).
    public func transcribeDetailed(_ samples: [Float], boost: [VocabTerm],
                                   cbw: Float = Pipeline.boostCbw, minSimilarity: Float = Pipeline.boostMinSimilarity) async throws -> Transcription {
        let t = try await Self.hear(asr, ctcModels, samples, boost: boost, cbw: cbw, minSimilarity: minSimilarity)
        if !boost.isEmpty { lastRescoreSeconds = t.rescoreSeconds }
        return t
    }

    /// `transcribeDetailed`, and the same samples through each extra recognizer and the same boost (#164): the
    /// alternates, in the order the extras were given. `seconds`: the wall time of it all. `concurrent` false runs
    /// them one after another (PoptalkBench `--pick-asr sequential`, to compare).
    public func transcribeAll(_ samples: [Float], boost: [VocabTerm], cbw: Float = Pipeline.boostCbw,
                              minSimilarity: Float = Pipeline.boostMinSimilarity, concurrent: Bool = true) async throws
        -> (heard: Transcription, alternates: [Transcription], seconds: Double) {
        let start = Date(), ctc = ctcModels
        let hear = { @Sendable (m: Loaded) in try await Self.hear(m, ctc, samples, boost: boost, cbw: cbw, minSimilarity: minSimilarity) }
        var all: [Transcription] = []
        if concurrent {
            all = try await withThrowingTaskGroup(of: (Int, Transcription).self) { group in
                for (i, m) in ([asr] + extras).enumerated() { group.addTask { (i, try await hear(m)) } }
                var out: [(Int, Transcription)] = []
                for try await r in group { out.append(r) }
                return out.sorted { $0.0 < $1.0 }.map(\.1)
            }
        } else { for m in [asr] + extras { all.append(try await hear(m)) } }
        if !boost.isEmpty { lastRescoreSeconds = all[0].rescoreSeconds }
        let seconds = Date().timeIntervalSince(start)
        // Timing only (no text).
        Logger(subsystem: "io.lyx.poptalk", category: "timing").info(
            "asr \(Double(samples.count) / 16_000, format: .fixed(precision: 1))s audio: \(all[0].asrSeconds, format: .fixed(precision: 2))s, rescore \(boost.count) terms \(all[0].rescoreSeconds, format: .fixed(precision: 2))s, with \(all.count - 1) more recognizers \(seconds, format: .fixed(precision: 2))s")
        return (all[0], Array(all.dropFirst()), seconds)
    }

    /// Each text's CTC log-likelihood given the audio, under the boost's CTC model: an acoustic score that doesn't
    /// depend on which recognizer wrote the text (#164, offline experiment). Texts are scored as their lowercased words.
    public func ctcScores(_ samples: [Float], texts: [String]) async throws -> [Double] {
        let spotter = CtcKeywordSpotter(models: ctcModels)
        let frames = try await spotter.spotKeywordsWithLogProbs(audioSamples: samples, customVocabulary: CustomVocabularyContext(terms: [])).logProbs
        let tokenizer = try await CtcTokenizer.load()
        return texts.map { SpeechMetrics.ctcLogLikelihood(frames, tokenizer.encode(SpeechMetrics.words($0).joined(separator: " ")), blank: spotter.blankId) }
    }

    /// One recognizer's pass: TDT or Apple's, then the CTC boost. Off the actor, so recognizers can run side by side.
    private static func hear(_ engine: Loaded, _ ctcModels: CtcModels, _ samples: [Float], boost: [VocabTerm],
                             cbw: Float, minSimilarity: Float) async throws -> Transcription {
        let asrStart = Date()
        var result: (text: String, timings: [TokenTiming])
        let confidence: Double
        switch engine {
        case .parakeet(let asr):
            var state = TdtDecoderState.make(decoderLayers: await asr.decoderLayerCount)
            let r = try await asr.transcribe(samples, decoderState: &state)
            (result, confidence) = ((r.text, r.tokenTimings ?? []), Double(r.confidence))
        case .apple:
            guard #available(macOS 26, *) else { throw SayError(description: "Apple speech needs macOS 26") }
            result = try await AppleSpeech.hear(samples)
            confidence = result.timings.isEmpty ? 0 : result.timings.reduce(0) { $0 + Double($1.confidence) } / Double(result.timings.count)
        }
        let asrSeconds = Date().timeIntervalSince(asrStart)
        let tokens = result.timings.map { SpeechToken(token: $0.token, start: $0.startTime, end: $0.endTime, confidence: Double($0.confidence)) }
        guard !boost.isEmpty else {
            return Transcription(raw: result.text, text: result.text, asrSeconds: asrSeconds, rescoreSeconds: 0, confidence: confidence, tokens: tokens)
        }
        // The rescorer leaves confident words alone; Apple's words went in as fully confident before they carried a
        // confidence, and still do.
        if case .apple = engine {
            result.timings = result.timings.map { TokenTiming(token: $0.token, tokenId: $0.tokenId, startTime: $0.startTime, endTime: $0.endTime, confidence: 1) }
        }

        let start = Date()
        let vocab = CustomVocabularyContext(terms: boost.map {
            CustomVocabularyTerm(text: $0.text, aliases: $0.aliases.isEmpty ? nil : $0.aliases)
        })
        let session = try await VocabularyBoostingSession(
            vocabulary: vocab, ctcModels: ctcModels,
            thresholds: .init(cbw: cbw, minSimilarity: min(minSimilarity, Pipeline.boostCandidateSimilarity)))
        let output = await session.rescore(
            text: result.text, tokenTimings: result.timings, audioSamples: samples)
        let rescoreSeconds = Date().timeIntervalSince(start)
        // Redone on our text rather than taking the rescorer's: its spotter rescue over-applies (#70).
        let replaced = (output?.replacements ?? []).compactMap { r in
            r.shouldReplace ? r.replacementWord.map { (span: r.originalWord, term: $0) } : nil
        }
        let text = Pipeline.applyBoosts(result.text, replaced, terms: boost, rescored: output?.text, minSimilarity: Double(minSimilarity))
        return Transcription(raw: result.text, text: Pipeline.splitFused(text, terms: boost), asrSeconds: asrSeconds, rescoreSeconds: rescoreSeconds,
                             confidence: confidence, tokens: tokens)
    }
}

struct SayError: Error, CustomStringConvertible { var description: String }

/// Text-to-speech test audio via `say`, for benchmarks and training data (#21).
public enum Speech {
    /// Synthesizes `text` into `cache` (once per text, voice and rate) and returns 16 kHz mono samples.
    public static func synthesize(_ text: String, voice: String? = nil, rate: Int? = nil, cache: URL) throws -> [Float] {
        let key = SHA256.hash(data: Data([text, voice ?? "", rate.map(String.init) ?? ""].joined(separator: "\u{0}").utf8))
            .prefix(8).map { String(format: "%02x", $0) }.joined()
        let file = cache.appendingPathComponent("\(key).aiff")
        if !FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
            let say = Process()
            say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            say.arguments = (voice.map { ["-v", $0] } ?? []) + (rate.map { ["-r", "\($0)"] } ?? []) + ["-o", file.path, "--", text]
            try say.run()
            say.waitUntilExit()
            guard say.terminationStatus == 0 else {
                try? FileManager.default.removeItem(at: file)
                throw SayError(description: "say failed (\(say.terminationStatus)) for voice \(voice ?? "default")")
            }
        }
        return try load(file)
    }

    /// Any audio file AVFoundation reads, as 16 kHz mono samples.
    public static func load(_ url: URL) throws -> [Float] { try AudioConverter().resampleAudioFile(url) }
}
