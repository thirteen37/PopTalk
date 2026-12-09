import Foundation

/// One way of writing a convention (#199): "6pm", "6 PM". `match` is a regex with named groups (the engine adds the
/// token boundaries); `write` renders those groups in this form (`ConventionTemplate`). A form without `write` is
/// counted but never written. `example` must pass the load checks (`ConventionRuleSet.check`).
public struct ConventionForm: Codable, Equatable, Sendable {
    public var id: String
    public var example: String
    public var match: String
    public var write: String?
    /// false: typing it counts, but the postpass never rewrites it into another form, as when it can mean something
    /// else ("6m": meters, minutes or millions).
    public var rewriteFrom: Bool?
}

/// A writing convention as data (#199): its forms, learned from typing and applied by the postpass
/// (`Pipeline.applyConventions`). Rules sharing a `pool` share evidence by form id ("6kg" counts towards "6m").
/// Built-in rules ship in `ConventionRuleSet.builtInJSON`; the user's own, in the same format, in
/// `convention-rules.json`, where one with a built-in's id replaces it and `enabled: false` turns it off.
public struct ConventionRule: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    /// `rewrite` only; `style` (per-app grammar through the formatter) is #199 part 2.
    public var kind: String
    public var version: Int
    public var pool: String?
    public var enabled: Bool?
    public var forms: [ConventionForm]

    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? id
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "rewrite"
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        pool = try c.decodeIfPresent(String.self, forKey: .pool)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled)
        forms = try c.decodeIfPresent([ConventionForm].self, forKey: .forms) ?? []
    }
}

/// A `write` template: literal text with `{g}` (the group's text, or nothing), `{g?text}` (`text` then the group's
/// text, or nothing when it didn't match) and `{g|filter|…}` placeholders; `{{` and `}}` are literal braces. Filters
/// are a fixed set and never run code: upper, lower, nocommas, commas, ordinal ("9" → "9th"), s ("s" unless "1").
public struct ConventionTemplate: Sendable, Equatable {
    public struct Problem: Error, Equatable { public let message: String }
    enum Part: Equatable, Sendable { case text(String), slot(group: String, prefix: String?, filters: [String]) }
    static let filters: Set = ["upper", "lower", "nocommas", "commas", "ordinal", "s"]

    let parts: [Part]

    public init(_ s: String) throws {
        var parts: [Part] = [], text = "", i = s.startIndex
        while i < s.endIndex {
            let c = s[i], next = s.index(after: i)
            if c == "{" || c == "}", next < s.endIndex, s[next] == c { text.append(c); i = s.index(after: next); continue }
            if c == "}" { throw Problem(message: "unmatched } in \"\(s)\"") }
            guard c == "{" else { text.append(c); i = next; continue }
            guard let close = s[next...].firstIndex(of: "}") else { throw Problem(message: "unclosed { in \"\(s)\"") }
            if !text.isEmpty { parts.append(.text(text)); text = "" }
            var body = s[next..<close].split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            let head = body.removeFirst()
            let q = head.firstIndex(of: "?")
            let group = q.map { String(head[..<$0]) } ?? head
            guard !group.isEmpty, group.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else {
                throw Problem(message: "bad group name in \"\(s)\"")
            }
            if let bad = body.first(where: { !Self.filters.contains($0) }) { throw Problem(message: "unknown filter \"\(bad)\"") }
            parts.append(.slot(group: group, prefix: q.map { String(head[head.index(after: $0)...]) }, filters: body))
            i = s.index(after: close)
        }
        if !text.isEmpty { parts.append(.text(text)) }
        self.parts = parts
    }

    /// The groups the template names: `optional` ones only inside `{g?…}`.
    var groups: (required: Set<String>, optional: Set<String>) {
        var r = Set<String>(), o = Set<String>()
        for case let .slot(g, prefix, _) in parts { if prefix == nil { r.insert(g) } else { o.insert(g) } }
        return (r, o.subtracting(r))
    }

    public func render(_ groups: [String: String]) -> String {
        parts.map { part in
            switch part {
            case .text(let t): return t
            case let .slot(g, prefix, filters):
                let v = groups[g] ?? ""
                if prefix != nil, v.isEmpty { return "" }
                return (prefix ?? "") + filters.reduce(v, Self.apply)
            }
        }.joined()
    }

