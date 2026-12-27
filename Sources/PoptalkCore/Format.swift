import Foundation

/// How a dictation is laid out for the app it goes into (#170, "Format for the app"): a step after cleanup that may
/// change only casing, punctuation, line breaks, list markers, and how numbers, dates and times are written. A style's
/// id: None ("plain") leaves the cleanup output as it is; Chat, Email and Prompt are built in (`AppFormatStyle.builtIn`),
/// and any other id is one of the owner's own styles. Checked by `Pipeline.formatKeepsWords`.
public struct AppFormat: RawRepresentable, Codable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public static let plain = AppFormat(rawValue: "plain"), chat = AppFormat(rawValue: "chat"),
                      email = AppFormat(rawValue: "email"), prompt = AppFormat(rawValue: "prompt")

    /// The global "Format for the app" switch, in local `UserDefaults`: off by default until benched and replayed.
    public static let key = "formatForApp"
    public static func enabled(_ d: UserDefaults) -> Bool { d.bool(forKey: key) }

    /// The Claude desktop app; every terminal gets Prompt too (the owner dictates there only to coding agents).
    static let promptApps: Set<String> = ["com.anthropic.claudefordesktop"]
    static let chatApps: Set<String> = [
        "com.tinyspeck.slackmacgap", "com.apple.MobileSMS", "net.whatsapp.WhatsApp", "desktop.WhatsApp", "com.hnc.Discord",
        "ru.keepcoder.Telegram", "org.telegram.desktop", "org.whispersystems.signal-desktop", "com.automattic.beeper.desktop",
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

/// A format style: its id, its name in Settings, and the prompt the model gets after `Prompts.formatRules`. Chat,
/// Email and Prompt are built in with default prompts the owner can edit (a built-in keeps its id and name); the owner
/// can add styles of their own. Edited and own styles are stored in `UserDefaults` under `key`; an unedited built-in
/// isn't, so a new default reaches it.
public struct AppFormatStyle: Codable, Equatable, Identifiable, Sendable {
    public var id: AppFormat
    public var name: String
    public var prompt: String

    public init(id: AppFormat, name: String, prompt: String) { (self.id, self.name, self.prompt) = (id, name, prompt) }

    /// One of the owner's own, with a new id.
    public static func new(name: String, prompt: String) -> AppFormatStyle {
        AppFormatStyle(id: AppFormat(rawValue: UUID().uuidString), name: name, prompt: prompt)
    }

    public static let key = "formatStyles"

    public static let builtIn: [AppFormatStyle] = zip([AppFormat.chat, .email, .prompt], zip(Prompts.formatStyleRules, Prompts.formatExamples))
        .map { id, p in AppFormatStyle(id: id, name: id.rawValue.capitalized, prompt: Prompts.stylePrompt(p.0, examples: p.1)) }

    var original: AppFormatStyle? { Self.builtIn.first { $0.id == id } }
    public var isBuiltIn: Bool { original != nil }
    /// An own style, or a built-in whose prompt differs from its default.
    public var isEdited: Bool { original?.prompt != prompt }
    /// A built-in with its default prompt back.
    public var reset: AppFormatStyle { original ?? self }

    /// The words a dictation needs before the model lays it out: Email and Prompt as shipped, `Pipeline.formatWords`
    /// (shorter, there's nothing to lay out); Chat as shipped, nil: code rules only (`Pipeline.chatRules`). An edited
    /// or own style, 0: its prompt may change any text, a number or a capital in one line included.
    public var minWords: Int? {
        guard !isEdited else { return 0 }
        return id == .chat ? nil : Pipeline.formatWords
    }

    /// The built-ins, edited where `d` says so, then the owner's own styles.
    public static func all(_ d: UserDefaults) -> [AppFormatStyle] {
        let saved = d.data(forKey: key).flatMap { try? JSONDecoder().decode([AppFormatStyle].self, from: $0) } ?? []
        return builtIn.map { b in saved.first { $0.id == b.id }.map { AppFormatStyle(id: b.id, name: b.name, prompt: $0.prompt) } ?? b }
            + saved.filter { !$0.isBuiltIn }
    }

    public static func save(_ styles: [AppFormatStyle], to d: UserDefaults) {
        d.set(try? JSONEncoder().encode(styles.filter(\.isEdited)), forKey: key)
    }

    /// `id`'s style in `styles`; nil for None or a style since deleted (which then formats nothing).
    public static func find(_ id: AppFormat, in styles: [AppFormatStyle]) -> AppFormatStyle? { styles.first { $0.id == id } }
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
    /// #182 step 7: with less than this left of the dictation's time budget, the format call is skipped.
    // ponytail: a fixed floor near the call's usual 0.9 s; scale it by words if long texts time out under it.
    public static let formatFloor: TimeInterval = 1

    /// `text` (a cleanup reply, or a raw transcript when `model` is nil) laid out in `style`. The model (`call` on
    /// `model`) runs over `style.minWords` words (`minWords`, the bench's, overrides it) and its reply is kept only if
    /// it passes `formatKeepsWords`. Otherwise, or on any error, `text` comes back, with Chat's code rules for Chat.
    /// None (nil) returns no run. `budget` caps the call's timeout (the pipeline's time left).
    public static func format(_ text: String, style: AppFormatStyle?, keep: [String], model: String?, call: Complete?,
                              minWords: Int? = nil, budget: TimeInterval = .infinity) async -> (text: String, run: FormatRun?) {
        guard let style, style.id != .plain else { return (text, nil) }
        var run = FormatRun(style: style.id)
        let fallback = style.id == .chat ? chatRules(text, keep: keep) : text
        let words = text.split(whereSeparator: \.isWhitespace).count
        guard let min = minWords ?? style.minWords, let model, let call, words > min else { return (fallback, run) }
        let messages = Prompts.format(style, text: text)
        run.messages = messages
        let start = Date()
        let reply = try? await $replyLimit.withValue(maxCleanupLength(text), operation: {
            try await call(model, messages, false, Swift.min(formatTimeout + 0.03 * Double(words), budget))
        })
        run.seconds = Date().timeIntervalSince(start)
        guard let reply else { return (fallback, run) }
        run.reply = reply
        let out = stripChatter(reply)
        run.passed = formatKeepsWords(text, out, style: style.id)
        return (run.passed! ? out : fallback, run)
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

    /// Whether formatting took the final "." off `before` ("p.m." too; not "..."), leaving no other mark in its place.
    public static func dropsPeriod(_ before: String, _ after: String) -> Bool {
        let (a, b) = (before.trimmingCharacters(in: .whitespacesAndNewlines), after.trimmingCharacters(in: .whitespacesAndNewlines))
        return a.hasSuffix(".") && !a.hasSuffix("..") && b.last.map { !".,;:!?…".contains($0) } == true
    }

    /// `s`, formatted from `unformatted`, as a sentence of its own: a first letter the style lowercased is a capital
    /// again. One that was lowercase before too ("iPhone") stays.
    static func startingSentence(_ s: String, as unformatted: String) -> String {
        guard s.first?.isLowercase == true, unformatted.first(where: { !$0.isWhitespace })?.isUppercase == true else { return s }
        return s.prefix(1).uppercased() + s.dropFirst()
    }

    /// The word check (#170, design §5.3): `output` has `input`'s words (letters and digits, lowercased, list markers
    /// at line starts left out, and spellings of one number, date or time as one: `canonical`) in the same order, every line break `input` has at the same word (a paragraph break
    /// stays one), and every list item `input` has. One exception: an "and" or "or" joining the last item of an
    /// inline enumeration may go where `output` starts a list item there ("a, b and c" → "- a\n- b\n- c").
    /// Chat may add no line break or list item at all. Also the bench's and a formatting LoRA's row filter.
    public static func formatKeepsWords(_ input: String, _ output: String, style: AppFormat) -> Bool {
        let a = canonical(laidOut(input)), b = canonical(laidOut(output)), chat = style == .chat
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

    /// `ws` with the spellings a style may choose between ("tone", #170) made one: a number in words or digits ("six",
    /// "6"; "twenty one", "21"; "05", "5"), an ordinal ("third", "3rd" → "3th"), a month or weekday and its short form
    /// ("Dec", "Tues" → "december", "tuesday"), a percent or dollar amount with the word or the sign ("5 percent", "5%"),
    /// and am/pm however written ("7pm", "7 p.m." → "7", "pm"). Number words
    /// that aren't one number ("seven thirty") count word by word, so "7:30" matches. A merged word keeps the first
    /// one's breaks. "second" reads as "2nd" (not after "a"; after a tens word, "twenty-second", as part of the number
    /// unless a duration); "mar", "sat", "sun" and "wed" as the month and days. A "00" after a number is dropped
    /// ("6:00", "$5.00"), and a day right after a month loses its ordinal mark ("Feb 28th" → "february", "28"), #191.
    static func canonical(_ ws: [LaidWord]) -> [LaidWord] {
        var out: [LaidWord] = [], i = 0
        func joins(_ k: Int) -> Bool { k < ws.count && ws[k].breaks == 0 && !ws[k].item }
        func emit(_ w: String, from k: Int) { var x = ws[k]; x.word = w; out.append(x) }
        while i < ws.count {
            let w = ws[i].word
            if let m = w.wholeMatch(of: /(\d+)(st|nd|rd|th|am|pm)?/), let n = Int(m.1) {
                let suffix = m.2.map(String.init), time = suffix.map { ["am", "pm"].contains($0) } ?? true
                // ":00" or ".00" after a number ("6:00", "$5.00") reads as the number alone.
                let zeros = m.1 == "00" && time && joins(i) && out.last?.word.allSatisfy(\.isNumber) == true
                if !zeros { emit(suffix.map { ["am", "pm"].contains($0) ? "\(n)" : "\(n)th" } ?? "\(n)", from: i) }
                if let suffix, ["am", "pm"].contains(suffix) { emit(suffix, from: i) }
                i += 1
            } else if isNumberWord(w) {
                var j = i + 1
                while joins(j), isNumberWord(ws[j].word) { j += 1 }
                // "twenty second" is 22nd, but not "a thirty second …" or "thirty second clip" (a duration).
                if joins(j), ws[j].word == "second", let t = number[ws[j - 1].word], t.kind == .tens, !t.ordinal,
                   i == 0 || !["a", "an"].contains(ws[i - 1].word), !(joins(j + 1) && durations.contains(ws[j + 1].word)) { j += 1 }
                let run = ws[i..<j].map(\.word)
                if let (n, ordinal) = parse(run) { emit(ordinal ? "\(n)th" : "\(n)", from: i) }
                else { for k in i..<j { let (n, ordinal) = number[ws[k].word].map { ($0.value, $0.ordinal) } ?? (2, true); emit(ordinal ? "\(n)th" : "\(n)", from: k) } }
                i = j
            } else if ["percent", "dollar", "dollars"].contains(w), ws[i].breaks == 0, out.last?.word.first?.isNumber == true {
                i += 1  // "5 percent" is "5%", "280 dollars" "$280": the sign isn't a word
            } else if ["a", "p"].contains(w), joins(i + 1), ws[i + 1].word == "m", out.last?.word.first?.isNumber == true {
                emit(w + "m", from: i)
                i += 2
            } else {
                emit(w == "second" && out.last?.word == "a" ? w : calendar[w] ?? w, from: i)  // "a second": the unit
                i += 1
            }
        }
        // A day right after a month drops its ordinal mark: "Feb 28th" and "Feb 28" are one date ("came 3rd" isn't "came 3").
        for k in out.indices.dropFirst() where months.contains(out[k - 1].word) {
            if let m = out[k].word.wholeMatch(of: /(\d+)th/) { out[k].word = String(m.1) }
        }
        return out
    }

    static let months = ["january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december"]

    /// Months and weekdays by their full and short names, lowercased.
    static let calendar: [String: String] = {
        var d: [String: String] = [:]
        for m in months { d[m] = m; d[String(m.prefix(3))] = m }
        d["sept"] = "september"
        d["second"] = "2th"  // the ordinal; `number` leaves it out, being a unit of time too
        for day in ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"] { d[day] = day; d[String(day.prefix(3))] = day }
        for (short, day) in ["tues": "tuesday", "weds": "wednesday", "thur": "thursday", "thurs": "thursday"] { d[short] = day }
        return d
    }()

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
/// and terms Chat keeps capitalized. `prompt` replaces the style's (an edited built-in, where "{default}" stands for
/// its default prompt, or an own style, whose id is then its name). `rejects`: a reply that rewords a word, which
/// the word check must reject (a unit test checks it). Written by Claude, invented and generic.
public struct FormatCase: Codable, Sendable {
    public var id: String
    public var style: AppFormat
    public var input: String
    public var expected: String
    public var keep: [String]?
    public var prompt: String?
    public var rejects: String?

    /// The style the case runs; nil for an unknown style with no prompt.
    public var formatStyle: AppFormatStyle? {
        let base = AppFormatStyle.find(style, in: AppFormatStyle.builtIn)
        guard let prompt else { return base }
        return AppFormatStyle(id: style, name: base?.name ?? style.rawValue,
                           prompt: prompt.replacingOccurrences(of: "{default}", with: base?.prompt ?? ""))
    }

    public static func load(jsonl: String) throws -> [FormatCase] {
        try jsonl.split(separator: "\n").filter { !$0.allSatisfy(\.isWhitespace) }
            .map { try JSONDecoder().decode(FormatCase.self, from: Data($0.utf8)) }
    }

    /// The first thing wrong with `output`, the format step's text for `input`, against `expected`; nil: a pass.
    /// Chat is exact (`mismatch`). Email and Prompt: the model failed (`timeout`), its reply failed the word check
    /// (`reworded`), list items differ (`wrongList`), line breaks do (`missedBreak`, `extraBreak`), or a word is
    /// written differently (`tone`: its casing, or how a number, date or time is spelled). Tolerance: a paragraph
    /// break at a sentence end, where the other text has none, is allowed when the paragraph counts differ by at most
    /// one; every other break, greeting and sign-off lines included, must match (line or paragraph alike).
    /// Punctuation isn't scored, nor the case of a list item's first letter.
    public static func score(input: String, expected: String, output: String, style: AppFormat, run: FormatRun?) -> FormatFailure? {
        if style == .chat || style == .plain { return output == expected ? nil : .mismatch }
        if run?.failed == true { return .timeout }
        if run?.passed == false { return .reworded }
        let (e, o) = (Pipeline.canonical(Pipeline.laidOut(expected)), Pipeline.canonical(Pipeline.laidOut(output)))
        guard e.map(\.word) == o.map(\.word) else { return .reworded }
        for (x, y) in zip(e, o) where x.item != y.item { return .wrongList }
        for (x, y) in zip(e, o) where (x.breaks > 0) != (y.breaks > 0) {
            let paragraph = x.breaks == 2 || y.breaks == 2
            if paragraph && x.afterStop { continue }
            return x.breaks > 0 ? .missedBreak : .extraBreak
        }
        let (pe, po) = (e.count { $0.breaks == 2 }, o.count { $0.breaks == 2 })
        if abs(pe - po) > 1 { return pe > po ? .missedBreak : .extraBreak }
        return written(expected) == written(output) ? nil : .tone
    }

    /// Each whitespace-separated word as written, its leading and trailing punctuation off, list markers left out, a
    /// list item's first word lowercased.
    static func written(_ s: String) -> [String] {
        s.split(separator: "\n").flatMap { line -> [String] in
            let m = line.prefixMatch(of: Pipeline.listMarker)
            let words = line[(m?.range.upperBound ?? line.startIndex)...].split(whereSeparator: \.isWhitespace)
                .map { $0.trimmingCharacters(in: .punctuationCharacters) }.filter { !$0.isEmpty }
            return m == nil || words.isEmpty ? words : [words[0].lowercased()] + words.dropFirst()
        }
    }
}

public enum FormatFailure: String, Codable, Sendable, CaseIterable {
    case reworded, missedBreak, extraBreak, wrongList, tone, timeout, mismatch
}
