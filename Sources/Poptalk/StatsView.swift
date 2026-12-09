import PoptalkCore
import SwiftUI

/// The Stats tab (#202): counts kept on this Mac, totals only (per-term uses are in Vocabulary). Settings wraps it in a
/// scroll view; `OverlayShots` draws it with sample numbers.
struct StatsView: View {
    let stats: UsageStats
    /// The saved vocabulary's terms now.
    let saved: [String]
    var now = Date()
    let reset: () -> Void

    /// The tab's height in Settings, which fits the content at the default text size; more scrolls.
    static let height = SettingsView.maxHeight

    private enum Metric: Hashable { case words, dictations }
    private enum Span: Hashable { case week, month, all }
    @State private var metric = Metric.words
    @State private var span = Span.month
    @State private var confirmReset = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Since \(stats.since.formatted(.dateTime.day().month(.abbreviated).year())) · on this Mac")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Reset Stats…") { confirmReset = true }
            }
            summary
            usage
            HStack(alignment: .top, spacing: 14) {
                corrections
                vocabulary
            }
            .fixedSize(horizontal: false, vertical: true)  // the two cards as tall as the taller
            Text("Counts only, kept on this Mac; no text. PopTalk sees fixes made soon after a dictation in the same field: later fixes, ⌘Z by hand and terminals aren't counted.")
                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
        .frame(width: SettingsView.width)
        .confirmationDialog("Reset stats?", isPresented: $confirmReset, titleVisibility: .visible) {
            Button("Reset Stats", role: .destructive, action: reset)
        } message: {
            Text("Every count starts again from zero today. History, vocabulary and learned terms stay, and each term keeps its last-used date.")
        }
    }

    // MARK: Summary

    private var summary: some View {
        let (words, dictations, active) = (stats.total(.words), stats.total(.dictations), stats.activeDays)
        let kept = stats.keptFraction
        return HStack(spacing: 0) {
            cell("Words dictated", words.formatted(), active == 0 ? "–" : "\((words / active).formatted()) per active day")
            Divider()
            cell("Dictations", dictations.formatted(), dictations == 0 ? "–" : "\((words / dictations).formatted()) words each")
            Divider()
            cell("Active days", active.formatted(), "of \(stats.calendarDays(to: now).formatted()) days")
            Divider()
            cell("Kept as dictated", kept.map { ($0).formatted(.percent.precision(.fractionLength(0))) } ?? "–") {
                Meter(fraction: kept ?? 0).padding(.top, 4)
            }
            Divider()
            cell("Words changed", stats.wordsChangedPer100.map { $0.formatted(.number.precision(.fractionLength(1))) } ?? "–",
                 "per 100 words")
        }
        .fixedSize(horizontal: false, vertical: true)
        .card(padding: 0)
    }

    private func cell(_ label: String, _ value: String, _ sub: String) -> some View {
        cell(label, value) { Text(sub).font(.caption).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8) }
    }

    private func cell(_ label: String, _ value: String, @ViewBuilder sub: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.caption).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
            Text(value).font(.system(size: 22, weight: .semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
            sub()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(10)
    }

    // MARK: Usage history

    /// The range's days, from `since` at the earliest.
    private var series: [(day: Date, value: Int)] {
        let back = switch span { case .week: -6; case .month: -29; case .all: 0 }
        let from = max(stats.since, Calendar.current.date(byAdding: .day, value: back, to: now)!)
        return stats.series(metric == .words ? .words : .dictations, from: span == .all ? stats.since : from, to: now)
    }

    private var usage: some View {
        let values = series
        let top = values.map(\.value).max() ?? 0
        let unit = metric == .words ? "words" : "dictations"
        let short = Date.FormatStyle.dateTime.day().month(.abbreviated)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Usage history").font(.headline)
                Spacer()
                Picker("Count", selection: $metric) {
                    Text("Words").tag(Metric.words)
                    Text("Dictations").tag(Metric.dictations)
                }
                .fixedSize()
                Picker("Range", selection: $span) {
                    Text("7 days").tag(Span.week)
                    Text("30 days").tag(Span.month)
                    Text("All").tag(Span.all)
                }
                .fixedSize()
            }
            .pickerStyle(.segmented).labelsHidden().controlSize(.small)
            HStack {
                Spacer()
                Text("\(top.formatted()) \(unit)").font(.caption2).foregroundStyle(.secondary).monospacedDigit()
            }
            GeometryReader { g in
                let n = CGFloat(max(values.count, 1))
                let gap = min(5, g.size.width / n * 0.4)
                let width = max(1, (g.size.width - gap * (n - 1)) / n)
                HStack(alignment: .bottom, spacing: gap) {
                    ForEach(values, id: \.day) { v in
                        RoundedRectangle(cornerRadius: min(2, width / 2))
                            .fill(v.value == 0 ? AnyShapeStyle(.quaternary) : AnyShapeStyle(Color.accentColor))
                            .frame(width: width, height: v.value == 0 || top == 0 ? 2 : max(2, g.size.height * CGFloat(v.value) / CGFloat(top)))
                            .help("\(v.day.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))): \(v.value.formatted()) \(unit)")
                    }
                }
                .frame(width: g.size.width, height: g.size.height, alignment: .bottomLeading)
            }
            .frame(height: 110)
            Divider()
            HStack {
                Text(values.first.map { $0.day.formatted(short) } ?? "")
                Spacer()
                Text(values.isEmpty ? "" : values[values.count / 2].day.formatted(short))
                Spacer()
                Text(values.last.map { $0.day.formatted(short) } ?? "")
            }
            .font(.caption2).foregroundStyle(.secondary)
        }
        .card()
    }

    // MARK: Corrections and vocabulary

    private var corrections: some View {
        let rows: [(String, Int)] = [("Undone", stats.total(.undos)), ("Fixed by voice", stats.total(.voiceCorrections)),
                                     ("Said again", stats.total(.redictations)), ("Fixed by typing", stats.total(.typedFixes))]
        let top = max(rows.map(\.1).max() ?? 0, 1)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("Corrections").font(.headline)
                Spacer()
                Text("\(stats.total(.fixed).formatted()) dictations fixed").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(rows, id: \.0) { label, n in
                HStack(spacing: 8) {
                    Text(label).frame(width: 96, alignment: .leading)
                    Meter(fraction: Double(n) / Double(top))
                    Text(n.formatted()).monospacedDigit().frame(minWidth: 28, alignment: .trailing)
                }
            }
            Divider()
            row("Edits of your own text", stats.total(.ownTextEdits).formatted())
        }
        .font(.callout)
        .frame(maxHeight: .infinity, alignment: .top)
        .card()
    }

    private var vocabulary: some View {
        let used = stats.termsUsed(saved: saved)
        return VStack(alignment: .leading, spacing: 8) {
            Text("Vocabulary").font(.headline)
            row("Saved terms used", "\(used.formatted()) of \(saved.count.formatted())")
            Meter(fraction: saved.isEmpty ? 0 : Double(used) / Double(saved.count))
            Divider()
            row("Offers accepted", "\(stats.total(.offersAccepted).formatted()) of \(stats.total(.offersShown).formatted()) · \(stats.offersPaidOff(saved: saved).formatted()) used")
            row("Learned from the screen", "\(stats.total(.learnedAdded).formatted()) · \(stats.total(.learnedReused).formatted()) reused")
        }
        .font(.callout)
        .frame(maxHeight: .infinity, alignment: .top)
        .card()
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text(value).monospacedDigit().foregroundStyle(.secondary)
        }
    }
}

/// A thin bar filled to `fraction` in the accent colour.
private struct Meter: View {
    let fraction: Double

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                SwiftUI.Capsule().fill(.quaternary)
                SwiftUI.Capsule().fill(Color.accentColor).frame(width: g.size.width * min(max(fraction, 0), 1))
            }
        }
        .frame(height: 4)
    }
}

private extension View {
    /// A rounded card, as Settings' grouped sections look.
    func card(padding: CGFloat = 12) -> some View {
        self.padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(.quinary))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator, lineWidth: 0.5))
    }
}
