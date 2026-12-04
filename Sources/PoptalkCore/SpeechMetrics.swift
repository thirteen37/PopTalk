import Foundation

/// Word-level scoring of recognized text against what was said.
public enum SpeechMetrics {
    /// Lowercased words; anything but letters, digits and apostrophes separates words ("to-do" → "to", "do").
    public static func words(_ s: String) -> [String] {
        s.lowercased().replacingOccurrences(of: "’", with: "'")
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "'")).inverted)
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "'")) }
            .filter { !$0.isEmpty }
    }

    /// CTC forward algorithm: the log-likelihood of the token sequence `ids` over every alignment to the frames.
    /// - Parameter logProbs: Per frame, the log-probability of each token id; `blank` is the CTC blank's id.
    /// - Returns: `-infinity` when no alignment exists (more tokens than frames, an id outside the rows).
    public static func ctcLogLikelihood(_ logProbs: [[Float]], _ ids: [Int], blank: Int) -> Double {
        guard !logProbs.isEmpty else { return ids.isEmpty ? 0 : -.infinity }
        let ext = ids.reduce(into: [blank]) { $0 += [$1, blank] }
        func add(_ x: Double, _ y: Double) -> Double { let m = max(x, y); return m == -.infinity ? m : m + log(exp(x - m) + exp(y - m)) }
        func lp(_ t: Int, _ s: Int) -> Double { logProbs[t].indices.contains(ext[s]) ? Double(logProbs[t][ext[s]]) : -.infinity }
        var a = [Double](repeating: -.infinity, count: ext.count)
        a[0] = lp(0, 0)
        if ext.count > 1 { a[1] = lp(0, 1) }
        for t in logProbs.indices.dropFirst() {
            let p = a
            for s in ext.indices {
                var v = p[s]
                if s > 0 { v = add(v, p[s - 1]) }
                if s > 1, ext[s] != blank, ext[s] != ext[s - 2] { v = add(v, p[s - 2]) }
                a[s] = v + lp(t, s)
            }
        }
        return ext.count > 1 ? add(a[ext.count - 1], a[ext.count - 2]) : a[0]
    }

    /// Levenshtein alignment over words: edit count, the reference positions matched exactly, and the
    /// hypothesis position matched or substituted at each reference position.
    static func align(_ ref: [String], _ hyp: [String]) -> (errors: Int, matched: Set<Int>, pairs: [Int: Int]) {
        var d = [[Int]](repeating: [Int](repeating: 0, count: hyp.count + 1), count: ref.count + 1)
        for i in 0...ref.count { d[i][0] = i }
        for j in 0...hyp.count { d[0][j] = j }
        for i in stride(from: 1, through: ref.count, by: 1) {
            for j in stride(from: 1, through: hyp.count, by: 1) {
                d[i][j] = min(d[i - 1][j - 1] + (ref[i - 1] == hyp[j - 1] ? 0 : 1), d[i - 1][j] + 1, d[i][j - 1] + 1)
            }
        }
        var matched = Set<Int>(), pairs: [Int: Int] = [:], (i, j) = (ref.count, hyp.count)
        while i > 0, j > 0 {
            let same = ref[i - 1] == hyp[j - 1]
            if d[i][j] == d[i - 1][j - 1] + (same ? 0 : 1) {
                if same { matched.insert(i - 1) }
                pairs[i - 1] = j - 1
                (i, j) = (i - 1, j - 1)
            } else if d[i][j] == d[i - 1][j] + 1 { i -= 1 } else { j -= 1 }
        }
        return (d[ref.count][hyp.count], matched, pairs)
    }

    /// (substitutions + deletions + insertions) / reference words.
    public static func wer(reference: String, hypothesis: String) -> Double {
        let ref = words(reference)
        let errors = align(ref, words(hypothesis)).errors
        return ref.isEmpty ? Double(errors) : Double(errors) / Double(ref.count)
    }

    /// Fraction of `terms` present as whole-word sequences, ignoring case and punctuation. `nil` without terms.
    public static func termRecall(_ terms: [String], in text: String) -> Double? {
        guard !terms.isEmpty else { return nil }
        let hyp = " " + words(text).joined(separator: " ") + " "
        return Double(terms.filter { hyp.contains(" " + words($0).joined(separator: " ") + " ") }.count) / Double(terms.count)
    }

    /// Reference words boosting got right that raw recognition missed (`fixed`), and ones raw recognition
    /// heard correctly that boosting replaced, or heard wrong and boosting made a different word raw lacks (`broken`;
    /// #70: "3.30pm" → "PopTalk" for "three thirty pm" was wrong both times, so it counted as neither).
    public static func boostChanges(reference: String, raw: String, boosted: String) -> (fixed: Int, broken: Int) {
        let (ref, rawWords, boostedWords) = (words(reference), words(raw), words(boosted))
        let (r, b) = (align(ref, rawWords).matched, align(ref, boostedWords))
        let worse = b.pairs.filter { i, j in !r.contains(i) && !b.matched.contains(i) && !rawWords.contains(boostedWords[j]) }
        return (b.matched.subtracting(r).count, r.subtracting(b.matched).count + worse.count)
    }

    /// Expected terms heard in `raw` but not in `boosted`. Matched inside words, ignoring case, spaces and
    /// punctuation, so "Q3" counts as heard in "Q3OKRs": the loss boost precision misses (#30).
    public static func termsLost(_ terms: [String], raw: String, boosted: String) -> [String] {
        func squashed(_ s: String) -> String { words(s).joined() }
        let (r, b) = (squashed(raw), squashed(boosted))
        return terms.filter { r.contains(squashed($0)) && !b.contains(squashed($0)) }
    }
}

