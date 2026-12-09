import Foundation

/// The Stats tab's counts (#202): integers per local calendar day, uses per saved term, and the date they start from.
/// Counted with history on or off. No text but saved-term keys, which vocabulary.json holds anyway: learned screen
/// terms and dictated text stay in memory (`Take`). The app calls the updates at its hook points; `seed` replays
/// history through the same ones.
public struct UsageStats: Codable, Equatable, Sendable {
    public enum Counter: String, Codable, CodingKeyRepresentable, CaseIterable, Sendable {
        /// Dictations (an applied insert with no selection) and their words (`SpeechMetrics.words`).
        case dictations, words
        /// Dictations hit by at least one fix signal, and by each one.
        case fixed, undos, voiceCorrections, redictations, typedFixes
        /// Words changed afterwards by typed fixes and voice corrections (`TypedCorrection.wordsChanged`).
        case wordsChanged
        /// Voice edits applied (a selection, or tap-then-hold), and those not fixing an insert of PopTalk's.
        case voiceEdits, ownTextEdits
        /// Vocabulary offers, on all three paths (outcome, typed fix, redictation).
        case offersShown, offersAccepted
        /// Screen terms newly learned, and writes of ones already learned (#87).
        case learnedAdded, learnedReused
    }

    public enum Signal: Hashable, Sendable { case undo, voice, redictation, typed }

    public struct TermUse: Codable, Equatable, Sendable {
        public var uses = 0
        public var lastUsed: Date?
        /// Saved by accepting an offer: a use of it pays the offer off.
        public var fromOffer = false

        public init(uses: Int = 0, lastUsed: Date? = nil, fromOffer: Bool = false) {
            (self.uses, self.lastUsed, self.fromOffer) = (uses, lastUsed, fromOffer)
        }
    }

    public var since: Date
    /// `day(_:)` keys → counts; a day appears once something is counted on it.
    public var days: [String: [Counter: Int]] = [:]
    /// Lowercased saved term → its uses; a term deleted from vocabulary goes at the next dictation.
    public var terms: [String: TermUse] = [:]

    /// A recent request, in memory only: which signals it got, and what it wrote that a fix takes back.
    private struct Take: Sendable {
        var day: String
        var at: Date
        var dictation = false
        var signals: Set<Signal> = []
        var saved: [String] = [], learnedAdded: [String] = [], learnedReused: [String] = []
    }
    private var takes: [UUID: Take] = [:]
    private static let maxTakes = 100

    private enum CodingKeys: String, CodingKey { case since, days, terms }

    public init(since: Date) { self.since = since }

    public static func == (a: Self, b: Self) -> Bool { (a.since, a.days, a.terms) == (b.since, b.days, b.terms) }

