import Foundation

/// How often one form was seen (#199): lifetime counts for display, and the decayed `weight` decisions use
/// (`typed + 3 × fixed`, half-life `ConventionStore.halfLife`, as of `last`).
public struct ConventionEvidence: Codable, Equatable, Sendable {
    public var typed = 0, fixed = 0
    public var weight = 0.0
    /// Distinct days it was seen on.
    public var days = 0
    public var last: Date?

    public init() {}

    /// Lifetime uses, a fix counting `ConventionStore.fixWeight`.
    public var uses: Double { Double(typed) + ConventionStore.fixWeight * Double(fixed) }

    public func weight(at now: Date) -> Double {
        guard let last else { return 0 }
        return weight * pow(0.5, max(0, now.timeIntervalSince(last)) / ConventionStore.halfLife)
    }
}

/// A rule's (or pool's) evidence and pin. `version`: the rule's when counted; a newer rule starts over.
public struct ConventionEntry: Codable, Equatable, Sendable {
    public var version: Int?
    /// A form id, "off" (never rewrite), or nil (follow the evidence).
    public var pinned: String?
    public var forms: [String: ConventionEvidence] = [:]
}

/// A word pair's evidence (#199): `wrote` is PopTalk's form; `forms` are keyed by spelling, PopTalk's included.
public struct WordConvention: Codable, Equatable, Sendable {
    public var wrote: String
    public var pinned: String?
    public var forms: [String: ConventionEvidence] = [:]
}

/// What a rule, pool or word pair does now (#199).
public enum ConventionStatus: Equatable, Sendable {
    case pinned(String), off, applied(String), mixed, learning, none
}

/// `conventions.json` (#199): counts per rule form and per word pair, plus pins. Next to the vocabulary file, on this
/// Mac only, mode 0600; separate from history, sync, stats and learned terms, and wiped on its own.
public struct ConventionFile: Codable, Equatable, Sendable {
    public var version = 2
    public var since: Date
    public var rules: [String: ConventionEntry] = [:]
    public var words: [String: WordConvention] = [:]

    public init(since: Date) { self.since = since }
}

public final class ConventionStore: @unchecked Sendable {
    public static var defaultURL: URL {
        VocabularyStore.defaultURL.deletingLastPathComponent().appendingPathComponent("conventions.json")
    }
    public static let halfLife: TimeInterval = 90 * 86_400
    /// Applied: a form with this much weight, seen on this many days, holding this share of the evidence.
    public static let minWeight = 5.0, minDays = 3, minShare = 0.8
    /// A typed fix of PopTalk's output counts as this many typed uses.
    public static let fixWeight = 3.0
    public static let maxWords = 500
    public static let wordMaxAge: TimeInterval = 180 * 86_400

    private let url: URL
    private let lock = NSLock()
    private var _file: ConventionFile

    public init(url: URL = ConventionStore.defaultURL, now: Date = Date()) {
        self.url = url
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        if let data = try? Data(contentsOf: url) {
            if let f = try? dec.decode(ConventionFile.self, from: data) { _file = f; return }
            // Unreadable: kept as conventions.json.bad, so the next save doesn't silently lose the pins in it.
            try? FileManager.default.removeItem(at: url.appendingPathExtension("bad"))
            try? FileManager.default.moveItem(at: url, to: url.appendingPathExtension("bad"))
        }
        _file = ConventionFile(since: now)
    }

    public var file: ConventionFile { lock.withLock { _file } }

    /// Counts one observation: a rule form, or a typed word. A word starts a pair only when typed differently from
    /// what PopTalk wrote; PopTalk's own form counts once the pair is known.
    public func observe(_ o: ConventionObservation, fixed: Bool = false, at now: Date = Date()) {
        update(now) { f in
            switch o.kind {
            case .rule(let version):
                var e = f.rules[o.key] ?? ConventionEntry()
                // A newer rule starts over; an older pool member (a user rule overrides one of them) just counts.
                if version > e.version ?? 0 { e.forms = [:]; e.version = version }
                e.forms[o.form] = Self.bump(e.forms[o.form] ?? ConventionEvidence(), fixed: fixed, now: now)
                f.rules[o.key] = e
            case .word(let wrote):
                guard f.words[o.key] != nil || o.form != wrote else { return }
                var w = f.words[o.key] ?? WordConvention(wrote: wrote)
                w.wrote = wrote
                w.forms[o.form] = Self.bump(w.forms[o.form] ?? ConventionEvidence(), fixed: fixed, now: now)
                f.words[o.key] = w
                Self.capWords(&f, now: now)
            }
        }
    }

    /// Pins a rule (or pool) to a form, to "off", or back to the evidence (nil). Works with learning off.
    public func pin(rule key: String, _ form: String?) {
        update(Date()) { f in
            var e = f.rules[key] ?? ConventionEntry()
            e.pinned = form
            f.rules[key] = e.pinned == nil && e.forms.isEmpty ? nil : e
        }
    }

    public func pin(word key: String, _ form: String?) {
        update(Date()) { f in f.words[key]?.pinned = form }
    }

