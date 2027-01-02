import AppKit
import Darwin
import Foundation
import FluidAudio
import MLX
import PoptalkCore
import PoptalkMLX
import PoptalkSpeech
import Vision

// PoptalkBench: scores Pipeline (cleanup + edits) against bench/cases.jsonl, from the repo root.
//   swift run PoptalkBench [--provider mlx|raw] [--cleanup-model ID (default: the E2B fine-tune)] [--edit-model ID]
//     [--runs 3] [--filter 'e-*'] [--cases FILE] [--out DIR]
//     [--speech-model best|v2|v3|ultra|bark3|bark3Clean|phonon2|apple (default: the app's, best: v2 picked among v2,
//       v3 and Ultra as the app does, #172, v2 alone with raw or --hold; apple: macOS 26's SpeechTranscriber, #164)] [--boost on|off] [--cbw 1] [--min-similarity 0.7]
//     [--dictation-prompt-file F] [--edit-prompt-file F]   (#74: replace the system prompts for this run)
//     [--oracle-terms]   (#75: recase on-screen mustContain terms in the transcript before the LLM; a ceiling)
//     [--recase-terms on|off]   (#75: force the label-free screen-term recaser on or off; default: per model)
//     [--skip-gate on]   (#75: skip the cleanup LLM for clean, Parakeet-cased dictations; runs record skippedLLM)
//     [--sound-alike on]   (#75 step 2, mlx: sound-alike screen terms the cleanup model confirms, written before it)
//     [--hold]   (#43, audio cases: simulate holding the key with live cleanup; prints preview latency and reuse at release)
//     [--context-off text,ocr,title,vocab]   (#96: blank those sources in every case, as an app profile turning them off)
//     [--guards -name,…]   (#108: turn off Pipeline.guardNames steps, or -prepass/-repairs/-rejects. Result files get
//       a -guards suffix, -model with every repair and reject off: training/bench.zsh's model-only pass)
//     [--format on]   (#170: the "Format for the app" switch on: each dictation gets its app's automatic style, None for
//       every bench case (they name no bundle ID), so results must equal a run without it; -format suffix)
//     [--levels]   (#96: send cases' `cleanup` level tag to the cleanup model, as if in ModelSettings.levelModels; -levels suffix.
//       Verbatim cases skip the model with or without it, as in the app)
//     [--pick v3,ultra,apple [--pick-margin NATS] [--pick-scorer adapter|base] [--pick-asr sequential]]   (#164, mlx, audio
//       dictations: those speech models hear each one too, and the cleanup model picks the hypothesis it rates the likeliest
//       transcript (Pipeline.pickHypothesis), beating the default's by more than the margin (default 0). base: scored with
//       the LoRA layers off, without the stored prefix. sequential: the recognizers one after another, to compare
//       timings. Runs the hold's prefill first, as the app does. Result files get a -pick suffix and each run's speech.pick.)
//   PoptalkBench --pick-selfcheck [--cleanup-model ID]   (#164: on invented text, pick scores from the stored prefix equal
//     those with the prompt cache off, and the well-formed sentence scores highest; prints the scores and milliseconds)
// --provider: mlx (default; in-process MLX, the only language-model provider since #204) or raw (#75): no LLM; dictation inserts the pre-passed transcript, scored without the raw-fallback failure.
// Cases with `speak` or `audio` (`--filter 's-*'`) run end to end: Parakeet → CTC boosting from the
// case's context → Pipeline. `speak` audio is cached in bench/audio-cache/.
//     [--confidences]   (#164: each run's speech also gets audioSeconds, the recognizer's confidence, the raw text's tokens
//       with times and confidences, and the CTC log-likelihood of the raw and boosted text)
//     [--audio-dir DIR]   (#99: DIR/<id>.wav, when there, replaces the case's audio; results go to bench/results-real/)
//     [--margin]   (#214, mlx: edit cases with expectExact record each run's margin, the teacher-forced mean log-prob per
//       token of the expected reply minus the model's own (BenchCase.expectedReply); prints the ones within 1 of 0)
//   swift run PoptalkBench --compare a.json b.json
//   PoptalkBench --compare a1.json a2.json a3.json -- b1.json b2.json b3.json   (#214: one file per seed, file i of each
//     side a pair: tables and families with runs summed over seeds, cases whose pass count changed, and an exact McNemar
//     verdict on discordant case-seeds, overall and per family with 10+; the two-file form prints the verdicts too)
//   PoptalkBench --format-cases bench/format-cases.jsonl [--cleanup-model ID] [--runs 1] [--min-words 25]   (#170: the
//     format step on its own; see below)
//   PoptalkBench --record [--filter 's-*'] [--out bench/audio-real] [--redo]   (#99: read each case's script into the mic;
//     see docs/real-voice-bench.md. Cases already recorded are skipped unless --redo.)
//   PoptalkBench --vad LIST --out JSON   (#166: Silero VAD chunk probabilities per audio file; scripts/vad-history.zsh)
Transcriber.quietLogs()
let args = CommandLine.arguments
func opt(_ name: String) -> String? { args.firstIndex(of: name).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
func fail(_ msg: Any) -> Never { FileHandle.standardError.write(Data("\(msg)\n".utf8)); exit(1) }
/// `--guards -a,-b`: `Pipeline.guardNames` steps turned off for this run (#108), in bench and `--replay` modes;
/// `-prepass`, `-repairs` and `-rejects` name a whole list.
let guardGroups = ["prepass": Pipeline.prepass.map(\.name), "repairs": Pipeline.repairs.map(\.name), "rejects": Pipeline.rejects.map(\.name)]
let guardsOff: Set<String> = Set((opt("--guards") ?? "").split(separator: ",").flatMap { g in
    let name = String(g.dropFirst())
    guard g.hasPrefix("-"), Pipeline.guardNames.contains(name) || guardGroups[name] != nil else {
        fail("--guards takes -name,… of: " + (guardGroups.keys.sorted() + Pipeline.guardNames).joined(separator: ", "))
    }
    return guardGroups[name] ?? [name]
})
func load(_ path: String) -> BenchReport {
    do { return try JSONDecoder().decode(BenchReport.self, from: Data(contentsOf: URL(fileURLWithPath: path))) } catch { fail("\(path): \(error)") }
}

if let i = args.firstIndex(of: "--compare") {
    let files = Array(args[(i + 1)...])
    let (fa, fb) = files.firstIndex(of: "--").map { (Array(files[..<$0]), Array(files[($0 + 1)...])) }
        ?? (Array(files.prefix(1)), Array(files.dropFirst().prefix(1)))
    guard !fa.isEmpty, fa.count == fb.count else {
        fail("usage: PoptalkBench --compare a.json b.json, or --compare a1.json a2.json … -- b1.json b2.json … (one file per seed, as many each side, in seed order)")
    }
    let (ra, rb) = (fa.map(load), fb.map(load))
    // #214: several seeds a side are pooled: runs summed over seeds in the tables.
    let (a, b) = (BenchReport.pooled(ra), BenchReport.pooled(rb))
    print("a: \(fa.joined(separator: " "))\n\(a.table())\n\nb: \(fb.joined(separator: " "))\n\(b.table())\n")
    let lines = BenchReport.compare(a, b).filter { fa.count == 1 || $0.hasPrefix("warning:") }
    print(lines.isEmpty ? "no per-case changes" : lines.joined(separator: "\n"))
    let families = BenchReport.familyTable([a, b])
    if !families.isEmpty { print("\n\(families)") }
    // One file a side: compare's lines already list the cases, so only the verdicts.
    print("\n" + BenchReport.seedCompare(ra, rb).filter { fa.count > 1 || $0.hasPrefix("verdict:") }.joined(separator: "\n"))
    exit(0)
}

// Silero VAD on saved audio (#166): `--vad LIST --out JSON`, LIST one audio path per line. Writes, per file stem,
// 256 ms chunk probabilities and summaries, with the VAD's milliseconds (mode 600). Prints counts only: the audio is history.
if let i = args.firstIndex(of: "--vad") {
    guard i + 1 < args.count, let outPath = opt("--out") else { fail("usage: PoptalkBench --vad LIST --out JSON") }
    let paths = try String(contentsOfFile: args[i + 1], encoding: .utf8).split(separator: "\n").map(String.init)
    let vad = try await VadManager()
    var out: [String: Any] = [:], failures: [String: Int] = [:], total = 0.0
    for p in paths {
        do {
            let samples = try Speech.load(URL(fileURLWithPath: p))
            let start = Date()
            let results = try await vad.process(samples)
            let ms = Date().timeIntervalSince(start) * 1000  // #167: the app's added time per dictation
            let probs = results.map { Double($0.probability) }
            let segments = await vad.segmentSpeech(from: results, totalSamples: samples.count)
            let dur = Double(samples.count) / Double(VadManager.sampleRate)
            total += dur
            out[URL(fileURLWithPath: p).deletingPathExtension().lastPathComponent] = [
                "dur": dur, "ms": ms, "maxProb": probs.max() ?? 0, "meanProb": probs.isEmpty ? 0 : probs.reduce(0, +) / Double(probs.count),
                "speechChunks": probs.filter { $0 >= 0.5 }.count, "speechSec": segments.map(\.duration).reduce(0, +),
                "probs": probs.map { Decimal(Int(($0 * 1000).rounded())) / 1000 },  // Decimal: JSON prints 0.072, not 0.07199…
            ]
        } catch { failures[String(describing: type(of: error)), default: 0] += 1 }
    }
    FileManager.default.createFile(atPath: outPath, contents: try JSONSerialization.data(withJSONObject: out, options: .sortedKeys),
                                   attributes: [.posixPermissions: 0o600])
    print("files \(paths.count), done \(out.count), failures \(failures), total \(String(format: "%.1f", total)) s")
    exit(0)
}

// Real-voice recording (#99): shows each case's script and context, records the default mic between two Enters,
// writes DIR/<id>.wav (16 kHz mono). The recordings are the user's voice: DIR stays gitignored.
if args.contains("--record") {
    let dir = opt("--out") ?? "bench/audio-real"
    let all: [BenchCase]
    do {
        all = try BenchCase.load(jsonl: String(contentsOfFile: opt("--cases") ?? "bench/cases.jsonl", encoding: .utf8))
            .filter { fnmatch(opt("--filter") ?? "s-*", $0.id, 0) == 0 && $0.speak != nil }
    } catch { fail(error) }
    let todo = BenchCase.toRecord(all, dir: dir, redo: args.contains("--redo"))
    print("\(todo.count) of \(all.count) cases to record into \(dir)/" + (todo.count < all.count ? " (\(all.count - todo.count) done; --redo records them again)" : ""))
    guard !todo.isEmpty else { exit(0) }
    guard await AudioRecorder.requestAccess() else {
        fail("no microphone access: allow your terminal app in System Settings → Privacy & Security → Microphone, then rerun")
    }
    do { try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) } catch { fail(error) }
    func line(_ prompt: String) -> String {
        print(prompt, terminator: "")
        fflush(stdout)
        guard let l = readLine() else { print(""); exit(0) }  // Ctrl-D: stop; what's kept so far stays
        return l.trimmingCharacters(in: .whitespaces).lowercased()
    }
    func brief(_ s: String?) -> String? {
        guard let s, !s.isEmpty else { return nil }
        let one = s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return one.count > 110 ? one.prefix(110) + "…" : one
    }
    let recorder = AudioRecorder()
    var kept = 0
    for (n, c) in todo.enumerated() {
        print("\n[\(n + 1)/\(todo.count)] \(c.id)")
        if let s = brief(c.context) { print("  screen: \(s)") }
        if let s = brief(c.ocr) { print("  ocr:    \(s)") }
        if !c.vocabulary.isEmpty { print("  vocabulary: \(c.vocabulary.joined(separator: ", "))") }
        print("\n  say:  \(c.speak!)\n")
        take: while true {
            _ = line("  Enter to start recording ")
            do { try recorder.start(deviceUID: nil) } catch { fail("can't open the microphone: \(error)") }
            _ = line("  ● recording… Enter to stop ")
            let samples = recorder.stop()
            let heard = AudioGate.hasSpeech(samples)
            switch line(String(format: "  %.1fs%@. r = retake, s = skip, q = quit, Enter = keep: ", Double(samples.count) / 16_000,
                               heard ? "" : " (no speech heard: check the input device and level)")) {
            case "r": continue take
            case "s": break take
            case "q": print("\(kept) kept"); exit(0)
            default:
                do { try WAV.pcm16(samples).write(to: URL(fileURLWithPath: BenchCase.recording(c.id, dir: dir)), options: .atomic) }
                catch { fail(error) }
                kept += 1
                break take
            }
        }
    }
    print("\n\(kept) kept in \(dir)/. Bench them: swift build -c release && .build/release/PoptalkBench --provider mlx "
        + "--cleanup-model \(ModelSettings.fineTune) --runs 1 --filter 's-*' --audio-dir \(dir)")
    exit(0)
}