/// A recognizer's token: its text, audio time in seconds and confidence (the emitted token's softmax probability for
/// Parakeet, the run's `transcriptionConfidence` for Apple's). PoptalkBench `--confidences` (#164).
public struct SpeechToken: Codable, Sendable {
    public var token: String
    public var start: Double, end: Double, confidence: Double
    public init(token: String, start: Double, end: Double, confidence: Double) {
        (self.token, self.start, self.end, self.confidence) = (token, start, end, confidence)
    }
}

/// Speech-stage results for one run of an audio case.
public struct SpeechRun: Codable, Sendable {
    public var raw: String, boosted: String
    public var boostTerms: Int
    public var asrSeconds: Double, rescoreSeconds: Double
    public var werRaw: Double, werBoosted: Double, werFinal: Double
    public var recallRaw: Double?, recallBoosted: Double?, recallFinal: Double?
    public var boostFixed: Int, boostBroken: Int
    /// `SpeechMetrics.termsLost`; nil in results from before the metric.
    public var termsLost: [String]? = nil
    /// The hypothesis pick (#164, PoptalkBench `--pick`); nil without it.
    public var pick: PickRun? = nil
    /// PoptalkBench `--confidences` (#164); nil without it. `confidence`: the recognizer's own for the whole clip.
    /// `tokens`: of the raw text. `ctcRaw`, `ctcBoosted`: `SpeechMetrics.ctcLogLikelihood` of each text under the
    /// boost's CTC model; nil when the text has more tokens than the audio has frames.
    public var audioSeconds: Double? = nil, confidence: Double? = nil, tokens: [SpeechToken]? = nil
    public var ctcRaw: Double? = nil, ctcBoosted: Double? = nil

    public init(raw: String, boosted: String, boostTerms: Int, asrSeconds: Double, rescoreSeconds: Double,
                werRaw: Double, werBoosted: Double, werFinal: Double,
                recallRaw: Double?, recallBoosted: Double?, recallFinal: Double?, boostFixed: Int, boostBroken: Int) {
        self.raw = raw
        self.boosted = boosted
        self.boostTerms = boostTerms
        self.asrSeconds = asrSeconds
        self.rescoreSeconds = rescoreSeconds
        self.werRaw = werRaw
        self.werBoosted = werBoosted
        self.werFinal = werFinal
        self.recallRaw = recallRaw
        self.recallBoosted = recallBoosted
        self.recallFinal = recallFinal
        self.boostFixed = boostFixed
        self.boostBroken = boostBroken
    }

    /// Scores raw and boosted recognition and the pipeline's `final` text against `reference`.
    /// `finalReference` (`BenchCase.written`) scores `final` when the intended text differs from what was said.
    public init(reference: String, finalReference: String? = nil, terms: [String], raw: String, boosted: String, final: String,
                boostTerms: Int, asrSeconds: Double, rescoreSeconds: Double) {
        let changes = SpeechMetrics.boostChanges(reference: reference, raw: raw, boosted: boosted)
        self.init(raw: raw, boosted: boosted, boostTerms: boostTerms, asrSeconds: asrSeconds, rescoreSeconds: rescoreSeconds,
                  werRaw: SpeechMetrics.wer(reference: reference, hypothesis: raw),
                  werBoosted: SpeechMetrics.wer(reference: reference, hypothesis: boosted),
                  werFinal: SpeechMetrics.wer(reference: finalReference ?? reference, hypothesis: final),
                  recallRaw: SpeechMetrics.termRecall(terms, in: raw),
                  recallBoosted: SpeechMetrics.termRecall(terms, in: boosted),
                  recallFinal: SpeechMetrics.termRecall(terms, in: final),
                  boostFixed: changes.fixed, boostBroken: changes.broken)
        termsLost = SpeechMetrics.termsLost(terms, raw: raw, boosted: boosted)
    }
}

