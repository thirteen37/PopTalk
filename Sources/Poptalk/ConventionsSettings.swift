import AppKit
import PoptalkCore
import SwiftUI

/// Settings → Context → Writing conventions (#199): the learning switch, a summary, and the Conventions sheet.
struct ConventionsSection: View {
    let learner: TypingLearner
    @AppStorage(TypingLearner.enabledKey) private var learning = false
    @State private var confirmOn = false
    @State private var confirmOff = false
    @State private var showing = false
    @State private var summary = ""

    var body: some View {
        Section {
            Toggle("Learn how I write from my typing", isOn: Binding(get: { learning }, set: { on in
                if on { confirmOn = true } else { confirmOff = true }
            }))
            Text("""
                Notices how you type times, units, spellings and words, and writes dictations the same way. Only counts \
                are kept, on this Mac. Never in terminals, code editors, password fields or private windows; Apps turns \
                it off for an app.
                """)
                .font(.footnote).foregroundStyle(.secondary)
            HStack {
                Text(summary).font(.footnote).foregroundStyle(.secondary)
                Spacer()
                Button("Conventions…") { showing = true }
            }
        } header: {
            Text("Writing conventions")
        }
        .onAppear(perform: refresh)
        .confirmationDialog("Learn from your typing?", isPresented: $confirmOn, titleVisibility: .visible) {
            Button("Turn On") { learning = true; refresh() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("PopTalk watches the keys you type in other apps and counts the forms it recognizes, like 6pm or 6 PM. The text itself is never stored or logged.")
        }
        .confirmationDialog("Stop learning and forget what was learned?", isPresented: $confirmOff, titleVisibility: .visible) {
            Button("Turn Off and Forget", role: .destructive) { learning = false; learner.stopLearning(); refresh() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Forms you pinned stay and still apply.")
        }
        .sheet(isPresented: $showing, onDismiss: refresh) { ConventionsSheet(learner: learner) }
    }

    private func refresh() {
        let c = learner.store.conventions(learner.rules, learning: learning)
        let keys = Set(c.rules.map(\.rule.key)).count
        summary = keys + c.words.count == 0 ? (learning ? "Nothing applied yet." : "Off.")
            : "Applied: \(keys) rule\(keys == 1 ? "" : "s"), \(c.words.count) word\(c.words.count == 1 ? "" : "s")."
    }
}

/// The learned conventions and the rules: a pin per rule and word, per-row forget, Forget All, the files.
struct ConventionsSheet: View {
    let learner: TypingLearner
    @Environment(\.dismiss) private var dismiss
    @AppStorage(TypingLearner.enabledKey) private var learning = false
    @State private var showWords = false
    @State private var file: ConventionFile?
    @State private var confirmForget = false

    /// One row per rule, or per pool of rules: its key, name and forms (id, example).
    private var groups: [(key: String, name: String, forms: [(id: String, example: String)])] {
        var seen = Set<String>()
        return learner.rules.rules.compactMap { r in
            guard seen.insert(r.key).inserted else { return nil }
            // Only forms the postpass can write: a pin on one without `write` would do nothing.
            return (r.key, r.rule.name, r.rule.forms.filter { $0.write != nil }.map { ($0.id, $0.example) })
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("", selection: $showWords) {
                Text("Rules").tag(false)
                Text("Words").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden()
            if showWords { words } else { rules }
            HStack {
                Button("Forget All…") { confirmForget = true }
                Button("Show File in Finder") { NSWorkspace.shared.activateFileViewerSelecting([ConventionStore.defaultURL]) }
                    .disabled(!FileManager.default.fileExists(atPath: ConventionStore.defaultURL.path))
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(width: 540, height: 480)
        .onAppear { file = learner.store.file }
        .confirmationDialog("Forget all conventions?", isPresented: $confirmForget, titleVisibility: .visible) {
            Button("Forget All", role: .destructive) { learner.store.forgetAll(); file = learner.store.file }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Deletes conventions.json: what was learned and every pin. Your rules file stays.")
        }
    }

    private var rules: some View {
        VStack(alignment: .leading, spacing: 8) {
            List {
                ForEach(groups, id: \.key) { g in
                    let entry = file?.rules[g.key]
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(g.name)
                            Text(detail(entry?.forms ?? [:], examples: Dictionary(g.forms.map { ($0.id, $0.example) }) { a, _ in a },
                                        status: ConventionStore.status(entry?.forms ?? [:], pinned: entry?.pinned, at: Date())))
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Picker("", selection: Binding(get: { entry?.pinned }, set: { learner.store.pin(rule: g.key, $0); file = learner.store.file })) {
                            Text("Automatic").tag(String?.none)
                            Text("Never change").tag(String?.some("off"))
                            ForEach(g.forms, id: \.id) { Text($0.example).tag(String?.some($0.id)) }
                        }
                        .labelsHidden().frame(width: 150)
                        Button { learner.store.forget(rule: g.key); file = learner.store.file } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless).help("Forget what was learned for this rule").disabled(entry?.forms.isEmpty ?? true)
                    }
                }
                ForEach(Array(learner.rules.problems.enumerated()), id: \.offset) { _, p in
                    Label("\(p.id): \(p.message)", systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(.orange)
                        .help(p.user ? "In your rules file; turned off until fixed." : "A built-in rule; turned off.")
                }
            }
            HStack {
                Text("Your rules: convention-rules.json, next to this list. A rule with a built-in's id replaces it.")
                    .font(.footnote).foregroundStyle(.secondary)
                Spacer()
                Button("Open Rules File") { openRulesFile() }
                Button("Reload Rules") { learner.reloadRules(); file = learner.store.file }
            }
        }
    }

    private var words: some View {
        let list = (file?.words ?? [:]).sorted { $0.key < $1.key }
        return List {
            if list.isEmpty {
                Text(learning ? "No words yet: when you type a word differently from how PopTalk wrote it, it shows here."
                     : "Learning is off.")
                    .foregroundStyle(.secondary)
            }
            ForEach(list, id: \.key) { key, w in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(w.wrote)
                        Text(detail(w.forms, examples: [:], status: ConventionStore.status(w.forms, pinned: w.pinned, at: Date())))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker("", selection: Binding(get: { w.pinned }, set: { learner.store.pin(word: key, $0); file = learner.store.file })) {
                        Text("Automatic").tag(String?.none)
                        Text("Never change").tag(String?.some("off"))
                        ForEach(Array(Set(w.forms.keys).union([w.wrote])).sorted(), id: \.self) { Text($0).tag(String?.some($0)) }
                    }
                    .labelsHidden().frame(width: 150)
                    Button { learner.store.forget(word: key); file = learner.store.file } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless).help("Forget this word")
                }
            }
        }
    }

    /// "Applied: 6pm · 6pm 12, 6 PM 1": the status, then each form's lifetime count.
    private func detail(_ forms: [String: ConventionEvidence], examples: [String: String], status: ConventionStatus) -> String {
        let name = { (id: String) in examples[id] ?? id }
        let s = switch status {
        case .pinned(let id): "Pinned: \(name(id))"
        case .off: "Never changed"
        case .applied(let id): learning ? "Applied: \(name(id))" : "Learned \(name(id)); learning is off"
        case .mixed: "Mixed: not applied"
        case .learning: "Learning"
        case .none: "Not seen yet"
        }
        let counts = forms.sorted { $0.value.uses > $1.value.uses }.map { "\(name($0.key)) \(Int($0.value.uses))" }
        return ([s] + (counts.isEmpty ? [] : [counts.joined(separator: ", ")])).joined(separator: " · ")
    }

    /// Opens the user's rules file, creating it with an empty list (and a pointer to the format) the first time.
    private func openRulesFile() {
        let url = ConventionRuleSet.userURL
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data("[]\n".utf8).write(to: url)
        }
        NSWorkspace.shared.open(url)
    }
}
