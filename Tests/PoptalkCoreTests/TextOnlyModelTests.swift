import Foundation
import Testing
@testable import PoptalkCore

@Test func textOnlyKeepsLanguageModelTensors() {
    #expect(TextOnlyModel.isText("language_model.model.layers.0.mlp.down_proj.weight"))
    #expect(TextOnlyModel.isText("language_model.model.embed_tokens_per_layer.scales"))
    for name in ["vision_tower.encoder.layers.0.x", "audio_tower.output_proj.bias", "embed_audio.embedding_projection.weight",
                 "embed_vision.embedding_projection.scales", "model.language_model.x"] {
        #expect(!TextOnlyModel.isText(name))
    }
}

@Test func safetensorsCopyKeepsOnlySelectedTensorsByteForByte() throws {
    let src = safetensorsFile([("audio_tower.a", [3], [1, 2, 3]), ("language_model.b", [2, 2], [4, 5, 6, 7]),
                               ("vision_tower.c", [1], [8]), ("language_model.d", [2], [9, 10])])
    let dst = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).safetensors")
    try Safetensors.copy(from: src, to: dst, keeping: TextOnlyModel.isText)
    let h = try Safetensors.Header(contentsOf: dst), file = try Data(contentsOf: dst)
    #expect(Set(h.tensors.keys) == ["language_model.b", "language_model.d"])
    #expect(h.metadata == ["format": "mlx"])
    #expect(h.tensors["language_model.b"]?.shape == [2, 2])
    #expect(file[h.tensors["language_model.b"]!.range] == Data([4, 5, 6, 7]))
    #expect(file[h.tensors["language_model.d"]!.range] == Data([9, 10]))
    #expect(h.dataStart % 8 == 0)
    #expect(file.count == h.dataStart + 6)
}

@Test func textOnlyConfigDropsVisionAndAudio() throws {
    let config = #"{"model_type": "gemma4", "text_config": {"hidden_size": 1536}, "vision_config": {"a": 1}, "audio_config": {"b": 2}}"#
    let out = try JSONSerialization.jsonObject(with: TextOnlyModel.config(Data(config.utf8))) as! [String: Any]
    #expect(Set(out.keys) == ["model_type", "text_config"])
    #expect((out["text_config"] as? [String: Int]) == ["hidden_size": 1536])
}

@Test func textOnlyModelBuildsADirectoryFromAFullOne() throws {
    let fm = FileManager.default
    let src = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: src, withIntermediateDirectories: true)
    try fm.moveItem(at: safetensorsFile([("audio_tower.a", [1], [1]), ("language_model.b", [1], [2])]),
                    to: src.appendingPathComponent("model.safetensors"))
    for f in ["config.json", "tokenizer.json", "tokenizer_config.json", "generation_config.json"] {
        try Data(#"{"vision_config": {}, "k": 1}"#.utf8).write(to: src.appendingPathComponent(f))
    }
    try Data("{{ x }}".utf8).write(to: src.appendingPathComponent("chat_template.jinja"))
    try Data("{}".utf8).write(to: src.appendingPathComponent("processor_config.json"))
    let dst = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("m-text")
    #expect(!TextOnlyModel.isComplete(dst))
    // A leftover from an interrupted run is replaced.
    try fm.createDirectory(at: TextOnlyModel.partial(dst), withIntermediateDirectories: true)
    try Data("junk".utf8).write(to: TextOnlyModel.partial(dst).appendingPathComponent("model.safetensors"))

    try TextOnlyModel.make(from: src, to: dst)
    #expect(Set(try fm.contentsOfDirectory(atPath: dst.path)) == ["model.safetensors", "config.json", "tokenizer.json",
                                                                  "tokenizer_config.json", "generation_config.json", "chat_template.jinja"])
    #expect(try Safetensors.Header(contentsOf: dst.appendingPathComponent("model.safetensors")).tensors.keys.sorted() == ["language_model.b"])
    #expect(try String(contentsOf: dst.appendingPathComponent("config.json"), encoding: .utf8) == #"{"k":1}"#)
    #expect(try String(contentsOf: dst.appendingPathComponent("tokenizer.json"), encoding: .utf8) == #"{"vision_config": {}, "k": 1}"#)
    #expect(!fm.fileExists(atPath: TextOnlyModel.partial(dst).path))
    #expect(TextOnlyModel.isComplete(dst))
    // The source is left alone; deleting it is the caller's call.
    #expect(fm.fileExists(atPath: src.appendingPathComponent("model.safetensors").path))
}

