import Foundation

/// How a dictation is laid out for the app it goes into (#170, "Format for the app"): a step after cleanup that may
/// change only casing, punctuation, line breaks and list markers. None ("plain") leaves the cleanup output as it is;
/// Chat is code rules only (`Pipeline.chatRules`); Email and Prompt ask the cleanup model with its LoRA layers off
/// (`Pipeline.formatComplete`), checked by `Pipeline.formatKeepsWords`.
public enum AppFormat: String, Codable, CaseIterable, Sendable {
    case plain, chat, email, prompt

    /// The global "Format for the app" switch, in local `UserDefaults`: off by default until benched and replayed.
    public static let key = "formatForApp"
    public static func enabled(_ d: UserDefaults) -> Bool { d.bool(forKey: key) }

    public var displayName: String { self == .plain ? "None" : rawValue.capitalized }

    /// The Claude desktop app; every terminal gets Prompt too (the owner dictates there only to coding agents).
    static let promptApps: Set<String> = ["com.anthropic.claudefordesktop"]
    static let chatApps: Set<String> = [
        "com.tinyspeck.slackmacgap", "com.apple.MobileSMS", "net.whatsapp.WhatsApp", "desktop.WhatsApp", "com.hnc.Discord",
        "ru.keepcoder.Telegram", "org.telegram.desktop", "org.whispersystems.signal-desktop",
    ]
    static let emailApps: Set<String> = ["com.apple.mail", "com.microsoft.Outlook"]
    static let emailHosts = ["mail.google.com", "outlook.live.com", "outlook.office.com"]

    /// The style with no profile setting one: by app (`terminal`: the app is one, `Terminal.isTerminal`), else by the
    /// page's host (a subdomain matches too), else None.
    public static func automatic(bundleID: String?, host: String?, terminal: Bool) -> AppFormat {
        func has(_ s: Set<String>) -> Bool { bundleID.map { b in s.contains { $0.lowercased() == b.lowercased() } } ?? false }
        if terminal || has(promptApps) { return .prompt }
        if has(chatApps) { return .chat }
        if has(emailApps) { return .email }
        let h = host?.lowercased() ?? ""
        return emailHosts.contains { h == $0 || h.hasSuffix("." + $0) } ? .email : .plain
    }
}

/// What the format step did for one dictation (#170), for history, the timing log and the bench. `messages` is set
/// when the model was called; `reply` when it answered; `passed` is the word check on that reply.
public struct FormatRun: Equatable, Sendable {
    public var style: AppFormat
    public var messages: [ChatMessage]?
    public var reply: String?
    public var passed: Bool?
    public var seconds: Double?

    public init(style: AppFormat, messages: [ChatMessage]? = nil, reply: String? = nil, passed: Bool? = nil, seconds: Double? = nil) {
        (self.style, self.messages, self.reply, self.passed, self.seconds) = (style, messages, reply, passed, seconds)
    }

    /// The model was called and gave no reply: it timed out or failed.
    public var failed: Bool { messages != nil && reply == nil }
}

extension Pipeline {
    /// Email and Prompt call the model only above this many words: below it there's nothing to lay out.
    public static let formatWords = 25
    /// Like cleanup's: a base, plus 30 ms per word (the model re-types the text).
    public static let formatTimeout: TimeInterval = 3

    /// `text` (a cleanup reply, or a raw transcript when `model` is nil) laid out in `style`. Chat runs code rules
    /// only. Email and Prompt call `call` on `model` over `minWords` words and keep the reply only if it passes
    /// `formatKeepsWords`; otherwise, or on any error, `text` comes back unchanged. None returns no run.
    public static func format(_ text: String, style: AppFormat, keep: [String], model: String?, call: Complete?,
                              minWords: Int = formatWords) async -> (text: String, run: FormatRun?) {
        switch style {
        case .plain: return (text, nil)
        case .chat: return (chatRules(text, keep: keep), FormatRun(style: .chat))
        case .email, .prompt:
            var run = FormatRun(style: style)
            let words = text.split(whereSeparator: \.isWhitespace).count
            guard let model, let call, words > minWords else { return (text, run) }
            let messages = Prompts.format(style, text: text)
            run.messages = messages
            let start = Date()
            defer { run.seconds = Date().timeIntervalSince(start) }
            guard let reply = try? await $replyLimit.withValue(maxCleanupLength(text), operation: {
                try await call(model, messages, false, formatTimeout + 0.03 * Double(words))
            }) else { return (text, run) }
            run.reply = reply
            let out = stripChatter(reply)
            run.passed = formatKeepsWords(text, out, style: style)
            run.seconds = Date().timeIntervalSince(start)
            return (run.passed! ? out : text, run)
        }
    }

    /// Chat (#170): the first word lowercased if it's a dictionary word, not "I" or an "I'" contraction, not all
    /// caps and not the start of a `keep` term (vocabulary and screen terms); and one final "." dropped ("?", "!",
    /// "…" and "..." stay). Everything else, inner punctuation and line breaks included, stays.
    public static func chatRules(_ s: String, keep: [String]) -> String {
        var out = s
        if out.hasSuffix("."), !out.hasSuffix("..") { out.removeLast() }
        let body = out.drop(while: \.isWhitespace)
        let word = String(body.prefix(while: \.isLetter))
        let kept = keep.contains { $0.split(separator: " ").first.map { $0.caseInsensitiveCompare(word) == .orderedSame } ?? false }
        guard word.first?.isUppercase == true, !kept, isCommonWord(word) else { return out }
        return String(out[..<body.startIndex]) + lowercasingFirstWord(body, unlessNamedIn: "")
    }