// LoRA cost (#192): the warm-up dictation prompt on the cleanup model, --tokens tokens at temperature 0, --rounds times
// with its LoRA layers on and off, printing median prefill ms and ms/token, and a hash of the token ids (compare it
// across POPTALK_LORA_SPLITK=0 and default runs: same tokens). Seconds per run; run with no other GPU job.
// --ids also prints the token ids, to count how many match between two builds; --prompt-tokens N keeps only the
// prompt's first N tokens (under 512: the unchunked prefill path).
//   PoptalkBench --lora-speed [--cleanup-model ID] [--tokens 80] [--rounds 5] [--ids] [--prompt-tokens N]
if args.contains("--lora-speed") {
    let model = opt("--cleanup-model") ?? ModelSettings.fineTune
    let (n, rounds) = (opt("--tokens").flatMap(Int.init) ?? 80, opt("--rounds").flatMap(Int.init) ?? 5)
    let cut = opt("--prompt-tokens").flatMap(Int.init)
    do {
        try await MLXProvider.prepare(model) { _ in }
        for lora in [true, false] {
            var runs: [(prefillMs: Double, msPerToken: Double, ids: [Int], promptTokens: Int)] = []
            for _ in 0..<rounds { runs.append(try await MLXProvider.loraSpeed(model, Prompts.warmup[0], tokens: n, lora: lora, promptTokens: cut)) }
            func median(_ xs: [Double]) -> Double { xs.sorted()[xs.count / 2] }
            print(String(format: "LoRA %@: prefill %.0f ms (%d prompt tokens), %.2f ms/token, %d tokens, ids hash %@%@", lora ? "on " : "off", median(runs.map(\.prefillMs)), runs[0].promptTokens,
                         median(runs.map(\.msPerToken)), runs[0].ids.count, String(UInt64(bitPattern: Int64(runs[0].ids.reduce(17) { $0 &* 31 &+ $1 })), radix: 16),
                         Set(runs.map(\.ids)).count == 1 ? "" : " (rounds DIFFER)"))
            if args.contains("--ids") { print("  ids \(runs[0].ids.map(String.init).joined(separator: " "))") }
        }
    } catch { fail(error) }
    exit(0)
}

// Warm-up probe (#33): prepares models as the app does, then times rounds 1–4 of ASR + rescore, a
// long-context dictation and an edit. Prefill/gen splits are in the timing log (see Transcriber/MLXProvider).
//   PoptalkBench --warmup-probe [--cleanup-model ID] [--edit-model ID]
if args.contains("--warmup-probe") {
    let cleanup = opt("--cleanup-model") ?? ModelSettings.fineTune
    let edit = opt("--edit-model") ?? ModelSettings.fineTune
    func elapsed(_ start: Date) -> String { String(format: "%.2fs", Date().timeIntervalSince(start)) }
    do {
        let all = try BenchCase.load(jsonl: String(contentsOfFile: "bench/cases.jsonl", encoding: .utf8))
        func find(_ id: String) -> BenchCase { all.first { $0.id == id }! }
        // --dictation a,b,…: cycled per round, to see whether each new prompt length is cold.
        let ds = (opt("--dictation") ?? "d-long-name-before-cursor").split(separator: ",").map { find(String($0)) }
        let (e, s) = (find("e-long-correct-far-name"), find("s-priya-q3"))
        let audio = try Speech.synthesize(s.speak!, voice: s.voice, rate: s.rate, cache: URL(fileURLWithPath: "bench/audio-cache"))
        var t = Date()
        // --idle N: wait N s after preparing, like a user would.
        for id in Set([cleanup, edit]) { try await MLXProvider.prepare(id) { _ in } }
        print("prepare models \(elapsed(t))")
        t = Date()
        let transcriber = try await Transcriber()
        print("transcriber init \(elapsed(t))")
        let complete = try await MLXProvider.make(preload: []).0
        let pipeline = Pipeline(complete: complete,
                                vocabulary: VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("poptalk-probe-\(UUID()).json")),
                                cleanupModel: cleanup, editModel: edit)
        let boost = Pipeline.boostTerms(saved: [], context: s.request.context)
        if let idle = opt("--idle").flatMap(Double.init) { try await Task.sleep(for: .seconds(idle)) }
        for round in 1...max(4, 2 * ds.count) {
            let h = try await transcriber.transcribeDetailed(audio, boost: boost)
            t = Date()
            let dr = await pipeline.run(ds[(round - 1) % ds.count].request)
            let ds = elapsed(t)
            t = Date()
            let er = await pipeline.run(e.request)
            print(String(format: "round %d: asr %.2fs rescore(%d terms) %.2fs | dictation %@ %@ | edit %@ %@", round, h.asrSeconds, boost.count,
                         h.rescoreSeconds, ds, "\(dr.outcome)".contains("raw") ? "RAW" : "ok", elapsed(t), "\(er.outcome)".hasPrefix("error") ? "ERR" : "ok"))
        }
    } catch { fail(error) }
    exit(0)
}

// The format adapter swap's check (#170): one format case --calls times with DIR's adapter swapped in on the cleanup
// model (DIR `base`: its LoRA off), printing the median seconds of the first and last 10 calls (a swap that leaves
// anything behind shows as growth) and whether every reply was the same; around them, a dictation's cleanup run twice
// before (cold, then warm prefix cache) and once after, which must give the warm run's output byte for byte. Exits 1
// on a changed cleanup output or format reply, or the last 10 calls 20% slower than the first. Run with no other GPU job.
//   PoptalkBench --format-swap-check DIR|base [--calls 50] [--case f-e-meeting-notes] [--dictation d-long-name-before-cursor]
if let dir = opt("--format-swap-check") {
    do {
        let model = opt("--cleanup-model") ?? ModelSettings.fineTune
        let call = dir == "base" ? MLXProvider.baseComplete : MLXProvider.formatComplete(adapter: dir)
        let id = opt("--dictation") ?? "d-long-name-before-cursor", fid = opt("--case") ?? "f-e-meeting-notes"
        guard let d = try BenchCase.load(jsonl: String(contentsOfFile: "bench/cases.jsonl", encoding: .utf8)).first(where: { $0.id == id }),
              let f = try FormatCase.load(jsonl: String(contentsOfFile: "bench/format-cases.jsonl", encoding: .utf8)).first(where: { $0.id == fid })
        else { fail("no case \(id) or \(fid)") }
        let pipeline = Pipeline(complete: try await MLXProvider.make(preload: [model]).0,
                                vocabulary: VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("poptalk-fsc-\(UUID()).json")),
                                cleanupModel: model, editModel: model)
        let cold = "\(await pipeline.run(d.request).outcome)", warm = "\(await pipeline.run(d.request).outcome)"
        var seconds: [Double] = [], replies = Set<String>()
        for _ in 0..<(opt("--calls").flatMap(Int.init) ?? 50) {
            let (_, run) = await Pipeline.format(f.input, style: f.formatStyle, keep: f.keep ?? [], model: model, call: call, minWords: 0)
            seconds.append(run?.seconds ?? .nan)
            replies.insert(run?.reply ?? "<none>")
        }
        let after = "\(await pipeline.run(d.request).outcome)"
        func median(_ xs: ArraySlice<Double>) -> Double { xs.sorted()[xs.count / 2] }
        let (first, last) = (median(seconds.prefix(10)), median(seconds.suffix(10)))
        print(String(format: "%@ on %@, %d calls of %@: first 10 median %.0f ms, last 10 %.0f ms (x%.2f); all: %@", dir, model,
                     seconds.count, fid, first * 1000, last * 1000, last / first, seconds.map { String(format: "%.0f", $0 * 1000) }.joined(separator: " ")))
        print("format replies: \(replies.count == 1 ? "all the same" : "\(replies.count) different")")
        print("cleanup: cold and warm \(cold == warm ? "same" : "DIFFER"); after the format calls \(after == warm ? "same as warm" : "CHANGED")")
        if after != warm || replies.count != 1 || last > first * 1.2 { exit(1) }
    } catch { fail(error) }
    exit(0)
}

/// System-wide wired memory, as `vm_stat`'s "wired down" (#62: a GPU op over a mapping wires all of it).
func wiredMB() -> Int {
    var s = vm_statistics64_data_t()
    var n = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &s) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &n) }
    }
    return kr == KERN_SUCCESS ? Int(s.wire_count) * Int(getpagesize()) / 1_048_576 : -1
}

// Memory probe (#257): where this process's memory goes, step by step, as the app loads and uses its models. Each line:
// footprint (Activity Monitor's), Neural Engine memory (the speech models; outside the footprint), malloc in use and
// what its zones hold (in use + freed but still dirty), MLX's active, buffer cache and peak, system-wide wired.
//   --speech v2,v3,ultra: each recognizer loaded alone, one after another, timed (load, first and second transcription
//     of a bench case's audio), then the CTC boost model and the VAD, then all released and the first reloaded.
//   --idle N: at the end, waits N s before transcribing again with the recognizer still loaded (the first of --speech).
//   --ocr: Vision's accurate OCR loaded as the app's launch prewarm does.
//   --llm off: skips the language model. Otherwise it loads and warms the cleanup model (--cleanup-model) and runs
//     --rounds rounds of --per-kind dictation and edit cases (bench/cases.jsonl, every nth) and half as many format cases
//     (bench/format-cases.jsonl, the format adapter swapped in as in the app), printing memory and the prefix caches'
//     MB per round, then median seconds and the largest transient MLX peak (KV cache and activations) per call kind.
//   --cache-limit MB sets MLX's buffer cache cap (Memory.cacheLimit) first; `clear` empties the cache after each call.
//   --per-call: each call's kind, ms and transient MLX peak (the token counts are in the timing log).
//   --relief: at the end, malloc_zone_pressure_relief, to see how much freed malloc memory the zones give back.
// Bench inputs only, never history. Run with no other GPU job.
//   PoptalkBench --memory-probe [--speech v2,v3,ultra] [--ocr] [--llm off] [--cache-limit MB|clear] [--rounds 3] [--per-kind 10] [--per-call] [--idle N] [--relief]
if args.contains("--memory-probe") {
    func mb(_ b: some BinaryInteger) -> Int { Int(b) >> 20 }
    func mem(_ step: String) {
        var info = task_vm_info_data_t()
        var n = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        _ = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &n) }
        }
        var z = malloc_statistics_t()
        malloc_zone_statistics(nil, &z)
        let m = Memory.snapshot()
        print("\(step): footprint \(mb(info.phys_footprint)), neural \(mb(info.ledger_tag_neural_nofootprint + info.ledger_tag_neural_footprint)), "
              + "malloc \(mb(z.size_in_use))/\(mb(z.size_allocated)), MLX active \(mb(m.activeMemory)) cache \(mb(m.cacheMemory)) "
              + "peak \(mb(m.peakMemory)), wired \(wiredMB()) (MB)")
        fflush(stdout)
    }
    func secs(_ t: Date) -> String { String(format: "%.2fs", Date().timeIntervalSince(t)) }
    func median(_ xs: [Double]) -> Double { xs.isEmpty ? .nan : xs.sorted()[xs.count / 2] }
    let clearEach = opt("--cache-limit") == "clear"
    if let v = opt("--cache-limit"), !clearEach {
        guard let n = Int(v) else { fail("--cache-limit takes MB or clear") }
        Memory.cacheLimit = n << 20
    }
    do {
        let cases = try BenchCase.load(jsonl: String(contentsOfFile: "bench/cases.jsonl", encoding: .utf8))
        mem("start")
        let s = cases.first { $0.id == "s-priya-q3" }!
        let audio = try Speech.synthesize(s.speak!, voice: s.voice, rate: s.rate, cache: URL(fileURLWithPath: "bench/audio-cache"))
        func hear(_ m: AsrManager) async throws -> String {
            let t = Date()
            var state = TdtDecoderState.make(decoderLayers: await m.decoderLayerCount)
            _ = try await m.transcribe(audio, decoderState: &state)
            return secs(t)
        }
        var loaded: [AsrManager] = []
        if let ids = opt("--speech")?.split(separator: ",").map(String.init) {
            for id in ids {
                guard let v = Transcriber.version(id) else { fail("unknown speech model \(id)") }
                let t = Date()
                let m = AsrManager()
                try await m.loadModels(try await AsrModels.downloadAndLoad(version: v))
                let load = secs(t)
                mem("+ \(id) (load \(load))")
                let (first, second) = (try await hear(m), try await hear(m))
                mem("  \(id) after transcribing \(String(format: "%.1f", Double(audio.count) / 16_000))s audio (first \(first), second \(second))")
                loaded.append(m)
            }
            var t = Date()
            let ctc = try await CtcModels.downloadAndLoad(variant: .ctc110m)
            mem("+ CTC boost model (load \(secs(t)))")
            t = Date()
            let vad = try await VadManager()
            _ = try await vad.process([Float](repeating: 0, count: VadManager.chunkSize))
            mem("+ VAD (load \(secs(t)))")
            for m in loaded { await m.cleanup() }
            loaded = []
            try await Task.sleep(for: .seconds(2))
            mem("recognizers released")
            if let id = ids.first, let v = Transcriber.version(id) {
                t = Date()
                let m = AsrManager()
                try await m.loadModels(try await AsrModels.downloadAndLoad(version: v))
                let load = secs(t)
                mem("\(id) reloaded (load \(load), first transcription \(try await hear(m)))")
                loaded.append(m)
            }
            withExtendedLifetime((ctc, vad)) {}
        }
        if args.contains("--ocr") {
            let t = Date()
            let ctx = CGContext(data: nil, width: 240, height: 60, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                bitmapInfo: CGImageAlphaInfo.none.rawValue)!
            ctx.setFillColor(gray: 1, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: 240, height: 60))
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            NSAttributedString(string: "Poptalk", attributes: [.font: NSFont.systemFont(ofSize: 32)]).draw(at: CGPoint(x: 10, y: 10))
            NSGraphicsContext.current = nil
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            try VNImageRequestHandler(cgImage: ctx.makeImage()!).perform([request])
            mem("+ Vision OCR prewarm (\(secs(t)))")
        }
        if opt("--llm") != "off" {
            let model = opt("--cleanup-model") ?? ModelSettings.fineTune
            var t = Date()
            try await MLXProvider.prepare(model) { _ in }
            mem("+ \(model) loaded and warmed (\(secs(t)))\(clearEach ? ", cache cleared after each call" : opt("--cache-limit").map { ", cache limit \($0) MB" } ?? "")")
            let per = opt("--per-kind").flatMap(Int.init) ?? 10
            func every<T>(_ xs: [T], _ k: Int) -> [T] { stride(from: 0, to: xs.count, by: max(1, xs.count / max(k, 1))).prefix(k).map { xs[$0] } }
            let ds = every(cases.filter { $0.id.hasPrefix("d-") }, per), es = every(cases.filter { $0.id.hasPrefix("e-") }, per)
            let fs = every(try FormatCase.load(jsonl: String(contentsOfFile: "bench/format-cases.jsonl", encoding: .utf8)), max(1, per / 2))
            let calls = ModelCallRecorder()
            let pipeline = Pipeline(complete: calls.wrap(try await MLXProvider.make(preload: []).0),
                                    vocabulary: VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("poptalk-mem-\(UUID()).json")),
                                    cleanupModel: model, editModel: model)
            let format = MLXProvider.formatComplete(adapter: ModelSettings.formatFineTune)
            var seconds: [String: [Double]] = [:], transient: [String: Int] = [:]
            func call(_ kind: String, _ body: () async -> Void) async {
                let before = Memory.activeMemory
                Memory.peakMemory = 0
                t = Date()
                await body()
                seconds[kind, default: []].append(Date().timeIntervalSince(t))
                transient[kind] = max(transient[kind] ?? 0, mb(Memory.peakMemory - before))
                if args.contains("--per-call") { print(String(format: "  %@ %.0f ms, transient %d MB", kind, seconds[kind]!.last! * 1000, max(0, mb(Memory.peakMemory - before)))) }
                if clearEach { Memory.clearCache() }
            }
            let start = Date()
            for round in 1...(opt("--rounds").flatMap(Int.init) ?? 3) {
                for c in ds + es {
                    let (k, before) = (c.id.hasPrefix("d-") ? "dictation" : "edit", calls.call)
                    await call(k) { _ = await pipeline.run(c.request) }
                    // Rule-handled (a bare phrase over a selection, a spelled word, …): no model call.
                    if calls.call == before { seconds[k + " (no model)", default: []].append(seconds[k]!.removeLast()) }
                }
                for f in fs { await call("format") { _ = await Pipeline.format(f.input, style: f.formatStyle, keep: f.keep ?? [], model: model, call: format, minWords: 0) } }
                let p = await MLXProvider.prefixCacheBytes(model)
                mem("round \(round): prefix caches \(mb(p.prompts)) + scores \(mb(p.scores)) + format \(mb(p.format)) MB")
            }
            for k in ["dictation", "edit", "format", "dictation (no model)", "edit (no model)"] where seconds[k] != nil {
                let xs = seconds[k] ?? []
                print(String(format: "%@: %d calls, median %.0f ms, largest transient MLX peak %d MB", k, xs.count, median(xs) * 1000, transient[k] ?? 0))
            }
            print(String(format: "workload %.1fs", Date().timeIntervalSince(start)))
        }
        // The recognizer still loaded, after the LLM's work and --idle seconds: whether its Neural Engine memory was
        // reclaimed meanwhile, and what the next transcription costs then.
        if let m = loaded.first {
            if let idle = opt("--idle").flatMap(Double.init) { try await Task.sleep(for: .seconds(idle)) }
            mem("before transcribing again")
            let (first, second) = (try await hear(m), try await hear(m))
            mem("transcribed again (first \(first), second \(second))")
        }
        if args.contains("--relief") {
            let freed = malloc_zone_pressure_relief(nil, 0)
            mem("after malloc pressure relief (\(mb(freed)) MB returned)")
        }
    } catch { fail(error) }
    exit(0)
}

