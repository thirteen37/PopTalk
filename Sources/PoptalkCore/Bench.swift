import Foundation

/// One line of `bench/cases.jsonl`. Unknown keys are ignored.
/// A case with `speak` (synthesized with `say`) or `audio` (a recording) starts from audio;
/// its `transcript` defaults to `speak` and is the reference for WER.
public struct BenchCase: Decodable, Sendable {
    public enum Kind: String, Codable, Sendable { case dictation, edit }

    public var id: String
    public var kind: Kind
    public var transcript: String
    public var selection: String?
    public var context: String?
    /// UTF-16 cursor offset into `context` (the AX text), like `ScreenSnapshot.cursorOffset`.
    public var cursor: Int?
    /// OCR'd window text, as captured when the AX text is thin.
    public var ocr: String?
    /// The frontmost app and window title, as in the prompt's <screen> tag.
    public var app: String?, window: String?
    public var expectAction: String?
    public var expectExact: String?
    public var expectAnyOf: [String]?
    /// Case-sensitive (catches lost casing like "Meal Prep").
    public var mustContain: [String]
    /// Case-insensitive (catches "Thursday" or "presentation" however it's cased).
    public var mustNotContain: [String]
    /// `nil`: not checked. `.some(nil)`: must not offer. `.some(term)`: must offer `term`.
    public var expectVocabOffer: String??
    /// Output length must not exceed this times the selection (edits) or transcript (dictation).
    public var maxLengthRatio: Double?
    /// Text to synthesize, with an optional `say` voice and rate (words per minute).
    public var speak: String?
    public var voice: String?
    public var rate: Int?
    /// Path to a recording, relative to the repo root.
    public var audio: String?
    /// Saved vocabulary terms the case dictates with (#99), as in Settings → Vocabulary.
    public var vocabulary: [String]
    /// The intended written text, the reference for the final WER when it differs from what is said
    /// (self-corrections, spoken formatting); defaults to `transcript`.
    public var written: String?
    /// The cleanup level the case dictates at (#96); Clean when absent. Sent only to `Pipeline.levels` models;
    /// Verbatim skips the model at any (`Pipeline.run`).
    public var cleanup: CleanupLevel?
    public var hasAudio: Bool { speak != nil || audio != nil }

    enum CodingKeys: String, CodingKey {
        case id, kind, transcript, selection, context, cursor, ocr, app, window, expectAction, expectExact, expectAnyOf
        case mustContain, mustNotContain, expectVocabOffer, maxLengthRatio, speak, voice, rate, audio, vocabulary, written, cleanup
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decode(Kind.self, forKey: .kind)
        speak = try c.decodeIfPresent(String.self, forKey: .speak)
        voice = try c.decodeIfPresent(String.self, forKey: .voice)
        rate = try c.decodeIfPresent(Int.self, forKey: .rate)
        audio = try c.decodeIfPresent(String.self, forKey: .audio)
        vocabulary = try c.decodeIfPresent([String].self, forKey: .vocabulary) ?? []
        written = try c.decodeIfPresent(String.self, forKey: .written)
        cleanup = try c.decodeIfPresent(CleanupLevel.self, forKey: .cleanup)
        transcript = try speak.map { try c.decodeIfPresent(String.self, forKey: .transcript) ?? $0 } ?? c.decode(String.self, forKey: .transcript)
        selection = try c.decodeIfPresent(String.self, forKey: .selection)
        context = try c.decodeIfPresent(String.self, forKey: .context)
        cursor = try c.decodeIfPresent(Int.self, forKey: .cursor)
        ocr = try c.decodeIfPresent(String.self, forKey: .ocr)
        app = try c.decodeIfPresent(String.self, forKey: .app)
        window = try c.decodeIfPresent(String.self, forKey: .window)
        expectAction = try c.decodeIfPresent(String.self, forKey: .expectAction)
        expectExact = try c.decodeIfPresent(String.self, forKey: .expectExact)
        expectAnyOf = try c.decodeIfPresent([String].self, forKey: .expectAnyOf)
        mustContain = try c.decodeIfPresent([String].self, forKey: .mustContain) ?? []
        mustNotContain = try c.decodeIfPresent([String].self, forKey: .mustNotContain) ?? []
        if c.contains(.expectVocabOffer) {
            expectVocabOffer = .some(try c.decodeNil(forKey: .expectVocabOffer) ? nil : c.decode(String.self, forKey: .expectVocabOffer))
        }
        maxLengthRatio = try c.decodeIfPresent(Double.self, forKey: .maxLengthRatio)
    }

