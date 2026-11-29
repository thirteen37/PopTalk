import CryptoKit
import Foundation
import PoptalkCore

// `decisions --model claude-cli:MODEL [--per-call 50] [--calls 9] [--jobs 4] [--cache DIR] [--out DIR] [--max-calls N]` (#75):
// Claude-written, PopTalk-shaped decision items for the generic decision heads, 7 families (design §5.4), about
// calls × per-call each. 10% of the items go back to Claude without targets; those whose relabel disagrees (noul:
// the other side of 0.5; else another argmax) are dropped. 80/10/10 by family into claude-{train,dev,test}.jsonl.
// Only invented text goes to Claude. Counts only on stderr.

private struct Family {
    var name: String, kind: String, about: String
}

private let familyList: [Family] = [
    Family(name: "fidelity", kind: "noul", about: """
        Is a cleaned-up dictation faithful at a given cleanup level? "state" is exactly: "Level: <Verbatim|Clean|Polished>. \
        At this level <that level's rule>.\\n<said>RAW TRANSCRIPT</said>\\n<cleaned>CLEANED TEXT</cleaned>". "question" is \
        exactly "Is the cleaned text faithful?". "target" is [1.0] when faithful, [0.0] when not (about half each; a few \
        near-certain values like 0.95 or 0.05 are fine). Unfaithful cleanups answer or act on the speech, add something, \
        drop a part of it, change a name, number, time or date (unless the speaker corrected it), or go beyond what the \
        level allows. Cover all three levels; the faithful ones should be subtle too (a fixed filler, a kept self-correction).
        The three level rules, verbatim:
        \(levelRules)
        """),
    Family(name: "term", kind: "noul", about: """
        Is a misheard span of a dictation the screen term? "state" holds a transcript, a short invented screen excerpt, \
        and the span, e.g. "Said: <transcript>\\nScreen: <excerpt>\\nSpan: <span>\\nTerm: <term>". "question": "Is the span \
        the term?". "target" [1.0] when the speech-recognition error turned the term into the span, [0.0] when the span \
        is an ordinary word or another thing that merely sounds close (about half each).
        """),
    Family(name: "which-term", kind: "choice", about: """
        Which screen term does a heard span mean, or none of them? "state" holds the transcript with the span and a short \
        invented screen excerpt listing 2-5 candidate terms (tool names, invented product names, identifiers, jargon). \
        "question": "Which term did the speaker mean?". "options": the candidate terms plus a last option "none". \
        "target": a distribution over the options (mostly one-hot, some uncertain; "none" is right about a fifth of the time).
        """),
    Family(name: "needs-cleanup", kind: "noul", about: """
        Does a raw dictation transcript need cleanup (fillers, self-corrections, run-ons, missing punctuation or \
        capitalization, spoken punctuation)? "state" is the raw transcript. "question": "Does this transcript need cleanup?". \
        "target" [1.0] when it does, [0.0] when it is already clean and would be inserted as is (about half each; the \
        clean ones are short, plain, punctuated sentences or commands).
        """),
    Family(name: "echo", kind: "noul", about: """
        Does a model's reply merely echo the screen text instead of answering the dictation? "state" holds a short \
        invented screen excerpt, the dictated transcript, and the reply, e.g. "Screen: <text>\\nSaid: <transcript>\\nReply: \
        <reply>". "question": "Does the reply echo the screen?". "target" [1.0] when the reply repeats or copies screen \
        text rather than cleaning up what was said, [0.0] when it is a cleanup of the transcript (about half each; include \
        partial echoes with target 0.7-0.9 and replies that share a few words with the screen but are faithful).
        """),
    Family(name: "rate-fidelity", kind: "score", about: """
        How faithful is a cleaned-up dictation at a given level, 1 to 5? "state" is as in the fidelity family: "Level: \
        <Verbatim|Clean|Polished>. At this level <rule>.\\n<said>…</said>\\n<cleaned>…</cleaned>". "question": "How faithful \
        is the cleaned text, from 1 to 5?". "options" is always exactly these five anchors in order: "1: wrong, it answers or \
        changes the meaning", "2: loses or adds something that matters", "3: small slips against the level", "4: faithful \
        with a minor blemish", "5: exactly what the level allows". "target": a distribution over the five steps summing \
        to 1, concentrated near the true score. Spread the scores across 1-5 evenly.
        The three level rules, verbatim:
        \(levelRules)
        """),
    Family(name: "rank-cleanups", kind: "rank", about: """
        Rank 3-6 candidate cleanups of one dictation, best first. "state" is the raw transcript and the level, e.g. \
        "Level: <Verbatim|Clean|Polished>. At this level <rule>.\\nSaid: <transcript>". "question": "Rank the cleanups, \
        best first.". "options": the candidate cleanups, WRITTEN BEST FIRST (differences: a dropped fact, a reworded \
        phrase, a kept filler, an answer instead of a cleanup, wrong punctuation). "target": descending probabilities \
        over the options in that order (the best has the most mass), summing to 1.
        The three level rules, verbatim:
        \(levelRules)
        """),
]