// Two adapters on one base (#156), as an adapter per cleanup level would run; B may be a copy of A. Loads and warms
// A as the app does, then B's weights beside it, printing footprint and system-wide wired memory (compare the steps'
// deltas) at each step; then --rounds rounds of a dictation with B made active, with A made active, and with A again
// (no swap, prefix cache warm): swap time, first token and total. --separate then also loads B as a model of its
// own, as the app does today for two adapter ids. Run with no other GPU job.
//   PoptalkBench --adapter-swap DIR_A DIR_B [--rounds 5] [--dictation d-long-name-before-cursor] [--separate]
if let i = args.firstIndex(of: "--adapter-swap") {
    guard i + 2 < args.count else { fail("usage: PoptalkBench --adapter-swap DIR_A DIR_B") }
    let (a, b) = (args[i + 1], args[i + 2])
    func mem(_ step: String) { print("\(step): footprint \(MLXProvider.footprintMB()) MB, wired \(wiredMB()) MB") }
    func ms(_ s: Double) -> String { String(format: "%.0f ms", s * 1000) }
    do {
        let id = opt("--dictation") ?? "d-long-name-before-cursor"
        guard let d = try BenchCase.load(jsonl: String(contentsOfFile: "bench/cases.jsonl", encoding: .utf8)).first(where: { $0.id == id })
        else { fail("no case \(id)") }
        mem("start")
        var t = Date()
        try await MLXProvider.prepare(a) { _ in }
        mem(String(format: "base + A, warmed in %.1fs", Date().timeIntervalSince(t)))
        let (dirA, dirB) = (URL(fileURLWithPath: a), URL(fileURLWithPath: b))
        let toB = try await MLXProvider.activateAdapter(a, dir: dirB), toA = try await MLXProvider.activateAdapter(a, dir: dirA)
        mem("+ B resident (first swaps: to B \(ms(toB)), to A \(ms(toA)))")
        let calls = ModelCallRecorder()
        let pipeline = Pipeline(complete: calls.wrap(try await MLXProvider.make(preload: []).0),
                                vocabulary: VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("poptalk-swap-\(UUID()).json")),
                                cleanupModel: a, editModel: a)
        for round in 1...(opt("--rounds").flatMap(Int.init) ?? 5) {
            for (name, dir) in [("B", dirB), ("A", dirA), ("A again", nil)] as [(String, URL?)] {
                var swap: Double?
                if let dir { swap = try await MLXProvider.activateAdapter(a, dir: dir) }
                t = Date()
                let r = await pipeline.run(d.request)
                print("round \(round) \(name): swap \(swap.map(ms) ?? "none"), first token \(calls.call?.firstTokenSeconds.map(ms) ?? "?"), "
                      + "total \(ms(Date().timeIntervalSince(t)))\("\(r.outcome)".contains("raw") ? " RAW" : "")")
            }
        }
        mem("after the rounds")
        if args.contains("--separate") {
            t = Date()
            try await MLXProvider.prepare(b) { _ in }
            mem(String(format: "+ B as a second model, as today (%.1fs)", Date().timeIntervalSince(t)))
        }
    } catch { fail(error) }
    exit(0)
}

// #75 step 2: adds `candidate` to each line of a term_probe.py pairs file: the best `termShortlist` run of `heard`
// for `term`, or null when the shortlist drops the pair. `--score MODEL` adds `score`, `MLXProvider.termScore` of
// the whole pair, and prints ms per pair to stderr.
//   PoptalkBench --term-shortlist training/term_pairs.jsonl [--score adapters/gemma-4-e2b-poptalk-v7] > pairs.jsonl
if let path = opt("--term-shortlist") {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { fail("can't read \(path)") }
    let model = opt("--score")
    if let model { _ = try await MLXProvider.termScore(model, "warm up", "Warmup") }
    var seconds = 0.0, n = 0
    for l in text.split(separator: "\n") {
        guard var o = (try? JSONSerialization.jsonObject(with: Data(l.utf8))) as? [String: Any],
              let heard = o["heard"] as? String, let term = o["term"] as? String else { fail("bad line in \(path)") }
        let all = Pipeline.termShortlist(heard, terms: [term]), whole = all.filter { $0.term == term }
        o["candidate"] = (whole.isEmpty ? all : whole).max { $0.score < $1.score }?.heard ?? NSNull()
        if let model {
            let start = Date()
            o["score"] = try await MLXProvider.termScore(model, heard, term)
            seconds += Date().timeIntervalSince(start); n += 1
        }
        print(String(decoding: try JSONSerialization.data(withJSONObject: o, options: .sortedKeys), as: UTF8.self))
    }
    if n > 0 { FileHandle.standardError.write(Data(String(format: "%.0f ms per pair\n", seconds * 1000 / Double(n)).utf8)) }
    exit(0)
}

let isoDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()

/// #206: `--lexicon FILE`, history JSONL (scripts/replay.zsh joins the history files into one): its lines in time order,
/// fed to a `HistoryLexicon` up to each replayed dictation's time, so each sees the lexicon it would have had.
final class LexiconFeed {
    let lexicon = HistoryLexicon()
    private let lines: [(at: Date, line: Data)]
    private var next = 0

    init(_ path: String) {
        struct At: Decodable { var at: Date }
        let text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        lines = text.split(separator: "\n").compactMap { l in
            let d = Data(l.utf8)
            return (try? isoDecoder.decode(At.self, from: d)).map { ($0.at, d) }
        }.sorted { $0.at < $1.at }
    }

    /// The lexicon as of `at` (lines strictly before it), ranked at that time.
    func terms(before at: Date) -> [LexiconTerm] {
        while next < lines.count, lines[next].at < at { lexicon.add(lines[next].line); next += 1 }
        return lexicon.terms(at: at)
    }
}

// #206: what the history lexicon adds per replayed dictation, with no model, each dictation seeing the lexicon of the
// history before it. Prints counts only (scripts/replay.zsh --lexicon-count).
// - Prompt terms (`Pipeline.lexiconPicks`) per `minScore`, on the unflagged dictations: dictations given any, terms per
//   dictation, and terms the inserted text doesn't have ("absent": there a listed term could only swap). Then recall,
//   over every dictation: "wanted", a lexicon term its typed fix or redictation has and its inserted text doesn't, and
//   "hit", dictations where a wanted term was listed. ms: the pick's own time.
//   PoptalkBench --lexicon-count in.jsonl --lexicon history.jsonl
if let path = opt("--lexicon-count") {
    struct Row: Decodable { var id, transcript: String; var vocabulary: [String]; var at: Date?; var text: String? }
    struct Line: Decodable { var type: String; var id: String; var at: Date; var by, text: String? }
    guard let lexPath = opt("--lexicon"), let text = try? String(contentsOfFile: path, encoding: .utf8),
          let history = try? String(contentsOfFile: lexPath, encoding: .utf8) else {
        fail("usage: PoptalkBench --lexicon-count in.jsonl --lexicon history.jsonl")
    }
    // What each dictation was fixed to: its latest typed fix, or the text of the take that said it again.
    var inserted: [String: String] = [:], fixed: [String: (at: Date, text: String)] = [:], again: [String: String] = [:]
    for l in history.split(separator: "\n") {
        guard let e = try? isoDecoder.decode(Line.self, from: Data(l.utf8)) else { continue }
        switch e.type {
        case "request": inserted[e.id] = e.text
        case "typedCorrection": if let t = e.text, fixed[e.id].map({ $0.at <= e.at }) ?? true { fixed[e.id] = (e.at, t) }
        case "redictation": if let by = e.by { again[e.id] = by }
        default: break
        }
    }
    func has(_ text: String, _ terms: [String]) -> Set<String> { Set(Pipeline.termsWritten(from: "", to: text, terms: terms, saved: [])) }
    let feed = LexiconFeed(lexPath)
    let mins = [0.75, 0.8, 0.85, 0.9, 1.0]
    struct Seen { var id: String; var size: Int; var picks, absent: [Int]; var wanted: Bool; var hit: [Bool]; var ms: Double }
    var seen: [Seen] = []
    for l in text.split(separator: "\n") {
        guard let r = try? isoDecoder.decode(Row.self, from: Data(l.utf8)), let at = r.at else { continue }
        let lex = feed.terms(before: at).map(\.text), said = Pipeline.stripHesitations(r.transcript)
        let out = r.text ?? ""
        let fix = [fixed[r.id]?.text, again[r.id].flatMap { inserted[$0] }].compactMap { $0 }.joined(separator: "\n")
        let wanted = has(fix, lex).subtracting(has(out, lex))
        let start = Date()
        let picks = mins.map { Pipeline.lexiconPicks(said, lexicon: lex, saved: r.vocabulary, minScore: $0) }
        let ms = Date().timeIntervalSince(start) * 1000 / Double(mins.count)
        seen.append(Seen(id: r.id, size: lex.count, picks: picks.map(\.count), absent: picks.map { p in p.count - has(out, p).count },
                         wanted: !wanted.isEmpty, hit: picks.map { !wanted.isDisjoint(with: $0) }, ms: ms))
    }
    _ = feed.terms(before: .distantFuture)  // every later undo and fix, to split off the flagged dictations
    let clean = seen.filter { !(UUID(uuidString: $0.id).map(feed.lexicon.flagged) ?? false) }
    func pct<T: Comparable>(_ xs: [T], _ p: Double) -> T? { let s = xs.sorted(); return s.isEmpty ? nil : s[max(0, Int((Double(s.count) * p).rounded(.up)) - 1)] }
    func mean(_ xs: [Int]) -> String { String(format: "%.2f", xs.isEmpty ? 0 : Double(xs.reduce(0, +)) / Double(xs.count)) }
    print("dictations \(seen.count), unflagged \(clean.count); lexicon terms p50 \(pct(seen.map(\.size), 0.5) ?? 0), p90 \(pct(seen.map(\.size), 0.9) ?? 0)")
    print(["min-score", "given", "terms/dict", "p90", "absent/dict", "wanted", "hit"].joined(separator: "\t"))
    for (k, m) in mins.enumerated() {
        print([String(m), "\(clean.count { $0.picks[k] > 0 })", mean(clean.map { $0.picks[k] }), "\(pct(clean.map { $0.picks[k] }, 0.9) ?? 0)",
               mean(clean.map { $0.absent[k] }), "\(seen.count(where: \.wanted))", "\(seen.count { $0.hit[k] })"].joined(separator: "\t"))
    }
    print(String(format: "pick ms p50 %.1f, p90 %.1f", pct(seen.map(\.ms), 0.5) ?? 0, pct(seen.map(\.ms), 0.9) ?? 0))
    exit(0)
}