    /// Clears a rule's counts; its pin stays.
    public func forget(rule key: String) {
        update(Date()) { f in
            guard let pin = f.rules[key]?.pinned else { f.rules[key] = nil; return }
            f.rules[key] = ConventionEntry(pinned: pin)
        }
    }

    /// Clears a word pair's counts (the pair goes, with its pin: it's learned, not configured).
    public func forget(word key: String) { update(Date()) { f in f.words[key] = nil } }

    /// Forgets everything learned. `keepPins`: turning learning off keeps the rule pins; Forget All deletes the file.
    public func forgetAll(keepPins: Bool = false, at now: Date = Date()) {
        lock.withLock {
            var f = ConventionFile(since: now)
            if keepPins {
                f.rules = _file.rules.compactMapValues { $0.pinned.map { ConventionEntry(pinned: $0) } }
                f.words = _file.words.compactMapValues { w in w.pinned.map { WordConvention(wrote: w.wrote, pinned: $0) } }
            }
            _file = f
            if keepPins { save() } else { try? FileManager.default.removeItem(at: url) }
        }
    }

    /// Drops the counts of rules that no longer exist (or are turned off). Not while any rule failed to load (a typo in
    /// the rules file would wipe its rules' evidence), and never a pinned entry.
    public func prune(_ rules: ConventionRuleSet) {
        guard rules.problems.isEmpty else { return }
        let known = rules.keys
        lock.withLock {
            let kept = _file.rules.filter { known.contains($0.key) || $0.value.pinned != nil }
            if kept.count != _file.rules.count { _file.rules = kept; save() }
        }
    }

    public static func status(_ forms: [String: ConventionEvidence], pinned: String?, at now: Date) -> ConventionStatus {
        if pinned == "off" { return .off }
        if let pinned { return .pinned(pinned) }
        // Volume by lifetime uses (a fix counts `fixWeight`); the share by decayed weight, so a changed habit takes over.
        let w = forms.mapValues { $0.weight(at: now) }
        let total = w.values.reduce(0, +), uses = forms.values.reduce(0) { $0 + $1.uses }
        guard total > 0 else { return .none }
        // Ties break by form id, so the answer doesn't depend on dictionary order.
        let (best, weight) = w.max { $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value }!
        guard weight / total >= minShare else { return uses >= minWeight ? .mixed : .learning }
        if let e = forms[best], e.uses >= minWeight, e.days >= minDays { return .applied(best) }
        return .learning
    }

    public func status(rule key: String, at now: Date = Date()) -> ConventionStatus {
        let e = file.rules[key]
        return Self.status(e?.forms ?? [:], pinned: e?.pinned, at: now)
    }

    /// What the postpass applies: pinned forms always, learned ones with `learning` on; only forms that have a
    /// `write`, and word pairs whose form differs from PopTalk's.
    public func conventions(_ rules: ConventionRuleSet, learning: Bool, at now: Date = Date()) -> ConventionSet {
        let f = file
        func target(_ s: ConventionStatus) -> String? {
            switch s {
            case .pinned(let id): id
            case .applied(let id) where learning: id
            default: nil
            }
        }
        let chosen = rules.rules.compactMap { r -> (CompiledConventionRule, String)? in
            let e = f.rules[r.key]
            guard let id = target(Self.status(e?.forms ?? [:], pinned: e?.pinned, at: now)), r.form(id)?.template != nil else { return nil }
            return (r, id)
        }
        let words = f.words.sorted { $0.key < $1.key }.compactMap { _, w -> WordPair? in
            guard let to = target(Self.status(w.forms, pinned: w.pinned, at: now)), to != w.wrote else { return nil }
            return WordPair(from: w.wrote, to: to)
        }
        return ConventionSet(rules: chosen, words: words)
    }

    static func bump(_ e: ConventionEvidence, fixed: Bool, now: Date) -> ConventionEvidence {
        var e = e
        let cal = Calendar.current
        if e.last.map({ !cal.isDate($0, inSameDayAs: now) }) ?? true { e.days += 1 }
        e.weight = e.weight(at: now) + (fixed ? fixWeight : 1)
        if fixed { e.fixed += 1 } else { e.typed += 1 }
        e.last = now
        return e
    }

    static func capWords(_ f: inout ConventionFile, now: Date) {
        func last(_ w: WordConvention) -> Date { w.forms.values.compactMap(\.last).max() ?? .distantPast }
        f.words = f.words.filter { $0.value.pinned != nil || now.timeIntervalSince(last($0.value)) < wordMaxAge }
        if f.words.count > maxWords {
            for (k, _) in f.words.sorted(by: { last($0.value) < last($1.value) }).prefix(f.words.count - maxWords) { f.words[k] = nil }
        }
    }

    private func update(_ now: Date, _ change: (inout ConventionFile) -> Void) {
        lock.withLock {
            var f = _file
            change(&f)
            guard f != _file else { return }
            _file = f
            save()
        }
    }

    /// Callers hold the lock. Written to a 0600 temp file, then renamed over: never readable by others, even briefly.
    /// ponytail: saved on every change; observations come a few a minute at most. Debounce if that changes.
    private func save() {
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        guard let data = try? enc.encode(_file) else { return }
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        guard fm.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return }
        if rename(tmp.path, url.path) != 0 { try? fm.removeItem(at: tmp) }
    }
}
