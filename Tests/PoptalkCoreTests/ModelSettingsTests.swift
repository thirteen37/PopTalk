import Foundation
import Testing
@testable import PoptalkCore

private func suite(_ saved: [String: String] = [:]) -> UserDefaults {
    let d = UserDefaults(suiteName: "poptalk-test-\(UUID())")!
    d.register(defaults: ModelSettings.defaults)
    for (k, v) in saved { d.set(v, forKey: k) }
    return d
}

@Test func freshInstallUsesMLXWithFineTune() {
    let s = ModelSettings.selection(suite())
    #expect(s.cleanupModel == ModelSettings.fineTune)
    #expect(s.editModel == ModelSettings.fineTune)
    #expect(s.mlxModels == [ModelSettings.fineTune])
}

private func tempDir(_ files: [String: String]) -> URL {
    let d = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    for (name, body) in files {
        let f = d.appendingPathComponent(name)
        try! FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! body.write(to: f, atomically: true, encoding: .utf8)
    }
    return d
}

@Test func adapterIdResolvesItsBase() {
    let root = tempDir(["adapters/a/adapter_config.json": #"{"model": "org/base", "num_layers": 16}"#,
                        "models/m/config.json": "{}"])
    let rel = ModelSettings.adapter("adapters/a", roots: [URL(fileURLWithPath: "/nonexistent"), root])
    #expect(rel?.base == "org/base")
    #expect(rel?.dir.standardizedFileURL == root.appendingPathComponent("adapters/a").standardizedFileURL)
    #expect(ModelSettings.adapter(root.appendingPathComponent("adapters/a").path, roots: [])?.base == "org/base")
    // Plain HF ids and full model dirs are not adapters.
    #expect(ModelSettings.adapter("mlx-community/gemma-4-e2b-it-4bit", roots: [root]) == nil)
    #expect(ModelSettings.adapter("models/m", roots: [root]) == nil)
}

// The bundled default adapter names the base E2B it was trained on (and runs on, unfused).
@Test func bundledFineTuneRunsOnBaseE2B() {
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../..")
    #expect(ModelSettings.adapter(ModelSettings.fineTune, roots: [repo])?.base == ModelSettings.e2b)
    #expect(ModelSettings.adapter(ModelSettings.e4bFineTune, roots: [repo])?.base == ModelSettings.e4b)
}

// #204: MLX is the only provider. A saved LM Studio or Apple provider, its server URL and LM Studio model ids
// (pre-per-provider ones too) are dropped on launch; the MLX models in effect are the saved or default ones.
@Test func migrationDropsRemovedProviders() {
    for p in ["lmstudio", "apple", "apple-pcc"] {
        let d = suite(["provider": p, "baseURL": "http://localhost:1234/v1", "lmstudioCleanupModel": "qwen/qwen3-4b",
                       "lmstudioEditModel": "qwen/qwen3-4b", "cleanupModel": "old", "editModel": "old"])
        ModelSettings.migrate(d)
        for k in ["provider", "baseURL", "lmstudioCleanupModel", "lmstudioEditModel", "cleanupModel", "editModel"] {
            #expect(d.object(forKey: k) == nil, "\(p) \(k)")
        }
        #expect(ModelSettings.selection(d) == .init(cleanupModel: ModelSettings.fineTune, editModel: ModelSettings.fineTune), "\(p)")
    }
    let d = suite(["provider": "apple", "mlxCleanupModel": ModelSettings.e4bFineTune])
    ModelSettings.migrate(d)
    #expect(ModelSettings.selection(d).mlxModels == [ModelSettings.e4bFineTune, ModelSettings.fineTune])
}

// #103: the E2B v6 fine-tune is the default again. E4B saved as the old default (#101) moves to it once; an
// E4B chosen after that stays.
@Test func migrationMovesOldDefaultE4BToFineTuneOnce() {
    let d = suite(["mlxCleanupModel": ModelSettings.e4b, "mlxEditModel": ModelSettings.e4b])
    ModelSettings.migrate(d)
    #expect(ModelSettings.selection(d) == .init(cleanupModel: ModelSettings.fineTune, editModel: ModelSettings.fineTune))
    d.set(ModelSettings.e4b, forKey: "mlxCleanupModel")
    d.set(ModelSettings.e4b, forKey: "mlxEditModel")
    ModelSettings.migrate(d)
    #expect(ModelSettings.selection(d) == .init(cleanupModel: ModelSettings.e4b, editModel: ModelSettings.e4b))
}

