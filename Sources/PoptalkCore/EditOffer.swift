import Foundation

/// The change offered when an edit gives up ("change X to Y" with X not found, or Y heard as X), from what every
/// recognizer heard and the words around. Only ever offered, never applied. No model; the weights were fitted on past
/// edits (training/edit_choices). The best change is offered, and the next two are a tap away: no untrained model told them
/// apart better than this order.
public enum EditOffer {
    /// The four best old words are combined with every new one.
    private static let olds = 4

    enum Weight {
        static let oldSaid = 0.81, oldClosest = 2.26, oldMean = 1.96, oldExtraWord = -1.64
        static let newSaid = 0.86, newBoosted = 0.86, newClosest = 0.06, newMean = 0.14, newAround = 0.74, newSameLetters = 0.5
    }

    /// `result` with `nearest` set when it is an edit that gave up on a change of words and has none, and `others`: the
    /// next best changes after it, or after a change that was made while the recognizers heard different words.
    /// `boosted`: what each recognizer heard; `raw`: the same without the vocabulary boost. `terms`: saved vocabulary
    /// and boost terms.
    public static func offered(_ result: PipelineResult, selection: String, boosted: [String], raw: [String], context: ScreenSnapshot,
                               terms: [String]) -> PipelineResult {
        let gaveUp = [.error(Pipeline.notFound), .nothing].contains(result.outcome)
        var made: String?
        if case .replaceSelection(let text, _) = result.outcome, !result.asHeard, differ(boosted, selection: selection) { made = text }
        guard gaveUp || made != nil, !selection.isEmpty else { return result }
        let start = Date()
        let around = [String(context.text.suffix(4000)), String(context.ocrText.prefix(3000))].flatMap(words) + terms
        let all = ranked(selection: selection, boosted: boosted, raw: raw, around: around)
        var out = result
        // Each another word: not one that only differs in capitals or marks, and not the same one again for other old words.
        let rest = { (text: String, to: String?) -> [NearestChange] in
            var used = Set(all.filter { squash($0.text) == squash(text) }.map { squash($0.to) })
            used.formUnion(EditCheck.changes(selection, text).map { squash($0.new.joined()) })
            if let to { used.insert(squash(to)) }
            return Array(all.filter { squash($0.text) != squash(text) && used.insert(squash($0.to)).inserted }.prefix(2))
        }
        if let made {
            out.others = rest(made, nil)
            out.trace.append(StageRecord("others", fired: !out.others.isEmpty, seconds: Date().timeIntervalSince(start)))
            return out
        }
        if let near = result.nearest { out.others = rest(near.text, near.to); return out }
        let best = all.first ?? saidAgain(boosted, selection: selection)
        out.trace.append(StageRecord("offer", fired: best != nil, seconds: Date().timeIntervalSince(start)))
        if let best { (out.outcome, out.nearest, out.others) = (.error(Pipeline.notFound), best, rest(best.text, best.to)) }
        return out
    }

    /// Whether the recognizers heard different new words in a "change X to Y", or not all heard one.
    private static func differ(_ heard: [String], selection: String) -> Bool {
        let ys = heard.map { Pipeline.spokenChange(Pipeline.editSaid($0, selection: selection)).map { squash($0.y) } }
        return Set(ys).count > 1
    }