// #179: screen terms per history press, as the app extracts them, and what extra terms could change. Each line of FILE:
// {id, app, window, ax, ocr, vocabulary?, raw?, transcript?, terms?}. Prints {id, screen: `boostTerms(saved: [])` texts
// over that context, cursor at the end}. With `terms` it adds `swaps`: those `applyBoosts` would let replace words of
// `raw` were the rescorer to propose them over some span of 1 to 3 words (an upper bound: no acoustics), and
// `recases`: those that change `recaseTerms` of `transcript` when added to the press's own terms and vocabulary.
// Output is history text: write it to a private temp file (training/carryover.py does, and prints counts only).
//   PoptalkBench --screen-terms rows.jsonl > out.jsonl
if let path = opt("--screen-terms") {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { fail("can't read \(path)") }
    func swaps(_ raw: String, _ term: String) -> Bool {
        let t = VocabTerm(text: term, aliases: Pipeline.boostAliases(term), fromScreen: true)
        let words = raw.split(whereSeparator: \.isWhitespace).map(String.init), heard = SpeechMetrics.words(raw)
        // Necessary for any swap: some run of words (a span plus the term's length either side) reaches minSimilarity.
        let forms = ([term] + t.aliases).map { SpeechMetrics.words($0).joined() }, longest = 3 + 2 * (term.split(separator: " ").count + 1)
        let near = heard.indices.contains { i in (i..<min(heard.count, i + longest)).contains { j in
            let run = heard[i...j].joined()
            return forms.contains { Pipeline.similarity(run, $0) >= Double(Pipeline.boostMinSimilarity) }
        } }
        guard near else { return false }
        for n in 1...min(3, max(1, words.count)) where n <= words.count {
            for i in 0...(words.count - n) {
                let out = Pipeline.applyBoosts(raw, [(words[i..<(i + n)].joined(separator: " "), term)], terms: [t])
                if SpeechMetrics.words(out) != heard { return true }
            }
        }
        return false
    }
    for l in text.split(separator: "\n") {
        guard let o = (try? JSONSerialization.jsonObject(with: Data(l.utf8))) as? [String: Any], let id = o["id"] as? String
        else { fail("bad line in \(path)") }
        let s = { (k: String) in o[k] as? String ?? "" }
        let context = ScreenSnapshot(appName: s("app"), windowTitle: s("window"), text: s("ax"), ocrText: s("ocr"))
        let screen = Pipeline.boostTerms(saved: [], context: context).map(\.text)
        var out: [String: Any] = ["id": id, "screen": screen]
        if let terms = o["terms"] as? [String] {
            let raw = s("raw"), said = Pipeline.stripHesitations(s("transcript"))
            let shown = context.titleAndDomain + "\n" + Prompts.trimmedContext(context)
            let own = (o["vocabulary"] as? [String] ?? []) + screen
            let base = Pipeline.recaseTerms(said, terms: own, screen: shown)
            out["swaps"] = terms.filter { swaps(raw, $0) }
            out["recases"] = terms.filter { Pipeline.recaseTerms(said, terms: own + [$0], screen: shown) != base }
        }
        print(String(decoding: try JSONSerialization.data(withJSONObject: out, options: .sortedKeys), as: UTF8.self))
    }
    exit(0)
}

// #75 step 2: adds `rejectedBy` to each line of a training/fidelity_probe.py pairs file: the deterministic
// `Pipeline.rejects` on (reply, transcript, screen), null when none holds. `--score MODEL` adds `scores`, the fidelity
// probe per level (`MLXProvider.yesNoScore` of `Pipeline.fidelityCheck`), and prints ms per score (mean, p50, p90) to stderr.
//   PoptalkBench --fidelity-pairs training/fidelity_pairs.jsonl [--score adapters/gemma-4-e2b-poptalk-v7] > pairs.jsonl
if let path = opt("--fidelity-pairs") {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { fail("can't read \(path)") }
    let model = opt("--score")
    if let model { _ = try await MLXProvider.yesNoScore(model, Pipeline.fidelityCheck(transcript: "warm up", reply: "Warm up.", level: .clean)) }
    var ms: [Double] = []
    for l in text.split(separator: "\n") {
        guard var o = (try? JSONSerialization.jsonObject(with: Data(l.utf8))) as? [String: Any],
              let said = o["transcript"] as? String, let reply = o["reply"] as? String else { fail("bad line in \(path)") }
        o["rejectedBy"] = Pipeline.rejectedBy(reply: reply, transcript: said, screen: o["screen"] as? String ?? "") ?? NSNull()
        if let model {
            var scores: [String: Double] = [:]
            for level in CleanupLevel.allCases {
                let start = Date()
                scores[level.rawValue] = try await MLXProvider.yesNoScore(model, Pipeline.fidelityCheck(transcript: said, reply: reply, level: level))
                ms.append(Date().timeIntervalSince(start) * 1000)
            }
            o["scores"] = scores
        }
        print(String(decoding: try JSONSerialization.data(withJSONObject: o, options: .sortedKeys), as: UTF8.self))
    }
    ms.sort()
    if !ms.isEmpty {
        let pct = { (p: Double) in ms[Int((Double(ms.count) * p).rounded(.up)) - 1] }
        FileHandle.standardError.write(Data(String(format: "%.0f ms per score, p50 %.0f, p90 %.0f\n",
                                                   ms.reduce(0, +) / Double(ms.count), pct(0.5), pct(0.9)).utf8))
    }
    exit(0)
}

// #75 decision heads: answers the requests in FILE with `MLXProvider.decide`, one output line per question:
// {id?, qi, probabilities, expected?, order?, ms} (`ms` is the whole request's wall time). FILE lines are either
// training/decider_golden.jsonl's {request: {state, questions}, qi} (answers question `qi`) or rows-<split>.jsonl's
// {id, group_id, kind, state, question, options, …} (rows sharing a group_id are one request, in file order).
// `--heads DIR` overrides adapters/decider-<base>-v2. `--repeat N` prints the median and p95 ms of a cold noul and a
// cold 10-option rank on fixed invented requests with the decider prefix cache off. Numbers only, never texts.
//   PoptalkBench --decide FILE --model M [--heads DIR] [--repeat N] [--out FILE]
if let path = opt("--decide") {
    guard let model = opt("--model") else { fail("--decide needs --model") }
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { fail("can't read \(path)") }
    let heads = opt("--heads").map { URL(fileURLWithPath: $0) }
    struct Req { var state: String; var questions: [DecisionQuestion] = []; var lines: [(id: String?, qi: Int, pick: Int)] = [] }
    var reqs: [Req] = [], byGroup: [String: Int] = [:]
    func question(_ o: [String: Any]) -> DecisionQuestion? {
        guard let k = (o["kind"] as? String).flatMap(DecisionKind.init(rawValue:)), let q = o["question"] as? String else { return nil }
        return DecisionQuestion(kind: k, question: q, options: o["options"] as? [String] ?? [])
    }
    for l in text.split(separator: "\n") {
        guard let o = (try? JSONSerialization.jsonObject(with: Data(l.utf8))) as? [String: Any] else { fail("bad line in \(path)") }
        if let r = o["request"] as? [String: Any], let state = r["state"] as? String, let qs = r["questions"] as? [[String: Any]] {
            let qi = o["qi"] as? Int ?? 0
            let all = qs.compactMap(question)
            guard qi < qs.count, all.count == qs.count else { fail("bad request in \(path)") }
            reqs.append(Req(state: state, questions: all, lines: [(o["id"] as? String, qi, qi)]))
        } else if let state = o["state"] as? String, let q = question(o) {
            let key = o["group_id"] as? String ?? o["id"] as? String ?? UUID().uuidString
            let i = byGroup[key] ?? { reqs.append(Req(state: state)); byGroup[key] = reqs.count - 1; return reqs.count - 1 }()
            reqs[i].lines.append((o["id"] as? String, reqs[i].questions.count, reqs[i].questions.count))
            reqs[i].questions.append(q)
        } else { fail("bad line in \(path)") }
    }
    var lines: [String] = []  // the first request's ms includes the model load
    for r in reqs {
        let start = Date()
        let results = try await MLXProvider.decide(model, state: r.state, questions: r.questions, heads: heads, limit: 600)
        let ms = Date().timeIntervalSince(start) * 1000
        for l in r.lines {
            let d = results[l.pick]
            var o: [String: Any] = ["qi": l.qi, "probabilities": d.probabilities, "ms": ms]
            if let id = l.id { o["id"] = id }
            if let e = d.expected { o["expected"] = e }
            if let ord = d.order { o["order"] = ord }
            lines.append(String(decoding: try JSONSerialization.data(withJSONObject: o, options: .sortedKeys), as: UTF8.self))
        }
    }
    let body = lines.joined(separator: "\n") + "\n"
    if let out = opt("--out") { try body.write(toFile: out, atomically: true, encoding: .utf8) } else { print(body, terminator: "") }
    if let n = opt("--repeat").flatMap(Int.init), n > 0 {
        setenv("POPTALK_PROMPT_CACHE", "0", 1)
        let state = "Please move the Thursday sync with the Lantern team to 3pm, the room is booked until then. Also remind Sam to send the signed budget sheet before Friday."
        let cold: [(String, DecisionQuestion)] = [
            ("noul", DecisionQuestion(kind: .noul, question: "Is this message urgent?", options: [])),
            ("rank10", DecisionQuestion(kind: .rank, question: "Which action matters most?",
                                        options: (1...10).map { "Option number \($0) about the sync" }))]
        _ = try await MLXProvider.decide(model, state: state, questions: [cold[0].1], heads: heads, limit: 600)
        for (name, q) in cold {
            var ms: [Double] = []
            for _ in 0..<n {
                let start = Date()
                _ = try await MLXProvider.decide(model, state: state, questions: [q], heads: heads, limit: 600)
                ms.append(Date().timeIntervalSince(start) * 1000)
            }
            ms.sort()
            FileHandle.standardError.write(Data(String(format: "cold %@: median %.0f ms, p95 %.0f ms (n=%d)\n", name, ms[(n - 1) / 2],
                                                       ms[max(0, Int((Double(n) * 0.95).rounded(.up)) - 1)], n).utf8))
        }
    }
    exit(0)
}