// A fresh install has nothing to move, and an E4B picked later stays.
@Test func freshInstallKeepsALaterE4BChoice() {
    let d = suite()
    ModelSettings.migrate(d)
    d.set(ModelSettings.e4b, forKey: "mlxEditModel")
    ModelSettings.migrate(d)
    #expect(ModelSettings.selection(d).editModel == ModelSettings.e4b)
    #expect(ModelSettings.selection(d).cleanupModel == ModelSettings.fineTune)
}

// Fine-tunes no longer bundled (v2-v4 until #101, v6 until #123, v7 and v8 until 0.4.0) move to the default, every launch; other
// ids, base E2B and a local adapter folder included, stay.
@Test func migrationMapsOldFineTunesToDefault() {
    for old in ["adapters/gemma-4-e2b-poptalk-v2", "adapters/gemma-4-e2b-poptalk-v3", "adapters/gemma-4-e2b-poptalk-v4",
                "adapters/gemma-4-e2b-poptalk-v6", "adapters/gemma-4-e2b-poptalk-v7", "adapters/gemma-4-e2b-poptalk-v8"] {
        let d = suite(["mlxCleanupModel": old, "mlxEditModel": old])
        ModelSettings.migrate(d)
        ModelSettings.migrate(d)
        let s = ModelSettings.selection(d)
        #expect(s.cleanupModel == ModelSettings.fineTune && s.editModel == ModelSettings.fineTune, "\(old)")
    }
    let local = "/Users/me/adapters/gemma-4-e2b-poptalk-v5"
    let d = suite(["mlxCleanupModel": local, "mlxEditModel": ModelSettings.e2b])
    ModelSettings.migrate(d)
    #expect(ModelSettings.selection(d) == .init(cleanupModel: local, editModel: ModelSettings.e2b))
}

@Test func sharedMLXModelLoadsOnce() {
    let s = ModelSettings.selection(suite(["mlxCleanupModel": ModelSettings.e4b, "mlxEditModel": ModelSettings.e4b]))
    #expect(s.mlxModels == [ModelSettings.e4b])
    // Defaults share one model; distinct cleanup and edit models load both.
    #expect(ModelSettings.selection(suite()).mlxModels.count == 1)
    #expect(ModelSettings.selection(suite(["mlxEditModel": "mlx-community/Qwen3.5-2B-MLX-4bit"])).mlxModels.count == 2)
}

@Test func modelNames() {
    #expect(ModelSettings.knownMLXModels.map(\.id) == [ModelSettings.fineTune, ModelSettings.e4bFineTune, ModelSettings.e4b])
    #expect(ModelSettings.displayName(ModelSettings.e4bFineTune) == "Gemma 4 E4B · PopTalk fine-tune")
    #expect(ModelSettings.displayName(ModelSettings.fineTune) == "Gemma 4 E2B · PopTalk fine-tune")
    #expect(ModelSettings.displayName(ModelSettings.e4b) == "Gemma 4 E4B")
    // Others: the folder or Hugging Face repo name.
    #expect(ModelSettings.displayName("/Users/me/models/gemma-4-e2b-poptalk-v2/") == "gemma-4-e2b-poptalk-v2")
    #expect(ModelSettings.displayName("mlx-community/Qwen3.5-2B-MLX-4bit") == "Qwen3.5-2B-MLX-4bit")
}