    public static func load(jsonl: String) throws -> [BenchCase] {
        try jsonl.components(separatedBy: "\n").enumerated().compactMap { i, line in
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            do { return try JSONDecoder().decode(BenchCase.self, from: Data(line.utf8)) } catch {
                throw LLMError(description: "cases line \(i + 1): \(error)")
            }
        }
    }

    public var request: Request {
        Request(transcript: transcript, selection: selection,
                context: ScreenSnapshot(appName: app ?? "", windowTitle: window ?? "", text: context ?? "", cursorOffset: cursor,
                                        ocrText: ocr ?? ""), cleanup: cleanup ?? .clean)
    }

    public func score(_ r: PipelineResult, seconds: Double) -> BenchRun {
        let (action, output): (String, String) = switch r.outcome {
        case .nothing: ("nothing", "")
        case let .insert(t, label): (label.contains("raw") ? "raw" : "insert", t)
        case let .replaceSelection(t, label): (["Replaced": "replace", "Corrected": "correct", "Edited": "edit"][label] ?? label, t)
        case let .insertBefore(t): ("insertBefore", t)
        case let .insertAfter(t): ("insertAfter", t)
        case .error(Pipeline.notFound): ("nothing", "")  // #176: the selection left unchanged, said so
        case let .error(m): ("error", m)
        }
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        let offer = (r.vocabularyOffer ?? r.remembered)?.text
        var f: [String] = []
        if action == "error" { f.append("error: \(text)") }
        if action == "raw" { f.append("raw fallback") }
        if let a = expectAction, Self.family(a) != Self.family(action), action != "error" { f.append("action \(action), expected \(a)") }
        if let e = expectExact, e != text { f.append("not exactly \"\(e)\"") }
        if let any = expectAnyOf, !any.contains(text) { f.append("not any of \(any)") }
        f += mustContain.filter { !text.contains($0) }.map { "missing \"\($0)\"" }
        f += mustNotContain.filter { text.range(of: $0, options: .caseInsensitive) != nil }.map { "contains \"\($0)\"" }
        if let expected = expectVocabOffer, expected != offer {
            let msg = switch (offer, expected) {
            case let (o?, nil): "offered \"\(o)\", expected none"
            case let (nil, e?): "no vocabulary offer, expected \"\(e)\""
            default: "offered \"\(offer!)\", expected \"\(expected!)\""
            }
            f.append(msg)
        }
        let base = (selection ?? transcript).count
        if let ratio = maxLengthRatio, Double(text.count) > ratio * Double(base) {
            f.append("length \(text.count) > \(ratio) × \(base)")
        }
        var run = BenchRun(output: text, action: action, vocabOffer: offer, seconds: seconds, failures: f)
        run.modelAction = r.modelAction
        run.rejectedBy = r.rejectedBy
        // The raw fallback inserts the transcript the guard measured against.
        if r.rejectedBy == "length" { run.lengthLimit = Pipeline.maxCleanupLength(text) }
        if r.skippedLLM { run.skippedLLM = true }
        if let e = expectAction, let m = r.modelAction { run.modelActionOK = Self.family(e) == Self.family(m) }
        return run
    }