    /// The word check (#170, design §5.3): `output` has `input`'s words (letters and digits, lowercased, list markers
    /// at line starts left out) in the same order, every line break `input` has at the same word (a paragraph break
    /// stays one), and every list item `input` has. One exception: an "and" or "or" joining the last item of an
    /// inline enumeration may go where `output` starts a list item there ("a, b and c" → "- a\n- b\n- c").
    /// Chat may add no line break or list item at all. Also the bench's and a formatting LoRA's row filter.
    public static func formatKeepsWords(_ input: String, _ output: String, style: AppFormat) -> Bool {
        let a = laidOut(input), b = laidOut(output), chat = style == .chat
        var i = 0, j = 0
        while i < a.count || j < b.count {
            guard i < a.count, j < b.count else { return false }
            let (x, y) = (a[i], b[j])
            if x.word == y.word {
                guard y.breaks >= x.breaks, !x.item || y.item, !chat || (y.breaks == x.breaks && y.item == x.item) else { return false }
                (i, j) = (i + 1, j + 1)
            } else if !chat, x.word == "and" || x.word == "or", x.breaks == 0, !x.item, y.item, i + 1 < a.count, a[i + 1].word == y.word {
                i += 1
            } else { return false }
        }
        return true
    }

    /// A word of laid-out text: lowercased letters and digits; the line breaks right before it (2: a paragraph or
    /// more); whether it starts a list item; whether it follows a sentence end (. ? ! …).
    struct LaidWord: Equatable { var word: String, breaks: Int, item: Bool, afterStop: Bool }

    static func laidOut(_ s: String) -> [LaidWord] {
        var out: [LaidWord] = [], breaks = 0, stop = false
        for (n, line) in s.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            if n > 0 { breaks += 1 }
            var rest = line[...], item = false
            if let m = line.prefixMatch(of: listMarker) { (rest, item) = (line[m.range.upperBound...], true) }
            var word = ""
            func flush() {
                guard !word.isEmpty else { return }
                out.append(LaidWord(word: word, breaks: min(breaks, 2), item: item, afterStop: stop))
                (word, breaks, item) = ("", 0, false)
            }
            for c in rest {
                if c.isLetter || c.isNumber { word += c.lowercased(); continue }
                flush()
                if !c.isWhitespace { stop = ".?!…".contains(c) }
            }
            flush()
        }
        return out
    }
}

/// A format bench case (#170, `bench/format-cases.jsonl`): cleanup-style `input`, a style, the `expected` layout,
/// and terms Chat keeps capitalized. Written by Claude, invented and generic.
public struct FormatCase: Codable, Sendable {
    public var id: String
    public var style: AppFormat
    public var input: String
    public var expected: String
    public var keep: [String]?

    public static func load(jsonl: String) throws -> [FormatCase] {
        try jsonl.split(separator: "\n").filter { !$0.allSatisfy(\.isWhitespace) }
            .map { try JSONDecoder().decode(FormatCase.self, from: Data($0.utf8)) }
    }

    /// The first thing wrong with `output`, the format step's text for `input`, against `expected`; nil: a pass.
    /// Chat is exact (`mismatch`). Email and Prompt: the model failed (`timeout`), its reply failed the word check
    /// (`reworded`), list items differ (`wrongList`), or line breaks do (`missedBreak`, `extraBreak`). Tolerance:
    /// a paragraph break at a sentence end, where the other text has none, is allowed when the paragraph counts
    /// differ by at most one; every other break, greeting and sign-off lines included, must match (line or paragraph
    /// alike).
    public static func score(input: String, expected: String, output: String, style: AppFormat, run: FormatRun?) -> FormatFailure? {
        if style == .chat || style == .plain { return output == expected ? nil : .mismatch }
        if run?.failed == true { return .timeout }
        if run?.passed == false { return .reworded }
        let (e, o) = (Pipeline.laidOut(expected), Pipeline.laidOut(output))
        guard e.map(\.word) == o.map(\.word) else { return .reworded }
        for (x, y) in zip(e, o) where x.item != y.item { return .wrongList }
        for (x, y) in zip(e, o) where (x.breaks > 0) != (y.breaks > 0) {
            let paragraph = x.breaks == 2 || y.breaks == 2
            if paragraph && x.afterStop { continue }
            return x.breaks > 0 ? .missedBreak : .extraBreak
        }
        let (pe, po) = (e.count { $0.breaks == 2 }, o.count { $0.breaks == 2 })
        return abs(pe - po) <= 1 ? nil : pe > po ? .missedBreak : .extraBreak
    }
}

public enum FormatFailure: String, Codable, Sendable, CaseIterable {
    case reworded, missedBreak, extraBreak, wrongList, timeout, mismatch
}