// Skip-gate eval (#75): runs `GateEval` on every dictation in history files (local and synced, deduped by id) and
// compares the gate's decision with what the cleanup model replied. Prints counts only.
//   PoptalkBench --gate-eval history.jsonl [history-*.jsonl …]
if let i = args.firstIndex(of: "--gate-eval") {
    struct Line: Decodable {
        var type: String; var id: UUID
        var transcript, selection, model, reply, outcome: String?
        var boost: [String]?; var messages: [ChatMessage]?
    }
    var requests: [UUID: Line] = [:], events: [UUID: Set<String>] = [:]
    for path in args[(i + 1)...] {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { fail("can't read \(path)") }
        for l in text.split(separator: "\n") {
            guard let r = try? JSONDecoder().decode(Line.self, from: Data(l.utf8)) else { continue }
            if r.type == "request" { if requests[r.id] == nil { requests[r.id] = r } } else { events[r.id, default: []].insert(r.type) }
        }
    }
    func group(_ m: String?) -> String {
        guard let m else { return "no LLM call" }
        if let v = m.firstMatch(of: /poptalk-(v\d+)/) { return String(v.1) }
        return m.lowercased().contains("e4b") ? "E4B" : "other"
    }
    // counts[group][row] where row is "skip|run" + "/" + a Change, "raw fallback", "events: …" etc.
    var counts: [String: [String: Int]] = [:]
    for r in requests.values where (r.selection ?? "").isEmpty {
        guard let said = r.transcript, !Pipeline.stripHesitations(said).isEmpty else { continue }
        let g = group(r.model)
        let screen = (r.messages ?? []).filter { $0.role == "user" }.map(\.content).joined(separator: "\n")
        let (skips, transcript) = GateEval.gate(said: said, boost: r.boost ?? [], screen: screen, model: r.model ?? "")
        let d = skips ? "skip" : "run"
        func add(_ row: String) { counts[g, default: [:]][row, default: 0] += 1 }
        add("dictations")
        add("gate \(d)")
        var same = "no reply"
        if let reply = r.reply {
            let change = GateEval.change(from: transcript, to: reply, terms: r.boost ?? [])
            same = change == .same || change == .trimmed ? "reply same" : "reply changed"
            add("\(d) / \(change.rawValue)")
            // Whether the model saw this transcript (the pre-pass or recaser may have changed since), and for
            // added or replaced words, whether they all come from the prompt (screen or vocabulary) or are digits.
            if !screen.contains(transcript) { add("\(d) / prompt lacks this transcript") }
            if change == .added || change == .replaced {
                func words(_ s: String) -> Set<String> { Set(s.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)) }
                let new = words(reply).subtracting(words(transcript))
                if !new.isEmpty, new.isSubset(of: words(screen)) { add("\(d) / \(change.rawValue): new words all in prompt") }
                if new.contains(where: { $0.contains(where: \.isNumber) }) { add("\(d) / \(change.rawValue): digits") }
            }
            if r.outcome?.contains("(raw)") == true { add("\(d) / \(same), raw fallback inserted") }
        } else if r.model != nil { add("\(d) / no reply") }
        for e in events[r.id] ?? [] { add("\(d) / event \(e)") }
        if !(events[r.id] ?? []).isDisjoint(with: ["undo", "correction", "typedCorrection", "redictation"]) {
            add("\(d) / undone or corrected, \(same)")
        }
    }
    for (g, rows) in counts.sorted(by: { $0.key < $1.key }) {
        print("== \(g)")
        for (k, v) in rows.sorted(by: { $0.key < $1.key }) { print("  \(k): \(v)") }
    }
    exit(0)
}

// Candidate system prompts (#74, GEPA): replace the dictation / edit system prompt, E4B's own included, for this run.
var promptFiles: [String: String] = [:]
for (flag, key) in [("--dictation-prompt-file", "dictationPrompt"), ("--edit-prompt-file", "editPrompt")] {
    guard let path = opt(flag) else { continue }
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { fail("\(flag): can't read \(path)") }
    if key == "dictationPrompt" { Prompts.dictationSystem = text; Prompts.e4bDictationSystem = text }
    else { Prompts.editSystem = text; Prompts.e4bEditSystem = text }
    promptFiles[key] = path
}

/// `--pick` (#164): the extra speech models, the margin in nats and the scorer, for the bench and `--replay --from-audio`.
let speechSetting = opt("--speech-model") ?? ModelSettings.defaults["speechModel"]!
// #172: Best-of (the default) is v2 alone with --provider raw (no model to pick with; the replay always has one) or with --hold.
let picksSpeech = args.contains("--replay") || (opt("--provider") != "raw" && !args.contains("--hold"))
let bestOfRecognizers = HypPick.recognizers(speechSetting) { _ in true }
let speechRecognizers = picksSpeech ? bestOfRecognizers : [bestOfRecognizers[0]]
let pickSpeechModel = speechRecognizers[0]
/// Best-of without --pick picks as the app does: its recognizers, the base scorer and margin 1.
let appPick = speechRecognizers.count > 1 && opt("--pick") == nil
let pickModels = HypPick.models(appPick ? speechRecognizers.joined(separator: ",") : opt("--pick"), primary: pickSpeechModel)
let pickMargin = opt("--pick-margin").flatMap(Double.init) ?? (appPick ? HypPick.defaultMargin : 0)
guard ["adapter", "base"].contains(opt("--pick-scorer") ?? "adapter") else { fail("--pick-scorer takes adapter or base") }
let pickBase = (opt("--pick-scorer") ?? (appPick ? "base" : "adapter")) == "base"
let pickConcurrent = opt("--pick-asr") != "sequential"
let pickScore: Pipeline.HypScore = { try await MLXProvider.hypScores($0, $1, base: pickBase).scores }
let pickEngines = pickModels.map { id -> Transcriber.Engine in
    guard let e = Transcriber.engine(id) else { fail("--pick: unknown speech model \(id)") }
    return e
}

if args.contains("--pick-selfcheck") {
    let model = opt("--cleanup-model") ?? ModelSettings.fineTune
    do {
        _ = try await MLXProvider.make(preload: [model])
        let p = Pipeline(complete: { _, _, _, _ in "" },
                         vocabulary: VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("poptalk-pick-\(UUID()).json")),
                         cleanupModel: model, editModel: model)
        let screen = ScreenSnapshot(appName: "Notes", windowTitle: "Trip",
                                    text: String(repeating: "Packing list for Lisbon with Priya: adapters, sunscreen and the train tickets. ", count: 30))
        let texts = ["Please ask Priya about the Lisbon trip.", "Please ask Prea about the Lisbon trip.", "Please ask Priya about the Lisbon trip trip."]
        let chats = texts.map { Pipeline.dictationMessages(model: model, transcript: $0, context: screen, vocabulary: []) }
        func timed(base: Bool = false, splitAt: Int? = nil) async throws -> (scores: [Double], reused: Int, ms: Double) {
            let t = Date()
            let r = try await MLXProvider.hypScores(model, chats, base: base, splitAt: splitAt)
            return (r.scores, r.reused, Date().timeIntervalSince(t) * 1000)
        }
        let (a, b) = p.dictationPrefix(context: screen, cleanup: .clean)
        try await MLXProvider.prefill(model, a, b)
        _ = try await timed()  // warm-up at this length
        let warm = try await timed(), base = try await timed(base: true)
        setenv("POPTALK_PROMPT_CACHE", "0", 1)
        // Without the stored prefix: prefilled with a break where the stored one ends, then in the default chunks.
        let cold = try await timed(splitAt: warm.reused), plain = try await timed()
        func show(_ xs: [Double]) -> String { xs.map { String(format: "%.3f", $0) }.joined(separator: " ") }
        func diff(_ x: [Double]) -> Double { zip(x, warm.scores).map { abs($0 - $1) }.max()! }
        print(String(format: "stored prefix:               %@ (%.0f ms, %d tok reused)", show(warm.scores), warm.ms, warm.reused))
        print(String(format: "cache off, same breaks:      %@ (%.0f ms, %d tok reused)", show(cold.scores), cold.ms, cold.reused))
        print(String(format: "cache off, default chunks:   %@ (%.0f ms)", show(plain.scores), plain.ms))
        print(String(format: "base (LoRA off), no prefix:  %@ (%.0f ms)", show(base.scores), base.ms))
        print(String(format: "largest difference from stored prefix: same breaks %.5f nats, default chunks %.3f nats (chunking noise)", diff(cold.scores), diff(plain.scores)))
        guard cold.reused == 0, warm.reused > 256, diff(cold.scores) < 1e-3 else { fail("pick-selfcheck FAILED: the stored prefix changes the scores, or wasn't used") }
        for s in [cold.scores, plain.scores, warm.scores, base.scores] where HypPick.choose(s) != 0 { fail("pick-selfcheck FAILED: the well-formed sentence doesn't score highest") }
        print("pick-selfcheck ok")
    } catch { fail(error) }
    exit(0)
}

// Format bench (#170, approach A): runs `Pipeline.format` on bench/format-cases.jsonl, the app's format step on its
// own, each case in its style (`FormatCase.formatStyle`: built in, edited or own). The model runs where the app's would
// (`AppFormatStyle.minWords`; --min-words N: over N words in every style, Chat included), as the app's default does:
// the format fine-tune (`ModelSettings.formatFineTune`), or --format-adapter DIR's, swapped in on the cleanup model for
// each call (`MLXProvider.formatComplete`); or with --format-model, with LoRA layers off (`MLXProvider.baseComplete`):
// base-e2b the cleanup model's base, base-e4b base E4B from its text-only copy, else a model id. The same goes for
// --format on in the main bench and --replay. Scores each run with `FormatCase.score` (word check, then
// layout against `expected`; see its tolerance) and prints passes per style, failures by kind, the format call's
// seconds (p50, p90) by input length, then every failing case with its input, expected and output (the reply, for a
// reworded one): the cases are invented, so they can be shown. Writes the runs to --out (default bench/results).
//   PoptalkBench --format-cases bench/format-cases.jsonl [--cleanup-model ID] [--format-model base-e2b|base-e4b | --format-adapter DIR]
//     [--runs 1] [--filter 'f-e-*'] [--min-words N] [--out DIR]
/// --format-model's model: nil for the cleanup model (`base-e2b`, or none given).
let formatModel: String? = switch opt("--format-model") {
case nil, "base-e2b": nil
case "base-e4b": ModelSettings.e4b
case let id?: id
}
/// The format adapter (#170): --format-adapter's, else the app's default unless --format-model picks a base.
let formatAdapter = opt("--format-adapter") ?? (opt("--format-model") == nil ? ModelSettings.formatFineTune : nil)
/// The format call: `formatAdapter` swapped in on the cleanup model; else the LoRA-off base call.
let formatCall = formatAdapter.map(MLXProvider.formatComplete(adapter:)) ?? MLXProvider.baseComplete
/// The spoken-instruction pass, as the app runs it: --instructions off skips it, on (the default) runs the app's adapter, DIR another one.
let instructionAdapter = opt("--instructions").flatMap { $0 == "on" ? nil : $0 } ?? ModelSettings.instructionFineTune
if instructionAdapter != "off", !FileManager.default.fileExists(atPath: instructionAdapter + "/adapter_config.json") { fail("no adapter at \(instructionAdapter)") }
let instructionCall: Pipeline.Complete? = instructionAdapter == "off" ? nil : MLXProvider.instructionComplete(adapter: instructionAdapter)
/// The edit-steps pass, as the app runs it: --steps off skips it, on (the default) runs the app's adapter, DIR another one.
let stepsAdapter = opt("--steps").flatMap { $0 == "on" ? nil : $0 } ?? ModelSettings.stepsFineTune
if stepsAdapter != "off", !FileManager.default.fileExists(atPath: stepsAdapter + "/adapter_config.json") { fail("no adapter at \(stepsAdapter)") }
let stepsCall: Pipeline.Complete? = stepsAdapter == "off" ? nil : MLXProvider.stepsComplete(adapter: stepsAdapter)
if formatModel != nil, opt("--format-adapter") != nil { fail("--format-model and --format-adapter don't go together") }
if let path = opt("--format-cases") {
    struct Run: Encodable {
        var id: String, style: AppFormat, words: Int, output: String, reply: String?, passed: Bool?
        var failure: FormatFailure?, seconds: Double?
    }
    struct Report: Encodable { var meta: [String: String]; var runs: [Run] }
    let model = formatModel ?? opt("--cleanup-model") ?? ModelSettings.fineTune
    let minWords = opt("--min-words").flatMap(Int.init)
    do {
        let cases = try FormatCase.load(jsonl: String(contentsOfFile: path, encoding: .utf8))
            .filter { fnmatch(opt("--filter") ?? "*", $0.id, 0) == 0 }
        if let c = cases.first(where: { $0.formatStyle == nil }) { fail("\(c.id): style \(c.style.rawValue) isn't built in and has no prompt") }
        _ = try await MLXProvider.make(preload: [model])
        // Untimed: the base path's first prefill and the built-in styles' prompt prefixes.
        for (style, examples) in zip(AppFormatStyle.builtIn, Prompts.formatExamples) {
            _ = await Pipeline.format(examples[0].input, style: style, keep: [], model: model, call: formatCall, minWords: 0)
        }
        var runs: [Run] = []
        for c in cases {
            for _ in 0..<(Int(opt("--runs") ?? "1") ?? 1) {
                let (text, run) = await Pipeline.format(c.input, style: c.formatStyle, keep: c.keep ?? [], model: model,
                                                        call: formatCall, minWords: minWords)
                runs.append(Run(id: c.id, style: c.style, words: c.input.split(whereSeparator: \.isWhitespace).count, output: text,
                                reply: run?.reply, passed: run?.passed,
                                failure: FormatCase.score(input: c.input, expected: c.expected, output: text, style: c.style, run: run),
                                seconds: run?.messages == nil ? nil : run?.seconds))
            }
        }
        func pct(_ xs: [Double], _ p: Double) -> Double { xs.isEmpty ? 0 : xs.sorted()[Int((Double(xs.count) * p).rounded(.up)) - 1] }
        print("model \(model)\(formatAdapter.map { ", format adapter \($0)" } ?? ""), min words \(minWords.map(String.init) ?? "per style"), \(cases.count) cases, \(runs.count) runs")
        var styles: [AppFormat] = []
        for c in cases where !styles.contains(c.style) { styles.append(c.style) }
        for style in styles {
            let r = runs.filter { $0.style == style }
            guard !r.isEmpty else { continue }
            let ids = Set(r.map(\.id)), ok = ids.filter { id in r.allSatisfy { $0.id != id || $0.failure == nil } }
            let kinds = Dictionary(grouping: r.compactMap(\.failure), by: { $0 }).map { "\($0.key.rawValue) \($0.value.count)" }.sorted()
            print("\(style.rawValue): \(ok.count)/\(ids.count) cases, \(r.filter { $0.failure == nil }.count)/\(r.count) runs"
                  + (kinds.isEmpty ? "" : "; failures: " + kinds.joined(separator: ", ")))
        }
        for (name, range) in [("1-25 words", 1...25), ("26-50 words", 26...50), ("51-100 words", 51...100), ("101+ words", 101...Int.max)] {
            let s = runs.filter { range.contains($0.words) }.compactMap(\.seconds)
            if !s.isEmpty { print(String(format: "format call %@: n %d, p50 %.2fs, p90 %.2fs", name, s.count, pct(s, 0.5), pct(s, 0.9))) }
        }
        let byID = Dictionary(uniqueKeysWithValues: cases.map { ($0.id, $0) })
        for kind in FormatFailure.allCases {
            let failed = runs.filter { $0.failure == kind }
            guard !failed.isEmpty else { continue }
            print("\n== \(kind.rawValue) (\(failed.count))")
            for r in failed {
                print("\n[\(r.id)]\n-- input:\n\(byID[r.id]!.input)\n-- expected:\n\(byID[r.id]!.expected)\n-- \(r.reply != nil && r.passed == false ? "reply" : "output"):\n\(r.passed == false ? r.reply! : r.output)")
            }
        }
        let day = DateFormatter()
        day.dateFormat = BenchReport.dateFormat
        let dir = URL(fileURLWithPath: opt("--out") ?? "bench/results")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("format-\(day.string(from: Date()))-\(((formatAdapter ?? model) as NSString).lastPathComponent).json")
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try enc.encode(Report(meta: ["model": model, "formatAdapter": formatAdapter ?? "", "minWords": minWords.map(String.init) ?? "per style", "footprintMB": "\(MLXProvider.footprintMB())"], runs: runs))
            .write(to: file)
        print("\nfootprint \(MLXProvider.footprintMB()) MB\nwrote \(file.path)")
    } catch { fail(error) }
    exit(0)
}