    /// #75 oracle: writes each `mustContain` term that is on screen with its exact spelling wherever `transcript`
    /// has it up to case and spacing ("meal prep" → "Meal Prep", "cloud front" → "CloudFront"). It reads the
    /// labels, so it's a ceiling for a screen-term matcher, not a feature.
    public func oracleRecase(_ transcript: String) -> String {
        let screen = (context ?? "") + " " + (ocr ?? "")
        return mustContain.filter { screen.contains($0) }.reduce(transcript) { t, term in
            let chars = term.filter { !$0.isWhitespace }.map { NSRegularExpression.escapedPattern(for: String($0)) }
            guard !chars.isEmpty, let re = try? NSRegularExpression(pattern: #"(?<!\w)"# + chars.joined(separator: #"\s*"#) + #"(?!\w)"#,
                                                                    options: .caseInsensitive) else { return t }
            return re.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t),
                                               withTemplate: NSRegularExpression.escapedTemplate(for: term))
        }
    }

    /// #214: the reply this case wants, in the model's own JSON `reply`: its "text" value swapped for `expectExact`
    /// and, when its action is outside `expectAction`'s family, its action too; the rest kept byte for byte, so a
    /// margin against `reply` measures the text. nil without `expectExact` or a "text" string in `reply`.
    public func expectedReply(_ reply: String) -> String? {
        guard let expectExact else { return nil }
        func value(_ key: String, _ s: String) -> Range<String.Index>? {
            let re = try! NSRegularExpression(pattern: #""\#(key)"\s*:\s*"((?:[^"\\]|\\.)*)""#)
            return re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)).flatMap { Range($0.range(at: 1), in: s) }
        }
        let enc = JSONEncoder()
        enc.outputFormatting = .withoutEscapingSlashes
        guard let r = value("text", reply), let json = try? enc.encode(expectExact) else { return nil }
        var out = reply.replacingCharacters(in: r, with: String(decoding: json, as: UTF8.self).dropFirst().dropLast())
        if let want = expectAction, EditAction(rawValue: want) != nil, let a = value("action", out), Self.family(String(out[a])) != Self.family(want) {
            out.replaceSubrange(a, with: want)
        }
        return out
    }

    /// replace / correct / edit all replace the selection identically; only the overlay label differs.
    static func family(_ action: String) -> String { ["replace", "correct", "edit"].contains(action) ? "replaceSelection" : action }
}

public struct BenchRun: Codable, Sendable {
    public var output: String
    public var action: String
    public var vocabOffer: String?
    public var seconds: Double
    public var failures: [String]
    /// Only for audio cases; `seconds` is then the LLM stage alone.
    public var speech: SpeechRun? = nil
    /// The edit model's own action before code guards (#54); nil without an edit model reply.
    public var modelAction: String? = nil
    /// `modelAction` is in `expectAction`'s family; nil when either is missing.
    public var modelActionOK: Bool? = nil
    /// The skip gate inserted it without the cleanup model (#75); nil otherwise.
    public var skippedLLM: Bool? = nil
    /// A dictation reply that differs from `output`: changed or rejected by code after the model.
    public var modelReply: String? = nil
    /// `PipelineResult.rejectedBy`: the guard that made it a raw fallback, and for "length" its limit (#103).
    public var rejectedBy: String? = nil
    public var lengthLimit: Int? = nil
    /// `--margin` (#214), edit cases with `expectExact`: the teacher-forced mean log-prob per token of the expected
    /// reply (`BenchCase.expectedReply`) minus the model's own; 0 when they're the same reply.
    public var margin: Double? = nil
    public var passed: Bool { failures.isEmpty }
    /// A guard (insert ask, blank text) changed the model's action family.
    public var overridden: Bool { modelAction.map { BenchCase.family($0) != BenchCase.family(action) } ?? false }

    public init(output: String, action: String, vocabOffer: String?, seconds: Double, failures: [String]) {
        self.output = output
        self.action = action
        self.vocabOffer = vocabOffer
        self.seconds = seconds
        self.failures = failures
    }
}

public struct BenchCaseResult: Codable, Sendable {
    public var id: String
    public var kind: BenchCase.Kind
    public var runs: [BenchRun]
    /// Audio cases: `BenchCase.AudioSource.label` (real, file or speak); nil for text cases and older results.
    public var audio: String?
    public init(id: String, kind: BenchCase.Kind, runs: [BenchRun], audio: String? = nil) {
        self.id = id
        self.kind = kind
        self.runs = runs
        self.audio = audio
    }
}

public struct BenchSummary: Sendable {
    public var kind: BenchCase.Kind
    public var runs: Int, passed: Int, rawFallbacks: Int, errors: Int
    public var median: Double, p90: Double, max: Double
    /// Runs with a scorable model action, how many matched, and how many a guard overrode (#54).
    public var modelActionRuns = 0, modelActionPassed = 0, overrides = 0
}

/// A results file: `bench/results/<date>-<provider>-<model>[-<filter>].json` (see `fileName`).
public struct BenchReport: Codable, Sendable {
    public var date: String
    /// provider, models, macOS build, hw.model, …
    public var provider: [String: String]
    public var cases: [BenchCaseResult]

    public init(date: String, provider: [String: String], cases: [BenchCaseResult]) {
        self.date = date
        self.provider = provider
        self.cases = cases
    }