// #161: an 8-bit or bf16 quant of E2B or E4B is the same family as the 4-bit id, for its text-only copy and prompts.
@Test func gemma4FamilyIgnoresTheQuant() {
    for q in ["4bit", "8bit", "bf16"] {
        #expect(ModelSettings.family("mlx-community/gemma-4-e2b-it-\(q)") == ModelSettings.e2b)
        #expect(ModelSettings.family("mlx-community/gemma-4-e4b-it-\(q)") == ModelSettings.e4b)
        #expect(ModelSettings.family("mlx-community/gemma-4-E2B-it-qat-\(q)") == ModelSettings.e2b)
        #expect(ModelSettings.family("mlx-community/gemma-4-E4B-it-qat-\(q)") == ModelSettings.e4b)
    }
    for id in [ModelSettings.fineTune, "adapters/gemma-4-e2b-it-8bit", "mlx-community/gemma-4-26b-a4b-it-8bit",
               "mlx-community/gemma-4-26B-A4B-it-qat-4bit", "mlx-community/gemma-4-E2B-it-qat-mxfp4",
               "mlx-community/Qwen3-0.6B-8bit", "google/gemma-4-e4b", "mlx-community/gemma-4-e4b-it-8bit/x"] {
        #expect(ModelSettings.family(id) == nil, "\(id)")
    }
}

@Test func adapterOnAn8BitBaseNamesThatBase() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let dir = root.appendingPathComponent("v7-8bit")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try Data(#"{"model": "mlx-community/gemma-4-e2b-it-8bit"}"#.utf8).write(to: dir.appendingPathComponent("adapter_config.json"))
    let base = try #require(ModelSettings.adapter("v7-8bit", roots: [root])?.base)
    #expect(ModelSettings.family(base) == ModelSettings.e2b)
}

@Test func speechModelDefaultsToBestOfAndFallsBackOnUnknownIds() {
    #expect(ModelSettings.speechModels.map(\.id) == [ModelSettings.bestOf, "v2", "v3", "ultra", "bark3Clean", "phonon2"])
    #expect(suite().string(forKey: "speechModel") == ModelSettings.bestOf)
    #expect(ModelSettings.speechModel(nil) == ModelSettings.bestOf)
    #expect(ModelSettings.speechModel("ultra") == "ultra")
    #expect(ModelSettings.speechModel("garbage") == ModelSettings.bestOf)
    #expect(ModelSettings.speechModels.allSatisfy { !$0.name.isEmpty && !$0.note.isEmpty })
}

@Test func modelStatusTitles() {
    #expect(ModelStatus.loading.title == "loading…")
    #expect(ModelStatus(downloaded: 0.423).title == "downloading 42%")
    #expect(ModelStatus(downloaded: 1) == .loading)  // download done, weights still loading
    #expect(ModelStatus.ready.title == "ready")
    #expect(ModelStatus.failed("offline").title == "⚠️ failed: offline")
    #expect(ModelStatus.failed("x").isFailed && !ModelStatus.loading.isFailed)
}

@Test func dictationBeforeModelIsReadyInsertsRawWithHint() async {
    let p = Pipeline(complete: { _, _, _, _ in throw Pipeline.ModelLoading() },
                     vocabulary: VocabularyStore(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
                     cleanupModel: "a", editModel: "b")
    #expect(await p.run(Request(transcript: "hello there", selection: nil, context: ScreenSnapshot())).outcome
            == .insert("hello there", label: "Dictated (raw) · model loading"))
    #expect(await p.run(Request(transcript: "make it formal", selection: "hi", context: ScreenSnapshot())).outcome
            == .error("Model still loading — selection unchanged"))
}

/// #172: the hypothesis pick toggle became the Best-of speech model.
@Test func hypothesisPickSettingMigratesToBestOf() {
    let on = suite(["speechModel": "ultra", HypPick.Key.models: HypPick.settingModels])
    ModelSettings.migrate(on)
    #expect(on.string(forKey: "speechModel") == ModelSettings.bestOf)
    #expect(on.string(forKey: HypPick.Key.models) == nil)

    let single = suite(["speechModel": "v2", HypPick.Key.models: ""])  // the toggle switched off again
    ModelSettings.migrate(single)
    #expect(single.string(forKey: "speechModel") == "v2")
    #expect(single.string(forKey: HypPick.Key.models) == nil)

    let unset = suite()
    ModelSettings.migrate(unset)
    #expect(unset.string(forKey: "speechModel") == ModelSettings.bestOf)
}
