import Foundation

/// A text-only copy of E4B or E2B, the fine-tune's base (#51, #72): the upstream repos also ship
/// vision and audio towers (~0.9 GB) that PopTalk never loads. The copy keeps the `language_model.*` tensors, config, tokenizer and chat template.
public enum TextOnlyModel {
    public static func isText(_ tensor: String) -> Bool { tensor.hasPrefix("language_model.") }

    static let files = ["config.json", "generation_config.json", "tokenizer.json", "tokenizer_config.json", "chat_template.jinja"]

    /// Where the text-only copy of `id` lives, for the ids that get one.
    public static func directory(for id: String, appSupport: URL) -> URL? {
        ModelSettings.family(id) != nil
            ? models(appSupport).appendingPathComponent((id as NSString).lastPathComponent + "-text") : nil
    }
    /// The safetensors files in the full model `dir` that hold text tensors: by its index when it has one (the 8-bit
    /// and bf16 repos are sharded, #161), else `model.safetensors`. Nil unless every one is there.
    public static func shards(in dir: URL) -> [String]? {
        struct Index: Decodable { let weight_map: [String: String] }
        let index = (try? Data(contentsOf: dir.appendingPathComponent("model.safetensors.index.json")))
            .flatMap { try? JSONDecoder().decode(Index.self, from: $0) }
        let names = index.map { Set($0.weight_map.filter { isText($0.key) }.values).sorted() } ?? ["model.safetensors"]
        let ok = !names.isEmpty && names.allSatisfy { FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path) }
        return ok ? names : nil
    }
    /// PopTalk's own Hugging Face cache for full downloads, deleted once stripped.
    public static func download(appSupport: URL) -> URL { models(appSupport).appendingPathComponent(".download") }
    static func models(_ appSupport: URL) -> URL { appSupport.appendingPathComponent("Poptalk/models") }
    /// Keeps the copies and downloads (GBs, all rebuildable) out of Time Machine; the folder stays in Application
    /// Support so cache cleaners can't force a multi-GB rebuild on the next dictation.
    public static func excludeFromBackup(appSupport: URL) throws {
        var dir = models(appSupport), values = URLResourceValues()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        values.isExcludedFromBackup = true
        try dir.setResourceValues(values)
    }

    /// The copy is built here, then renamed into place, so `isComplete` never sees a half-written one.
    public static func partial(_ dir: URL) -> URL { dir.appendingPathExtension("partial") }
    public static func isComplete(_ dir: URL) -> Bool {
        FileManager.default.fileExists(atPath: dir.appendingPathComponent("config.json").path)
    }

    /// `config.json` without the vision and audio sections (the text loader reads only `text_config`).
    public static func config(_ data: Data) throws -> Data {
        guard var obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "TextOnlyModel", code: 1, userInfo: [NSLocalizedDescriptionKey: "config.json is not an object"])
        }
        obj["vision_config"] = nil
        obj["audio_config"] = nil
        return try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    /// Builds `dst` from the full model directory `src` (left untouched; it may be the shared HF cache).
    public static func make(from src: URL, to dst: URL) throws {
        let fm = FileManager.default, tmp = partial(dst)
        guard let shards = shards(in: src) else {
            throw NSError(domain: "TextOnlyModel", code: 2, userInfo: [NSLocalizedDescriptionKey: "\(src.path): weights missing"])
        }
        try? fm.removeItem(at: tmp)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        // HF snapshot files are symlinks into the cache's blobs: copy what they point at.
        func source(_ name: String) -> URL { src.appendingPathComponent(name).resolvingSymlinksInPath() }
        // No index: the loader then takes every model*.safetensors here.
        for s in shards { try Safetensors.copy(from: source(s), to: tmp.appendingPathComponent(s), keeping: isText) }
        for f in files where fm.fileExists(atPath: source(f).path) {
            if f == "config.json" {
                try config(Data(contentsOf: source(f))).write(to: tmp.appendingPathComponent(f))
            } else {
                try fm.copyItem(at: source(f), to: tmp.appendingPathComponent(f))
            }
        }
        try? fm.removeItem(at: dst)  // never complete here: callers check `isComplete` first
        try fm.moveItem(at: tmp, to: dst)
    }
}