    /// "yyyy-MM-dd" of `date` in the local calendar.
    public static func day(_ date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    private mutating func add(_ c: Counter, _ n: Int = 1, on day: String) {
        if n != 0 { days[day, default: [:]][c, default: 0] += n }
    }

    private mutating func take(_ id: UUID, at: Date, _ change: (inout Take) -> Void) {
        change(&takes[id, default: Take(day: Self.day(at), at: at)])
        if takes.count > Self.maxTakes, let oldest = takes.min(by: { $0.value.at < $1.value.at })?.key { takes[oldest] = nil }
    }

    // MARK: Updates

    /// A dictation of `text` was inserted. A saved term is used when `text` spells it (whole word, case-sensitive)
    /// more often than the recognizer's `raw` transcript did.
    public mutating func dictated(_ id: UUID, at: Date, text: String, raw: String, saved: [String]) {
        let day = Self.day(at)
        add(.dictations, on: day)
        add(.words, SpeechMetrics.words(text).count, on: day)
        let keys = Set(saved.map { $0.lowercased() })
        terms = terms.filter { keys.contains($0.key) }
        let wrote = Pipeline.termsWritten(from: raw, to: text, terms: saved, saved: [])
        for t in wrote {
            terms[t.lowercased(), default: TermUse()].uses += 1
            terms[t.lowercased()]?.lastUsed = at
        }
        take(id, at: at) { $0.dictation = true; $0.saved = wrote }
    }

    /// Request `id` taught `learn()` new screen terms, or wrote ones already learned. The terms stay in memory.
    public mutating func learned(_ id: UUID, at: Date, added: [String], reused: [String]) {
        add(.learnedAdded, added.count, on: Self.day(at))
        add(.learnedReused, reused.count, on: Self.day(at))
        take(id, at: at) { $0.learnedAdded = added; $0.learnedReused = reused }
    }

    /// A fix signal on dictation `id`, on the dictation's day: each signal once, `fixed` once whatever hit it. Of the
    /// terms it wrote, the ones `takeBack` picks are taken back.
    private mutating func fix(_ id: UUID, _ signal: Signal, wordsChanged: Int = 0, takeBack: (String) -> Bool = { _ in false }) {
        guard var t = takes[id], t.dictation, t.signals.insert(signal).inserted else { return }
        if t.signals.count == 1 { add(.fixed, on: t.day) }
        add([.undo: .undos, .voice: .voiceCorrections, .redictation: .redictations, .typed: .typedFixes][signal]!, on: t.day)
        add(.wordsChanged, wordsChanged, on: t.day)
        for s in t.saved where takeBack(s) {
            if let u = terms[s.lowercased()]?.uses { terms[s.lowercased()]?.uses = max(0, u - 1) }
        }
        let (added, reused) = (t.learnedAdded.filter(takeBack), t.learnedReused.filter(takeBack))
        add(.learnedAdded, -added.count, on: t.day)
        add(.learnedReused, -reused.count, on: t.day)
        t.saved.removeAll(where: takeBack)
        t.learnedAdded.removeAll(where: takeBack)
        t.learnedReused.removeAll(where: takeBack)
        takes[id] = t
    }

    /// PopTalk's undo took dictation `id` out, and every term it wrote with it.
    public mutating func undone(_ id: UUID) { fix(id, .undo) { _ in true } }

    /// Dictation `id` was said again (`LastInsert.redictated`).
    public mutating func redictated(_ id: UUID) { fix(id, .redictation) }

    /// The user typed over dictation `id` (#86): the words changed, and the terms typed over taken back.
    public mutating func typedFix(_ id: UUID, _ fix: TypedCorrection) {
        guard let t = takes[id] else { return }
        let back = Set(fix.reverted(t.saved + t.learnedAdded + t.learnedReused))
        self.fix(id, .typed, wordsChanged: fix.wordsChanged) { back.contains($0) }
    }

    /// A voice edit of `selection` into `result` (nil: not applied), `correcting` the request whose fresh insert it
    /// edits (`LastInsert.corrected`): a voice correction of that dictation, its terms edited out taken back.
    public mutating func voiceEdit(at: Date, correcting: UUID?, selection: String, result: String?) {
        if let correcting {
            fix(correcting, .voice, wordsChanged: result.map { TypedCorrection.wordsChanged(from: selection, to: $0) } ?? 0) {
                Pipeline.count($0, in: selection) > Pipeline.count($0, in: result ?? selection)
            }
        }
        guard result != nil else { return }
        add(.voiceEdits, on: Self.day(at))
        if correcting == nil { add(.ownTextEdits, on: Self.day(at)) }
    }

    /// A request, as history records it: a dictation or a voice edit, and a redictation of `repeating`. `applied`: its
    /// text went in.
    public mutating func request(_ r: HistoryRequest, applied: Bool, correcting: UUID?, repeating: UUID?, saved: [String]) {
        let sel = r.selection?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if sel.isEmpty {
            if applied, r.action == "insert", let text = r.text { dictated(r.id, at: r.at, text: text, raw: r.rawTranscript, saved: saved) }
        } else {
            let result = r.text.map { r.action == "insertBefore" ? $0 + sel : r.action == "insertAfter" ? sel + $0 : $0 }
            voiceEdit(at: r.at, correcting: correcting, selection: sel, result: applied ? result : nil)
        }
        if let repeating { redictated(repeating) }
    }

    public mutating func offerShown(at: Date) { add(.offersShown, on: Self.day(at)) }

    public mutating func offerAccepted(_ term: String, at: Date) {
        add(.offersAccepted, on: Self.day(at))
        terms[term.lowercased(), default: TermUse()].fromOffer = true
    }

    /// Counts start again from zero at `at`: day rows and uses go; each term's last use and offer flag stay.
    public mutating func reset(at: Date) {
        (since, days, takes) = (at, [:], [:])
        for k in terms.keys { terms[k]?.uses = 0 }
    }

    // MARK: Figures

    public func total(_ c: Counter) -> Int { days.values.reduce(0) { $0 + ($1[c] ?? 0) } }

    /// Days with a dictation.
    public var activeDays: Int { days.values.count { ($0[.dictations] ?? 0) > 0 } }

    /// Calendar days from `since` through `now`'s day.
    public func calendarDays(to now: Date, calendar: Calendar = .current) -> Int {
        (calendar.dateComponents([.day], from: calendar.startOfDay(for: since), to: calendar.startOfDay(for: now)).day ?? 0) + 1
    }

    /// One value per calendar day from `from`'s day through `to`'s, empty days 0.
    public func series(_ c: Counter, from: Date, to: Date, calendar: Calendar = .current) -> [(day: Date, value: Int)] {
        var out: [(day: Date, value: Int)] = []
        var d = calendar.startOfDay(for: from)
        let end = calendar.startOfDay(for: to)
        while d <= end {
            out.append((d, days[Self.day(d, calendar: calendar)]?[c] ?? 0))
            d = calendar.date(byAdding: .day, value: 1, to: d)!
        }
        return out
    }

    /// Kept as dictated: the share of dictations no fix signal hit; nil before the first.
    public var keptFraction: Double? {
        let n = total(.dictations)
        return n == 0 ? nil : 1 - Double(total(.fixed)) / Double(n)
    }

    /// Words changed afterwards per 100 words dictated; nil before the first.
    public var wordsChangedPer100: Double? {
        let n = total(.words)
        return n == 0 ? nil : 100 * Double(total(.wordsChanged)) / Double(n)
    }

    /// Of `saved`, the terms used at least once.
    public func termsUsed(saved: [String]) -> Int { saved.count { (terms[$0.lowercased()]?.uses ?? 0) > 0 } }

    /// Saved terms accepted from an offer and used since.
    public func offersPaidOff(saved: [String]) -> Int {
        saved.count { terms[$0.lowercased()].map { $0.fromOffer && $0.uses > 0 } ?? false }
    }

    // MARK: Seeding

    /// The counts history holds (`HistoryStore.ownRecords`, in time order), replayed through the same updates as live
    /// counting, from its first request (else `now`). History doesn't record learned terms, nor offers accepted after a
    /// typed fix before #202. `saved`: the vocabulary now.
    public static func seed(_ records: [Data], saved: [String], now: Date) -> UsageStats {
        struct Line: Decodable { var type: String }
        let dec = HistoryStore.decoder
        var requests: [HistoryRequest] = [], items: [Either] = []
        for data in records {
            guard let line = try? dec.decode(Line.self, from: data) else { continue }
            if line.type == "request" {
                if let r = try? dec.decode(HistoryRequest.self, from: data) { requests.append(r); items.append(.request(r)) }
            } else if let e = try? dec.decode(HistoryEvent.self, from: data) {  // a kind added later is skipped
                items.append(.event(e))
            }
        }
        var correctionOf: [UUID: UUID] = [:], repeatOf: [UUID: UUID] = [:]
        for case .event(let e) in items {
            if e.type == .correction, let by = e.by { correctionOf[by] = e.id }
            if e.type == .redictation, let by = e.by { repeatOf[by] = e.id }
        }
        var s = UsageStats(since: requests.map(\.at).min() ?? now)
        var byID: [UUID: HistoryRequest] = [:]
        for item in items {
            switch item {
            case .request(let r):
                byID[r.id] = r
                guard !["Cleaned up", "Couldn't clean up"].contains(r.outcome) else { continue }  // a raw insert's cleanup
                let applied = applied(r)
                s.request(r, applied: applied, correcting: correctionOf[r.id], repeating: repeatOf[r.id], saved: saved)
                if r.vocabularyOffer != nil, applied { s.offerShown(at: r.at) }
            case .event(let e):
                switch e.type {
                case .undo: s.undone(e.id)
                case .typedCorrection:
                    if let span = e.text, let r = byID[e.id], let text = r.text,
                       let fix = TypedCorrection(inserted: text, span: span, transcript: r.transcript) { s.typedFix(e.id, fix) }
                case .vocabularyAccepted:
                    if let term = e.text ?? byID[e.id]?.vocabularyOffer { s.offerAccepted(term, at: e.at) }
                default: break
                }
            }
        }
        return s
    }

    private enum Either { case request(HistoryRequest), event(HistoryEvent) }

    /// Whether a recorded request's text went in: not an error, nothing, or a result left on the clipboard.
    static func applied(_ r: HistoryRequest) -> Bool {
        r.text != nil && !r.outcome.hasSuffix("copied to clipboard") && r.outcome != "Couldn't edit the last dictation"
    }
}

/// `UsageStats` in Application Support next to vocabulary.json (not synced), mode 0600, saved on every update.
public final class UsageStatsStore: @unchecked Sendable {
    public static var defaultURL: URL {
        VocabularyStore.defaultURL.deletingLastPathComponent().appendingPathComponent("stats.json")
    }

