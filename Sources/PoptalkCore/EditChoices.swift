import Foundation

/// The changes offered when an edit gives up ("change X to Y" with X not found, or Y heard as X): up to four, from what
/// every recognizer heard and the words around. Only ever offered, never applied. No model; the weights were fitted on
/// past edits (training/edit_choices).
public enum EditChoices {
    public static let most = 4
    /// The four best old words are combined with every new one.
    private static let olds = 4

    enum Weight {
        static let oldSaid = 0.81, oldClosest = 2.26, oldMean = 1.96, oldExtraWord = -1.64
        static let newSaid = 0.86, newBoosted = 0.86, newClosest = 0.06, newMean = 0.14, newAround = 0.74, newSameLetters = 0.5
    }

    /// `result` with `choices` when it is an edit that gave up on a change of words; as it was otherwise. `boosted`: what
    /// each recognizer heard; `raw`: the same without the vocabulary boost. `terms`: saved vocabulary and boost terms.
    public static func offered(_ result: PipelineResult, selection: String, boosted: [String], raw: [String], context: ScreenSnapshot,
                               terms: [String]) -> PipelineResult {
        guard [.error(Pipeline.notFound), .nothing].contains(result.outcome), !selection.isEmpty else { return result }
        let start = Date()
        let around = [String(context.text.suffix(4000)), String(context.ocrText.prefix(3000))].flatMap(words) + terms
        let found = ranked(selection: selection, boosted: boosted, raw: raw, around: around)
        var seen = Set<String>(), choices: [NearestChange] = []
        for c in [result.nearest].compactMap({ $0 }) + found where choices.count < most && seen.insert(c.text).inserted { choices.append(c) }
        var out = result
        out.trace.append(StageRecord("choices", fired: choices.count > 1, seconds: Date().timeIntervalSince(start), note: "\(choices.count)"))
        guard let first = choices.first else { return out }
        (out.outcome, out.nearest, out.choices) = (.error(Pipeline.notFound), first, choices)
        return out
    }

    /// The changes to `selection`, best first, without repeats.
    static func ranked(selection: String, boosted: [String], raw: [String], around: [String]) -> [NearestChange] {
        let pairs = { (texts: [String]) in texts.compactMap { Pipeline.spokenChange(Pipeline.stripHesitations($0)) }.filter { Pipeline.isOfferable($0.y) } }
        let main = pairs(boosted), all = main + pairs(raw)
        guard !all.isEmpty else { return [] }
        let xs = all.map(\.x), ys = all.map(\.y), mainYs = main.map(\.y)

        // Every run of 1 to 3 words, once.
        let ns = selection as NSString
        let tokens = Pipeline.token.matches(in: selection, range: NSRange(location: 0, length: min(ns.length, 3000))).map(\.range)
        var seen = Set<String>(), old: [(text: String, score: Double)] = []
        for i in tokens.indices {
            for n in 0..<min(3, tokens.count - i) {
                let text = ns.substring(with: NSUnionRange(tokens[i], tokens[i + n]))
                guard seen.insert(text).inserted else { continue }
                let near = closeness(text, xs)
                old.append((text, Weight.oldSaid * share(text, xs) + Weight.oldClosest * near.most + Weight.oldMean * near.mean + Weight.oldExtraWord * Double(n)))
            }
        }
        // Stable: ties go to the earlier run.
        old = Array(sorted(old).prefix(olds))

        var new: [(text: String, score: Double)] = [], known = Set<String>()
        let pool = Set(around.map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.count > 1 })
        let candidates = ys + pool.map { ($0, closeness($0, ys).most) }.filter { $0.1 >= 0.6 }
            .sorted { ($1.1, $0.0) < ($0.1, $1.0) }.prefix(40).map(\.0)
        for y in candidates where known.insert(y).inserted {
            let near = closeness(y, ys)
            new.append((y, Weight.newSaid * share(y, ys) + Weight.newBoosted * share(y, mainYs) + Weight.newClosest * near.most
                + Weight.newMean * near.mean + (pool.contains(y) ? Weight.newAround : 0)))
        }

        var both: [(text: (String, String), score: Double)] = []
        let oldSum = logSum(old.map(\.score))
        for x in old {
            let to = new.filter { $0.text != x.text }.map { ($0.text, $0.score + (squash($0.text) == squash(x.text) ? Weight.newSameLetters : 0)) }
            let sum = logSum(to.map(\.1))
            both += to.map { ((x.text, $0.0), x.score - oldSum + $0.1 - sum) }
        }
        var used = Set<[String]>()
        return sorted(both).compactMap { c in
            let (x, y) = c.text
            guard used.insert([squash(x), squash(y)]).inserted,
                  let text = Pipeline.replacingWord(x, with: y, in: selection, followCase: true), text != selection else { return nil }
            return NearestChange(from: x, to: y, text: text)
        }
    }

    /// Best first; ties keep their order.
    private static func sorted<T>(_ all: [(text: T, score: Double)]) -> [(text: T, score: Double)] {
        all.enumerated().sorted { ($1.element.score, $0.offset) < ($0.element.score, $1.offset) }.map(\.element)
    }

    private static func words(_ s: String) -> [String] {
        Pipeline.token.matches(in: s, range: NSRange(location: 0, length: (s as NSString).length)).map { (s as NSString).substring(with: $0.range) }
    }

    private static func squash(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }

    /// The part of `heard` that is `s`, spacing, case and punctuation aside.
    private static func share(_ s: String, _ heard: [String]) -> Double {
        heard.isEmpty ? 0 : Double(heard.count { squash($0) == squash(s) }) / Double(heard.count)
    }

    private static func closeness(_ s: String, _ heard: [String]) -> (most: Double, mean: Double) {
        let all = heard.map { similarity(s, $0) }
        return (all.max() ?? 0, all.reduce(0, +) / Double(max(all.count, 1)))
    }

    /// By sound, 0 to 1: the folded spellings, or their average with the consonant skeletons.
    static func similarity(_ a: String, _ b: String) -> Double {
        let (a, b) = (Pipeline.soundFold(squash(a)), Pipeline.soundFold(squash(b)))
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        func near(_ a: String, _ b: String) -> Double { 1 - Double(Pipeline.levenshtein(Array(a), Array(b))) / Double(max(a.count, b.count)) }
        let whole = near(a, b)
        return max(whole, (whole + near(Pipeline.skeleton(a), Pipeline.skeleton(b))) / 2)
    }

    private static func logSum(_ scores: [Double]) -> Double {
        guard let top = scores.max() else { return 0 }
        return top + log(scores.reduce(0) { $0 + exp($1 - top) })
    }
}
