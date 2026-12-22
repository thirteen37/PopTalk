import Foundation

/// A spoken shortcut (#239): dictating `trigger` alone inserts `text` as is, without the cleanup model.
/// `text` is user content: never logged.
public struct Snippet: Codable, Hashable, Sendable {
    public var trigger: String
    public var text: String

    public init(trigger: String, text: String) { (self.trigger, self.text) = (trigger, text) }

    /// What a trigger and a dictation are compared as: hesitations (um, uh) dropped, then only letters and digits,
    /// lowercased. So case, punctuation, spacing and hyphens don't matter.
    static func key(_ s: String) -> String {
        Pipeline.stripHesitations(s).lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// The snippet whose trigger is the whole of `transcript`; nil for anything more or less ("my address is …").
    /// ponytail: whole dictation only; in-sentence expansion would need a way to say a trigger literally.
    public static func match(_ transcript: String, in snippets: [Snippet]) -> Snippet? {
        let k = key(transcript)
        return k.isEmpty ? nil : snippets.first { key($0.trigger) == k }
    }

    /// Why `trigger` can't be saved among `snippets` (`editing`: the index being edited, not a duplicate of itself).
    public static func problem(trigger: String, among snippets: [Snippet], editing: Int? = nil) -> String? {
        let k = key(trigger)
        if k.isEmpty { return "The trigger can't be empty." }
        let clash = snippets.indices.contains { $0 != editing && key(snippets[$0].trigger) == k }
        return clash ? "Another snippet has this trigger." : nil
    }
}

/// Saved snippets, a JSON array of `Snippet` next to vocabulary.json, on this Mac only.
public final class SnippetStore: @unchecked Sendable {
    public static var defaultURL: URL {
        VocabularyStore.defaultURL.deletingLastPathComponent().appendingPathComponent("snippets.json")
    }

    private let url: URL
    private let lock = NSLock()
    private var _snippets: [Snippet]
    public var snippets: [Snippet] { lock.withLock { _snippets } }

    public init(url: URL = SnippetStore.defaultURL) {
        self.url = url
        _snippets = (try? JSONDecoder().decode([Snippet].self, from: Data(contentsOf: url))) ?? []
    }

    public func save(_ snippets: [Snippet]) throws {
        try lock.withLock {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try enc.encode(snippets).write(to: url, options: .atomic)
            _snippets = snippets
        }
    }
}
