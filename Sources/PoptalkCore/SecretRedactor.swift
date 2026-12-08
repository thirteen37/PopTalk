import Foundation

/// Replaces secret-shaped strings in screen text with `placeholder` (#178), once, where the snapshot is built, so they
/// never reach the prompt, the opt-in history or the boost terms. Patterns are kept narrow: a false positive costs a
/// context word and a boost term.
public enum SecretRedactor {
    public static let placeholder = "[redacted]"

    /// A name that holds a secret, at the end of an identifier: `password`, `DB_PASSWORD`, `client_secret`, `x-api-key`.
    private static let key = #"\b(?:[A-Za-z0-9]+[_-])*(?:password|passwd|passphrase|pwd|secret|token|api[_-]?key|apikey|access[_-]?key|private[_-]?key)"#

    /// The first capture group that took part is redacted, else the whole match.
    private static let patterns: [(regex: NSRegularExpression, valid: (@Sendable (String) -> Bool)?)] = ([
        (#"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b"#, nil),  // AWS access key ID
        (#"\b(?:[sr]k_(?:live|test)_[0-9A-Za-z]{16,}|whsec_[0-9A-Za-z]{20,})"#, nil),  // Stripe
        (#"\bsk-[A-Za-z0-9_-]{20,}"#, nil),  // OpenAI (and Anthropic)
        (#"\b(?:gh[pousr]_[A-Za-z0-9]{36,}|github_pat_[A-Za-z0-9_]{22,})"#, nil),  // GitHub
        (#"\bAIza[0-9A-Za-z_-]{35}(?![0-9A-Za-z_-])"#, nil),  // Google API key
        (#"\bxox[abposr]-[0-9A-Za-z-]{10,}"#, nil),  // Slack
        (#"\beyJ[0-9A-Za-z_-]{8,}\.eyJ[0-9A-Za-z_-]{8,}\.[0-9A-Za-z_-]{8,}"#, nil),  // JWT
        (#"\bBearer[ \t]+([A-Za-z0-9._~+/=-]{20,})"#, nil),
        // Cut off by a text budget, a key block is redacted to the end.
        (#"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?(?:-----END [A-Z0-9 ]*PRIVATE KEY-----|\z)"#, nil),
        // key = "value" in any form; key=value unspaced (config, query strings); key: value only with a digit in it,
        // so `password: String` stays.
        ("(?i)" + key + #"["']?[ \t]*[:=][ \t]*(?:"([^"\n]+)"|'([^'\n]+)')"#, nil),
        ("(?i)" + key + #"=(?!=)([^\s"'&;,<>)]+)"#, nil),
        ("(?i)" + key + #"["']?:[ \t]*(?=[^\s"']*[0-9])([^\s"',;]+)"#, nil),
        (#"\b[A-Za-z][A-Za-z0-9+.-]*://[^\s/:@]+:([^\s/@]+)@"#, nil),  // user:pass@host
        (#"(?i)[?&](?:sig|signature|x-amz-signature|x-goog-signature)=([^&\s#"']+)"#, nil),
        (#"(?im)^[ \t]*export[ \t]+(?:[A-Za-z0-9]+_)*(?:key|token|secret|password|passwd|pwd|credentials?)(?:_[A-Za-z0-9]+)*[ \t]*=[ \t]*(\S.*)$"#, nil),
        (#"\b[A-Z]{2}[0-9]{2}(?: ?[A-Z0-9]{4}){2,7}(?: ?[A-Z0-9]{1,3})?\b"#, isIBAN),
    ] as [(String, (@Sendable (String) -> Bool)?)]).map { (try! NSRegularExpression(pattern: $0.0), $0.1) }

    public static func redact(_ text: String) -> String { redact(text, offsets: []).text }

    /// Also moves UTF-16 `offsets` into `text` (cursor, field length) to match; one inside a secret lands after its placeholder.
    static func redact(_ text: String, offsets: [Int?]) -> (text: String, offsets: [Int?]) {
        let ns = text as NSString
        var found: [NSRange] = []
        for (regex, valid) in patterns {
            for m in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let r = (1..<m.numberOfRanges).lazy.map(m.range(at:)).first { $0.location != NSNotFound } ?? m.range
                if r.length > 0, valid?(ns.substring(with: r)) ?? true { found.append(r) }
            }
        }
        guard !found.isEmpty else { return (text, offsets) }
        var spans: [NSRange] = []  // sorted, overlaps merged
        for r in found.sorted(by: { $0.location < $1.location }) {
            if let last = spans.last, r.location < last.upperBound {
                spans[spans.count - 1] = NSUnionRange(last, r)
            } else { spans.append(r) }
        }
        let out = NSMutableString(string: text)
        for r in spans.reversed() { out.replaceCharacters(in: r, with: placeholder) }
        let p = placeholder.utf16.count
        func move(_ o: Int) -> Int {
            var shift = 0
            for r in spans {
                if o >= r.upperBound { shift += p - r.length } else if o > r.location { return r.location + shift + p } else { break }
            }
            return o + shift
        }
        return (out as String, offsets.map { $0.map(move) })
    }

    /// ISO 13616: 15–34 characters whose mod-97 check (country and check digits moved to the end) is 1.
    private static func isIBAN(_ s: String) -> Bool {
        let c = Array(s.filter { $0 != " " })
        guard (15...34).contains(c.count) else { return false }
        var rem = 0
        for ch in c[4...] + c[..<4] {
            guard let v = ch.isNumber ? ch.wholeNumberValue : ch.isUppercase ? Int(ch.asciiValue! - 55) : nil else { return false }
            rem = (v < 10 ? rem * 10 + v : rem * 100 + v) % 97
        }
        return rem == 1
    }
}

extension ScreenSnapshot {
    /// Every piece of screen text with its secrets redacted, the cursor and field length moved to match.
    public func redacted() -> ScreenSnapshot {
        var s = self
        let r = SecretRedactor.redact(text, offsets: [cursorOffset, fieldLength])
        (s.text, s.cursorOffset, s.fieldLength) = (r.text, r.offsets[0], r.offsets[1])
        (s.ocrText, s.windowTitle) = (SecretRedactor.redact(ocrText), SecretRedactor.redact(windowTitle))
        return s
    }
}