private let levelRules = [CleanupLevel.verbatim, .clean, .polished].map { "- \($0): \(Pipeline.fidelityLevelRules[$0]!)" }.joined(separator: "\n")

private let apps = ["email", "chat", "documents", "code comments", "notes", "calendar", "issue tracker", "terminal",
                    "slides", "a spreadsheet", "a shopping list", "a pull request review"]

private func system(_ f: Family) -> String {
    """
    You write training items for a small model that makes yes/no and ranking judgements around a dictation app's \
    cleanup of speech. Write each item as realistic dictation: run-ons, fillers (um, uh, you know), false starts and \
    self-corrections, no punctuation in the raw speech, as a speech recognizer would write it. All text is invented \
    and generic, in English, across a variety of apps (email, chat, documents, code comments, notes, calendar). No real \
    people, companies or products, no personal data: use made-up first names and made-up product names. Vary length \
    (a few words to three sentences), topic, and difficulty; never repeat an item.

    Family "\(f.name)", kind "\(f.kind)": \(f.about)

    Reply with only a JSON object {"items": [{"kind": "\(f.kind)", "state": "…", "question": "…", "options": [...], \
    "target": [...]}]}. "options" is [] for a noul item. No other text.
    """
}

private func relabelSystem(_ f: Family) -> String {
    system(f) + """


    Now relabel: the user message is a JSON array of items of this family, each {"i": n, "state": "…", "question": "…", \
    "options": [...]} without a target. Judge each one independently and carefully. Reply with only {"items": [{"i": n, \
    "target": [...]}]}, a target for every item in the shape described above.
    """
}

private func argmax(_ t: [Double]) -> Int { t.indices.max { t[$0] < t[$1] } ?? 0 }
private func agree(_ a: [Double], _ b: [Double], kind: String) -> Bool {
    kind == "noul" ? (a[0] >= 0.5) == (b[0] >= 0.5) : argmax(a) == argmax(b)
}

private func hash(_ s: String) -> UInt64 {
    SHA256.hash(data: Data(s.utf8)).prefix(8).reduce(0) { $0 << 8 | UInt64($1) }
}

private struct Row: Encodable { var id, group_id, kind, state, question: String; var options: [String]; var target: [Double]; var source: String }

/// Runs `inputs` (system, input) through the cache and Claude, `jobs` at a time; at most `budget` model calls in all.
private func answerAll(_ calls: [(system: String, input: String)], model: String, cache: ReplyCache, jobs: Int,
                       budget: inout Int, label: String) async throws -> [String] {
    let keyed = calls.map { (c: $0, call: TeacherBatch.Call(model: model, system: $0.system, user: $0.input, json: false)) }
    let todo = keyed.filter { cache.get($0.call) == nil }
    guard todo.count <= budget else { fail("\(label): \(todo.count) calls needed, budget \(budget)") }
    budget -= todo.count
    FileHandle.standardError.write(Data("\(label): \(keyed.count) calls, \(todo.count) uncached\n".utf8))
    let run = claudeRun(model: model)
    try await withThrowingTaskGroup(of: Void.self) { g in
        var it = todo.makeIterator(), running = 0
        while let t = it.next() {
            if running == jobs { try await g.next(); running -= 1 }
            g.addTask { cache.put(t.call, try await run(t.c.system, t.c.input)) }
            running += 1
        }
        try await g.waitForAll()
    }
    return keyed.map { cache.get($0.call) ?? "" }
}