    static func apply(_ v: String, _ filter: String) -> String {
        switch filter {
        case "upper": return v.uppercased()
        case "lower": return v.lowercased()
        case "nocommas": return v.replacingOccurrences(of: ",", with: "")
        case "commas":
            let plain = v.replacingOccurrences(of: ",", with: "")
            let parts = plain.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
            guard let whole = parts.first, whole.allSatisfy(\.isNumber) else { return v }
            var out = ""
            for (n, c) in whole.reversed().enumerated() { if n > 0, n % 3 == 0 { out.append(",") }; out.append(c) }
            return String(out.reversed()) + (parts.count > 1 ? "." + parts[1] : "")
        case "ordinal":
            guard let n = Int(v) else { return v }
            let suffix = (11...13).contains(n % 100) ? "th" : [1: "st", 2: "nd", 3: "rd"][n % 10] ?? "th"
            return v + suffix
        case "s": return v == "1" ? "" : "s"
        default: return v
        }
    }
}

/// A form ready to match: `regex` finds it inside text (no letter or digit may touch either side), `whole` matches
/// a whole token, `ending` one that ends the string.
public struct CompiledConventionForm: Sendable {
    public let form: ConventionForm
    let regex: NSRegularExpression, whole: NSRegularExpression, ending: NSRegularExpression
    let groupNames: [String]
    let template: ConventionTemplate?

    public var id: String { form.id }

    init(_ f: ConventionForm) throws {
        // Not glued to letters or digits, nor to a currency sign ("$6m") or a dotted name ("github.com", "v1.6pm").
        let edge = #"(?<![\p{L}\p{N}\p{Sc}])(?<![\p{L}\p{N}]\.)(?:"#, after = #")(?![\p{L}\p{N}])(?!\.[\p{L}\p{N}])"#
        do {
            regex = try NSRegularExpression(pattern: edge + f.match + after)
            whole = try NSRegularExpression(pattern: #"\A(?:"# + f.match + #")\z"#)
            ending = try NSRegularExpression(pattern: edge + f.match + #")\z"#)
        } catch { throw ConventionTemplate.Problem(message: "form \(f.id): the regex doesn't compile") }
        let names = try! NSRegularExpression(pattern: #"\(\?<([A-Za-z][A-Za-z0-9]*)>"#)
        groupNames = names.matches(in: f.match, range: NSRange(f.match.startIndex..., in: f.match)).compactMap {
            Range($0.range(at: 1), in: f.match).map { String(f.match[$0]) }
        }
        template = try f.write.map(ConventionTemplate.init)
        form = f
    }

    func groups(_ m: NSTextCheckingResult, in s: String) -> [String: String] {
        var out: [String: String] = [:]
        for g in groupNames { if let r = Range(m.range(withName: g), in: s) { out[g] = String(s[r]) } }
        return out
    }

    /// The groups of `s` read as a whole token of this form; nil if it isn't one.
    func parse(_ s: String) -> [String: String]? {
        whole.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)).map { groups($0, in: s) }
    }

    func isWhole(_ s: String) -> Bool { parse(s) != nil }

    /// `groups` written in this form, only if the result reads back as this form.
    func render(_ groups: [String: String]) -> String? {
        guard let out = template?.render(groups), isWhole(out) else { return nil }
        return out
    }
}

public struct CompiledConventionRule: Sendable {
    public let rule: ConventionRule
    public let forms: [CompiledConventionForm]
    /// From `convention-rules.json`.
    public let user: Bool
    /// Where its evidence and pin live: the pool, else the rule's id.
    public var key: String { rule.pool ?? rule.id }

    public func form(_ id: String) -> CompiledConventionForm? { forms.first { $0.id == id } }
}

/// The rules in force (#199): user rules first, then built-ins, each having passed the load checks; `problems` names
/// the ones turned off and the first check each failed, for Settings.
public struct ConventionRuleSet: Sendable {
    public struct Problem: Sendable, Equatable { public let id: String; public let user: Bool; public let message: String }

    public static let userFileName = "convention-rules.json"
    public static var userURL: URL { VocabularyStore.defaultURL.deletingLastPathComponent().appendingPathComponent(userFileName) }

    public let rules: [CompiledConventionRule]
    public let problems: [Problem]

    public var keys: Set<String> { Set(rules.map(\.key)) }