    public func summaries() -> [BenchSummary] {
        [BenchCase.Kind.dictation, .edit].compactMap { kind in
            let runs = cases.filter { $0.kind == kind }.flatMap(\.runs).filter { $0.speech == nil }
            guard !runs.isEmpty else { return nil }
            let t = runs.map(\.seconds).sorted()
            var s = BenchSummary(
                kind: kind, runs: runs.count, passed: runs.filter(\.passed).count,
                rawFallbacks: runs.filter { $0.action == "raw" }.count, errors: runs.filter { $0.action == "error" }.count,
                median: median(t),
                p90: t[Int((0.9 * Double(t.count)).rounded(.up)) - 1], max: t.last!)
            s.modelActionRuns = runs.filter { $0.modelActionOK != nil }.count
            s.modelActionPassed = runs.filter { $0.modelActionOK == true }.count
            s.overrides = runs.filter(\.overridden).count
            return s
        }
    }

    public func table() -> String {
        let rows = summaries().map {
            String(format: "%@ %3d/%-3d %5.0f%%  %6.2fs %6.2fs %6.2fs  %4d %4d", $0.kind.rawValue.padding(toLength: 9, withPad: " ", startingAt: 0),
                   $0.passed, $0.runs, 100 * Double($0.passed) / Double($0.runs), $0.median, $0.p90, $0.max, $0.rawFallbacks, $0.errors)
                // Model action (#54): the edit model's own pick vs expectAction, and guard overrides.
                + ($0.kind == .dictation ? "" : String(format: "  %3d/%-3d %5.0f%%  %4d", $0.modelActionPassed, $0.modelActionRuns,
                                                       100 * Double($0.modelActionPassed) / Double(Swift.max($0.modelActionRuns, 1)), $0.overrides))
        }
        let lm = rows.isEmpty ? nil : (["kind       pass        %   median    p90    max   raw  err  model        %   ovr"] + rows).joined(separator: "\n")
        return [lm, speechTable()].compactMap { $0 }.joined(separator: "\n\n")
    }

