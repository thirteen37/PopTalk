import Foundation

// Spoken "colon" and "slash" written as ":" and "/", only where the words around them make the symbol clear.
// Everything else stays words, for the cleanup model: people also talk about colons and slashes.
extension Pipeline {
    private static let slash = #"(?:forward\s+)?slash"#
    /// One spoken part of an address or path: a word, or words the recognizer already joined with dots.
    private static let part = #"(?!(?:slash|backslash|colon|dot|forward)\b)[\p{L}\p{N}][\p{L}\p{N}_'-]*(?:\.[\p{L}\p{N}][\p{L}\p{N}_-]*)*"#
    /// What can follow inside an address: more parts, a port, and a slash that ends the clause.
    private static let more = #"(?:,?\s+(?:dot|\#(slash))\s+\#(part)|,?\s+colon\s+\d+\b)*(?:,?\s+\#(slash)(?=\s*(?:[.,;!?]|$)))?"#
    private static let schemes = "https?|ftps?|sftp|ssh|git|file|wss?|smb|s3|gs|mailto|postgres(?:ql)?|mysql|redis|mongodb|obsidian|vscode"
    private static let topDomains = "com|org|net|io|dev|ai|app|co|edu|gov|me|uk|sh|info|local"

    private static func regex(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p, options: .caseInsensitive) }

    /// "https colon slash slash example dot com slash docs", with or without what follows the "://".
    private static let url = regex(#"\b(\#(schemes)),?\s+colon,?\s+(?:\#(slash),?\s+\#(slash)|double\s+slash)\b((?:,?\s+\#(slash))?\s+\#(part)\#(more))?"#)
    /// "C colon slash Users slash me": a drive letter ("a" and "I" are words).
    private static let drive = regex(#"(?<!\S)([b-hj-z]),?\s+colon,?\s+\#(slash)\s+(\#(part)\#(more))"#)
    /// "riverfest dot org slash schedule", or "riverfest.org slash schedule".
    private static let domain = regex(#"\b(?:\#(part)(?:\s+dot\s+\#(part))*\s+dot\s+(?:\#(topDomains))|(?!\d)[\p{L}\p{N}][\p{L}\p{N}_-]*(?:\.[\p{L}\p{N}_-]+)+),?\s+\#(slash)\s+\#(part)\#(more)"#)
    /// Two or more slashes, one word between each: "slash tmp slash notes", "src slash lib slash main". Group 1: the word before.
    private static let path = regex(#"(?:\b(\#(part))\s+|(?<!\S))(\#(slash)\s+\#(part)(?:\s+\#(slash)\s+\#(part))+)"#)
    private static let pair = regex(#"\b(and|he|she|his|him|they|yes)\s+\#(slash)\s+(or|she|he|her|him|them|no)\b"#)
    private static let pairs: Set = ["and/or", "he/she", "she/he", "his/her", "him/her", "she/her", "he/him", "they/them", "yes/no"]

    /// Words a path starts after ("go to slash tmp slash notes"), rather than being its first part.
    /// ponytail: a word list; another verb before a path from the root is taken as the path's first part.
    private static let beforeRoot: Set = ["to", "in", "at", "from", "on", "under", "into", "inside", "of", "is", "are", "was", "and", "or", "with",
                                          "for", "as", "by", "via", "like", "called", "named", "open", "check", "see", "run", "edit", "delete", "visit",
                                          "try", "use", "copy", "move", "remove", "read", "list", "type", "file", "folder", "directory", "path"]
    /// Words that make "slash" a noun or a verb of the sentence ("a slash", "we slash prices").
    private static let notBefore: Set = ["a", "an", "the", "this", "that", "each", "every", "one", "another", "no", "extra", "i", "we", "you", "will",
                                         "would", "can", "could", "should", "must", "might", "may", "don't", "then", "word", "words"]
    private static let notInside: Set = ["a", "an", "the", "and", "or", "then", "to"]

    /// The spoken parts written together: "example dot com slash docs" → "example.com/docs".
    private static func joined(_ s: String) -> String {
        [(#"\s*,?\s*\b"# + slash + #"\b\s*"#, "/"), (#"\s+dot\s+"#, "."), (#",?\s+colon\s+(?=\d)"#, ":")]
            .reduce(s) { $0.replacingOccurrences(of: $1.0, with: $1.1, options: [.regularExpression, .caseInsensitive]) }
            .trimmingCharacters(in: .whitespaces)
    }

    /// Every match of `re` replaced by what `write` makes of its groups (nil: left as said).
    private static func rewrite(_ s: String, _ re: NSRegularExpression, _ write: ([String]) -> String?) -> String {
        let ns = s as NSString
        return re.matches(in: s, range: NSRange(location: 0, length: ns.length)).reversed().reduce(ns) { out, m in
            let groups = (0..<m.numberOfRanges).map { m.range(at: $0).location == NSNotFound ? "" : ns.substring(with: m.range(at: $0)) }
            return write(groups).map { out.replacingCharacters(in: m.range, with: $0) as NSString } ?? out
        } as String
    }

    /// The last `prepass` step: "colon" and "slash" as symbols in web addresses, drive and folder paths, and pairs such
    /// as "and slash or". A lone "slash" or "colon", or "colon slash" with no address around it, stays words.
    /// ponytail: a path needs two slashes ("docs slash api" stays), since "we slash prices" looks the same with one.
    public static func spokenSymbols(_ s: String) -> String {
        guard s.range(of: "slash", options: .caseInsensitive) != nil else { return s }
        var out = rewrite(s, url) { g in
            let rest = joined(g[2]), ended = beforeRoot.union(notInside).contains(rest.lowercased())  // "https colon slash slash and …"
            return g[1].lowercased() + "://" + (ended ? " " : "") + rest
        }
        out = rewrite(out, drive) { $0[1].uppercased() + ":/" + joined($0[2]) }
        out = rewrite(out, domain) { joined($0[0]) }
        out = rewrite(out, path) { g in
            let (first, rest) = (g[1], joined(g[2]))
            guard !notBefore.contains(first.lowercased()),
                  !rest.split(separator: "/").contains(where: { notInside.contains($0.lowercased()) }) else { return nil }
            return first.isEmpty ? rest : first + (beforeRoot.contains(first.lowercased()) ? " " : "") + rest
        }
        return rewrite(out, pair) { g in
            pairs.contains("\(g[1])/\(g[2])".lowercased()) ? "\(g[1])/\(g[2])" : nil
        }
    }

    private static let symbolName = #"(?:double\s+slash|(?:forward\s+)?slash|back\s?slash|colon)"#
    private static let onlySymbols = regex(#"^(?:(?:an?|the)\s+)?(\#(symbolName)(?:,?\s+\#(symbolName))*)$"#)
    private static let between = regex(#"(?<!\S)([\p{L}\p{N}][\p{L}\p{N}_.'-]*)\s+\#(slash)\s+(?=\#(part))"#)
    private static let colonAfter = regex(#"(?<!\S)([\p{L}\p{N}][\p{L}\p{N}_.'-]*)\s+colon(?:(\s+)(?=\#(part))|$)"#)

    /// New text for an edit, where a symbol's name nearly always means the symbol: a text of only names ("slash", "a colon",
    /// "colon slash slash") is the symbols, and `spokenSymbols` applies. With `inside` (the Y of "change X to Y"), one between two words
    /// does too ("docs slash api" → "docs/api", "note colon milk" → "note: milk"), unless the word before makes it a noun or verb.
    static func symbolsWritten(_ text: String, inside: Bool = false) -> String {
        let bare = trimmedSpan(text)
        if let m = onlySymbols.firstMatch(in: bare, range: NSRange(location: 0, length: (bare as NSString).length)) {
            return [(#"double\s+slash"#, "//"), (#"back\s?slash"#, #"\\"#), (slash, "/"), ("colon", ":"), (#"[\s,]+"#, "")]
                .reduce((bare as NSString).substring(with: m.range(at: 1))) {
                    $0.replacingOccurrences(of: $1.0, with: $1.1, options: [.regularExpression, .caseInsensitive])
                }
        }
        let out = spokenSymbols(text)
        guard inside else { return out }
        func symbol(_ mark: String, _ g: [String]) -> String? { notBefore.contains(g[1].lowercased()) ? nil : g[1] + mark }
        return rewrite(rewrite(out, between) { symbol("/", $0) }, colonAfter) { g in
            symbol(g[2].isEmpty ? ":" : ": ", g)
        }.replacing(/(\d): (?=\d)/) { "\($0.1):" }
    }

    /// `utterance` with the Y of "change X to Y" as `symbolsWritten`; as is when it is no such change.
    static func symbolsInChange(_ utterance: String) -> String {
        guard let y = changeParts(utterance)?.y, !y.isEmpty, let r = utterance.range(of: y, options: .backwards) else { return utterance }
        return utterance.replacingCharacters(in: r, with: symbolsWritten(y, inside: true))
    }

    private static let symbolNames: [String: Character] = ["slash": "/", "forward slash": "/", "backslash": "\\", "colon": ":", "semicolon": ";",
                                                           "dash": "-", "hyphen": "-", "comma": ",", "underscore": "_"]

    /// "change X to <symbols>" (after `symbolsInChange`) with X in the selection exactly once, as a word or as the symbol X
    /// names ("change dash to slash" over "red-blue"): the symbols in its place. Put in for a word, a colon goes
    /// on the word before and nothing is left after "//". Nil otherwise, for the paths a change took before.
    static func changeToSymbol(_ utterance: String, selection: String) -> String? {
        guard let said = changeParts(utterance), !said.y.isEmpty, said.y.allSatisfy({ ":/\\".contains($0) }) else { return nil }
        let x = droppingPointer(said.x)
        if occurrences(of: x, in: selection) == 1,
           let r = wholeWord(x).firstMatch(in: selection, range: NSRange(location: 0, length: (selection as NSString).length)).flatMap({ Range($0.range, in: selection) }) {
            var (before, after) = (selection[..<r.lowerBound], selection[r.upperBound...])
            if said.y.hasPrefix(":") { while before.last == " " { before.removeLast() } }
            if said.y.hasSuffix("//") { after = after.drop { $0 == " " } }
            return String(before) + said.y + String(after)
        }
        guard let mark = symbolNames[x.lowercased()], selection.count(where: { $0 == mark }) == 1, let i = selection.firstIndex(of: mark) else { return nil }
        return String(selection[..<i]) + said.y + String(selection[selection.index(after: i)...])
    }
}