    private let url: URL
    private let lock = NSLock()
    private var _value: UsageStats
    /// No stats file yet: the first launch with stats, which `seed` fills from history once.
    public private(set) var needsSeed: Bool

    public init(url: URL = UsageStatsStore.defaultURL, now: Date = Date()) {
        self.url = url
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let loaded = (try? Data(contentsOf: url)).flatMap { try? dec.decode(UsageStats.self, from: $0) }
        (_value, needsSeed) = (loaded ?? UsageStats(since: now), loaded == nil)
    }

    public var value: UsageStats { lock.withLock { _value } }

    /// Once, without a stats file: replaces the counts with `make()`'s, e.g. `UsageStats.seed`. Holds the lock while it
    /// runs, so an update waits for it rather than being lost.
    /// ponytail: an update between launch and this call is replaced; it runs first thing at launch, before a dictation can.
    public func seed(_ make: () -> UsageStats) {
        lock.withLock {
            guard needsSeed else { return }
            (_value, needsSeed) = (make(), false)
            save()
        }
    }

    public func update(_ change: (inout UsageStats) -> Void) {
        lock.withLock {
            change(&_value)
            save()
        }
    }

    /// Callers hold the lock. A failed write keeps the counts in memory.
    private func save() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard (try? enc.encode(_value).write(to: url, options: .atomic)) != nil else { return }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