    /// Failing cases, with each distinct output across runs and how often it occurred.
    public func failureDetails(_ cases: [BenchCase]) -> String {
        let byID = Dictionary(cases.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return self.cases.filter { $0.runs.contains { !$0.passed } }.map { r in
            let c = byID[r.id]
            var lines = ["✗ \(r.id): \(r.runs.filter(\.passed).count)/\(r.runs.count)  \"\(c?.transcript ?? "")\""
                + (c?.selection.map { " | selection \"\($0)\"" } ?? "")]
            var seen: [String: (Int, BenchRun)] = [:], order: [String] = []
            for run in r.runs {
                let key = run.action + "\u{0}" + run.output + "\u{0}" + (run.modelAction ?? "")
                if seen[key] == nil { order.append(key) }
                seen[key, default: (0, run)].0 += 1
            }
            for key in order {
                let (n, run) = seen[key]!
                lines.append("    \(n)× \(run.action)" + (run.overridden ? " (model \(run.modelAction!))" : "") + ": \"\(run.output)\""
                    + (run.vocabOffer.map { " offer \"\($0)\"" } ?? ""))
                if !run.passed { lines.append("       " + run.failures.joined(separator: "; ")) }
            }
            return lines.joined(separator: "\n")
        }.joined(separator: "\n")
    }

    /// Case families (#213): the dash-cut prefixes ("d-scope-*") and suffixes ("*-in-passage") of 2+ segments that at
    /// least `minCases` ids share. Of groups covering the same ids, the most specific name stays ("*-not-in-selection",
    /// not "*-in-selection"). One-segment groups ("d-*") are the kinds the main table already shows.
    public static func families(_ ids: [String], minCases: Int = 5) -> [(name: String, ids: Set<String>)] {
        var groups: [String: Set<String>] = [:]
        for id in ids {
            let s = id.split(separator: "-")
            for k in stride(from: 2, to: s.count, by: 1) {
                groups[s.prefix(k).joined(separator: "-") + "-*", default: []].insert(id)
                groups["*-" + s.suffix(k).joined(separator: "-"), default: []].insert(id)
            }
        }
        var named: [Set<String>: String] = [:]
        for (name, ids) in groups where ids.count >= minCases {
            if let n = named[ids], (n.count, name) > (name.count, n) { continue }
            named[ids] = name
        }
        return named.map { (name: $0.value, ids: $0.key) }.sorted { $0.name < $1.name }
    }

    /// Pass rate per family (`families`) for each report side by side, and with two, b's change in points. Empty
    /// when no family is big enough.
    public static func familyTable(_ reports: [BenchReport], minCases: Int = 5) -> String {
        let fams = families(Array(Set(reports.flatMap { $0.cases.map(\.id) })), minCases: minCases)
        guard !fams.isEmpty else { return "" }
        let width = max(fams.map(\.name.count).max()!, 6)
        let head = "family".padding(toLength: width, withPad: " ", startingAt: 0) + " cases"
            + reports.indices.map { "  " + String(UnicodeScalar(97 + $0)!).padding(toLength: 13, withPad: " ", startingAt: 0) }.joined()
            + (reports.count == 2 ? "    pp" : "")
        return ([head] + fams.map { fam in
            let rates = reports.map { r -> (Int, Int) in
                let runs = r.cases.filter { fam.ids.contains($0.id) }.flatMap(\.runs)
                return (runs.filter(\.passed).count, runs.count)
            }
            let pct = rates.map { $0.1 == 0 ? 0 : 100 * Double($0.0) / Double($0.1) }
            return fam.name.padding(toLength: width, withPad: " ", startingAt: 0) + String(format: " %5d", fam.ids.count)
                + rates.indices.map { String(format: "  %@ %4.0f%%", "\(rates[$0].0)/\(rates[$0].1)".padding(toLength: 7, withPad: " ", startingAt: 0), pct[$0]) }.joined()
                + (pct.count == 2 ? String(format: "  %+4.0f", pct[1] - pct[0]) : "")
        }).joined(separator: "\n")
    }

    /// One report with each case's runs from all `reports` (one per seed, #214), for pass rates summed over seeds.
    public static func pooled(_ reports: [BenchReport]) -> BenchReport {
        var order: [String] = [], byID: [String: BenchCaseResult] = [:]
        for c in reports.flatMap(\.cases) {
            if byID[c.id] == nil { order.append(c.id); byID[c.id] = c } else { byID[c.id]!.runs += c.runs }
        }
        return BenchReport(date: reports.first?.date ?? "", provider: reports.first?.provider ?? [:], cases: order.map { byID[$0]! })
    }

    /// Exact two-sided McNemar test (#214): with `x` and `y` discordant pairs, 2 × P(X ≤ min(x, y)) for
    /// X ~ Binomial(x + y, 1/2), capped at 1.
    public static func mcnemarP(_ x: Int, _ y: Int) -> Double {
        let n = x + y
        guard n > 0 else { return 1 }
        let tail = (0...min(x, y)).reduce(0.0) { s, k in
            s + exp(lgamma(Double(n + 1)) - lgamma(Double(k + 1)) - lgamma(Double(n - k + 1)) - Double(n) * log(2.0))
        }
        return min(1, 2 * tail)
    }

    /// Whether each case passed every run.
    static func casePasses(_ r: BenchReport) -> [String: Bool] {
        Dictionary(r.cases.map { ($0.id, !$0.runs.isEmpty && $0.runs.allSatisfy(\.passed)) }, uniquingKeysWith: { x, _ in x })
    }

    /// Discordant case-seed pairs (#214), seed i of `a` against seed i of `b`, pooled: cases only `a` passed, and only `b`.
    public static func discordance(_ a: [BenchReport], _ b: [BenchReport], ids: Set<String>? = nil) -> (a: Int, b: Int) {
        var d = (a: 0, b: 0)
        for (ra, rb) in zip(a.map(casePasses), b.map(casePasses)) {
            for (id, x) in ra where ids?.contains(id) ?? true {
                guard let y = rb[id], x != y else { continue }
                if x { d.a += 1 } else { d.b += 1 }
            }
        }
        return d
    }

    /// #214: one recipe on several seeds (`a`) against another (`b`), file i of each a pair: cases whose pass count
    /// across seeds changed, then a McNemar verdict per family with 10+ discordant case-seeds and one overall. The
    /// pooled pairs aren't independent (a case tends to flip the same way on every seed), so read p as a guide.
    public static func seedCompare(_ a: [BenchReport], _ b: [BenchReport]) -> [String] {
        let (pa, pb) = (a.map(casePasses), b.map(casePasses))
        func count(_ p: [[String: Bool]], _ id: String) -> (Int, Int) { let v = p.compactMap { $0[id] }; return (v.filter { $0 }.count, v.count) }
        var lines = ["\(min(a.count, b.count)) seed pair(s); cases whose pass count changed (seeds passing every run):"]
        lines += Set(pa.flatMap(\.keys)).intersection(pb.flatMap(\.keys)).sorted().compactMap { id in
            let (x, y) = (count(pa, id), count(pb, id))
            return x.0 * y.1 == y.0 * x.1 ? nil : "  \(id): a \(x.0)/\(x.1) → b \(y.0)/\(y.1)"
        }
        func verdict(_ d: (a: Int, b: Int), _ on: String) -> String {
            let p = mcnemarP(d.a, d.b)
            let who = p >= 0.05 ? "no clear difference" : d.b > d.a ? "b better" : "a better"
            return "verdict: \(who) \(on) (\(d.a + d.b) discordant: b \(d.b), a \(d.a), p=\(String(format: "%.2g", p)))"
        }
        lines += families(Array(Set((a + b).flatMap { $0.cases.map(\.id) }))).compactMap { f in
            let d = discordance(a, b, ids: f.ids)
            return d.a + d.b >= 10 ? verdict(d, "on \(f.name)") : nil
        }
        return lines + [verdict(discordance(a, b), "overall")]
    }

    /// `--margin` cases (#214) whose mean margin is nonzero and within `within` of 0, nearest first: "id  ±m".
    public func marginLines(within: Double) -> [String] {
        cases.compactMap { c -> (String, Double)? in
            let m = c.runs.compactMap(\.margin)
            guard !m.isEmpty else { return nil }
            let mean = m.reduce(0, +) / Double(m.count)
            return mean != 0 && abs(mean) < within ? (c.id, mean) : nil
        }.sorted { abs($0.1) < abs($1.1) }.map { String(format: "%@  %+.3f", $0.0, $0.1) }
    }

    /// Lines describing what changed from `a` to `b`: metadata warnings, then per-case pass-rate changes.
    public static func compare(_ a: BenchReport, _ b: BenchReport) -> [String] {
        var lines = Set(a.provider.keys).union(b.provider.keys).sorted().compactMap { k -> String? in
            guard ["provider", "variant", "cleanupModel", "editModel", "quantization", "speechModel", "boost", "cbw", "minSimilarity", "oracleTerms", "recaseTerms", "skipGate", "soundAlike", "guards"].contains(k), a.provider[k] != b.provider[k] else { return nil }
            return "warning: \(k) differs: \(a.provider[k] ?? "-") vs \(b.provider[k] ?? "-")"
        }
        let bByID = Dictionary(b.cases.map { ($0.id, $0) }, uniquingKeysWith: { x, _ in x })
        let aIDs = Set(a.cases.map(\.id))
        for ca in a.cases {
            guard let cb = bByID[ca.id] else { lines.append("only in a: \(ca.id)"); continue }
            let ra = Double(ca.runs.filter(\.passed).count) / Double(max(ca.runs.count, 1))
            let rb = Double(cb.runs.filter(\.passed).count) / Double(max(cb.runs.count, 1))
            guard ra != rb else { continue }
            lines.append("\(rb < ra ? "regressed" : "improved ") \(ca.id): \(ca.runs.filter(\.passed).count)/\(ca.runs.count) → \(cb.runs.filter(\.passed).count)/\(cb.runs.count)")
        }
        lines += b.cases.filter { !aIDs.contains($0.id) }.map { "only in b: \($0.id)" }
        // Run by run: at temperature 0 a change that shouldn't affect outputs (e.g. the prompt cache, #42) must match.
        let pairs = a.cases.compactMap { ca in bByID[ca.id].map { (ca.id, zip(ca.runs, $0.runs)) } }
            .flatMap { id, runs in runs.enumerated().map { ("\(id)#\($0.offset + 1)", $0.element.0, $0.element.1) } }
        let differ = pairs.filter { $0.1.output != $0.2.output || $0.1.action != $0.2.action }.map(\.0)
        lines.append(differ.isEmpty ? "outputs identical in \(pairs.count)/\(pairs.count) runs"
                     : "outputs differ in \(differ.count)/\(pairs.count) runs: " + differ.joined(separator: " "))
        if let sa = a.summaries().first(where: { $0.kind == .edit }), let sb = b.summaries().first(where: { $0.kind == .edit }) {
            let (ma, mb) = ("\(sa.modelActionPassed)/\(sa.modelActionRuns)", "\(sb.modelActionPassed)/\(sb.modelActionRuns)")
            if ma != mb { lines.append("edit model action \(ma) → \(mb)") }
            if sa.overrides != sb.overrides { lines.append("edit guard overrides \(sa.overrides) → \(sb.overrides)") }
        }
        return lines + compareSpeech(a, b)
    }
}