// #182 step 0: PoptalkBench --command-count in.jsonl
// Counts the dictations of a replay input (scripts/replay.zsh --commands) that say a phrase of `Commands.table`, per kind
// and per phrase, and how many today's prepass executes one in. No model. Prints counts only: the phrases are the
// table's own, never history text.
if let i = args.firstIndex(of: "--command-count") {
    struct In: Decodable { var transcript: String }
    guard i + 1 < args.count, let text = try? String(contentsOfFile: args[i + 1], encoding: .utf8) else { fail("usage: PoptalkBench --command-count in.jsonl") }
    let c = Commands.census(text.split(separator: "\n").compactMap { try? JSONDecoder().decode(In.self, from: Data($0.utf8)).transcript })
    func pct(_ n: Int) -> String { c.dictations == 0 ? "0.0%" : String(format: "%.1f%%", 100 * Double(n) / Double(c.dictations)) }
    print("dictations\t\(c.dictations)")
    print("kind\tsaid\tof all\texecuted by the prepass")
    for k in Command.Kind.allCases { print("\(k.rawValue)\t\(c.withPhrase[k] ?? 0)\t\(pct(c.withPhrase[k] ?? 0))\t\(c.executed[k] ?? 0)") }
    print("phrase\tdictations")
    for cmd in Commands.table where c.perPhrase[cmd.phrase] != nil { print("\(cmd.phrase)\t\(c.perPhrase[cmd.phrase]!)") }
    exit(0)
}

// #182 step 3: PoptalkBench --span-pairs training/span_pairs.jsonl [--misses]
// `Commands.cue` on invented {id, text, phrase, command} rows, no model: a command is a "yes", `unclear` counted both
// ways. --misses also prints each row the cue got wrong.
if let path = opt("--span-pairs") {
    struct Row: Decodable { var id, text, phrase: String; var command: Bool }
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { fail("can't read \(path)") }
    var n: [String: Int] = [:]
    for l in text.split(separator: "\n") {
        guard let r = try? JSONDecoder().decode(Row.self, from: Data(l.utf8)), let span = r.text.range(of: r.phrase, options: .caseInsensitive),
              let c = Commands.table.first(where: { $0.phrase == r.phrase.lowercased() }) else { fail("bad line in \(path)") }
        let cue = Commands.cue(in: r.text, at: span, kind: c.kind)
        n["\(r.command ? "command" : "mention") read as \(cue.rawValue)", default: 0] += 1
        if args.contains("--misses"), (cue == .command) != r.command { print("\(r.id)\t\(r.command ? "command" : "mention")\t\(cue.rawValue)") }
    }
    func k(_ a: String, _ b: String) -> Int { n["\(a) read as \(b)"] ?? 0 }
    func pr(_ name: String, tp: Int, fp: Int, fn: Int) {
        print(String(format: "%@: precision %.2f (%d/%d), recall %.2f (%d/%d)", name, Double(tp) / Double(max(tp + fp, 1)), tp, tp + fp,
                     Double(tp) / Double(max(tp + fn, 1)), tp, tp + fn))
    }
    for key in n.keys.sorted() { print("\(key)\t\(n[key]!)") }
    pr("command cue only", tp: k("command", "command"), fp: k("mention", "command"), fn: k("command", "unclear") + k("command", "mention"))
    pr("command or unclear", tp: k("command", "command") + k("command", "unclear"), fp: k("mention", "command") + k("mention", "unclear"),
       fn: k("command", "mention"))
    exit(0)
}

/// The spoken-instruction pass in a replay's output: whether it changed the text, its seconds, and why it didn't ("failed", "void", "left out:N").
struct InstructionRun: Encodable {
    var changed: Bool, seconds: Double, note: String?
    init?(_ trace: [StageRecord]) {
        let runs = trace.filter { $0.name == "spokenInstructions" }
        guard !runs.isEmpty else { return nil }
        (changed, seconds, note) = (runs.contains(where: \.fired), runs.compactMap(\.seconds).reduce(0, +), runs.compactMap(\.note).first)
    }
}

// #182 step 0: PoptalkBench --replay-edits in.jsonl out.jsonl --edit-model ID [--edit-prompt-file F]
// The edit pass of the replay (scripts/replay.zsh --edits): each history edit (a selection, or a tap-then-hold edit of
// the last insert) through Pipeline again. in: {id, transcript, selection, app, window, ax, ocr, vocabulary} per line;
// `alternates` and `raws` (optional): what the other recognizers heard, and all of them without the boost, for `EditPick`
// and `EditOffer` (`vocabulary` is then the boost terms too). out: {id, action, label, output, modelAction?,
// fired, seconds, instructions?, picked, offer?, others, vocabulary} (`offer`: the text the nearest-word offer would give; `others`:
// the texts further taps would; `check`: how sure `EditCheck` was, and `checkSeconds` its part of `seconds`; `--check off`: without it; `vocabulary`: whether a word was offered for it). Prints progress only: inputs and outputs are history content.
if let i = args.firstIndex(of: "--replay-edits") {
    struct In: Decodable { var id, transcript, selection, app, window, ax, ocr: String; var vocabulary: [String]; var alternates, raws: [String]? }
    struct Out: Encodable { var id, action, label, output: String; var modelAction: String?; var fired: [String]; var seconds: Double; var instructions: InstructionRun?; var picked: Int; var offer: String?; var others: [String]; var vocabulary: Bool; var check: String?; var checkSeconds: Double? }
    guard i + 2 < args.count, let model = opt("--edit-model") else { fail("usage: PoptalkBench --replay-edits in.jsonl out.jsonl --edit-model ID") }
    do {
        let lines = try String(contentsOfFile: args[i + 1], encoding: .utf8).split(separator: "\n")
        let complete = try await MLXProvider.make(preload: [model]).0
        for w in Prompts.warmup { _ = try? await complete(model, w, false, 60) }
        FileManager.default.createFile(atPath: args[i + 2], contents: nil, attributes: [.posixPermissions: 0o600])
        let out = try FileHandle(forWritingTo: URL(fileURLWithPath: args[i + 2]))
        let start = Date(), saved = VocabularyStore()
        for (n, line) in lines.enumerated() {
            let r = try JSONDecoder().decode(In.self, from: Data(line.utf8))
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("poptalk-replay-\(UUID())")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let store = VocabularyStore(url: dir.appendingPathComponent("v.json"))
            for t in r.vocabulary { try store.add(saved.terms.first { $0.text == t } ?? VocabTerm(text: t)) }
            var p = Pipeline(complete: complete, vocabulary: store, cleanupModel: model, editModel: model)
            p.remembers = false
            (p.instructionComplete, p.stepsComplete) = (instructionCall, stepsCall)
            let t = Date()
            let hearings = [r.transcript] + (r.alternates ?? [])
            let context = ScreenSnapshot(appName: r.app, windowTitle: r.window, text: r.ax, ocrText: r.ocr).redacted()
            let picked = EditPick.picked(hearings, raw: r.raws ?? [], selection: r.selection, terms: store.terms, context: context)
            var res = await p.run(Request(transcript: picked.text, selection: r.selection, context: context))
            if r.alternates != nil {
                res = EditOffer.offered(res, selection: r.selection, boosted: hearings, raw: r.raws ?? [],
                                          context: ScreenSnapshot(text: r.ax, ocrText: r.ocr).redacted(), terms: r.vocabulary)
                if opt("--check") != "off" {
                    res = await EditCheck.checked(res, selection: r.selection, heard: hearings, model: model, score: MLXProvider.baseYesNoScore)
                }
            }
            try? FileManager.default.removeItem(at: dir)
            let (action, label, output): (String, String, String) = switch res.outcome {
            case let .replaceSelection(s, l): ("replace", l, s)
            case let .insert(s, l): ("insert", l, s)
            case let .insertBefore(s): ("insertBefore", "Inserted", s)
            case let .insertAfter(s): ("insertAfter", "Inserted", s)
            case .nothing: ("nothing", "Nothing", "")
            case .error: ("error", "Error", "")
            }
            let o = Out(id: r.id, action: action, label: label, output: output, modelAction: res.modelAction,
                        fired: res.trace.filter(\.fired).map(\.name),
                        seconds: Date().timeIntervalSince(t), instructions: InstructionRun(res.trace), picked: picked.index, offer: res.nearest?.text,
                        others: res.others.map(\.text), vocabulary: res.vocabularyOffer != nil,
                        check: res.trace.first { $0.name == "editCheck" }?.note, checkSeconds: res.trace.first { $0.name == "editCheck" }?.seconds)
            try out.write(contentsOf: JSONEncoder().encode(o) + Data([0x0A]))
            if (n + 1) % 25 == 0 { print("\(n + 1)/\(lines.count) \(Int(Date().timeIntervalSince(start)))s") }
        }
        try out.close()
        print(String(format: "done %d in %.0fs", lines.count, Date().timeIntervalSince(start)))
    } catch { fail(error) }
    exit(0)
}

