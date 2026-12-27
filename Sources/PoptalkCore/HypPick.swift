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

    /// The recognizers a speech model setting runs, the default first. `bestOf` runs only the extras `downloaded` says
    /// are there, so it is v2 alone until v3 and Ultra have downloaded. Any other id is itself.
    public static func recognizers(_ speechModel: String, downloaded: (String) -> Bool) -> [String] {
        guard speechModel == ModelSettings.bestOf else { return [speechModel] }
        let all = settingModels.split(separator: ",").map(String.init)
        return [all[0]] + all.dropFirst().filter(downloaded)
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

    /// `texts` with "you" where one has a texter's "U" (Parakeet Ultra) and another heard "you" in that place. A "U" no
    /// other recognizer heard as "you" stays: it may be the letter. All stay when one heard it next to another single
    /// letter ("C P U"), a spelling another misheard as "you".
    public static func spellingYou(_ texts: [String]) -> [String] {
        let tokens = texts.map { WordDiff.tokens($0) }, keys = tokens.map { $0.map { $0.key.lowercased() } }
        let letter = { (w: String) in w.count == 1 && w.first!.isLetter && w != "a" && w != "i" }
        guard !keys.contains(where: { k in zip(k, k.dropFirst()).contains { letter($0) && letter($1) && ($0 == "u" || $1 == "u") } })
        else { return texts }
        return texts.indices.map { i in
            guard keys[i].contains("u") else { return texts[i] }
            var hits = Set<Int>()
            for other in keys where other.contains("you") {
                for (a, b) in SpeechMetrics.align(keys[i], other).pairs where keys[i][a] == "u" && other[b] == "you" { hits.insert(a) }
            }
            var out = texts[i]
            for h in hits.sorted(by: >) {  // from the end, so earlier ranges stay valid
                let t = tokens[i][h]
                let word = texts[i][t.range].replacing(/[Uu]/, with: t.sentenceStart && t.key == "U" ? "You" : "you")
                out.replaceSubrange(t.range, with: word)
            }
            return out
        }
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

    /// The outcome overlay's speech model details (#184): a row per place the `groups` disagree, words compared as
    /// `SpeechMetrics.words` does (case doesn't count). Each row has up to `before` words of the picked text before it
    /// and `after` after ("…" where more were left out), and what each group heard there, the picked one first,
    /// groups that heard the same sharing it. `span`: the picked words, in the picked group's text.
    public static func differences(_ groups: [PickGroup], before: Int = 2, after: Int = 1) -> [PickDiff] {
        guard let ref = groups.firstIndex(where: \.picked) ?? groups.indices.first else { return [] }
        let p = WordDiff.tokens(groups[ref].text)
        let caseless = { (a: WordDiff.Token, b: WordDiff.Token) in a.key.lowercased() == b.key.lowercased() }
        // Per group: its tokens, the token of it each picked word matched, and the picked ranges it differs over.
        var heard: [(tokens: [WordDiff.Token], match: [Int?])] = [], spans: [Range<Int>] = []
        for g in groups {
            let t = WordDiff.tokens(g.text)
            var match = [Int?](repeating: nil, count: p.count), (i, start) = (0, nil as Int?)
            for op in WordDiff.align(p, t, removedFirst: true, same: caseless) {
                switch op {
                case .keep(let a, let b):
                    if let s = start { spans.append(s..<a); start = nil }
                    (match[a], i) = (b, a + 1)
                case .remove(let a): start = start ?? a; i = a + 1
                case .add: start = start ?? i
                }
            }
            if let s = start { spans.append(s..<p.count) }
            heard.append((t, match))
        }
        // Spans that overlap or touch are one row, so the words either side of a row are heard alike by every group.
        var rows: [Range<Int>] = []
        for s in spans.sorted(by: { ($0.lowerBound, $0.upperBound) < ($1.lowerBound, $1.upperBound) }) {
            if let last = rows.last, s.lowerBound <= last.upperBound { rows[rows.count - 1] = last.lowerBound..<max(last.upperBound, s.upperBound) }
            else { rows.append(s) }
        }
        func words(_ text: String, _ t: [WordDiff.Token], _ r: Range<Int>) -> String {
            r.isEmpty ? "" : String(text[t[r.lowerBound].range.lowerBound..<t[r.upperBound - 1].range.upperBound])
        }
        return rows.map { r in
            var found: [(text: String, key: [String], groups: [Int])] = []
            for k in [ref] + groups.indices.filter({ $0 != ref }) {
                let (t, match) = heard[k]
                let lo = r.lowerBound > 0 ? match[r.lowerBound - 1]! + 1 : 0, hi = r.upperBound < p.count ? match[r.upperBound]! : t.count
                let text = words(groups[k].text, t, lo..<hi), key = SpeechMetrics.words(text)
                if let v = found.firstIndex(where: { $0.key == key }) { found[v].groups.append(k) } else { found.append((text, key, [k])) }
            }
            let variants = found.enumerated().map { n, v in
                PickVariant(text: v.text, label: v.groups.sorted().map { groups[$0].label }.joined(separator: ", "), picked: n == 0)
            }
            let b = max(0, r.lowerBound - before), a = min(p.count, r.upperBound + after), text = groups[ref].text
            return PickDiff(before: (b > 0 ? "…" : "") + words(text, p, b..<r.lowerBound),
                            after: words(text, p, r.upperBound..<a) + (a < p.count ? "…" : ""),
                            variants: variants,
                            span: r.isEmpty ? nil : p[r.lowerBound].range.lowerBound..<p[r.upperBound - 1].range.upperBound)
        }
    }
}

/// A row of `HypPick.differences`: the words around a disagreement and what each group heard there.
public struct PickDiff: Equatable, Sendable {
    public var before: String
    public var after: String
    public var variants: [PickVariant]
    public var span: Range<String.Index>?
}

/// What one or more groups heard at a `PickDiff`: "sync", heard by "v3, Ultra", the picked one.
public struct PickVariant: Equatable, Sendable {
    public var text: String
    public var label: String
    public var picked: Bool

    public init(text: String, label: String, picked: Bool) { (self.text, self.label, self.picked) = (text, label, picked) }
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
        // A "u" for "you" is a spelling, not another hearing: no candidate wins or loses by it.
        let given = HypPick.spellingYou([heard] + alternates)
        let texts = HypPick.candidates(given[0], alternates: Array(given.dropFirst()))
        var picked = HypPicked(text: given[0], candidates: 1 + alternates.count, distinct: texts.count)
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
        picked.index = given.firstIndex(of: picked.text) ?? 0
        return picked
    }
}