/// The hypothesis pick's stage in one run of an audio case (#164). `raw` and `boosted` stay the default recognizer's.
public struct PickRun: Codable, Sendable {
    /// Hypotheses heard, and those with different words. The cleanup model scores only when `distinct` > 1.
    public var candidates: Int, distinct: Int
    /// The speech model whose hypothesis went to cleanup, that text, and whether it isn't the default's.
    public var picked: String, text: String, changed: Bool
    public var scoreSeconds: Double
    /// Every recognizer and its boost, wall time; and that less the default recognizer's own pass. Side by side that
    /// pass is itself slower, so the cost is `asrWallSeconds` against a run without `--pick`.
    public var asrWallSeconds: Double, extraAsrSeconds: Double
    public var werPicked: Double, recallPicked: Double?

    public init(_ p: HypPicked, models: [String], reference: String, terms: [String], asrWallSeconds: Double, defaultSeconds: Double) {
        (candidates, distinct, picked, text, changed) = (p.candidates, p.distinct, models[p.index], p.text, p.changed)
        (scoreSeconds, self.asrWallSeconds, extraAsrSeconds) = (p.seconds, asrWallSeconds, asrWallSeconds - defaultSeconds)
        (werPicked, recallPicked) = (SpeechMetrics.wer(reference: reference, hypothesis: p.text), SpeechMetrics.termRecall(terms, in: p.text))
    }
}

public struct SpeechSummary: Sendable {
    public var runs: Int, passed: Int
    /// Mean per-utterance WER. ponytail: not corpus WER; fine while utterances are similar in length.
    public var werRaw: Double, werBoosted: Double, werFinal: Double
    public var recallRaw: Double?, recallBoosted: Double?, recallFinal: Double?
    public var boostFixed: Int, boostBroken: Int
    /// Total `SpeechRun.termsLost`; nil when no run recorded it.
    public var termsLost: Int?
    /// fixed / (fixed + broken): of the words boosting changed, how many it changed for the better.
    public var boostPrecision: Double? { boostFixed + boostBroken == 0 ? nil : Double(boostFixed) / Double(boostFixed + boostBroken) }
    public var asrMedian: Double, rescoreMedian: Double, llmMedian: Double
}

func median(_ xs: [Double]) -> Double {
    let t = xs.sorted(), mid = t.count / 2
    return t.isEmpty ? 0 : t.count % 2 == 1 ? t[mid] : (t[mid - 1] + t[mid]) / 2
}

extension BenchReport {
    /// - Parameter audio: only cases with this `BenchCaseResult.audio` source; nil for all.
    public func speechSummary(audio: String? = nil) -> SpeechSummary? {
        let runs = cases.filter { audio == nil || $0.audio == audio }.flatMap(\.runs).filter { $0.speech != nil }
        let s = runs.map { $0.speech! }
        guard !s.isEmpty else { return nil }
        func mean(_ xs: [Double]) -> Double { xs.reduce(0, +) / Double(xs.count) }
        func meanOpt(_ xs: [Double?]) -> Double? { let v = xs.compactMap { $0 }; return v.isEmpty ? nil : mean(v) }
        return SpeechSummary(
            runs: runs.count, passed: runs.filter(\.passed).count,
            werRaw: mean(s.map(\.werRaw)), werBoosted: mean(s.map(\.werBoosted)), werFinal: mean(s.map(\.werFinal)),
            recallRaw: meanOpt(s.map(\.recallRaw)), recallBoosted: meanOpt(s.map(\.recallBoosted)), recallFinal: meanOpt(s.map(\.recallFinal)),
            boostFixed: s.map(\.boostFixed).reduce(0, +), boostBroken: s.map(\.boostBroken).reduce(0, +),
            termsLost: s.contains { $0.termsLost != nil } ? s.map { $0.termsLost?.count ?? 0 }.reduce(0, +) : nil,
            asrMedian: median(s.map(\.asrSeconds)), rescoreMedian: median(s.map(\.rescoreSeconds)), llmMedian: median(runs.map(\.seconds)))
    }

    /// One block per audio source when a run mixes them (#99: real-voice recordings and synthesized `speak`).
    func speechTable() -> String? {
        let sources = Set(cases.filter { $0.runs.contains { $0.speech != nil } }.compactMap(\.audio)).sorted()
        guard sources.count > 1 else { return speechTable(audio: nil) }
        return sources.compactMap { speechTable(audio: $0) }.joined(separator: "\n\n")
    }