    /// The bundled rules plus the user's file (nil or missing: none). Never throws: a bad rule or file is a problem.
    public static func load(builtIn: Data = Data(builtInJSON.utf8), user: Data? = nil) -> ConventionRuleSet {
        var problems: [Problem] = []
        let dec = JSONDecoder()
        var mine: [ConventionRule] = []
        if let user {
            do { mine = try dec.decode([ConventionRule].self, from: user) }
            catch { problems.append(Problem(id: userFileName, user: true, message: "not a JSON array of rules")) }
        }
        let shipped = ((try? dec.decode([ConventionRule].self, from: builtIn)) ?? []).filter { b in !mine.contains { $0.id == b.id } }
        var out: [CompiledConventionRule] = []
        for (rule, user) in mine.map({ ($0, true) }) + shipped.map({ ($0, false) }) where rule.enabled != false {
            do {
                let c = try check(rule, user: user)
                // The forms of one rule may not read another's examples: two rules would fight over a token.
                if let other = out.first(where: { o in
                    o.forms.contains { f in c.forms.contains { f.isWhole($0.form.example) } }
                        || c.forms.contains { f in o.forms.contains { f.isWhole($0.form.example) } }
                }) { throw ConventionTemplate.Problem(message: "an example also matches rule \(other.rule.id)") }
                if let pool = rule.pool, let mate = out.first(where: { $0.rule.pool == pool }),
                   Set(mate.forms.map(\.id)) != Set(rule.forms.map(\.id)) {
                    throw ConventionTemplate.Problem(message: "its forms differ from the rest of pool \(pool)")
                }
                out.append(c)
            } catch {
                problems.append(Problem(id: rule.id, user: user, message: (error as? ConventionTemplate.Problem)?.message ?? "\(error)"))
            }
        }
        return ConventionRuleSet(rules: out, problems: problems)
    }

    /// Text like what a regex meets, then ever longer runs of one character (a card or tracking number) without a
    /// match at the end: nested quantifiers take exponential time there, so they show up at a length that's still quick.
    static let stress = [String(repeating: "6 pm 10,000 e-mail $5.00 Dec 9th aaaa 1111 ", count: 50)]
        + [8, 16, 24, 32, 48].flatMap { n in ["1", "a", "A", "1 ", "a ", "1.", "1,"].map { String(repeating: $0, count: n) + "!" } }

    /// Over 5 ms on a stress string three times running (a busy machine gets more chances); stops at the first slow one.
    static func slow(_ re: NSRegularExpression) -> Bool {
        stress.contains { s in
            (0..<3).allSatisfy { _ in
                let start = Date()
                _ = re.numberOfMatches(in: s, range: NSRange(s.startIndex..., in: s))
                return Date().timeIntervalSince(start) > 0.005
            }
        }
    }

    /// The load checks: a rewrite rule of two or more forms with distinct ids; regexes that compile and stay fast;
    /// templates naming only filters that exist and groups every form captures (or `{g?…}` ones some form does);
    /// each example a whole token of its own form only; rendering that round-trips between every pair of forms and
    /// is idempotent.
    static func check(_ rule: ConventionRule, user: Bool) throws -> CompiledConventionRule {
        func fail(_ m: String) -> ConventionTemplate.Problem { ConventionTemplate.Problem(message: m) }
        guard rule.kind == "rewrite" else { throw fail("\(rule.kind) rules aren't supported yet") }
        guard rule.forms.count >= 2, Set(rule.forms.map(\.id)).count == rule.forms.count else {
            throw fail("needs two or more forms with different ids")
        }
        let forms = try rule.forms.map(CompiledConventionForm.init)
        let everyForm = forms.dropFirst().reduce(Set(forms[0].groupNames)) { $0.intersection($1.groupNames) }
        let someForm = Set(forms.flatMap(\.groupNames))
        for f in forms {
            guard let t = f.template else { continue }
            if let g = t.groups.required.first(where: { !everyForm.contains($0) }) { throw fail("form \(f.id) writes {\(g)}, which not every form captures") }
            if let g = t.groups.optional.first(where: { !someForm.contains($0) }) { throw fail("form \(f.id) writes {\(g)}, which no form captures") }
        }
        // User rules only: the built-ins are timed by a unit test, so a busy launch can't turn one off.
        for f in forms where user && slow(f.regex) { throw fail("form \(f.id): the regex is too slow") }
        for f in forms {
            guard !f.form.example.isEmpty, f.isWhole(f.form.example) else { throw fail("example \"\(f.form.example)\" doesn't match its form \(f.id)") }
            if let other = forms.first(where: { $0.id != f.id && $0.isWhole(f.form.example) }) {
                throw fail("example \"\(f.form.example)\" also matches form \(other.id)")
            }
        }
        for a in forms {
            let ga = a.parse(a.form.example)!
            for b in forms where b.id != a.id && b.template != nil {
                guard let out = b.template?.render(ga), let gb = b.parse(out) else {
                    throw fail("example \"\(a.form.example)\" written as \(b.id) isn't a \(b.id)")
                }
                if a.template != nil, a.template!.render(gb) != a.form.example {
                    throw fail("example \"\(a.form.example)\" doesn't round-trip through \(b.id)")
                }
                if b.template!.render(gb) != out { throw fail("form \(b.id) isn't idempotent on \"\(out)\"") }
            }
            if let t = a.template, t.render(ga) != a.form.example { throw fail("example \"\(a.form.example)\" isn't idempotent in its own form") }
        }
        return CompiledConventionRule(rule: rule, forms: forms, user: user)
    }
}
