import Foundation
import PoptalkCore
import PoptalkMLX
import PoptalkSpeech

// PoptalkDatagen: batch helpers for fine-tuning data (#21). JSONL in (stdin), JSONL out (stdout).
//   transcribe [--cache DIR]  {id, speak, voice?, rate?, context?} → {id, raw, boosted}
//       `say` → Parakeet TDT v2 → CTC boosting from the context's terms, as in the app; one model load.
//   decisions --model claude-cli:MODEL [--per-call 50] [--calls 9] [--max-calls 120] [--out DIR]   (no stdin; Decisions.swift, #75)
//   render                    {id, kind, transcript, selection?, context?, vocabulary?, cleanup?, target?} → {id, messages}
//       The exact production chat (Prompts.dictation / Prompts.edit after Pipeline.stripHesitations; dictation
//       also after Pipeline.dictationPrepass, through Pipeline.dictationMessages: short ones get no screen text, #124).
//       `cleanup` (verbatim|clean|polished, #96) adds the level tag a level-trained model sees; clean or absent adds none.
//       Verbatim's prepass keeps a spoken cancel ("scratch that") and a corrected small number, as the app's does
//       (the app skips the model at Verbatim, so Verbatim rows train nothing it runs).
//       Dictation targets get Pipeline.spokenNumbers too, so they keep the digits the model sees (#59).
//   teach --model ID          {id, messages} → {id, output}   (in-process MLX, greedy, like the app)
//   pipeline --model ID       {id, transcript, selection?, context?, vocabulary?, cleanup?} → {id, label, output, reply?, rejectedBy?}
//       --model claude-cli:MODEL [--cache DIR] [--batch 25] [--jobs 4] [--max-batches N] [--prompts default]: Claude
//       through `claude -p` in batches, with E4B's prompts, or with --prompts default the adapters' (ClaudeTeacher.swift,
//       #133, #156); --max-batches caps the calls for a dry run.
//       The app's Pipeline end to end with the model's own prompts (E4B: its dictation prompt, D, and edit prompt) and
//       guards; `rejectedBy` names the guard that made a dictation reply a raw fallback (E2B v6 teacher, #103).
//       `cleanup` dictates at that level (#96): the tag, and for E4B Prompts.e4bLevelRules; clean or absent is as before.
//   format-styles             (no stdin) → the built-in format styles, {id, name, prompt} per line (#170)
//   format --model claude-cli:MODEL [--cache DIR] [--batch 25] [--jobs 4] [--max-batches N]
//       {id, style: {id, name, prompt}, input} → {id, output, reply?, passed?}: `input` through the app's
//       Pipeline.format in `style` at any length, Claude answering in batches (ClaudeTeacher.swift); `passed`: the
//       word check (`Pipeline.formatKeepsWords`) on the reply, nil when none came.
//   render-format             {id, style, input, target?} → {id, messages}: the app's format chat (Prompts.format)
//       plus `target` as the assistant turn (#170).
// `context` is {appName?, windowTitle?, text?, cursorOffset?, ocrText?}, mirroring ScreenSnapshot.
Transcriber.quietLogs()
let args = CommandLine.arguments
func opt(_ name: String) -> String? { args.firstIndex(of: name).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
func fail(_ msg: Any) -> Never { FileHandle.standardError.write(Data("\(msg)\n".utf8)); exit(1) }

struct Context: Codable {
    var appName: String?, windowTitle: String?, text: String?, cursorOffset: Int?, ocrText: String?
    var snapshot: ScreenSnapshot {
        ScreenSnapshot(appName: appName ?? "", windowTitle: windowTitle ?? "", text: text ?? "", cursorOffset: cursorOffset, ocrText: ocrText ?? "")
    }
}

struct Item: Codable {
    var id: String
    var kind: String?
    var transcript: String?
    var selection: String?
    var context: Context?
    var vocabulary: [VocabTerm]?
    var target: String?
    var cleanup: CleanupLevel?
    var speak: String?
    var voice: String?
    var rate: Int?
    var messages: [ChatMessage]?
    var style: AppFormatStyle?
    var input: String?
}

let enc = JSONEncoder()
enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
struct PipelineOut: Encodable { var id, label, output: String; var reply, rejectedBy: String? }

/// One item through the app's Pipeline with `model`'s prompts and guards (`pipeline`).
func runPipeline(_ it: Item, model: String, complete: @escaping Pipeline.Complete) async throws -> PipelineOut {
    // A fresh vocabulary per item: the item's terms only, and an edit's "remember" can't leak into the next.
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("poptalk-datagen-\(UUID())")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = VocabularyStore(url: dir.appendingPathComponent("v.json"))
    for t in it.vocabulary ?? [] { try store.add(t) }
    let calls = ModelCallRecorder()
    // Generous deadlines: a teacher is judged on its reply, not on the app's latency budget.
    var p = Pipeline(complete: calls.wrap(complete), vocabulary: store, cleanupModel: model, editModel: model,
                     cleanupTimeout: 30, editTimeout: 60)
    p.levels = true  // the teacher writes every level's targets (#96); Clean prompts don't change
    let res = await p.run(Request(transcript: it.transcript ?? "", selection: it.selection, context: it.context?.snapshot ?? ScreenSnapshot(),
                                  cleanup: it.cleanup ?? .clean))
    let (label, output): (String, String) = switch res.outcome {
    case let .insert(s, l): (l, s)
    case let .replaceSelection(s, l): (l, s)
    case let .insertBefore(s): ("insertBefore", s)
    case let .insertAfter(s): ("insertAfter", s)
    case .nothing: ("Nothing", "")
    case let .error(m): ("error", m)
    }
    return PipelineOut(id: it.id, label: label, output: output, reply: calls.call?.reply, rejectedBy: res.rejectedBy)
}

func emit(_ obj: some Encodable) {
    guard let d = try? enc.encode(obj) else { fail("encode failed") }
    FileHandle.standardOutput.write(d + Data("\n".utf8))
}

if args.dropFirst().first == "format-styles" {
    for s in AppFormatStyle.builtIn { emit(s) }
    exit(0)
}

if args.dropFirst().first == "decisions" {
    do { try await decisions() } catch { fail(error) }
    exit(0)
}

var items: [Item] = []
while let line = readLine(strippingNewline: true) {
    guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
    do { items.append(try JSONDecoder().decode(Item.self, from: Data(line.utf8))) } catch { fail("line \(items.count + 1): \(error)") }
}

switch args.dropFirst().first {
case "render":
    struct Out: Encodable { var id: String; var messages: [ChatMessage] }
    for it in items {
        let ctx = it.context?.snapshot ?? ScreenSnapshot()
        let said = Pipeline.stripHesitations(it.transcript ?? "")
        let isEdit = !(it.selection ?? "").isEmpty
        var m = if isEdit {
            Prompts.edit(instruction: said, selection: it.selection!, context: ctx, vocabulary: it.vocabulary ?? [])
        } else {
            Pipeline.dictationMessages(model: ModelSettings.e2b, transcript: Pipeline.dictationPrepass(said, cleanup: it.cleanup ?? .clean), context: ctx,
                                       vocabulary: it.vocabulary ?? [], cleanup: it.cleanup ?? .clean)
        }
        if let t = it.target { m.append(ChatMessage(role: "assistant", content: isEdit ? t : Pipeline.correctSmallNumbers(Pipeline.spokenNumbers(t)))) }
        emit(Out(id: it.id, messages: m))
    }

case "render-format":
    struct Out: Encodable { var id: String; var messages: [ChatMessage] }
    for it in items {
        guard let style = it.style, let input = it.input else { fail("\(it.id): render-format needs style and input") }
        var m = Prompts.format(style, text: input)
        if let t = it.target { m.append(ChatMessage(role: "assistant", content: t)) }
        emit(Out(id: it.id, messages: m))
    }

case "format":
    guard let model = opt("--model"), model.hasPrefix("claude-cli:") else { fail("format needs --model claude-cli:MODEL") }
    do { try await claudeFormat(items, model: String(model.dropFirst("claude-cli:".count)), emit: emit) } catch { fail(error) }

case "transcribe":
    struct Out: Encodable { var id: String; var raw: String; var boosted: String }
    let cache = URL(fileURLWithPath: opt("--cache") ?? "training/out/audio-cache")
    do {
        let t = try await Transcriber(version: .v2)
        for (i, it) in items.enumerated() {
            guard let speak = it.speak else { fail("\(it.id): no speak") }
            let audio: [Float]
            do { audio = try Speech.synthesize(speak, voice: it.voice, rate: it.rate, cache: cache) } catch {
                FileHandle.standardError.write(Data("skip \(it.id): \(error)\n".utf8)); continue
            }
            let boost = Pipeline.boostTerms(saved: it.vocabulary ?? [], context: it.context?.snapshot ?? ScreenSnapshot())
            let r = try await t.transcribeDetailed(audio, boost: boost)
            emit(Out(id: it.id, raw: r.raw, boosted: r.text))
            if i % 100 == 0 { FileHandle.standardError.write(Data("\(i)/\(items.count)\n".utf8)) }
        }
    } catch { fail(error) }

case "teach":
    struct Out: Encodable { var id: String; var output: String }
    guard let model = opt("--model") else { fail("teach needs --model") }
    do {
        let (complete, _) = try await MLXProvider.make(preload: [model])
        for it in items {
            emit(Out(id: it.id, output: (try? await complete(model, it.messages ?? [], true, 60)) ?? ""))
        }
    } catch { fail(error) }

case "pipeline":
    guard let model = opt("--model") else { fail("pipeline needs --model") }
    if model.hasPrefix("claude-cli:") {
        do { try await claudePipeline(items, model: String(model.dropFirst("claude-cli:".count)), emit: emit) } catch { fail(error) }
        break
    }
    do {
        let complete = try await MLXProvider.make(preload: [model]).0
        for w in Prompts.warmup { _ = try? await complete(model, w, false, 60) }
        for (i, it) in items.enumerated() {
            emit(try await runPipeline(it, model: model, complete: complete))
            if i % 100 == 0 { FileHandle.standardError.write(Data("\(i)/\(items.count)\n".utf8)) }
        }
    } catch { fail(error) }

default:
    fail("usage: PoptalkDatagen render|render-format|transcribe|teach|pipeline|format|format-styles|decisions [--model ID] [--cache DIR] < in.jsonl > out.jsonl")
}