    func speechTable(audio: String?) -> String? {
        guard let s = speechSummary(audio: audio) else { return nil }
        func pct(_ x: Double?) -> String { x.map { String(format: "%5.1f%%", 100 * $0) } ?? "     -" }
        let head = audio.map { "speech \($0.padding(toLength: 5, withPad: " ", startingAt: 0)) " } ?? "speech     "
        return """
            \(head)pass \(s.passed)/\(s.runs)   boost fixed \(s.boostFixed) broken \(s.boostBroken) lost \(s.termsLost.map(String.init) ?? "-") precision \(pct(s.boostPrecision))
                         raw   boosted    final
            WER       \(pct(s.werRaw))    \(pct(s.werBoosted))   \(pct(s.werFinal))
            recall    \(pct(s.recallRaw))    \(pct(s.recallBoosted))   \(pct(s.recallFinal))
            \(String(format: "median    asr %.2fs  rescore %.3fs  llm %.2fs", s.asrMedian, s.rescoreMedian, s.llmMedian))
            """ + (pickTable(audio: audio).map { "\n" + $0 } ?? "")
    }

    /// The hypothesis pick's lines (#164), for runs that have one: counts and milliseconds only.
    func pickTable(audio: String?) -> String? {
        let s = cases.filter { audio == nil || $0.audio == audio }.flatMap(\.runs).compactMap(\.speech).filter { $0.pick != nil }
        guard !s.isEmpty else { return nil }
        let p = s.map { $0.pick! }
        func mean(_ xs: [Double]) -> Double { xs.isEmpty ? 0 : 100 * xs.reduce(0, +) / Double(xs.count) }
        func ms(_ xs: [Double]) -> String {
            let t = xs.sorted()
            return t.isEmpty ? "-" : String(format: "p50 %.0f p90 %.0f", 1000 * median(t), 1000 * t[Int((0.9 * Double(t.count)).rounded(.up)) - 1])
        }
        let better = s.filter { $0.pick!.werPicked < $0.werBoosted }.count, worse = s.filter { $0.pick!.werPicked > $0.werBoosted }.count
        let by = Dictionary(grouping: p.filter(\.changed), by: \.picked).map { "\($0.key) \($0.value.count)" }.sorted().joined(separator: ", ")
        return """
            pick      \(p.count) runs: candidates differ in \(p.filter { $0.distinct > 1 }.count), pick changed the transcript in \(p.filter(\.changed).count)\(by.isEmpty ? "" : " (\(by))"), WER better \(better) worse \(worse)
            \(String(format: "          WER boosted %.1f%% -> picked %.1f%%   recall %.1f%% -> %.1f%%", mean(s.map(\.werBoosted)), mean(p.map(\.werPicked)), mean(s.compactMap(\.recallBoosted)), mean(p.compactMap(\.recallPicked))))
                      ms: score \(ms(p.filter { $0.distinct > 1 }.map(\.scoreSeconds))) (runs scored), extra asr \(ms(p.map(\.extraAsrSeconds))), all asr \(ms(p.map(\.asrWallSeconds)))
            """
    }

    /// Per-case changes in boosted recognition, and changed speech summary metrics.
    static func compareSpeech(_ a: BenchReport, _ b: BenchReport) -> [String] {
        let bByID = Dictionary(b.cases.map { ($0.id, $0) }, uniquingKeysWith: { x, _ in x })
        var lines = a.cases.compactMap { ca -> String? in
            guard let x = ca.runs.first?.speech?.boosted, let y = bByID[ca.id]?.runs.first?.speech?.boosted, x != y else { return nil }
            return "changed   \(ca.id) boosted: \"\(x)\" → \"\(y)\""
        }
        guard let sa = a.speechSummary(), let sb = b.speechSummary() else { return lines }
        let metrics: [(String, Double?, Double?)] = [
            ("werRaw", sa.werRaw, sb.werRaw), ("werBoosted", sa.werBoosted, sb.werBoosted), ("werFinal", sa.werFinal, sb.werFinal),
            ("recallRaw", sa.recallRaw, sb.recallRaw), ("recallBoosted", sa.recallBoosted, sb.recallBoosted),
            ("recallFinal", sa.recallFinal, sb.recallFinal), ("boostPrecision", sa.boostPrecision, sb.boostPrecision),
        ]
        func f(_ x: Double?) -> String { x.map { String(format: "%.3f", $0) } ?? "-" }
        lines += metrics.filter { f($0.1) != f($0.2) }.map { "speech \($0.0) \(f($0.1)) → \(f($0.2))" }
        func n(_ x: Int?) -> String { x.map(String.init) ?? "-" }
        if sa.termsLost != sb.termsLost { lines.append("speech termsLost \(n(sa.termsLost)) → \(n(sb.termsLost))") }
        return lines
    }
}
