import Foundation

/// The last few results PopTalk inserted (#241), dictations and edits, newest first: the menu bar's Recent list and
/// Paste Last Result. In memory only, never written anywhere, history on or off, so it's gone at quit.
public struct RecentResults {
    public private(set) var items: [String] = []
    public let limit: Int

    public init(limit: Int = 10) { self.limit = limit }

    public var last: String? { items.first }

    /// Adds `text`, trimmed, as the newest; a repeat moves up rather than showing twice. Blank text is skipped.
    public mutating func add(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        items.removeAll { $0 == t }
        items = Array(([t] + items).prefix(limit))
    }

    /// `text` on one line for a menu: whitespace runs (line breaks too) become one space, cut to `max` characters with "…".
    public static func menuTitle(_ text: String, max: Int = 50) -> String {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.count > max ? line.prefix(max - 1) + "…" : line
    }
}