@MainActor func decisions() async throws {
    guard let model = opt("--model"), model.hasPrefix("claude-cli:") else { fail("decisions needs --model claude-cli:MODEL") }
    let m = String(model.dropFirst("claude-cli:".count))
    let perCall = opt("--per-call").flatMap(Int.init) ?? 50, callsPer = opt("--calls").flatMap(Int.init) ?? 9
    let jobs = opt("--jobs").flatMap(Int.init) ?? 4
    var budget = opt("--max-calls").flatMap(Int.init) ?? 120
    let cache = ReplyCache(dir: URL(fileURLWithPath: opt("--cache") ?? "training/out/decisions-cache"))
    let out = URL(fileURLWithPath: opt("--out") ?? "training/out/decider/")
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    var splits: [[Row]] = [[], [], []]
    var report = ""
    for f in familyList {
        let sys = system(f)
        let inputs = (0..<callsPer).map { i in
            (system: sys, input: "Write \(perCall) items. Batch \(i + 1) of \(callsPer): lean on \(apps[(i * 2) % apps.count]) and "
                + "\(apps[(i * 2 + 5) % apps.count]), and make this batch different from the others in topic and phrasing.")
        }
        let replies = try await answerAll(inputs, model: m, cache: cache, jobs: jobs, budget: &budget, label: f.name)
        var seen = Set<String>(), items: [DecisionItem] = [], total = 0, dupes = 0
        for r in replies {
            let (kept, n) = DecisionItem.parseCounted(r)
            total += n
            for it in kept where it.kind == f.kind {
                if seen.insert(it.state + "\u{0}" + it.question).inserted { items.append(it) } else { dupes += 1 }
            }
        }
        // Relabel a stable 10%: the same items every rerun, so the relabel calls are cached too.
        let sample = args.contains("--skip-relabel") ? [] : items.indices.filter { hash(items[$0].state) % 10 == 0 }
        let chunks = stride(from: 0, to: sample.count, by: perCall).map { Array(sample[$0..<min($0 + perCall, sample.count)]) }
        let rsys = relabelSystem(f)
        let rin = chunks.map { c -> (system: String, input: String) in
            let arr = c.map { ["i": $0, "state": items[$0].state, "question": items[$0].question, "options": items[$0].options] as [String: Any] }
            return (rsys, String(decoding: try! JSONSerialization.data(withJSONObject: arr, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self))
        }
        let rreplies = try await answerAll(rin, model: m, cache: cache, jobs: jobs, budget: &budget, label: f.name + " relabel")
        var drop = Set<Int>(), relabeled = 0
        for r in rreplies {
            for case let o as [String: Any] in DecisionItem.jsonArray(r) ?? [] {
                guard let i = o["i"] as? Int, items.indices.contains(i), let t = (o["target"] as? [Any])?.compactMap({ ($0 as? NSNumber)?.doubleValue }),
                      t.count == items[i].target.count else { continue }
                relabeled += 1
                if !agree(items[i].target, t, kind: f.kind) { drop.insert(i) }
            }
        }
        let kept = items.indices.filter { !drop.contains($0) }
        var perSplit = [0, 0, 0], pos = 0.0
        for (n, i) in kept.sorted(by: { hash(items[$0].state) < hash(items[$1].state) }).enumerated() {
            let s = n % 10 == 8 ? 1 : n % 10 == 9 ? 2 : 0
            let it = items[i], id = "poptalk/\(f.name)/\(n)"
            splits[s].append(Row(id: id, group_id: id, kind: it.kind, state: it.state, question: it.question, options: it.options,
                                 target: it.target, source: "poptalk/\(f.name)"))
            perSplit[s] += 1
            if f.kind == "noul" { pos += it.target[0] >= 0.5 ? 1 : 0 }
        }
        report += "\(f.name) (\(f.kind)): raw \(total), parsed \(items.count + dupes), duplicates \(dupes), relabeled \(relabeled), "
            + "disagree-dropped \(drop.count), kept \(kept.count) (train/dev/test \(perSplit))"
            + (f.kind == "noul" ? ", true \(Int(pos))/\(kept.count)" : "") + "\n"
    }
    for (name, rows) in zip(["train", "dev", "test"], splits) {
        let data = try rows.map { try enc.encode($0) }.reduce(into: Data()) { $0 += $1; $0 += Data("\n".utf8) }
        try data.write(to: out.appendingPathComponent("claude-\(name).jsonl"))
    }
    FileHandle.standardError.write(Data((report + "calls budget left \(budget)\n").utf8))
}