// History replay: runs dictation requests through Pipeline with an MLX cleanup model, as the app would.
//   PoptalkBench --replay in.jsonl out.jsonl --cleanup-model ID [--cleanup-timeout S]   (S: the base deadline, app default 4)
//     [--dictation-prompt-file F] [--guards -name,…]   (scripts/replay.zsh: the ship check)
//     [--lexicon history.jsonl]   (#206: the history lexicon, as of each row's `at`, as the app has it; out also gets
//       lexicon, the terms the prompt listed)
//     [--skip-gate on]   (#122: the skip gate on; out also gets skippedLLM, gateStop? and gateSeconds?)
//     [--format on [--format-model base-e2b|base-e4b | --format-adapter DIR]]   (#170: "Format for the app" on, as the app
//       by default (the format fine-tune) or with that format model: each row gets the automatic style of its
//       `bundleID` (no profiles, no domain); out also gets format, formatCalled, formatPassed and formatSeconds)
//     [--fidelity on|shadow|off]   (#75 step 2: the fidelity probe, `on` by default like the app: rejects below
//       Pipeline.fidelityProbeThreshold; `shadow` scores without acting; `off` skips it. Out also gets fidelity?,
//       fidelityRejects? and fidelitySeconds?)
//     [--from-audio DIR [--pick v3,ultra …]]   (#164: each dictation heard again from its saved audio, DIR/<in's audio>, boosted
//       with in's `boost` terms, then picked (--pick, as in the bench) and cleaned up; rows without the file are skipped. Out
//       also gets transcript, asrSeconds, pipelineSeconds and with --pick candidates, distinct, picked, pickChanged,
//       pickSeconds; `seconds` is then all of it. scripts/replay-audio.zsh runs it; out belongs in the history folder.)
//       [--skip-silent off]   (#167: the app's silence check, on by default: a recording the VAD finds silent is an empty
//       transcript, without the recognizers; out also gets vadSkipped. POPTALK_SKIP_SILENT=0 does the same, for the script.)
//     [--conventions FILE]   (#199: the writing-conventions postpass on every dictation, with FILE's pins (and learned
//       counts, as if learning were on) over the bundled rules; `fired` then lists "conventions" where it rewrote.)
// `fired` (#182): the names of the `Pipeline.rules` that changed or decided something (`PipelineResult.trace`).
// in: {id, transcript, app, window, ax, ocr, vocabulary: [String]} per line; out: {id, label, output, reply?, user?, rejectedBy?, repaired, seconds}
// (`repaired`: the names of the repairs that changed the reply, #117).
// Prints counts only: the inputs and outputs are history content and stay in the files.
if let i = args.firstIndex(of: "--replay") {
    struct In: Decodable { var id, transcript, app, window, ax, ocr: String; var vocabulary: [String]; var audio: String?; var boost: [String]?; var bundleID: String?; var at: Date? }
    struct Out: Encodable {
        var id, label, output: String; var reply, user, rejectedBy: String?; var repaired: [String]; var seconds: Double
        var skippedLLM: Bool?, gateStop: String?, gateSeconds: Double?
        var fidelity: Double?, fidelityRejects: Bool?, fidelitySeconds: Double?
        var transcript: String?, asrSeconds: Double?, pipelineSeconds: Double?
        var candidates: Int?, distinct: Int?, picked: String?, pickChanged: Bool?, pickSeconds: Double?
        var vadSkipped: Bool?
        var format: String?, formatCalled: Bool?, formatPassed: Bool?, formatSeconds: Double?
        var fired: [String]?
        var cues: String?
        var lexicon: [String]?
        var instructions: InstructionRun?
    }
    let formatOn = opt("--format") == "on"
    let fidelity = opt("--fidelity") ?? "on"
    guard ["on", "shadow", "off"].contains(fidelity) else { fail("--fidelity takes on, shadow or off") }
    guard i + 2 < args.count, let model = opt("--cleanup-model") else { fail("usage: PoptalkBench --replay in.jsonl out.jsonl --cleanup-model ID") }
    // #199: a conventions.json fixture (pins, or learned counts) and the bundled rules: the postpass on every dictation.
    let conventions: ConventionSet? = opt("--conventions").map { path in
        guard FileManager.default.fileExists(atPath: path) else { fail("no conventions file at \(path)") }
        return ConventionStore(url: URL(fileURLWithPath: path)).conventions(ConventionRuleSet.load(), learning: true)
    }
    if let conventions { print("conventions: \(conventions.rules.count) rules, \(conventions.words.count) word pairs") }
    do {
        let lines = try String(contentsOfFile: args[i + 1], encoding: .utf8).split(separator: "\n")
        let complete = try await MLXProvider.make(preload: [model] + (formatOn ? [formatModel].compactMap { $0 } : [])).0
        for w in Prompts.warmup { _ = try? await complete(model, w, false, 60) }
        let audioDir = opt("--from-audio").map { URL(fileURLWithPath: $0) }
        var transcriber: Transcriber?, noAudio = 0, silent = 0
        let skipSilent = opt("--skip-silent").map { $0 != "off" } ?? (ProcessInfo.processInfo.environment["POPTALK_SKIP_SILENT"] != "0")
        if audioDir != nil {
            guard let engine = Transcriber.engine(pickSpeechModel) else { fail("unknown --speech-model") }
            transcriber = try await Transcriber(engine, extra: pickEngines)
            _ = try await transcriber!.transcribeAll([Float](repeating: 0, count: 16_000), boost: [VocabTerm(text: "Poptalk")])
        }
        FileManager.default.createFile(atPath: args[i + 2], contents: nil, attributes: [.posixPermissions: 0o600])
        let out = try FileHandle(forWritingTo: URL(fileURLWithPath: args[i + 2]))
        let start = Date(), saved = VocabularyStore()
        let feed = opt("--lexicon").map(LexiconFeed.init)
        for (n, line) in lines.enumerated() {
            let r = try isoDecoder.decode(In.self, from: Data(line.utf8))
            // #206: the history lexicon as of this dictation, picked from as in the app.
            let lex = feed.flatMap { f in r.at.map { f.terms(before: $0) } } ?? []
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("poptalk-replay-\(UUID())")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let store = VocabularyStore(url: dir.appendingPathComponent("v.json"))
            // The prompt lists term texts only; aliases come from today's saved vocabulary.
            for t in r.vocabulary { try store.add(saved.terms.first { $0.text == t } ?? VocabTerm(text: t)) }
            let calls = ModelCallRecorder()
            var features = DictationFeatures()
            features.guardsOff = guardsOff
            features.skipGate = opt("--skip-gate") == "on"
            (features.fidelityShadow, features.fidelityProbe) = (fidelity == "shadow", fidelity == "on")
            var p = Pipeline(complete: calls.wrap(complete), vocabulary: store, lexicon: lex.map(\.text),
                             cleanupModel: model, editModel: model,
                             cleanupTimeout: opt("--cleanup-timeout").flatMap(Double.init) ?? 4, features: features)
            if fidelity != "off" { p.fidelityScore = MLXProvider.yesNoScore }
            if formatOn { (p.formatComplete, p.formatModel) = (formatCall, formatModel) }
            p.instructionComplete = instructionCall
            // Redacted as `ScreenContext.capture` does (#178); older history predates it.
            let context = ScreenSnapshot(appName: r.app, windowTitle: r.window, text: r.ax, ocrText: r.ocr).redacted()
            // #139: the hold's prefill, as the app runs it once capture is done; untimed, like the hold itself.
            let (a, b) = p.dictationPrefix(context: context, cleanup: .clean)
            try? await MLXProvider.prefill(model, a, b)
            var t = Date()
            var transcript = r.transcript, asrSeconds: Double?, picked: HypPicked?, vadSkipped: Bool?
            if let transcriber, let audioDir {
                guard let name = r.audio, let samples = try? Speech.load(audioDir.appendingPathComponent(name)) else { noAudio += 1; try? FileManager.default.removeItem(at: dir); continue }
                // History keeps the boost terms' texts; aliases as `boostTerms` adds them, and today's saved ones. A term
                // not in the request's saved vocabulary came from the screen or the learned list (#169).
                let boost = (r.boost ?? []).map { b in
                    let known = saved.terms.first { $0.text == b }?.aliases ?? []
                    return VocabTerm(text: b, aliases: known + Pipeline.boostAliases(b).filter { a in !known.contains { $0.lowercased() == a } },
                                     fromScreen: !r.vocabulary.contains { $0.lowercased() == b.lowercased() })
                }
                t = Date()
                vadSkipped = skipSilent ? await transcriber.isSilent(samples) : nil
                if vadSkipped == true {
                    (transcript, asrSeconds) = ("", Date().timeIntervalSince(t))
                    silent += 1
                } else {
                    let all = try await transcriber.transcribeAll(samples, boost: boost, concurrent: pickConcurrent)
                    (transcript, asrSeconds) = (all.heard.text, all.seconds)
                    if !pickModels.isEmpty {
                        picked = await p.pickHypothesis(all.heard.text, alternates: all.alternates.map(\.text), context: context, margin: pickMargin, score: pickScore)
                        transcript = picked!.text
                    }
                }
            }
            let pipelineStart = Date()
            var request = Request(transcript: transcript, selection: nil, context: context)
            request.conventions = conventions
            if formatOn {
                request.format = AppFormatStyle.find(AppFormat.automatic(bundleID: r.bundleID, host: nil, terminal: Terminal.contains(r.bundleID)),
                                                  in: AppFormatStyle.builtIn)
            }
            let res = await p.run(request)
            let pipelineSeconds = Date().timeIntervalSince(pipelineStart)
            try? FileManager.default.removeItem(at: dir)
            let (label, output): (String, String) = switch res.outcome {
            case let .insert(s, l): (l, s)
            case .nothing: ("Nothing", "")
            default: ("other", "")
            }
            let o = Out(id: r.id, label: label, output: output, reply: calls.call?.reply,
                        user: calls.call?.messages.last?.content, rejectedBy: res.rejectedBy, repaired: res.repaired, seconds: Date().timeIntervalSince(t),
                        skippedLLM: features.skipGate ? res.skippedLLM : nil, gateStop: res.skipGateStop, gateSeconds: res.skipGateSeconds,
                        fidelity: res.fidelityScore, fidelityRejects: res.fidelityScore.map { $0 < Pipeline.fidelityProbeThreshold(model) },
                        fidelitySeconds: res.fidelitySeconds,
                        transcript: asrSeconds == nil ? nil : transcript, asrSeconds: asrSeconds, pipelineSeconds: asrSeconds == nil ? nil : pipelineSeconds,
                        candidates: picked?.candidates, distinct: picked?.distinct, picked: picked.map { ([pickSpeechModel] + pickModels)[$0.index] },
                        pickChanged: picked?.changed, pickSeconds: picked?.seconds, vadSkipped: vadSkipped,
                        format: res.format?.style.rawValue, formatCalled: res.format.map { $0.messages != nil },
                        formatPassed: res.format?.passed, formatSeconds: res.format?.messages == nil ? nil : res.format?.seconds,
                        fired: res.trace.filter(\.fired).map(\.name),
                        cues: res.trace.first { $0.name == "commandCue" }?.note, lexicon: feed == nil ? nil : res.lexicon,
                        instructions: InstructionRun(res.trace))
            try out.write(contentsOf: JSONEncoder().encode(o) + Data([0x0A]))
            if (n + 1) % 25 == 0 { print("\(n + 1)/\(lines.count) \(Int(Date().timeIntervalSince(start)))s footprint \(MLXProvider.footprintMB()) MB") }
        }
        try out.close()
        print(String(format: "done %d in %.0fs; footprint %d MB", lines.count, Date().timeIntervalSince(start), MLXProvider.footprintMB())
              + (audioDir == nil ? "" : "; \(noAudio) skipped without audio; \(silent) silent" + (skipSilent ? "" : " (check off)")))
    } catch { fail(error) }
    exit(0)
}

let provider = opt("--provider") ?? "mlx"
guard ["mlx", "raw"].contains(provider) else { fail("--provider takes mlx or raw: MLX is the only language-model provider (#204)") }
let cleanupModel = opt("--cleanup-model") ?? ModelSettings.fineTune
let editModel = opt("--edit-model") ?? cleanupModel
let runs = Int(opt("--runs") ?? "3") ?? 3
let margin = args.contains("--margin")
if margin, provider != "mlx" { fail("--margin needs the mlx provider") }

let cases: [BenchCase]
do {
    cases = try BenchCase.load(jsonl: String(contentsOfFile: opt("--cases") ?? "bench/cases.jsonl", encoding: .utf8))
        .filter { c in opt("--filter").map { fnmatch($0, c.id, 0) == 0 } ?? true }
} catch { fail(error) }
guard !cases.isEmpty else { fail("no cases match") }

var meta: [String: String]
let complete: Pipeline.Complete
do {
    // mlx: cleanup/edit models are Hugging Face ids, local MLX directories or LoRA adapter directories, loaded in-process.
    (complete, meta) = provider == "raw" ? ({ _, _, _, _ in throw LLMError(description: "raw: no LLM") }, [:])
        : try await MLXProvider.make(preload: [cleanupModel, editModel] + (opt("--format") == "on" ? [formatModel].compactMap { $0 } : []))
} catch { fail(error) }
meta["provider"] = provider
meta["runs"] = "\(runs)"
if margin { meta["margin"] = "on" }
meta.merge(promptFiles) { $1 }
let oracleTerms = args.contains("--oracle-terms")
if oracleTerms { meta["oracleTerms"] = "on" }
if let v = opt("--recase-terms") { Pipeline.recaseOverride = v != "off" }
meta["recaseTerms"] = Pipeline.recaseOverride ?? Pipeline.recasesTerms(cleanupModel) ? "on" : "off"
let skipGate = opt("--skip-gate") == "on"
var features = DictationFeatures()
features.skipGate = skipGate
if skipGate { meta["skipGate"] = "on" }
features.soundAlikeTerms = opt("--sound-alike") == "on"
if features.soundAlikeTerms { meta["soundAlike"] = "on" }
// ponytail: "text" is focused and nearby text together; cases don't keep them apart.
let contextOff = Set((opt("--context-off") ?? "").split(separator: ",").map(String.init))
if !contextOff.isEmpty { meta["contextOff"] = contextOff.sorted().joined(separator: ",") }
features.screenTerms = !contextOff.contains("vocab")
features.guardsOff = guardsOff
if !guardsOff.isEmpty { meta["guards"] = guardsOff.sorted().map { "-" + $0 }.joined(separator: ",") }
let levels = args.contains("--levels")
if levels { meta["levels"] = "on" }
meta["instructions"] = opt("--instructions") ?? "on"
let formatOn = opt("--format") == "on"
if formatOn { meta["format"] = "on"; meta["formatModel"] = formatModel; meta["formatAdapter"] = formatAdapter }
meta["macOS"] = ProcessInfo.processInfo.operatingSystemVersionString
var size = 0
sysctlbyname("hw.model", nil, &size, nil, 0)
var hw = [UInt8](repeating: 0, count: size)
sysctlbyname("hw.model", &hw, &size, nil, 0)
meta["hwModel"] = String(decoding: hw.prefix { $0 != 0 }, as: UTF8.self)