    /// The selection said again instead of an instruction, to fix a word in it: the hearing nearly the same as the
    /// selection but not the same, as one change of the words that differ. The one most recognizers agree on; ties go to
    /// the earlier one.
    static func saidAgain(_ heard: [String], selection: String) -> NearestChange? {
        let old = tokens(selection)
        guard old.count >= 4, old.count <= 300 else { return nil }
        let near = heard.map { Pipeline.stripHesitations($0) }.filter { h in
            let new = SpeechMetrics.words(h), was = SpeechMetrics.words(selection)
            return new != was && Pipeline.changeParts(h) == nil
                && 10 * SpeechMetrics.align(was, new).matched.count >= 6 * max(was.count, new.count)
        }
        let votes = Dictionary(near.map { (SpeechMetrics.words($0), 1) }, uniquingKeysWith: +)
        guard let most = votes.values.max() else { return nil }
        // On a tie, one without words that are in no dictionary (and not in the selection) first: those are misheard.
        let tied = near.filter { votes[SpeechMetrics.words($0)] == most }, was = Set(SpeechMetrics.words(selection))
        let said = tied.first { SpeechMetrics.words($0).allSatisfy { was.contains($0) || Pipeline.isCommonWord($0) } } ?? tied[0]
        let new = tokens(said)
        var p = zip(old, new).prefix { $0.0.key == $0.1.key }.count
        var q = min(zip(old.reversed(), new.reversed()).prefix { $0.0.key == $0.1.key }.count, min(old.count, new.count) - p)
        // Words only added or only left out: with the word next to them, to have something to name.
        if p + q == min(old.count, new.count) { if p > 0 { p -= 1 } else if q > 0 { q -= 1 } }
        guard p + q < old.count, p + q < new.count else { return nil }
        let from = NSUnionRange(old[p].range, old[old.count - q - 1].range), to = NSUnionRange(new[p].range, new[new.count - q - 1].range)
        let ns = selection as NSString, put = (said as NSString).substring(with: to)
        let text = ns.replacingCharacters(in: from, with: put)
        return text == selection ? nil : NearestChange(from: ns.substring(with: from), to: put, text: text)
    }

    /// Only a part of the selection said again ("raft" over "Print it with a draft underneath."): the change of the run
    /// that sounds like it. Nil when nothing there does (it is new text for the selection), or it is there as said.
    static func partSaidAgain(_ said: String, selection: String) -> NearestChange? {
        let said = Pipeline.trimmedSpan(said), key = squash(said), n = tokens(said).count, old = tokens(selection), ns = selection as NSString
        guard n > 0, key.count > 2, old.count >= n + 2, old.count <= 300, Pipeline.isOfferable(said) else { return nil }
        let runs = (max(1, n - 1)...(n + 1)).flatMap { k in (0...(old.count - k)).map { ns.substring(with: NSUnionRange(old[$0].range, old[$0 + k - 1].range)) } }
        guard !runs.contains(where: { squash($0) == key }),
              let best = runs.map({ ($0, Pipeline.soundSimilarity(squash($0), key)) }).max(by: { $0.1 < $1.1 }), best.1 >= Pipeline.soundSpanMin else { return nil }
        // Its capital is only the recognizer's start of a sentence.
        let first = tokens(said)[0].key, to = Pipeline.isCommonWord(first) ? first + said.dropFirst(first.count) : said
        guard let text = Pipeline.replacingWord(best.0, with: to, in: selection, followCase: true), text != selection else { return nil }
        return NearestChange(from: best.0, to: to, text: text)
    }

    private static func tokens(_ s: String) -> [(key: String, range: NSRange)] {
        Pipeline.token.matches(in: s, range: NSRange(location: 0, length: (s as NSString).length))
            .map { ((s as NSString).substring(with: $0.range).lowercased().replacingOccurrences(of: "’", with: "'"), $0.range) }
    }

    /// The changes to `selection`, best first, without repeats.
    static func ranked(selection: String, boosted: [String], raw: [String], around: [String]) -> [NearestChange] {
        // "change all to fall" with "all" in the text means that word.
        let all = Pipeline.occurrences(of: "all", in: selection) > 0
        let pairs = { (texts: [String]) in texts.compactMap { Pipeline.spokenChange(Pipeline.editSaid($0, selection: selection), allIsAWord: all) }.filter { Pipeline.isOfferable($0.y) } }
        let main = pairs(boosted), heard = main + pairs(raw)
        guard !heard.isEmpty else { return [] }
        let xs = heard.map(\.x), ys = heard.map(\.y), mainYs = main.map(\.y)

        // Every run of 1 to 3 words, once.
        let ns = selection as NSString
        let spots = Pipeline.token.matches(in: selection, range: NSRange(location: 0, length: min(ns.length, 3000))).map(\.range)
        var seen = Set<String>(), old: [(text: String, score: Double)] = []
        for i in spots.indices {
            for n in 0..<min(3, spots.count - i) {
                let text = ns.substring(with: NSUnionRange(spots[i], spots[i + n]))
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

    /// Whether a run of 1 to 3 words of `selection` sounds about like `x`.
    static func sounds(like x: String, in selection: String) -> Bool {
        let all = words(selection)
        return all.indices.contains { i in (1...3).contains { i + $0 <= all.count && similarity(all[i..<(i + $0)].joined(separator: " "), x) >= 0.5 } }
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
