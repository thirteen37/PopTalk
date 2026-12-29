import Foundation

/// Which MLX models the app uses (in-process MLX is the only language-model provider, #204), in UserDefaults.
public enum ModelSettings {
    public static let e2b = "mlx-community/gemma-4-e2b-it-4bit"
    /// The E2B v10 fine-tune (#219: v9's rows plus passage-edit pairs, 22 layers; v9 from #216 still bundled, v8 from
    /// #186 and v7 from #123 dropped after 0.4.0), the default for dictation and edits: a LoRA adapter applied unfused on `e2b` at load,
    /// trained on `Prompts.dictationSystem` / `editSystem`. Relative: see `adapter(_:roots:)`.
    public static let fineTune = "adapters/gemma-4-e2b-poptalk-v10"
    public static let e4b = "mlx-community/gemma-4-e4b-it-4bit"
    /// The E4B fine-tune on all-Claude data (#156): fewer raw fallbacks than v7 on real history, slower.
    public static let e4bFineTune = "adapters/gemma-4-e4b-poptalk-clean-claude2"
    /// The format fine-tune (#170), the default format model: a LoRA adapter on `e2b` shaped like `fineTune`'s, swapped
    /// in for the cleanup model's own adapter for each format call (`MLXProvider.formatComplete(adapter:)`).
    public static let formatFineTune = "adapters/gemma-4-e2b-poptalk-format2"
    /// The adapter of the spoken-instruction pass (`Pipeline.instructionComplete`), swapped in the same way: "colon" and
    /// "slash" said as symbols, how to write or spell something, line breaks (training/lora-meta2.yaml).
    public static let instructionFineTune = "adapters/gemma-4-e2b-poptalk-instructions"
    /// The adapter of the edit-steps pass (`Pipeline.stepsComplete`), swapped in the same way: which words a spoken edit
    /// changes or removes, and which of several (training/lora-ops1.yaml).
    public static let stepsFineTune = "adapters/gemma-4-e2b-poptalk-steps"
    /// format1 (16 layers, v7's and v8's shape; no longer bundled), saved by the picker before format2: read as
    /// `formatFineTune`, since v9's and v10's 22 layers can't take it.
    static let oldFormatFineTune = "adapters/gemma-4-e2b-poptalk-format1"

    /// `e2b` or `e4b` for that model at any MLX quant (`-4bit`, `-8bit`, `-bf16`, and the QAT builds
    /// `gemma-4-E2B-it-qat-4bit` etc.; #161), else nil: the quants share the text-only copy, the registry's settings
    /// and E4B's prompts.
    public static func family(_ id: String) -> String? {
        let stem = id.lowercased().replacing(/(-qat)?-(\d+bit|bf16)$/, with: "-4bit")
        return [e2b, e4b].contains(stem) ? stem : nil
    }

    /// Model ids and adapter dirs trained on the cleanup-level tag (#96): only these get `<style cleanup=…/>`.
    /// None yet; PoptalkBench `--levels` sends it to an unmarked candidate. Verbatim needs none: it skips the model.
    public static let levelModels: Set<String> = []

    /// The MLX models offered by name in Settings; any other id is "Custom".
    public static let knownMLXModels: [(id: String, name: String)] = [
        (fineTune, "Gemma 4 E2B · PopTalk fine-tune"),
        (e4bFineTune, "Gemma 4 E4B · PopTalk fine-tune"),
        (e4b, "Gemma 4 E4B"),
    ]

    /// A known model's name, else the folder or Hugging Face repo name.
    public static func displayName(_ id: String) -> String {
        knownMLXModels.first { $0.id == id }?.name ?? (id as NSString).lastPathComponent
    }

    /// The default speech model (#172): Parakeet v2, v3 and Ultra hear each dictation and the language model picks the
    /// transcript (`HypPick.recognizers`). Not a recognizer: `Transcriber.version(_:)` doesn't know it.
    public static let bestOf = "best"

    /// Speech models offered in Settings and by PoptalkBench `--speech-model` (#73), by stable id;
    /// `Transcriber.version(_:)` maps each but `bestOf` to FluidAudio's `AsrModelVersion`.
    public static let speechModels: [(id: String, name: String, note: String)] = [
        (bestOf, "Best of v2, v3 and Ultra", "English. Parakeet v2, v3 and Ultra each hear the dictation and the language model picks the likeliest transcript: fewer misheard words, about 0.1 s slower."),
        ("v2", "Parakeet TDT v2", "English."),
        ("v3", "Parakeet TDT v3", "25 European languages."),
        ("ultra", "Parakeet Ultra", "25 European languages; more accurate than v3 at the same speed."),
        ("bark3Clean", "Bark 3.0 Clean", "English. Drops fillers, false starts and repeated words."),
        ("phonon2", "Phonon-2", "English. Faster than v3; needs macOS 15."),
    ]

    /// A saved speech model id, or the default for an unset or unknown one.
    public static func speechModel(_ saved: String?) -> String {
        speechModels.contains { $0.id == saved } ? saved! : defaults["speechModel"]!
    }