let audioCases = cases.filter(\.hasAudio)
let boostOn = (opt("--boost") ?? "on") != "off"
let cbw = opt("--cbw").flatMap(Float.init) ?? Pipeline.boostCbw
let minSimilarity = opt("--min-similarity").flatMap(Float.init) ?? Pipeline.boostMinSimilarity
var transcriber: Transcriber?
var samples: [String: [Float]] = [:]
// --audio-dir (#99): real-voice recordings, where there, replace the synthesized or committed audio.
let audioDir = audioCases.isEmpty ? nil : opt("--audio-dir")
var sources: [String: BenchCase.AudioSource] = [:]
for c in audioCases { sources[c.id] = c.audioSource(audioDir: audioDir) }
if let audioDir {
    meta["audioDir"] = audioDir
    meta["realAudio"] = "\(sources.values.filter { $0.label == "real" }.count)/\(audioCases.count)"
}
if !audioCases.isEmpty {
    let speechModel = pickSpeechModel
    guard let engine = Transcriber.engine(speechModel) else {
        fail("--speech-model must be one of " + ModelSettings.speechModels.map(\.id).joined(separator: "|") + "|apple")
    }
    meta["speechModel"] = appPick ? speechSetting : speechModel
    meta["boost"] = boostOn ? "on" : "off"
    meta["cbw"] = "\(cbw)"
    meta["minSimilarity"] = "\(minSimilarity)"
    do {
        let cache = URL(fileURLWithPath: "bench/audio-cache")
        for c in audioCases {
            samples[c.id] = switch sources[c.id]! {
            case let .real(path), let .file(path): try Speech.load(URL(fileURLWithPath: path))
            case .speak: try Speech.synthesize(c.speak!, voice: c.voice, rate: c.rate, cache: cache)
            }
        }
        let before = MLXProvider.footprintMB()
        transcriber = try await Transcriber(engine, extra: pickEngines)
        // Warm up: the first pass compiles and loads the CoreML models.
        _ = try await transcriber!.transcribeAll(samples[audioCases[0].id]!, boost: [VocabTerm(text: "Poptalk")])
        // Resident memory the recognizers add (#164): compare a --pick run's with a run's without.
        meta["speechFootprintMB"] = "\(MLXProvider.footprintMB() - before)"
    } catch { fail(error) }
    if !pickModels.isEmpty {
        guard provider == "mlx", !args.contains("--hold") else { fail("--pick needs the mlx provider and no --hold") }
        meta.merge(["pick": pickModels.joined(separator: ","), "pickMargin": "\(pickMargin)", "pickScorer": pickBase ? "base" : "adapter",
                    "pickAsr": pickConcurrent ? "concurrent" : "sequential"]) { $1 }
    }
}

/// A pipeline whose saved vocabulary is `vocabulary` (a case's, #99), in a throwaway store.
let pipeline = { (calls: ModelCallRecorder?, vocabulary: [String]) in
    let store = VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("poptalk-bench-\(UUID()).json"))
    for t in vocabulary { try? store.add(VocabTerm(text: t)) }
    var p = Pipeline(complete: calls?.wrap(complete) ?? complete, vocabulary: store,
                     cleanupModel: cleanupModel, editModel: editModel, features: features)
    if provider == "mlx" { p.termScore = MLXProvider.termScore }
    if provider == "mlx", formatOn { (p.formatComplete, p.formatModel) = (formatCall, formatModel) }
    if provider == "mlx" { (p.instructionComplete, p.stepsComplete) = (instructionCall, stepsCall) }
    if levels { p.levels = true }
    return p
}

// Warm up (model load, caches), then time a trivial request: a slow one means the GPU is busy with other work,
// and timings would be skewed.
_ = await pipeline(nil, cases[0].vocabulary).run(cases[0].request)
let probeStart = Date()
_ = try? await complete(cleanupModel, [ChatMessage(role: "user", content: "Reply with: ok")], false, 30)
let probe = Date().timeIntervalSince(probeStart)
// ponytail: a fixed 2 s threshold.
if probe > 2 { print(String(format: "warning: idle probe took %.1fs; the GPU may be busy, timings will be noisy", probe)) }

let hold = args.contains("--hold")
/// --hold: speculative runs per dictation, preview seconds (tick → cleaned result), and per release whether the
/// last speculative result was reused, the pipeline seconds that saves, and whether it equals the fresh result.
var holdStats = (runs: [Int](), preview: [Double](), release: [(hit: Bool, seconds: Double, same: Bool?)]())
var results: [BenchCaseResult] = []
for c in cases {
    var caseRuns: [BenchRun] = []
    for _ in 0..<runs {
        var request = c.request
        if contextOff.contains("text") { (request.context.text, request.context.cursorOffset) = ("", nil) }
        if contextOff.contains("ocr") { request.context.ocrText = "" }
        if contextOff.contains("title") { request.context.windowTitle = "" }
        // #170: what the app resolves for a case's app with no profiles; cases carry no bundle ID or domain.
        if formatOn {
            request.format = AppFormatStyle.find(AppProfiles.resolve(bundleID: nil, domain: nil, isPrivate: false, profiles: [], defaults: ContextSources()).format,
                                              in: AppFormatStyle.builtIn)
        }
        var heard: Transcription?
        var pick: PickRun?
        var boost: [VocabTerm] = []
        if let transcriber, let audio = samples[c.id] {
            boost = boostOn ? Pipeline.boostTerms(saved: c.vocabulary.map { VocabTerm(text: $0) }, context: request.context,
                                                  fromScreen: !contextOff.contains("vocab")) : []
            do {
                if pickModels.isEmpty { heard = try await transcriber.transcribeDetailed(audio, boost: boost, cbw: cbw, minSimilarity: minSimilarity) }
                else {
                    let all = try await transcriber.transcribeAll(audio, boost: boost, cbw: cbw, minSimilarity: minSimilarity, concurrent: pickConcurrent)
                    heard = all.heard
                    if request.selection == nil {
                        let p = pipeline(nil, c.vocabulary)
                        // #139: the hold's prefill, as the app runs it before release; untimed, like the hold itself.
                        let (a, b) = p.dictationPrefix(context: request.context, cleanup: request.cleanup)
                        try? await MLXProvider.prefill(cleanupModel, a, b)
                        let picked = await p.pickHypothesis(all.heard.text, alternates: all.alternates.map(\.text), context: request.context,
                                                            cleanup: request.cleanup, margin: pickMargin, score: pickScore)
                        pick = PickRun(picked, models: [pickSpeechModel] + pickModels, reference: c.transcript, terms: c.mustContain,
                                       asrWallSeconds: all.seconds, defaultSeconds: all.heard.asrSeconds + all.heard.rescoreSeconds)
                    }
                }
            } catch { fail("\(c.id): \(error)") }
            request.transcript = pick?.text ?? heard!.text
        }
        if oracleTerms, c.kind == .dictation { request.transcript = c.oracleRecase(request.transcript) }
        // --hold (#43): first the hold, as the app runs it: growing prefixes at 500 ms ticks, then 0.6 s of
        // silence before release; a speculative run at each pause. Release (`request`) hears the audio plus the silence.
        var held: (request: Request, result: PipelineResult)?
        if hold, let transcriber, let audio = samples[c.id] {
            let full = audio + [Float](repeating: 0, count: 9_600)
            var previous: String?
            for end in stride(from: 8_000, through: full.count, by: 8_000) {
                let prefix = Array(full[..<end])
                guard AudioGate.hasSpeech(prefix) else { continue }
                let tick = Date()
                guard let text = try? await transcriber.transcribeDetailed(prefix, boost: boost).text else { continue }
                defer { previous = text }
                guard LivePreview.shouldRun(text, lastRun: held?.request.transcript, previous: previous,
                                            paused: LivePreview.paused(prefix), edit: request.selection != nil) else { continue }
                var p = pipeline(nil, c.vocabulary)
                p.remembers = false
                var spec = request
                spec.transcript = text
                held = (spec, await LivePreview.$speculative.withValue(true) { await p.run(spec) })
                holdStats.preview.append(Date().timeIntervalSince(tick))
            }
            holdStats.runs.append(holdStats.preview.count - holdStats.runs.reduce(0, +))
            do { heard = try await transcriber.transcribeDetailed(full, boost: boost, cbw: cbw, minSimilarity: minSimilarity) }
            catch { fail("\(c.id): \(error)") }
            request.transcript = heard!.text
        }
        let start = Date()
        let calls = ModelCallRecorder()
        let r = await pipeline(calls, c.vocabulary).run(request)
        if hold, samples[c.id] != nil {
            let reused = held.flatMap { LivePreview.sameInput($0.request, request) ? LivePreview.reusable($0.result) : nil }
            holdStats.release.append((reused != nil, Date().timeIntervalSince(start), reused.map { $0 == r }))
        }
        var run = c.score(r, seconds: Date().timeIntervalSince(start))
        // A dictation reply the code changed or rejected (restoreMarks, fidelity guards), to see why.
        if c.kind == .dictation, let reply = calls.call?.reply?.trimmingCharacters(in: .whitespacesAndNewlines), reply != run.output {
            run.modelReply = reply
        }
        if provider == "raw" { run.failures.removeAll { $0 == "raw fallback" } }
        // #214: how far the expected edit reply is from the model's own, teacher-forced.
        if margin, let call = calls.call, call.kind == "edit", let reply = call.reply, let want = c.expectedReply(reply) {
            if want == reply { run.margin = 0 }
            else if let s = try? await MLXProvider.replyLogProbs(call.model, call.messages, [want, reply]) { run.margin = s[0] - s[1] }
        }
        if let heard {
            run.speech = SpeechRun(reference: c.transcript, finalReference: c.written, terms: c.mustContain, raw: heard.raw, boosted: heard.text, final: run.output,
                                   boostTerms: boost.count, asrSeconds: heard.asrSeconds, rescoreSeconds: heard.rescoreSeconds)
            run.speech?.pick = pick
            if args.contains("--confidences"), let transcriber, let audio = samples[c.id] {
                let ctc = (try? await transcriber.ctcScores(audio, texts: [heard.raw, heard.text])) ?? []
                run.speech?.audioSeconds = Double(audio.count) / 16_000
                run.speech?.confidence = heard.confidence
                run.speech?.tokens = heard.tokens
                run.speech?.ctcRaw = ctc.first.flatMap { $0.isFinite ? $0 : nil }
                run.speech?.ctcBoosted = ctc.last.flatMap { $0.isFinite ? $0 : nil }
            }
        }
        caseRuns.append(run)
    }
    print("\(caseRuns.allSatisfy(\.passed) ? "✓" : "✗") \(c.id)  \(caseRuns.filter(\.passed).count)/\(runs)"
        + (caseRuns[0].speech.map { "  heard \"\($0.raw)\"" + ($0.boosted == $0.raw ? "" : " → boosted \"\($0.boosted)\"") } ?? ""))
    results.append(BenchCaseResult(id: c.id, kind: c.kind, runs: caseRuns, audio: sources[c.id]?.label))
}

if hold, !holdStats.release.isEmpty {
    func median(_ xs: [Double]) -> Double { xs.isEmpty ? 0 : xs.sorted()[xs.count / 2] }
    let hits = holdStats.release.filter(\.hit)
    print(String(format: "\nhold: %.1f speculative runs per dictation; preview median %.2fs, max %.2fs; reuse %d/%d; "
                 + "release pipeline median %.2fs (saved on a hit); reused = fresh result %d/%d",
                 Double(holdStats.runs.reduce(0, +)) / Double(holdStats.runs.count), median(holdStats.preview),
                 holdStats.preview.max() ?? 0, hits.count, holdStats.release.count, median(holdStats.release.map(\.seconds)),
                 hits.filter { $0.same == true }.count, hits.count))
}

let day = DateFormatter()
day.dateFormat = BenchReport.dateFormat
let date = day.string(from: Date())
if provider == "mlx" { meta.merge(["cleanupModel": cleanupModel, "editModel": editModel, "footprintMBAfterRun": "\(MLXProvider.footprintMB())"]) { $1 } }
let report = BenchReport(date: date, provider: meta, cases: results)
let details = report.failureDetails(cases)
print((details.isEmpty ? "\n" : "\n\(details)\n\n") + report.table())
let families = BenchReport.familyTable([report])
if !families.isEmpty { print("\n\(families)") }
if margin {
    let near = report.marginLines(within: 1)
    print("\nmargin (expected − own reply, mean log-prob per token) within 1 of 0: " + (near.isEmpty ? "none" : "\n" + near.joined(separator: "\n")))
}
if skipGate {
    let skipped = results.filter { $0.runs.contains { $0.skippedLLM == true } }
    print("\nskip gate: \(skipped.count)/\(results.filter { $0.kind == .dictation }.count) dictation cases skipped the LLM: "
        + skipped.map { "\($0.id)\($0.runs.allSatisfy(\.passed) ? "" : " ✗")" }.joined(separator: ", "))
}

let audioTag: String = audioCases.isEmpty ? "" : audioDir.map(BenchCase.audioTag) ?? "-audio"
let model = (provider == "mlx" ? cleanupModel + (editModel == cleanupModel ? "" : "+" + editModel) : "default") + audioTag
    + (guardsOff.isEmpty ? "" : guardsOff.isSuperset(of: guardGroups["repairs"]! + guardGroups["rejects"]!) ? "-model" : "-guards")
    + (levels ? "-levels" : "") + (formatOn ? "-format" : "") + (audioCases.isEmpty || pickModels.isEmpty ? "" : "-pick")
// Real-voice results hold what the user said, ad-libs included: gitignored, commit counts only (#99).
let dir = URL(fileURLWithPath: opt("--out") ?? (audioDir == nil ? "bench/results" : "bench/results-real"))
let file = dir.appendingPathComponent(BenchReport.fileName(date: date, provider: provider, model: model, filter: opt("--filter")))
do {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    try enc.encode(report).write(to: file)
    print("\nwrote \(file.path)")
} catch { fail(error) }
