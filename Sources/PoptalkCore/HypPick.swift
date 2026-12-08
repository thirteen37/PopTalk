import Foundation

/// The hypothesis pick (#164; the default speech model, `ModelSettings.bestOf`, since #172): several recognizers hear
/// one dictation, and the cleanup model's total log-probability of each hypothesis as the prompt's transcript picks the
/// one cleanup gets.
public enum HypPick {
    /// The UserDefaults keys. `models`: before #172, the Settings toggle's extra speech models; `ModelSettings.migrate`
    /// turns a non-empty one into `bestOf`. `margin`: nats, no UI; unset is `defaultMargin`. `details`: the outcome
    /// overlay shows what each recognizer heard (`groups`), Settings > Advanced; off by default.
    public enum Key { public static let models = "hypothesisPick", margin = "hypothesisPickMargin", details = "showSpeechModelDetails" }
    public static let settingModels = "v2,v3,ultra"  // `bestOf`'s recognizers, the default first
    public static let defaultMargin = 1.0  // #164: as good as 0 on history replay, with fewer picks made worse

    /// The recognizers a speech model setting runs, the default first. `bestOf` needs the MLX provider (its model
    /// scores the transcripts; else v2 alone) and runs only the extras `downloaded` says are there, so it is v2 alone
    /// until v3 and Ultra have downloaded. Any other id is itself.
    public static func recognizers(_ speechModel: String, provider: String, downloaded: (String) -> Bool) -> [String] {
        guard speechModel == ModelSettings.bestOf else { return [speechModel] }
        let all = settingModels.split(separator: ",").map(String.init)
        return provider == "mlx" ? [all[0]] + all.dropFirst().filter(downloaded) : [all[0]]
    }

    /// The extra speech models of a `Key.models` value, without `primary` or repeats.
    public static func models(_ value: String?, primary: String) -> [String] {
        var seen: Set = [primary]
        return (value ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// The default hypothesis, then each alternate with other words (`SpeechMetrics.words`: case and punctuation
    /// don't count) than every candidate before it. An alternate with no words is none.
    public static func candidates(_ heard: String, alternates: [String]) -> [String] {
        var seen: Set = [SpeechMetrics.words(heard)]
        return [heard] + alternates.filter { let w = SpeechMetrics.words($0); return !w.isEmpty && seen.insert(w).inserted }
    }

    /// The best-scored candidate's index; the default's (0) unless that one beats it by more than `margin`.
    public static func choose(_ scores: [Double], margin: Double = 0) -> Int {
        guard let first = scores.first, !first.isNaN else { return scores.firstIndex { !$0.isNaN } ?? 0 }
        var best = 0
        for (i, s) in scores.enumerated() where s > scores[best] { best = i }
        return scores[best] > first + margin ? best : 0
    }

    /// A speech model's name without what the Parakeet models share: "v2", "v3", "Ultra". An unknown id as is.
    public static func shortName(_ id: String) -> String {
        (ModelSettings.speechModels.first { $0.id == id }?.name ?? id)
            .replacingOccurrences(of: "Parakeet ", with: "").replacingOccurrences(of: "TDT ", with: "")
    }

    /// The outcome overlay's line per transcript: recognizers with the same words (`SpeechMetrics.words`) share one,
    /// in the picked recognizer's text if it is among them, else the first's. None when all have the same words.
    public static func groups(_ candidates: [HypCandidate]) -> [PickGroup] {
        var keys: [[String]] = [], groups: [PickGroup] = []
        for c in candidates {
            let (w, name) = (SpeechMetrics.words(c.transcript), shortName(c.model))
            if let i = keys.firstIndex(of: w) {
                groups[i].label += ", " + name
                if c.picked { (groups[i].text, groups[i].picked) = (c.transcript, true) }
            } else {
                keys.append(w)
                groups.append(PickGroup(label: name, text: c.transcript, picked: c.picked))
            }
        }
        return groups.count > 1 ? groups : []
    }
}

/// One recognizer's hypothesis in a pick: its `ModelSettings.speechModels` id and boosted transcript. Stored in the
/// opt-in history (`HistoryRequest.candidates`) only.
public struct HypCandidate: Codable, Equatable, Sendable {
    public var model: String
    public var transcript: String
    public var picked: Bool

    public init(model: String, transcript: String, picked: Bool) {
        (self.model, self.transcript, self.picked) = (model, transcript, picked)
    }
}

/// A line of the outcome overlay's candidates (`HypPick.groups`): "v2, v3" and what they heard.
public struct PickGroup: Equatable, Sendable {
    public var label: String
    public var text: String
    public var picked: Bool
}

/// What `Pipeline.pickHypothesis` chose. `index`: into the default followed by the alternates, as given.
public struct HypPicked: Sendable, Equatable {
    public var text: String
    public var index = 0
    public var candidates: Int
    public var distinct: Int
    /// The scoring call's seconds; 0 without one.
    public var seconds = 0.0
    public var changed: Bool { index != 0 }
}

extension Pipeline {
    /// The total log-probability of each chat's transcript; the chats differ only there (MLX: `MLXProvider.hypScore`).
    public typealias HypScore = @Sendable (_ model: String, _ chats: [[ChatMessage]]) async throws -> [Double]

    /// Picks among `heard` and `alternates` (other recognizers' hypotheses, boosted alike) the one `score` rates the
    /// likeliest transcript of the cleanup prompt for `context`: the system prompt, screen and vocabulary of the
    /// cleanup call that follows, so their KV is shared with it. Each is scored as heard, without the prepass.
    /// Every candidate gets the screen the longest would (`cleanupContext`). One distinct candidate: no call. A failed
    /// call keeps `heard`.
    public func pickHypothesis(_ heard: String, alternates: [String], context: ScreenSnapshot, cleanup: CleanupLevel = .clean,
                               margin: Double = 0, score: HypScore) async -> HypPicked {
        let texts = HypPick.candidates(heard, alternates: alternates)
        var picked = HypPicked(text: heard, candidates: 1 + alternates.count, distinct: texts.count)
        guard texts.count > 1 else { return picked }
        let words = texts.map { $0.split(whereSeparator: \.isWhitespace).count }.max()!
        let seen = Self.cleanupContext(context, words: words)
        let chats = texts.map {
            Prompts.dictation(model: cleanupModel, transcript: $0, context: seen, vocabulary: vocabulary.terms, cleanup: levels ? cleanup : .clean)
        }
        let start = Date()
        let scores = try? await score(cleanupModel, chats)
        picked.seconds = Date().timeIntervalSince(start)
        guard let scores, scores.count == texts.count else { return picked }
        picked.text = texts[HypPick.choose(scores, margin: margin)]
        picked.index = ([heard] + alternates).firstIndex(of: picked.text) ?? 0
        return picked
    }
}