@Test func textOnlyDirectoryIsForGemma4Bases() {
    let support = URL(fileURLWithPath: "/AS")
    #expect(TextOnlyModel.directory(for: "mlx-community/gemma-4-e2b-it-4bit", appSupport: support)?.lastPathComponent
            == "gemma-4-e2b-it-4bit-text")  // base of local E2B adapters from training/
    #expect(TextOnlyModel.directory(for: ModelSettings.e4b, appSupport: support)?.path
            == "/AS/Poptalk/models/gemma-4-e4b-it-4bit-text")  // #72
    #expect(TextOnlyModel.directory(for: "mlx-community/gemma-4-e4b-it-8bit", appSupport: support)?.path
            == "/AS/Poptalk/models/gemma-4-e4b-it-8bit-text")  // #161
    #expect(TextOnlyModel.directory(for: "mlx-community/gemma-4-e2b-it-bf16", appSupport: support)?.lastPathComponent
            == "gemma-4-e2b-it-bf16-text")
    #expect(TextOnlyModel.directory(for: "mlx-community/gemma-4-E2B-it-qat-4bit", appSupport: support)?.lastPathComponent
            == "gemma-4-E2B-it-qat-4bit-text")
    #expect(TextOnlyModel.directory(for: "/some/local/dir", appSupport: support) == nil)
    #expect(TextOnlyModel.directory(for: "mlx-community/Qwen3-0.6B-4bit", appSupport: support) == nil)  // #68
    #expect(TextOnlyModel.download(appSupport: support).path == "/AS/Poptalk/models/.download")
}

// #161: the 8-bit and bf16 repos are sharded. Each shard holding text tensors is stripped under its own name, the
// index is dropped (the loader then reads every model*.safetensors), and a shard of only towers is left out.
@Test func textOnlyModelStripsAShardedModel() throws {
    let fm = FileManager.default
    let src = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: src, withIntermediateDirectories: true)
    let shards: [String: [(String, [Int], [UInt8])]] = [
        "model-00001-of-00003.safetensors": [("language_model.a", [1], [1]), ("audio_tower.b", [1], [2])],
        "model-00002-of-00003.safetensors": [("language_model.c", [1], [3])],
        "model-00003-of-00003.safetensors": [("vision_tower.d", [1], [4])]]
    var map: [String: String] = [:]
    for (name, tensors) in shards {
        try fm.moveItem(at: safetensorsFile(tensors), to: src.appendingPathComponent(name))
        for t in tensors { map[t.0] = name }
    }
    try JSONSerialization.data(withJSONObject: ["metadata": [String: String](), "weight_map": map])
        .write(to: src.appendingPathComponent("model.safetensors.index.json"))
    try Data("{}".utf8).write(to: src.appendingPathComponent("config.json"))
    #expect(TextOnlyModel.shards(in: src) == ["model-00001-of-00003.safetensors", "model-00002-of-00003.safetensors"])

    let dst = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("m-text")
    try TextOnlyModel.make(from: src, to: dst)
    #expect(Set(try fm.contentsOfDirectory(atPath: dst.path))
            == ["model-00001-of-00003.safetensors", "model-00002-of-00003.safetensors", "config.json"])
    #expect(try Safetensors.Header(contentsOf: dst.appendingPathComponent("model-00001-of-00003.safetensors")).tensors.keys.sorted()
            == ["language_model.a"])
    #expect(TextOnlyModel.isComplete(dst))

    // A shard the index names but the cache lacks (an interrupted download) is not a full model.
    try fm.removeItem(at: src.appendingPathComponent("model-00002-of-00003.safetensors"))
    #expect(TextOnlyModel.shards(in: src) == nil)
    #expect(throws: (any Error).self) { try TextOnlyModel.make(from: src, to: dst) }
}

@Test func textOnlyModelsFolderIsExcludedFromBackup() throws {
    let appSupport = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try TextOnlyModel.excludeFromBackup(appSupport: appSupport)
    let models = TextOnlyModel.download(appSupport: appSupport).deletingLastPathComponent()
    #expect(try models.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    try TextOnlyModel.excludeFromBackup(appSupport: appSupport)  // already there: no throw
}