    public static let defaults: [String: String] = [
        "speechModel": bestOf,
        "mlxCleanupModel": fineTune,
        "mlxEditModel": fineTune,
    ]

    /// Set once E4B saved as #101's default has moved to the fine-tune, so an E4B picked later stays.
    static let movedToFineTune = "mlxMovedToFineTuneV6"
    /// Fine-tunes no longer bundled (v2-v4 until #101, v6 until #123, v7 and v8 until 0.4.0): they fall back to the default.
    static let oldFineTunes = ["v2", "v3", "v4", "v6", "v7", "v8"].map { "adapters/gemma-4-e2b-poptalk-\($0)" }

    /// #204: MLX is the only provider; the LM Studio and Apple settings (`removedKeys`) go, so a saved LM Studio or
    /// Apple provider runs the saved or default MLX models. #103: the fine-tune is the default again; old bundled fine-tunes fall back to it, and E4B (#101's default)
    /// moves to it once. #172: the hypothesis pick's toggle (`HypPick.Key.models`) became the `bestOf` speech model.
    public static func migrate(_ d: UserDefaults) {
        if !(d.string(forKey: HypPick.Key.models) ?? "").isEmpty { d.set(bestOf, forKey: "speechModel") }
        d.removeObject(forKey: HypPick.Key.models)
        let once = !d.bool(forKey: movedToFineTune)
        for key in ["mlxCleanupModel", "mlxEditModel"] {
            guard let v = d.string(forKey: key), oldFineTunes.contains(v) || (once && v == e4b) else { continue }
            d.removeObject(forKey: key)
        }
        d.set(true, forKey: movedToFineTune)
        for key in removedKeys { d.removeObject(forKey: key) }
    }

    /// The provider choice, LM Studio's server URL and model ids, and the model ids saved before per-provider fields.
    static let removedKeys = ["provider", "baseURL", "lmstudioCleanupModel", "lmstudioEditModel", "cleanupModel", "editModel"]

    /// An MLX model id names a LoRA adapter when it is a directory holding an `adapter_config.json`, as
    /// `mlx_lm.lora` writes it; that file's `model` is the base it runs on. A relative id is looked up
    /// in each of `roots` in turn (the app's Resources, then the working directory).
    public static func adapter(_ id: String, roots: [URL]) -> (base: String, dir: URL)? {
        struct Config: Decodable { let model: String }
        let path = (id as NSString).expandingTildeInPath
        let dirs = path.hasPrefix("/") ? [URL(fileURLWithPath: path)] : roots.map { $0.appendingPathComponent(path) }
        for dir in dirs {
            guard let data = try? Data(contentsOf: dir.appendingPathComponent("adapter_config.json")),
                  let config = try? JSONDecoder().decode(Config.self, from: data) else { continue }
            return (config.model, dir)
        }
        return nil
    }

    public struct Selection: Equatable, Sendable {
        public var cleanupModel: String, editModel: String
        /// The format step's model (#170), loaded beside the others: nil, the cleanup model.
        public var formatModel: String?
        /// The format step's LoRA adapter (#170), swapped in on the cleanup model: nil, its LoRA layers off.
        public var formatAdapter: String?
        /// MLX models to load and keep warm, each once.
        public var mlxModels: [String] {
            var ids: [String] = []
            for id in [cleanupModel, editModel, formatModel].compactMap({ $0 }) where !ids.contains(id) { ids.append(id) }
            return ids
        }
    }

    /// The format model setting (#170): unset or `formatFineTune` for the format fine-tune, empty for the cleanup
    /// model's own base, else a model id (base E4B). Used only with "Format for the app" on, so it loads nothing otherwise.
    public static let formatModelKey = "mlxFormatModel"

    public static func selection(_ d: UserDefaults) -> Selection {
        let saved = d.string(forKey: formatModelKey).map { $0 == oldFormatFineTune ? formatFineTune : $0 }
        let format = AppFormat.enabled(d) ? saved ?? formatFineTune : ""
        return Selection(cleanupModel: d.string(forKey: "mlxCleanupModel") ?? "", editModel: d.string(forKey: "mlxEditModel") ?? "",
                         formatModel: ["", formatFineTune].contains(format) ? nil : format,
                         formatAdapter: format == formatFineTune ? format : nil)
    }
}

/// Load state of an in-process model, shown in the menu.
public enum ModelStatus: Equatable, Sendable {
    case loading, downloading(Double), ready, failed(String)

    /// From a download progress fraction: once complete, the weights are still loading.
    public init(downloaded f: Double) { self = f < 1 ? .downloading(f) : .loading }

    public var isFailed: Bool { if case .failed = self { true } else { false } }

    public var title: String {
        switch self {
        case .loading: "loading…"
        case .downloading(let f): "downloading \(Int(f * 100))%"
        case .ready: "ready"
        case .failed(let msg): "⚠️ failed: \(msg)"
        }
    }
}
