// SCRATCH LAB
func labRows<T: Decodable>(_ p: String, _: T.Type) throws -> [T] {
    try String(contentsOfFile: p, encoding: .utf8).split(separator: "\n").map { try JSONDecoder().decode(T.self, from: Data($0.utf8)) }
}
func labWrite<T: Encodable>(_ rows: [T], _ p: String) throws {
    var d = Data(); for r in rows { d += try JSONEncoder().encode(r) + Data([0x0A]) }; try d.write(to: URL(fileURLWithPath: p))
}
if let i = args.firstIndex(of: "--lab-hear") {
    struct In: Decodable { var id, audio: String; var boost: [String] }
    struct Out: Encodable { var id: String; var texts, raws: [String]; var blank, frames, vocab: Int }
    do {
        let saved = VocabularyStore()
        let t = try await Transcriber(Transcriber.engine("v2")!, extra: [Transcriber.engine("v3")!, Transcriber.engine("ultra")!])
        var out: [Out] = []
        for r in try labRows(args[i + 1], In.self) {
            guard let samples = try? Speech.load(URL(fileURLWithPath: r.audio)) else { print("no audio"); continue }
            let boost = r.boost.map { b in
                let known = saved.terms.first { $0.text == b }?.aliases ?? []
                return VocabTerm(text: b, aliases: known + Pipeline.boostAliases(b).filter { a in !known.contains { $0.lowercased() == a } },
                                 fromScreen: !saved.terms.contains { $0.text.lowercased() == b.lowercased() })
            }
            let all = try await t.transcribeAll(samples, boost: boost)
            let (lp, blank) = try await t.labLogProbs(samples)
            let hs = [all.heard] + all.alternates
            out.append(Out(id: r.id, texts: hs.map(\.text), raws: hs.map(\.raw), blank: blank, frames: lp.count, vocab: lp.first?.count ?? 0))
            try lp.flatMap { $0 }.withUnsafeBytes { Data($0) }.write(to: URL(fileURLWithPath: args[i + 3] + "/\(r.id).f32"))
        }
        try labWrite(out, args[i + 2]); print("done hear \(out.count)")
    } catch { fail(error) }
    exit(0)
}
if let i = args.firstIndex(of: "--lab") {
    struct In: Decodable { var id, selection, app, window, ax, ocr: String; var vocabulary, texts: [String] }
    struct Out: Encodable { var id, output: String; var fired: [String]; var seconds: Double }
    let (k, model) = (Int(args[i + 3])!, args[i + 4])
    do {
        let complete = try await MLXProvider.make(preload: [model]).0
        var out: [Out] = []
        for r in try labRows(args[i + 1], In.self) {
            let ctx = ScreenSnapshot(appName: r.app, windowTitle: r.window, text: r.ax, ocrText: r.ocr).redacted()
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lab-\(UUID())")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let store = VocabularyStore(url: dir.appendingPathComponent("v.json"))
            for v in r.vocabulary { try store.add(VocabTerm(text: v)) }
            var p = Pipeline(complete: complete, vocabulary: store, cleanupModel: model, editModel: model)
            p.remembers = false
            (p.instructionComplete, p.stepsComplete) = (instructionCall, stepsCall)
            let t = Date()
            let res = await p.run(Request(transcript: r.texts[k], selection: r.selection, context: ctx))
            let s = Date().timeIntervalSince(t)
            try? FileManager.default.removeItem(at: dir)
            let text: String = switch res.outcome {
            case let .replaceSelection(s, _): s
            case let .insertBefore(s): s + r.selection
            case let .insertAfter(s): r.selection + s
            case .error: "ERROR" + (res.nearest.map { "|" + $0.text } ?? "")
            default: "NOTHING"
            }
            out.append(Out(id: r.id, output: text, fired: res.trace.filter(\.fired).map(\.name), seconds: s))
        }
        try labWrite(out, args[i + 2]); print("done pipe \(out.count)")
    } catch { fail(error) }
    exit(0)
}
if let i = args.firstIndex(of: "--lab-lm") {
    struct In: Decodable { var id, system: String; var users: [String] }
    struct Out: Encodable { var id: String; var scores: [Double]; var seconds: Double }
    let model = args[i + 3]
    do {
        _ = try await MLXProvider.make(preload: [model])
        var out: [Out] = []
        for r in try labRows(args[i + 1], In.self) {
            let t = Date()
            let s = try await MLXProvider.hypScores(model, r.users.map { [ChatMessage(role: "system", content: r.system), ChatMessage(role: "user", content: $0)] }, base: true).scores
            out.append(Out(id: r.id, scores: s, seconds: Date().timeIntervalSince(t)))
        }
        try labWrite(out, args[i + 2]); print("done lm \(out.count)")
    } catch { fail(error) }
    exit(0)
}
if let i = args.firstIndex(of: "--lab-gen") {
    struct In: Decodable { var id, system, user: String }
    struct Out: Encodable { var id, reply: String; var seconds: Double }
    let model = args[i + 3]
    do {
        let complete = try await MLXProvider.make(preload: [model]).0
        let call = args.contains("--lab-base") ? MLXProvider.baseComplete : complete
        var out: [Out] = []
        for r in try labRows(args[i + 1], In.self) {
            let t = Date()
            let s = (try? await call(model, [ChatMessage(role: "system", content: r.system), ChatMessage(role: "user", content: r.user)], false, 20)) ?? ""
            out.append(Out(id: r.id, reply: s, seconds: Date().timeIntervalSince(t)))
        }
        try labWrite(out, args[i + 2]); print("done gen \(out.count)")
    } catch { fail(error) }
    exit(0)
}
if let i = args.firstIndex(of: "--lab-lp") {
    struct In: Decodable { var id, audio: String; var boost: [String] }
    struct Out: Encodable { var id: String; var frames, period, copies: Int; var seconds: Double }
    do {
        let t = try await Transcriber(Transcriber.engine("v2")!)
        for v in ["raw", "gain", "noise", "tile", "tilegain"] {
            var out: [Out] = []
            try FileManager.default.createDirectory(atPath: args[i + 2] + "/\(v)", withIntermediateDirectories: true)
            for r in try labRows(args[i + 1], In.self) {
                guard var s = try? Speech.load(URL(fileURLWithPath: r.audio)) else { continue }
                if v.hasSuffix("gain") { let m = s.map { abs($0) }.max() ?? 1; s = s.map { $0 * 0.7 / max(m, 1e-4) } }
                let period = ((s.count + 4000 + 1279) / 1280) * 1280
                var copies = 1
                if v.hasPrefix("tile"), period * 2 <= 240_000 {
                    copies = 240_000 / period
                    let one = s + [Float](repeating: 0, count: period - s.count)
                    s = (0..<copies).flatMap { _ in one }
                } else if v == "noise", s.count < 240_000 {
                    s += (s.count..<240_000).map { _ in Float.random(in: -0.002...0.002) }
                }
                let t0 = Date()
                let (lp, _) = try await t.labLogProbs(s)
                out.append(Out(id: r.id, frames: lp.count, period: period / 1280, copies: copies, seconds: Date().timeIntervalSince(t0)))
                try lp.flatMap { $0 }.withUnsafeBytes { Data($0) }.write(to: URL(fileURLWithPath: args[i + 2] + "/\(v)/\(r.id).f32"))
            }
            try labWrite(out, args[i + 2] + "/\(v).jsonl")
        }
        print("done lp")
    } catch { fail(error) }
    exit(0)
}
if let i = args.firstIndex(of: "--lab-perturb") {
    struct In: Decodable { var id, audio: String; var boost: [String] }
    struct Out: Encodable { var id: String; var texts: [[String]]; var seconds: [Double] }
    func speed(_ s: [Float], _ f: Double) -> [Float] {
        (0..<Int(Double(s.count) / f)).map { k in
            let x = Double(k) * f, a = Int(x); let w = Float(x - Double(a))
            return a + 1 < s.count ? s[a] * (1 - w) + s[a + 1] * w : 0
        }
    }
    do {
        let t = try await Transcriber(Transcriber.engine("v2")!, extra: [Transcriber.engine("v3")!, Transcriber.engine("ultra")!])
        var out: [Out] = []
        for r in try labRows(args[i + 1], In.self) {
            guard let s = try? Speech.load(URL(fileURLWithPath: r.audio)) else { continue }
            var o = Out(id: r.id, texts: [], seconds: [])
            for v in [s, speed(s, 0.88), speed(s, 1.12), [Float](repeating: 0, count: 8000) + s + [Float](repeating: 0, count: 8000)] {
                let t0 = Date()
                let all = try await t.transcribeAll(v, boost: [])
                o.texts.append(([all.heard] + all.alternates).map(\.text)); o.seconds.append(Date().timeIntervalSince(t0))
            }
            out.append(o)
        }
        try labWrite(out, args[i + 2]); print("done perturb \(out.count)")
    } catch { fail(error) }
    exit(0)
}
if let i = args.firstIndex(of: "--lab-time") {
    struct In: Decodable { var id, audio: String; var boost: [String] }
    do {
        let v2 = Transcriber.engine("v2")!
        let one = try await Transcriber(v2), three = try await Transcriber(v2, extra: [Transcriber.engine("v3")!, Transcriber.engine("ultra")!])
        let rows = try labRows(args[i + 1], In.self).compactMap { r in (try? Speech.load(URL(fileURLWithPath: r.audio))).map { ($0, r.boost.map { VocabTerm(text: $0) }) } }
        var a: [Double] = [], b: [Double] = []
        for round in 0..<4 { for (k, r) in rows.enumerated() {
            for w in (k % 2 == 0 ? [0, 1] : [1, 0]) {
                let t = Date()
                _ = try await (w == 0 ? one : three).transcribeAll(r.0, boost: r.1)
                if round > 0 { if w == 0 { a.append(Date().timeIntervalSince(t)) } else { b.append(Date().timeIntervalSince(t)) } }
            }
        } }
        // Same clip, same round: the added time.
        func p(_ x: [Double]) -> String { let s = x.sorted(); return String(format: "p50 %.0f ms p90 %.0f ms", s[s.count / 2] * 1000, s[s.count * 9 / 10] * 1000) }
        print("one", p(a), "| three", p(b), "| added", p(zip(a, b).map { $1 - $0 }), "n", a.count)
        let secs = rows.map { Double($0.0.count) / 16000 }; print("clip seconds", p(secs.map { $0 / 1000 }))
    } catch { fail(error) }
    exit(0)
}
