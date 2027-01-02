import Foundation

public struct Request: Sendable {
    public var transcript: String
    public var selection: String?
    public var context: ScreenSnapshot
    /// The press's resolved cleanup level (#96); dictations only. Verbatim skips the cleanup model for every model;
    /// Polished reaches only `Pipeline.levels` models.
    public var cleanup: CleanupLevel
    /// The press's `boostTerms` over `context` (with screen terms), worked out once by the app (#149); nil: `run`
    /// works them out.
    public var terms: [VocabTerm]?
    /// How a dictation is laid out for its app (#170, `AppFormatStyle`); nil (None) unless the "Format for the app"
    /// switch is on. Edits ignore it.
    public var format: AppFormatStyle?
    /// The user's writing conventions (#199) for the postpass (`applyConventions`); nil: none. Dictations only.
    public var conventions: ConventionSet?

    public init(transcript: String, selection: String?, context: ScreenSnapshot, cleanup: CleanupLevel = .clean) {
        self.transcript = transcript
        self.selection = selection
        self.context = context
        self.cleanup = cleanup
    }
}

public enum Outcome: Equatable, Sendable {
    case nothing
    case insert(String, label: String)
    case replaceSelection(String, label: String)
    case insertBefore(String)
    case insertAfter(String)
    case error(String)
}

public struct PipelineResult: Equatable, Sendable {
    public var outcome: Outcome
    public var vocabularyOffer: VocabTerm?
    public var remembered: VocabTerm?
    /// Inserted raw because the language model was still loading: can be cleaned up once it's ready.
    public var degraded: Bool
    /// The edit model's parsed action (`EditAction` raw value) before code guards; nil without an edit model reply (#54).
    public var modelAction: String?
    /// The skip gate inserted the dictation without the cleanup model (#75).
    public var skippedLLM: Bool
    /// Screen or learned terms (not saved vocabulary) whose spelling the casing fix wrote (#87).
    public var recased: [String] = []
    /// Inserted as is: Shift was held (#131, `Pipeline.asHeard`) or a snippet fired (#239). Nothing is learned from it.
    public var asHeard = false
    /// The guard that turned a dictation reply into a raw fallback: empty, echoesContext, length, dropsContent,
    /// dropsCorrection, dropsProtected or fidelityProbe (replay counts); nil when there was no reply or it was used.
    public var rejectedBy: String?
    /// The `Pipeline.repairs` that changed a dictation reply beyond surrounding whitespace, in order (replay counts).
    public var repaired: [String] = []
    /// With the skip gate on: the check that kept the model (`skipGateStop`, nil if it skipped) and the gate's
    /// own seconds (#122, replay counts).
    public var skipGateStop: String?
    public var skipGateSeconds: Double?
    /// The fidelity probe's score of the repaired reply and its own seconds (#75 step 2), when it ran; replay counts.
    public var fidelityScore: Double?
    public var fidelitySeconds: Double?
    /// The format step (#170) for a dictation with a style other than None; nil otherwise.
    public var format: FormatRun?
    /// The format step took the final period off (Chat), so a sentence dictated right after puts it back
    /// (`LastInsert.period`).
    public var droppedPeriod = false
    /// The inserted text as it reads after such a period: a sentence of its own, without `fitToCursor`'s leading space
    /// or lowercase start. Set with every cleaned or raw dictation.
    public var asSentence: String?
    /// With a `Pipeline.notFound` error: the closest word there and the change it would make, to offer.
    public var nearest: NearestChange?
    /// The next best changes after `nearest`, or after the change made: a tap puts the next one in its place.
    public var others: [NearestChange] = []
    /// The history lexicon terms (#206) the cleanup prompt listed after saved vocabulary (replay counts).
    public var lexicon: [String] = []
    /// The stages and rules this request reached, in order (#182): names, whether each fired, seconds. No text.
    public var trace: [StageRecord] = []

    public init(outcome: Outcome, vocabularyOffer: VocabTerm? = nil, remembered: VocabTerm? = nil, degraded: Bool = false,
                modelAction: String? = nil, skippedLLM: Bool = false) {
        self.outcome = outcome
        self.skippedLLM = skippedLLM
        self.vocabularyOffer = vocabularyOffer
        self.remembered = remembered
        self.degraded = degraded
        self.modelAction = modelAction
    }
}

/// Decides what a hotkey press does. All side effects are injected.
public struct Pipeline: Sendable {
    public typealias Complete = @Sendable (_ model: String, _ messages: [ChatMessage], _ json: Bool, _ timeout: TimeInterval) async throws -> String

    /// Thrown by a `Complete` whose model isn't loaded yet: dictation falls back to the raw transcript.
    public struct ModelLoading: Error { public init() {} }

    let complete: Complete
    let vocabulary: VocabularyStore
    /// Learned screen terms (#87), boosted and recased like saved vocabulary; empty with the setting off.
    let learned: [VocabTerm]
    /// The history lexicon (#206, `HistoryLexicon`), ranked; empty with history off. `lexiconPicks` lists a few in the prompt.
    let lexicon: [String]
    let cleanupModel: String, editModel: String
    let cleanupTimeout: TimeInterval, editTimeout: TimeInterval
    /// Term recasing and the skip gate (#75); the app reads them from Settings on each press.
    let features: DictationFeatures
    /// False for speculative runs (#43): a "remember" edit reports `remembered` without saving it.
    public var remembers = true
    /// The yes/no term check for `DictationFeatures.soundAlikeTerms` (#75 step 2): nil skips it.
    public var termScore: TermScore?
    /// The fidelity probe (#75 step 2, `DictationFeatures.fidelityProbe`): nil skips it.
    public var fidelityScore: YesNoScore?
    /// The cleanup model was trained on the level tag (#96): `ModelSettings.levelModels`, or PoptalkBench `--levels`.
    /// Otherwise a dictation is sent and checked as Clean. Verbatim is never sent: `run` skips the model for it.
    public var levels: Bool
    /// The format step's model call (#170): the cleanup model with its LoRA layers off; nil gives
    /// Email and Prompt nothing to call, so only Chat's code rules run. Not wrapped by a `ModelCallRecorder`, so
    /// history's cleanup call stays the cleanup call.
    public var formatComplete: Complete?
    /// The model `formatComplete` runs (#170); nil: the cleanup model.
    public var formatModel: String?
    /// The spoken-instruction pass (`SpokenInstructions.swift`), on the cleanup model: nil skips it. Not wrapped by a
    /// `ModelCallRecorder` either.
    public var instructionComplete: Complete?
    /// The edit-steps pass (`EditSteps.swift`), on the cleanup model: nil skips it. Not wrapped either.
    public var stepsComplete: Complete?
    /// Saved snippets (#239): a dictation that is only a trigger inserts its text, before any other step.
    public var snippets: [Snippet] = []

    public init(complete: @escaping Complete, vocabulary: VocabularyStore, learned: [VocabTerm] = [], lexicon: [String] = [],
                cleanupModel: String, editModel: String,
                cleanupTimeout: TimeInterval = 4, editTimeout: TimeInterval = 20, features: DictationFeatures = DictationFeatures()) {
        self.features = features
        self.complete = complete
        self.vocabulary = vocabulary
        self.learned = learned
        self.lexicon = lexicon
        self.cleanupModel = cleanupModel
        self.editModel = editModel
        self.cleanupTimeout = cleanupTimeout
        self.editTimeout = editTimeout
        self.levels = ModelSettings.levelModels.contains(cleanupModel)
    }

    private static let literally = try! NSRegularExpression(pattern: #"^\s*literally\s*[:,]?\s*"#, options: .caseInsensitive)
    // Object must be the selection itself (or absent): "replace the commas with …" is an edit.
    // "change this to French / bullet points" is usually a transform, so change/changed stay with the model.
    // The lookahead keeps "replace this with something shorter / a more formal one" with the model too.
    // #157: so does a style or format ask ("swap this to a casual tone", "… with a bulleted list", "… to Japanese").
    private static let styleWords = #"tone|style|voice|register|casual|formal|informal|polite|friendly|professional|bullet(?:s|ed)?|list|numbered|(?:title|sentence|upper|lower|camel|snake)\s*case|caps|english|french|spanish|german|italian|portuguese|japanese|chinese|korean"#
    static let replaceWith = try! NSRegularExpression(
        pattern: #"^\s*(?:replace|replaced|replacing|swap|swapped)(?:\s+(?:this|that|it|the\s+selection))?\s+(?:with|to|for)\s+(?!(?:be|more|less|something|a\s+(?:more|less))\b)(?![\s\S]*\b(?:"# + styleWords + #")\b)([\s\S]+)$"#,
        options: .caseInsensitive)

    public func run(_ r: Request) async -> PipelineResult {
        var trace: [StageRecord] = []
        var res = await run(r, trace: &trace)
        if case .replaceSelection(let text, let label) = res.outcome, !res.asHeard, let selection = r.selection,
           let lower = Self.spelledInLowercase(text, utterance: r.transcript, selection: selection) {
            res.outcome = .replaceSelection(lower, label: label)
            res.vocabularyOffer = nil  // an ordinary word is no vocabulary term
        }
        // An edit that comes out as the text it was given changed nothing, whichever step decided it: say so.
        if case .replaceSelection(let text, _) = res.outcome, text == r.selection, !res.asHeard {
            res.outcome = Self.changeParts(Self.editSaid(r.transcript, selection: r.selection ?? "")) != nil ? .error(Self.notFound) : .nothing
            res.modelAction = res.modelAction ?? EditAction.replace.rawValue
            res.vocabularyOffer = nil
        }
        if res.outcome == .error(Self.notFound), res.nearest == nil, let selection = r.selection {
            res.nearest = Self.nearestChange(Self.editSaid(r.transcript, selection: selection), selection: selection)
            if let near = res.nearest, let lower = Self.spelledInLowercase(near.text, utterance: r.transcript, selection: selection) {
                res.nearest = NearestChange(from: near.from, to: near.to.lowercased(), text: lower)
            }
            trace.append(StageRecord("nearest", fired: res.nearest != nil))
        }
        res.trace = trace
        return res
    }

    private func run(_ r: Request, trace: inout [StageRecord]) async -> PipelineResult {
        func mark(_ name: String, _ fired: Bool, seconds: Double? = nil, note: String? = nil) {
            trace.append(StageRecord(name, fired: fired, seconds: seconds, note: note))
        }
        let transcript = (r.selection ?? "").isEmpty ? Self.stripHesitations(r.transcript) : Self.editSaid(r.transcript, selection: r.selection ?? "")
        mark("stripHesitations", transcript != r.transcript.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !transcript.isEmpty else { return PipelineResult(outcome: .nothing) }
        // #239: as is, without the model; over a selection, in its place, as a dictation would be.
        let snippet = Self.snippet(r, snippets)
        if !snippets.isEmpty { mark("snippet", snippet != nil) }
        if let snippet { return snippet }
        /// Spoken instructions in `s` carried out; `s` itself without the pass.
        func carryOut(_ s: String) async -> String {
            guard let instructionComplete else { return s }
            let (text, seconds, note) = await Self.instructionsCarriedOut(s, model: cleanupModel, call: instructionComplete)
            mark("spokenInstructions", text != s, seconds: seconds, note: note)
            return text
        }

        guard let selection = r.selection, !selection.isEmpty else {
            let screen = r.context.titleAndDomain + "\n" + Prompts.trimmedContext(r.context)
            let saved = vocabulary.terms.map(\.text)
            let terms = (r.terms ?? Self.boostTerms(saved: vocabulary.terms, learned: learned, context: r.context)).map(\.text)
            let recase = Self.recaseOverride ?? (features.recaseTerms && Self.recasesTerms(cleanupModel))
            let recaseWith = features.screenTerms ? terms : saved + learned.map(\.text).filter { !Self.isDictionaryPhrase($0) }
            var recased = !recase ? transcript : Self.recaseTerms(transcript, terms: recaseWith, screen: screen)
            if recase { mark("recaseTerms", recased != transcript) }
            if recase, features.soundAlikeTerms, let termScore {
                let (before, start) = (recased, Date())
                recased = await Self.soundAlikeTerms(recased, terms: Self.recaseCandidates(recaseWith)) {
                    try await termScore(cleanupModel, $0, $1)
                }
                mark("soundAlikeTerms", recased != before, seconds: Date().timeIntervalSince(start))
            }
            let fixed = !recase ? [] : Self.termsWritten(from: transcript, to: recased, terms: Self.recaseCandidates(recaseWith),
                                                         saved: saved + Self.recaseCandidates(saved))
            let off = features.guardsOff
            // Verbatim (#96) needs no model, so it holds whatever the model: inserted after the prepass, below.
            let verbatim = r.cleanup == .verbatim
            let level = levels || verbatim ? r.cleanup : .clean
            // #182 steps 3 and 4: how each layout or cancel phrase said reads (`Commands.cue`), whether or not a step executes it.
            let cues = Commands.found(in: recased).filter { $0.command.kind != .correction }
                .map { ($0.command.act, Commands.cue(in: recased, at: $0.range, kind: $0.command.kind)) }
            if !cues.isEmpty {
                mark("commandCue", cues.contains { $0.1 == .command }, note: cues.map { "\($0.0.rawValue):\($0.1.rawValue)" }.joined(separator: ","))
            }
            let heard = Self.understand(recased, off: off, cleanup: level) { mark($0, $1) }
            mark("commandTags", !heard.tags.isEmpty, note: heard.tags.isEmpty ? nil : Command.Kind.allCases.compactMap { k in
                let n = heard.tags.filter { $0.kind == k }.count
                return n == 0 ? nil : "\(k.rawValue):\(n)"
            }.joined(separator: ","))
            // Everything said was cancelled ("… Scratch that.", #98).
            guard !heard.text.isEmpty else { return PipelineResult(outcome: .nothing) }
            // After the prepass, which writes the quotes, marks and line breaks it is sure of; before the model and its
            // guards, which take the text as written for what was said. Verbatim needs no model.
            let transcript = verbatim ? heard.text : await carryOut(heard.text)
            // #206: the lexicon terms near something said; none when there's no lexicon, so no trace either.
            let picks = Self.lexiconPicks(transcript, lexicon: lexicon, saved: saved)
            if !lexicon.isEmpty { mark("lexicon", !picks.isEmpty, note: "\(picks.count)") }
            var asSentence: String?, droppedPeriod = false
            func fit(_ s: String, unformatted: String) -> String {
                var s = s
                if let c = r.conventions, !c.isEmpty {  // #199: last on the text, before it's fit to the cursor
                    let (text, n) = Self.applyConventions(s, c, keep: terms)
                    mark("conventions", n > 0, note: n > 0 ? "\(n)" : n < 0 ? "timed out" : nil)
                    s = text
                }
                let out = Self.fitToCursor(s, r.context, transcript: r.transcript)
                mark("fitToCursor", out != s)
                asSentence = Self.startingSentence(s, as: unformatted) + (out.hasSuffix(" ") && !s.hasSuffix(" ") ? " " : "")
                droppedPeriod = r.format != nil && Self.dropsPeriod(unformatted, s)
                return out
            }
            // Near misses count screen terms either way: the model still sees the screen.
            let gateStart = Date()
            let gate = !features.skipGate || verbatim ? nil
                : (stop: Self.skipGateStop(said: r.transcript, transcript: transcript, terms: Self.recaseCandidates(terms)),
                   seconds: Date().timeIntervalSince(gateStart))
            // #170: after cleanup and its guards, before `fit`. Only a used cleanup reply reaches the model (`model`);
            // raw, Verbatim and skip-gate inserts get the code rules only.
            // #182 step 7: one time budget for the model calls. Cleanup's allowance plus the format call's 30 ms per
            // word, from the cleanup call on; the format call gets what is left, or is skipped under `formatFloor`.
            var deadline: Date?
            func layout(_ s: String, model: Bool) async -> (String, FormatRun?) {
                let left = deadline?.timeIntervalSinceNow ?? .infinity
                let (text, run) = await Self.format(s, style: r.format, keep: terms, model: model && left >= Self.formatFloor ? formatModel ?? cleanupModel : nil,
                                                    call: formatComplete, budget: left)
                if let run { mark("format", text != s, seconds: run.messages == nil ? nil : run.seconds, note: model && left < Self.formatFloor ? "budget" : nil) }
                return (text, run)
            }
            func result(_ outcome: Outcome, degraded: Bool = false, skippedLLM: Bool = false, format: FormatRun? = nil) -> PipelineResult {
                var res = PipelineResult(outcome: outcome, degraded: degraded, skippedLLM: skippedLLM)
                res.recased = fixed
                res.lexicon = picks
                (res.skipGateStop, res.skipGateSeconds) = (gate?.stop, gate?.seconds)
                res.format = format
                if case .insert = outcome { (res.asSentence, res.droppedPeriod) = (asSentence, droppedPeriod) }
                return res
            }
            if verbatim { mark("verbatim", true) }
            if let gate { mark("skipGate", gate.stop == nil, seconds: gate.seconds, note: gate.stop) }
            if verbatim || gate.map({ $0.stop == nil }) == true {
                let (text, run) = await layout(transcript, model: false)
                return result(.insert(fit(text, unformatted: transcript), label: "Dictated"), skippedLLM: true, format: run)
            }
            // Base covers cold starts; 20 ms per word covers long dictations.
            let words = transcript.split(whereSeparator: \.isWhitespace).count
            let messages = Self.dictationMessages(model: cleanupModel, transcript: transcript, context: r.context,
                                                  vocabulary: vocabulary.terms + picks.map { VocabTerm(text: $0) }, cleanup: level)
            // Model chatter guard: a cleanup far longer than what was said is the model answering, not cleaning.
            // MLX stops generating once a reply is certainly past it (#100), unless `length` is off (#118).
            let limit = Self.maxCleanupLength(transcript)
            mark("shortScreen", words <= Self.shortDictationWords)
            let reply: String?
            let called = Date()
            deadline = called + cleanupTimeout + 0.05 * Double(words)
            do {
                reply = try await Self.$replyLimit.withValue(off.contains("length") ? nil : limit) {
                    try await complete(cleanupModel, messages, false, cleanupTimeout + 0.02 * Double(words))
                }
            }
            catch is ModelLoading {
                mark("cleanup", false, note: "loading")
                let (text, run) = await layout(transcript, model: false)
                return result(.insert(fit(text, unformatted: transcript), label: "Dictated (raw) · model loading"), degraded: true, format: run)
            }
            catch { reply = nil }
            mark("cleanup", reply != nil, seconds: Date().timeIntervalSince(called), note: reply == nil ? "failed" : nil)
            guard let reply else {
                let (text, run) = await layout(transcript, model: false)
                return result(.insert(fit(text, unformatted: transcript), label: "Dictated (raw)"), format: run)
            }
            // What the model saw (#143): a short dictation's prompt has no screen text.
            let seen = Self.cleanupContext(r.context, words: words)
            let shown = seen.titleAndDomain + " " + Prompts.trimmedContext(seen)
            var repaired: [String] = []
            let cleaned = Self.repairs.filter { !off.contains($0.name) }.reduce(reply) { out, step in
                let next = step.run(out, transcript, shown)
                let changed = next.trimmingCharacters(in: .whitespacesAndNewlines) != out.trimmingCharacters(in: .whitespacesAndNewlines)
                if changed { repaired.append(step.name) }
                mark(step.name, changed)
                return next
            }
            var rejectedBy = Self.rejectedBy(reply: cleaned, transcript: transcript, screen: shown, level: level, off: off)
            // The rejects run in order up to the first that holds.
            for name in Self.rejects.map(\.name) where !off.contains(name) {
                mark(name, name == rejectedBy)
                if name == rejectedBy { break }
            }
            // Scored even after a deterministic reject, so the replay can count the overlap.
            var fidelity: (score: Double?, seconds: Double)?
            if let fidelityScore, features.fidelityProbe || features.fidelityShadow, !cleaned.isEmpty {
                let start = Date()
                let score = try? await fidelityScore(cleanupModel, Self.fidelityCheck(transcript: transcript, reply: cleaned, level: level))
                fidelity = (score, Date().timeIntervalSince(start))
                if rejectedBy == nil, features.fidelityProbe, let score, score < Self.fidelityProbeThreshold(cleanupModel) { rejectedBy = "fidelityProbe" }
                mark("fidelityProbe", rejectedBy == "fidelityProbe", seconds: fidelity?.seconds, note: score == nil ? "failed" : nil)
            }
            let used = rejectedBy == nil ? cleaned : transcript
            let (text, run) = await layout(used, model: rejectedBy == nil)
            var res = result(.insert(fit(text, unformatted: used), label: rejectedBy == nil ? "Dictated" : "Dictated (raw)"), format: run)
            res.rejectedBy = rejectedBy
            res.repaired = repaired
            (res.fidelityScore, res.fidelitySeconds) = (fidelity?.score, fidelity?.seconds)
            return res
        }

        let ns = transcript as NSString
        // Saved terms that are no ordinary words are names too; after a dash, as a capital opening a line doesn't tell.
        let saved = vocabulary.terms.map(\.text).filter { !Self.isDictionaryPhrase($0) }.map { "\n- " + $0 }.joined()
        let cased = { (s: String) in Self.matchingCase(s, of: selection, names: transcript + "\n" + r.context.text + saved) }
        let literal = Self.literally.firstMatch(in: transcript, range: NSRange(location: 0, length: ns.length))
        mark("literally", literal != nil)
        if let m = literal {
            let text = ns.substring(from: m.range.length)
            return PipelineResult(outcome: Self.isBlank(text) ? .nothing : .replaceSelection(cased(text), label: "Replaced"))
        }
        // "Change the third red to blue", "drop the last very": the model says which words, code finds them.
        var read: [EditStep]?
        let stepped = await editBySteps(transcript, selection: selection, read: &read, carryOut: carryOut) { mark("editSteps", $0, seconds: $1, note: $2) }
        if let stepped { return stepped }
        // #234: "change X to Y" with Y spelled after the word, spelled with "space", or with how to write it; before
        // `spelledWord`, which would take only the last spelled word ("L E E" of "K A I space L E E").
        let asSpelled = Self.changeAsSpelled(transcript, selection: selection)
        mark("changeAsSpelled", asSpelled != nil)
        if let text = asSpelled {
            return PipelineResult(outcome: .replaceSelection(text, label: "Corrected"))
        }
        // #50: a trailing spelling ("… A J A Y") is a correction to that word; before #53, which would paste the letters.
        let spelled = Self.spelledOut(transcript, selection: selection)
        mark("spelledWord", spelled != nil)
        if let word = spelled {
            // #211: "change X to <spelling>" over a passage that has X swaps only X, as `spliceChange` does.
            let x = Self.changeParts(transcript)?.x
            let spliced = x.flatMap { x in SpeechMetrics.words(selection).count > SpeechMetrics.words(x).count
                ? Self.replacingWord(x, with: word, in: selection) : nil }
            // A passage without X as said: only the run that sounds like it, never the whole passage for one word.
            if spliced == nil, Self.spelledNamesAWord(transcript, selection: selection) {
                guard let found = Self.spelledBySound(transcript, word: word, selection: selection) else {
                    return PipelineResult(outcome: .error(Self.notFound))
                }
                let offer = found.word.caseInsensitiveCompare(found.span) == .orderedSame ? nil
                    : VocabTerm(text: found.word, aliases: [found.span.lowercased()])
                return PipelineResult(outcome: .replaceSelection(found.text, label: "Corrected"), vocabularyOffer: offer)
            }
            let was = spliced == nil ? selection : x!
            let offer = word.caseInsensitiveCompare(was) == .orderedSame ? nil : VocabTerm(text: word, aliases: [was.lowercased()])
            // A selection of one word keeps its punctuation.
            let whole = SpeechMetrics.words(selection).count == 1 ? Self.replacingWord(Self.trimmedSpan(selection), with: word, in: selection) : nil
            return PipelineResult(outcome: .replaceSelection(spliced ?? whole ?? word, label: "Corrected"), vocabularyOffer: offer)
        }
        // #53: "replace this with X" is a whole replacement; the model tends to paste the utterance.
        if let m = Self.replaceWith.firstMatch(in: transcript, range: NSRange(location: 0, length: ns.length)) {
            var text = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespaces)
            text = Self.matchingEndMark(text, of: selection, said: text)
            if !Self.isBlank(text) {
                text = await carryOut(text)  // after the check: "/" alone counts as blank
                mark("replaceWith", true)
                return PipelineResult(outcome: .replaceSelection(Self.matchingEdges(cased(text), of: selection), label: "Replaced"))
            }
        }
        mark("replaceWith", false)
        // "change X to slash": from here on the edit reads Y as it is to be written.
        var utterance = transcript
        // A Y said letter by letter stays: the edit knows its casing from X, and the pass would write "KAFKA".
        if instructionComplete != nil, let (x, said) = Self.changeParts(transcript), !Self.isBlank(said), !Self.isSpelledOut(said) {
            let y = await carryOut(said)
            var marks = Self.changeToMarks(Self.droppingPointer(x), y, selection: selection)
            // X can be a mark's name too ("change dash to slash").
            if marks == nil, y != said, Self.isBlank(y), Self.occurrences(of: Self.droppingPointer(x), in: selection) == 0 {
                marks = Self.changeToMarks(await carryOut(Self.droppingPointer(x)).trimmingCharacters(in: .whitespaces), y, selection: selection)
            }
            mark("changeToMarks", marks != nil)
            if let marks { return PipelineResult(outcome: .replaceSelection(marks, label: "Corrected")) }
            if y != said, let r = transcript.range(of: said, options: .backwards) { utterance = transcript.replacingCharacters(in: r, with: y) }
        }
        // #233: "change X to Y" with X there once, as said: no model, which can change the word next to X instead.
        let asSaid = Self.changeAsSaid(utterance, selection: selection)
        mark("changeAsSaid", asSaid != nil)
        if let text = asSaid {
            return PipelineResult(outcome: .replaceSelection(text, label: "Corrected"))
        }
        // #176: "change X to Y" with X misheard as Y, or as a word the selection lacks: the span that sounds like it.
        let bySound = Self.changeBySound(utterance, selection: selection)
        mark("changeBySound", bySound != nil)
        if let text = bySound {
            return PipelineResult(outcome: .replaceSelection(text, label: "Corrected"))
        }
        // "change sync to sync" over "sync": the other spelling is wanted, which `nearest` offers.
        let homophone = Self.wantsHomophone(utterance, selection: selection)
        mark("homophone", homophone)
        if homophone { return PipelineResult(outcome: .error(Self.notFound)) }

        if let removed = await removeByStep(transcript, selection: selection, read: read, mark: { mark("removeByStep", $0, seconds: $1, note: $2) }) { return removed }

        let messages = Prompts.edit(instruction: utterance, selection: selection, context: r.context, vocabulary: vocabulary.terms, model: editModel)
        let raw: String
        let called = Date()
        do { raw = try await complete(editModel, messages, true, editTimeout) }
        // Nothing sensible to do raw with a selection: say so and leave it untouched.
        catch is ModelLoading {
            mark("editModel", false, note: "loading")
            return PipelineResult(outcome: .error("Model still loading — selection unchanged"))
        }
        catch {
            mark("editModel", false, seconds: Date().timeIntervalSince(called), note: "failed")
            let timedOut = (error as? URLError)?.code == .timedOut
            return PipelineResult(outcome: .error(timedOut ? "Model took too long" : "Couldn't reach the language model"))
        }
        guard var edit = try? EditResult.parse(raw) else {
            mark("editModel", false, seconds: Date().timeIntervalSince(called), note: "unparsed")
            return PipelineResult(outcome: .error("Didn't understand the model's reply"))
        }
        mark("editModel", true, seconds: Date().timeIntervalSince(called), note: edit.action.rawValue)
        edit.text = Self.unescape(edit.text)  // #145: the selection went in escaped

        // A bare phrase over a selection replaces it; models sometimes pick insert anyway.
        var action = edit.action
        if action == .insertBefore || action == .insertAfter, !Self.asksToInsert(utterance) { action = .replace }
        mark("asksToInsert", action != edit.action)
        // An empty replacement would silently delete the selection.
        let blank = action != .insertBefore && action != .insertAfter && Self.isBlank(edit.text)
        mark("blankReplacement", blank)
        if blank {
            return PipelineResult(outcome: .nothing, modelAction: edit.action.rawValue)
        }
        if action == .correct || action == .replace || action == .edit {
            // #176: a change that names no word here, or changes nothing, says so rather than guess.
            let changes = Self.changeParts(utterance) != nil
            let spliced = Self.spliceChange(edit.text, utterance: utterance, selection: selection, shortReplies: action != .edit)
            mark("spliceChange", spliced != edit.text)
            guard let text = spliced,
                  !(changes && text.trimmingCharacters(in: .whitespacesAndNewlines) == selection.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                return PipelineResult(outcome: changes ? .error(Self.notFound) : .nothing, modelAction: edit.action.rawValue)
            }
            // #233: X repeated, every X kept and another word changed: as a change that changed nothing.
            let keeps = Self.keepsEveryX(text, utterance: utterance, selection: selection)
            mark("keepsEveryX", keeps)
            guard !keeps else { return PipelineResult(outcome: .error(Self.notFound), modelAction: edit.action.rawValue) }
            mark("doublesSelection", Self.doublesSelection(text, selection: selection))
            guard !Self.doublesSelection(text, selection: selection) else {
                return PipelineResult(outcome: .nothing, modelAction: edit.action.rawValue)
            }
            mark("echoesInstruction", Self.echoesInstruction(text, utterance: utterance, selection: selection))
            guard !Self.echoesInstruction(text, utterance: utterance, selection: selection) else {
                return PipelineResult(outcome: .nothing, modelAction: edit.action.rawValue)
            }
            // The model wrote something other than the letters said, or the words that say to write capitals.
            let misspelled = changes && (!Self.keepsSpelling(text, utterance: utterance) || Self.typesCapitals(text, utterance: utterance, selection: selection))
            mark("keepsSpelling", misspelled)
            guard !misspelled else { return PipelineResult(outcome: .error(Self.notFound), modelAction: edit.action.rawValue) }
            let rewrites = Self.rewritesRest(text, utterance: utterance, selection: selection)
            mark("rewritesRest", rewrites)
            guard !rewrites else { return PipelineResult(outcome: .error(Self.notFound), modelAction: edit.action.rawValue) }
            edit.text = action == .correct ? Self.bareCorrection(text, utterance: utterance, selection: selection) ?? text : text
            // #185: a bare correction the model called `replace`.
            let bareReplace = action == .replace ? Self.bareReplace(text, utterance: utterance, selection: selection) : nil
            mark("bareReplace", bareReplace != nil)
            if let fixed = bareReplace { (action, edit.text) = (.correct, fixed) }
            // All of the text replaced by what was said, when that is one word of it put right: offered as that change.
            let part = SpeechMetrics.words(edit.text) == SpeechMetrics.words(utterance) ? EditOffer.partSaidAgain(utterance, selection: selection) : nil
            mark("partSaidAgain", part != nil)
            if let part {
                var res = PipelineResult(outcome: .error(Self.notFound), modelAction: edit.action.rawValue)
                res.nearest = part
                return res
            }
        }
        // New text said over the selection takes the selection's looks. Called `correct`, it may be a name put right, so
        // it only loses the period the recognizer added.
        if action == .replace {
            edit.text = Self.matchingEndMark(edit.text.trimmingCharacters(in: .whitespaces), of: selection, said: utterance)
            edit.text = Self.matchingEdges(cased(edit.text), of: selection)
        } else if action == .correct, SpeechMetrics.words(edit.text) == SpeechMetrics.words(utterance) {
            edit.text = Self.matchingEdges(Self.matchingEndMark(edit.text, of: selection, said: utterance, adds: false), of: selection)
        }
        let outcome: Outcome = switch action {
        case .replace: .replaceSelection(edit.text, label: "Replaced")
        case .correct: .replaceSelection(edit.text, label: "Corrected")
        case .edit: .replaceSelection(edit.text, label: "Edited")
        // Models sometimes repeat the selection in an insert; drop it so it isn't duplicated.
        case .insertBefore: .insertBefore(edit.text.hasSuffix(selection) ? String(edit.text.dropLast(selection.count)) : edit.text)
        case .insertAfter: .insertAfter(edit.text.hasPrefix(selection) ? String(edit.text.dropFirst(selection.count)) : edit.text)
        }
        if action == .insertBefore { mark("insertDedupe", edit.text.hasSuffix(selection)) }
        if action == .insertAfter { mark("insertDedupe", edit.text.hasPrefix(selection)) }
        // Only a term the edit actually produced, and not just the selection, is worth saving.
        guard let term = edit.vocabulary,
              edit.text.localizedCaseInsensitiveContains(term.text),
              term.text.caseInsensitiveCompare(selection) != .orderedSame,
              !Self.isNumberPhrase(term.text)
        else { return PipelineResult(outcome: outcome, modelAction: edit.action.rawValue) }
        if edit.remember, !remembers { return PipelineResult(outcome: outcome, remembered: term, modelAction: edit.action.rawValue) }
        if edit.remember, (try? vocabulary.add(term)) != nil {
            return PipelineResult(outcome: outcome, remembered: term, modelAction: edit.action.rawValue)
        }
        // #185: dictionary words ("whether" for "weather") aren't offered, as for screen terms (#130).
        let offer = Self.isDictionaryPhrase(term.text) ? nil : term
        return PipelineResult(outcome: outcome, vocabularyOffer: offer, modelAction: edit.action.rawValue)
    }
}

extension Pipeline {
    /// The longest dictation, in words after the prepass, whose prompt gets no screen text (#116).
    public static let shortDictationWords = 5

    /// The screen the cleanup model sees for a dictation of `words` words. Up to `shortDictationWords`, no screen
    /// text: over long screens E2B v6 copied the screen instead of cleaning so short a dictation (#116). App, title,
    /// domain and vocabulary stay. `echoesContext` checks this too (#143); the casing fix and boost terms see it all.
    static func cleanupContext(_ c: ScreenSnapshot, words: Int) -> ScreenSnapshot {
        guard words <= shortDictationWords else { return c }
        var c = c
        (c.text, c.ocrText, c.cursorOffset) = ("", "", nil)
        return c
    }

    /// The cleanup chat for `transcript` (after `dictationPrepass`), with `cleanupContext`'s screen. `PoptalkDatagen
    /// render` builds training prompts with it too, so they match the app's (#124).
    public static func dictationMessages(model: String, transcript: String, context: ScreenSnapshot,
                                         vocabulary: [VocabTerm], cleanup: CleanupLevel = .clean) -> [ChatMessage] {
        let words = transcript.split(whereSeparator: \.isWhitespace).count
        return Prompts.dictation(model: model, transcript: transcript, context: cleanupContext(context, words: words),
                                 vocabulary: vocabulary, cleanup: cleanup)
    }

    /// Two cleanup chats for `context` that differ only in the transcript (#139): what they share, up to `<transcript>`,
    /// starts every prompt of a dictation over `shortDictationWords` words on this screen, so the hold can prefill it.
    public func dictationPrefix(context: ScreenSnapshot, cleanup: CleanupLevel) -> ([ChatMessage], [ChatMessage]) {
        let rest = " the quick brown fox jumps over"
        func chat(_ first: String) -> [ChatMessage] {
            Self.dictationMessages(model: cleanupModel, transcript: first + rest, context: context, vocabulary: vocabulary.terms,
                                   cleanup: levels ? cleanup : .clean)
        }
        return (chat("Hello"), chat("Thanks"))
    }

    /// Saved vocabulary, then learned screen terms (#87), then up to 60 screen terms ranked by closeness to the cursor
    /// in the window the LLM sees, for speech-recognition boosting. Each gets its `boostAliases`.
    /// `fromScreen` false (#40): saved and learned terms only. A term of only dictionary words from the screen or the
    /// learned list is left out, before the cap (#142). A single word ("Install", "Setup"), boosted, swapped real words
    /// ("installed" → "Install", #130), and with them in the list the rescorer missed names next to them (#132: "todo as"
    /// stayed, not "Todoist"). A phrase ("New Message", "Recent Files") would only be recased, an ordinary "new message"
    /// capitalised after a window title (#138), and learned. Saved terms always stay; `applyBoosts` keeps any
    /// dictionary-word term, and any screen or learned identifier (`fromScreen`, #169), from swapping real words.
    public static func boostTerms(saved: [VocabTerm], learned: [VocabTerm] = [], context: ScreenSnapshot,
                                  fromScreen: Bool = true) -> [VocabTerm] {
        var known = Set<String>()
        let w = Prompts.window(context)
        let guess = { (t: VocabTerm) in !isDictionaryPhrase(t.text) }
        // #142: filtered before the cap, so labels ("Send", "Cancel") don't push names off it.
        let screen = !fromScreen ? [] : TermExtractor.terms(from: w.text, cursor: w.cursor, title: context.titleAndDomain, limit: .max)
            .filter(guess).prefix(60)
        let guessed = (learned.filter(guess) + screen).map { t in var t = t; t.fromScreen = true; return t }
        return (saved + guessed).filter { known.insert($0.text.lowercased()).inserted }
            .map { t in
                var t = t
                t.aliases += boostAliases(t.text).filter { a in !t.aliases.contains { $0.lowercased() == a } }
                return t
            }
    }

    /// How many of `boost` (from `boostTerms`) came from saved vocabulary, learned terms and the screen, for the log (#88).
    public static func boostSources(_ boost: [VocabTerm], saved: [VocabTerm], learned: [VocabTerm]) -> (saved: Int, learned: Int, screen: Int) {
        let s = Set(saved.map { $0.text.lowercased() }), l = Set(learned.map { $0.text.lowercased() })
        let fromSaved = boost.filter { s.contains($0.text.lowercased()) }.count
        let fromLearned = boost.filter { !s.contains($0.text.lowercased()) && l.contains($0.text.lowercased()) }.count
        return (fromSaved, fromLearned, boost.count - fromSaved - fromLearned)
    }

    /// The longest dictation cleanup the chatter guard accepts, in characters after `stripChatter` and `restoreMarks`.
    public static func maxCleanupLength(_ transcript: String) -> Int { Int(Double(transcript.count) * 1.5 + 40) }

    /// `maxCleanupLength` during a dictation cleanup's `complete`, nil otherwise (edits can legitimately grow, and
    /// with the `length` guard off the whole reply is wanted):
    /// MLX stops generating once `pastReplyLimit` holds, since that reply falls back to raw anyway (#100).
    @TaskLocal public static var replyLimit: Int?

    /// True once `partial`, the start of a reply, is past `limit` however the reply goes on. What the guard measures
    /// can't drop below `partial`'s non-space characters after `stripChatter`, less 20: a tag cut mid-way (≤ 13),
    /// one list marker `restoreMarks` removes (≤ 3) and a grapheme joined across chunks. An open <think> may still
    /// close and be stripped, so it never stops. ponytail: spaces never count, so a reply padded with them runs on.
    public static func pastReplyLimit(_ partial: String, limit: Int) -> Bool {
        guard partial.count > limit + 20 else { return false }
        let s = stripChatter(partial)
        return !s.contains("<think>") && s.count(where: { !$0.isWhitespace }) > limit + 20
    }

    private static let think = try! NSRegularExpression(pattern: #"<think>[\s\S]*?</think>|</?transcript>"#)

    /// Not all caps ("ER", "UM" are acronyms) nor "err" (a verb); "er", "errr", "erm" are sounds (#135).
    static let hesitation = try! NSRegularExpression(
        pattern: #"(?<![\w-])(?-i:(?![A-Z]{2,}(?![\w-])))(?:u+m+|u+h+|e+(?:r|rrr+|r+m+)|h+m+)(?![\w-])[,.!?]?"#,
        options: .caseInsensitive)

    /// The dictation guards (#108), in order. `prepass`: what the cleanup model sees of a dictation after
    /// `stripHesitations` and the casing fix. `repairs`: applied to its reply. `rejects`: the first that holds makes
    /// the reply a raw fallback, its name the `rejectedBy`. `DictationFeatures.guardsOff` turns steps off by name.
    public static let prepass: [(name: String, run: @Sendable (String) -> String)] = [
        ("spokenFormatting", spokenFormatting),  // #48
        ("spokenMarks", spokenMarks),  // #182 step 3b
        ("spokenCancel", spokenCancel),  // #98
        ("spokenNumbers", spokenNumbers),  // #59
        ("correctedUnit", correctUnits),  // #182 step 8
    ]
    /// The prepass steps that apply a self-correction or cancel: Verbatim (#96) skips them.
    static let selfCorrections: Set = ["spokenCancel", "correctedUnit"]
    /// A repair sees the screen the model saw too, as a reject does (`ReplyCheck.screen`).
    public static let repairs: [(name: String, run: @Sendable (_ out: String, _ said: String, _ screen: String) -> String)] = [
        ("stripChatter", { out, _, _ in stripChatter(out) }),
        ("restoreMarks", { out, said, _ in restoreMarks(out, transcript: said) }),
        ("openingCue", { out, said, _ in restoreOpeningCue(out, transcript: said) }),  // #105
        ("opener", { out, said, _ in restoreOpener(out, transcript: said) }),  // #171
        ("restoreSpoken", { restoreSpoken($0, transcript: $1, screen: $2) }),  // #190
    ]
    /// What a reject sees besides the reply and the transcript: `maxCleanupLength`, the screen the model saw, and the
    /// level it was sent (#96: Clean unless the model takes levels).
    public struct ReplyCheck: Sendable { var limit: Int, screen: String, cleanup = CleanupLevel.clean }
    public static let rejects: [(name: String, test: @Sendable (_ out: String, _ said: String, _ check: ReplyCheck) -> Bool)] = [
        ("empty", { out, _, _ in out.isEmpty }),
        // Before length, so a long screen echo is named an echo (#116).
        ("echoesContext", { out, said, c in echoesContext(out, transcript: said, context: c.screen) }),
        ("length", { out, _, c in out.count > c.limit }),
        // ponytail: the same at every level. Polished fixes grammar and homophones (#96), so its rewording will need a
        // looser `lost` share (or synonym-tolerant matching) when c.cleanup == .polished, once a level-trained model is benched.
        ("dropsContent", { out, said, _ in dropsContent(out, transcript: said) }),
        ("dropsCorrection", { out, said, _ in dropsCorrection(out, transcript: said) }),  // #173
        ("dropsProtected", { out, said, _ in dropsProtected(out, transcript: said) }),
        ("swapsScreenTerm", { out, said, c in !screenSwaps(out, transcript: said, screen: c.screen).isEmpty }),  // #190
    ]
    public static var guardNames: [String] { prepass.map(\.name) + repairs.map(\.name) + rejects.map(\.name) }

    /// The first of `rejects` not in `off` that holds for a repaired `reply` to the pre-passed `transcript`, with
    /// `screen` what the model saw; nil: the reply is used. PoptalkBench `--fidelity-pairs` scores invented pairs with it.
    public static func rejectedBy(reply: String, transcript: String, screen: String = "", level: CleanupLevel = .clean,
                                  off: Set<String> = []) -> String? {
        let check = ReplyCheck(limit: maxCleanupLength(transcript), screen: screen, cleanup: level)
        return rejects.first { !off.contains($0.name) && $0.test(reply, transcript, check) }?.name
    }

    /// The `prepass` steps not in `off`. PoptalkDatagen render uses it too, so training transcripts match production.
    /// Verbatim (#96) skips `selfCorrections`: a cancel cue and what it cancels stay, like any self-correction.
    /// `ran`: called per step that ran, with its name and whether it changed the text (the trace, #182).
    public static func dictationPrepass(_ s: String, off: Set<String> = [], cleanup: CleanupLevel = .clean,
                                        ran: (String, Bool) -> Void = { _, _ in }) -> String {
        let off = cleanup == .verbatim ? off.union(selfCorrections) : off
        return prepass.filter { !off.contains($0.name) }.reduce(s) { text, step in
            let out = step.run(text)
            ran(step.name, out != text)
            return out
        }
    }

    /// The utterance explicitly asks to add text rather than replace the selection.
    /// English-only, like the speech model (Parakeet v2 transcribes English only): revisit the
    /// keywords if v3 or another multilingual model is enabled.
    /// ponytail: English keyword list; extend if users phrase inserts differently.
    public static func asksToInsert(_ utterance: String) -> Bool {
        utterance.range(of: #"\b(add|append|prepend|insert|before|after|at the (start|end|beginning|top|bottom))\b"#,
                        options: [.regularExpression, .caseInsensitive]) != nil
    }

    static let change = try! NSRegularExpression(
        pattern: #"^(?:.*?\b(?:change|changed|replace|replaced|swap|swapped)\s+(?:the\s+word\s+)?(.+?)\s+(?:to|with|into|for)|(.+?)\s+should\s+(?:be|say|read))\s+(\S.*)$"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators])

    /// X and Y in "change X to Y", "replace X with Y", "swap X for Y" or "X should be Y" (#155); nil when the
    /// utterance isn't one, or X is the selection itself ("change this to French", "it should be shorter").
    /// `allIsAWord`: "all" is an X like any other.
    static func changeParts(_ utterance: String, allIsAWord: Bool = false) -> (x: String, y: String)? {
        let ns = utterance as NSString
        guard let m = change.firstMatch(in: utterance, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let r = m.range(at: 1).location != NSNotFound ? m.range(at: 1) : m.range(at: 2)
        let x = TypedCorrection.trimmed(ns.substring(with: r).trimmingCharacters(in: .whitespaces))
        let first = SpeechMetrics.words(x).first ?? ""
        let whole = ["this", "that", "it", "these", "those", "them", "everything"].contains(first)
            || first == "all" && !allIsAWord
            || ["the selection", "the text"].contains(x.lowercased())
        return x.isEmpty || whole ? nil : (x, trimmedSpan(ns.substring(with: m.range(at: 3))))
    }

    static func trimmedSpan(_ s: String) -> String {
        s.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".,!?")))
    }

    /// #155: over a passage, "change X to Y" often comes back as just Y (as `correct`, or `replace`), or as the
    /// instruction itself, which would paste either over the whole selection. An echoed instruction (any action; its
    /// X is the utterance's) puts the utterance's Y in place of X. Otherwise, with `shortReplies`, a reply with fewer
    /// words than the selection keeps untouched goes in place of X. Either way every whole-word match of X, any
    /// case, is replaced and the rest kept byte for byte; nil, so nothing is pasted, when X isn't in the selection.
    /// Any other reply comes back as is. #222: a short reply that repeats the selection's words next to X ("on
    /// Thursday", X's whole clause) goes in without them; what's left being X means nothing changed, so nil.
    /// ponytail: aligns words at X's edges only; a reply that also rewords a neighbour pastes that neighbour twice.
    /// Diff the reply against the selection if that shows up.
    static func spliceChange(_ reply: String, utterance: String, selection: String, shortReplies: Bool = true) -> String? {
        guard let said = changeParts(utterance) else { return reply }
        // #188: a Y spelled out ("to K A F K A", "all caps S Q L") is the word, cased as `spelledWord` cases it, in
        // place of X whatever the reply did with it.
        if let word = bareSpelling(said.y), let spliced = replacingWord(said.x, with: word, in: selection) { return spliced }
        // A change-shaped reply is an echo if its X is the utterance's, or it's mostly the utterance's words (reworded).
        let echo = changeParts(reply).map { r in
            let words = SpeechMetrics.words(reply)
            let (heard, shown) = (Set(SpeechMetrics.words(utterance)), Set(SpeechMetrics.words(selection)))
            return r.x.caseInsensitiveCompare(said.x) == .orderedSame
                || words.count(where: heard.contains) > words.count(where: shown.contains)
        } ?? false
        let x = said.x
        guard echo || shortReplies && SpeechMetrics.words(reply).count < SpeechMetrics.words(selection).count - SpeechMetrics.words(x).count
        else { return reply }
        var y = echo ? said.y : trimmedSpan(reply)
        if !echo, let mid = droppingContext(of: x, from: y, selection: selection) {
            if SpeechMetrics.words(mid) == SpeechMetrics.words(x) { return nil }
            y = trimmedSpan(mid)
        }
        return y.isEmpty ? nil : replacingWord(x, with: y, in: selection)
    }

    /// #222: `reply` without its leading words that are the selection's just before X and its trailing words that are
    /// the selection's just after X (the X giving the most); nil when it shares no such word.
    static func droppingContext(of x: String, from reply: String, selection: String) -> String? {
        let ns = reply as NSString
        let spans = wordToken.matches(in: reply, range: NSRange(location: 0, length: ns.length)).map(\.range)
            .filter { !SpeechMetrics.words(ns.substring(with: $0)).isEmpty }
        let r = spans.map { SpeechMetrics.words(ns.substring(with: $0)).joined() }
        let (s, xw) = (SpeechMetrics.words(selection), SpeechMetrics.words(x))
        let k = xw.count
        guard k > 0, s.count >= k else { return nil }
        let best = (0...s.count - k).filter { s[$0..<$0 + k].elementsEqual(xw) }.map { i in
            let p = (0...min(i, r.count)).last { r.prefix($0).elementsEqual(s[(i - $0)..<i]) }!
            let q = (0...min(s.count - i - k, r.count - p)).last { r.suffix($0).elementsEqual(s[(i + k)..<(i + k + $0)]) }!
            return (p, q)
        }.max { $0.0 + $0.1 < $1.0 + $1.1 }
        guard let (p, q) = best, p + q > 0 else { return nil }
        guard p + q < r.count else { return "" }
        return ns.substring(with: NSRange(location: spans[p].location, length: NSMaxRange(spans[r.count - q - 1]) - spans[p].location))
    }

    private static let wordToken = try! NSRegularExpression(pattern: #"[\p{L}\p{M}\p{N}'’]+"#)

    /// #163: the reply is the whole selection plus a near-copy of it (E4B Clean "changing" a word the selection lacks
    /// by appending an edited second copy). In words, any case: the selection's words appear in order, and of the
    /// rest over 70% are the selection's and they hold over 70% of its distinct words. "Add a sentence …" passes: a
    /// new sentence shares few words. Selections under 4 words never count.
    static func doublesSelection(_ reply: String, selection: String) -> Bool {
        let (sel, out) = (SpeechMetrics.words(selection), SpeechMetrics.words(reply))
        guard sel.count >= 4, out.count > sel.count,
              let i = (0...out.count - sel.count).first(where: { out[$0..<$0 + sel.count].elementsEqual(sel) })
        else { return false }
        let rest = out[..<i] + out[(i + sel.count)...]
        let (shown, left) = (Set(sel), Set(rest))
        return 10 * rest.count(where: shown.contains) > 7 * rest.count && 10 * shown.count(where: left.contains) > 7 * shown.count
    }

    /// #188: the reply is the instruction itself, word for word ("Remove roughly" over a passage), so the edit
    /// wasn't done. Only for an utterance that `readsAsInstruction` whose first word (the edit verb, or
    /// "please") the selection lacks and that names a word of 4+ letters the selection has: new text that opens
    /// with an edit verb names nothing there, and a re-dictation of the selection has its first word. An edit verb on
    /// "this", "that" or "it" ("Rewrite this as a haiku") names the selection itself, so it needs no such word.
    /// ponytail: a word match; an echo reworded or with a word added passes. Score similarity if history shows those.
    static func echoesInstruction(_ reply: String, utterance: String, selection: String) -> Bool {
        let said = SpeechMetrics.words(utterance), shown = Set(SpeechMetrics.words(selection))
        guard SpeechMetrics.words(reply) == said, let first = said.first, !shown.contains(first),
              readsAsInstruction(utterance) else { return false }
        return said.dropFirst().contains { $0.count > 3 && shown.contains($0) }
            || editsSelection.firstMatch(in: utterance, range: NSRange(location: 0, length: (utterance as NSString).length)) != nil
    }

    /// An utterance that opens with a verb for rewriting text, on the selection as a whole. Not "add", "put", "make",
    /// "move" or "cut": "Put it in the fridge" is as likely new text. Or up to 5 words opening with "change", "replace"
    /// or "swap": a "change X to Y" whose "to" wasn't heard. Short new text like that is turned down too; "literally"
    /// before it puts it in.
    private static let editsSelection = try! NSRegularExpression(
        pattern: #"^\s*(?:(?:please|can\s+you|could\s+you|would\s+you|just|now|okay|ok)[\s,]+)*"#
            + #"(?:fix|correct|change|replace|swap|rewrite|rephrase|reword|shorten|lengthen|expand|summari[sz]e|translate"#
            + #"|capitali[sz]e|uppercase|lowercase|bulleti[sz]e|format|turn|convert)\s+(?:this|that|it|these|those|them)\b"#
            + #"|^\s*(?:change|replace|swap)\s+(?!of\b)\S+(?:\s+\S+){0,3}\s*$"#,
        options: .caseInsensitive)

    /// Drops pure hesitation sounds (um, uh, er, erm, hmm). Context-dependent fillers
    /// ("like", "basically", "you know") are left to the LLM, since they can be real words.
    public static func stripHesitations(_ s: String) -> String {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        var out = hesitation.stringByReplacingMatches(
            in: trimmed, range: NSRange(location: 0, length: (trimmed as NSString).length), withTemplate: "")
        out = out.replacingOccurrences(of: #"\s+([,.!?…])"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ",;:-–—")))
        if trimmed.first?.isUppercase == true, let f = out.first { out = f.uppercased() + out.dropFirst() }
        return out
    }

    /// An edit's transcript without hesitations, except one that stands where the word to change does: "change er to the"
    /// is "a", heard as a sound. Dropped, it would leave "change to the", which the model takes as a rewrite.
    /// Numbers are `numbersAsWritten`, and "Tam to T H O M" over a text with "Tam" is a change without its "change": the
    /// model would put the word in place of the whole text.
    static func editSaid(_ s: String, selection: String) -> String {
        let said = numbersAsWritten(stripHesitations(s.replacingOccurrences(of: #"\b((?:change|replace|swap)d?\s+)(?:er|uh|ah|eh)(?=\s+(?:to|with|into|for)\s)"#, with: "$1a",
                                                options: [.regularExpression, .caseInsensitive])), selection: selection)
        guard changeParts(said) == nil, let to = said.range(of: " to ", options: .caseInsensitive), bareSpelling(trimmedSpan(String(said[to.upperBound...]))) != nil,
              case let x = droppingPointer(String(said[..<to.lowerBound])), SpeechMetrics.words(x).count <= 3,
              occurrences(of: x, in: selection) > 0 || EditOffer.sounds(like: x, in: selection) else { return said }
        return "change " + said
    }

    /// Whether a reply to "change X to Y" changed more of the selection than X: for each X there, over as many words as X
    /// or Y has, plus one unless both are one word. Not when X or Y is about style ("change tone to formal"), or nothing
    /// there sounds like X, which then describes something ("change the ending to a question", "change passive to active").
    static func rewritesRest(_ reply: String, utterance: String, selection: String) -> Bool {
        let there = { (x: String) in occurrences(of: x, in: selection) }
        guard let (x, y) = changeParts(utterance, allIsAWord: there("all") > 0), isPlainWords(y),
              (x + " " + y).range(of: #"\b(?:"# + styleWords + #")\b"#, options: [.regularExpression, .caseInsensitive]) == nil,
              there(x) > 0 || EditOffer.sounds(like: droppingPointer(x), in: selection) else { return false }
        let (old, new) = (SpeechMetrics.words(selection), SpeechMetrics.words(reply))
        let most = max(SpeechMetrics.words(x).count, SpeechMetrics.words(y).count)
        return max(old.count, new.count) - SpeechMetrics.align(old, new).matched.count > max(there(x), 1) * (most == 1 ? 1 : most + 1)
    }

    /// Shift held while dictating (#131): the transcript as heard (boosted, nothing else), spaced like a dictation; a
    /// selection is replaced by it. No prepass, model, casing fix or learning (`asHeard`).
    public static func asHeard(_ r: Request) -> PipelineResult {
        guard !isBlank(r.transcript) else { return PipelineResult(outcome: .nothing) }
        let selected = !(r.selection ?? "").isEmpty
        var res = PipelineResult(outcome: selected ? .replaceSelection(r.transcript, label: "Raw")
                                 : .insert(leadingSpace(r.context) + r.transcript, label: "Raw"))
        res.asHeard = true
        return res
    }

    /// The snippet `r`'s whole transcript triggers, inserted as `asHeard` inserts but labelled "Snippet" (#239).
    static func snippet(_ r: Request, _ snippets: [Snippet]) -> PipelineResult? {
        guard let s = Snippet.match(r.transcript, in: snippets), !s.text.allSatisfy(\.isWhitespace) else { return nil }
        var res = PipelineResult(outcome: (r.selection ?? "").isEmpty ? .insert(leadingSpace(r.context) + s.text, label: "Snippet")
                                 : .replaceSelection(s.text, label: "Snippet"))
        res.asHeard = true
        return res
    }

    static func isBlank(_ s: String) -> Bool {
        s.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)).isEmpty
    }

    /// True when most of `output`'s words (and at least 3) weren't said but are on screen:
    /// the model echoed `<screen>` instead of cleaning the transcript (#29). A word at least 0.7 `similarity` to a run
    /// of 1–3 said words, joined, is a misheard term the model fixed ("core vanta" → "Korvanta", #143), not an echo.
    static func echoesContext(_ output: String, transcript: String, context: String) -> Bool {
        func words(_ s: String) -> [Substring] { s.lowercased().split { !$0.isLetter && !$0.isNumber } }
        func echo(_ n: Int) -> Bool { n >= 3 && n * 2 > out.count }
        let heard = words(transcript), said = Set(heard), shown = Set(words(context)), out = words(output)
        let unsaid = out.filter { !said.contains($0) && shown.contains($0) }
        guard echo(unsaid.count) else { return false }
        // `similarity` ≥ 0.7 unrolled, as in `termShortlist`: the raw strings or their skeletons within 30% edits,
        // each run's computed once. Edit distance is at least the length difference, so a pair whose lengths are
        // further apart than 7 : 10 is skipped.
        func key(_ s: String) -> [[Character]] { [Array(s), Array(skeleton(s))] }
        let runs = Set(heard.indices.flatMap { i in (i + 1...min(i + 3, heard.count)).map { heard[i..<$0].joined() } }).map(key)
        let fixes = Set(unsaid).filter { w in
            let k = key(String(w))
            return runs.contains { r in
                zip(k, r).contains { a, b in
                    let n = max(a.count, b.count)
                    return n > 0 && 10 * min(a.count, b.count) >= 7 * n && 10 * levenshtein(a, b) <= 3 * n
                }
            }
        }
        return echo(unsaid.count { !fixes.contains($0) })
    }

    /// Words a faithful cleanup may drop: function words, fillers and self-correction markers.
    private static let droppable: Set<String> = [
        "the", "and", "but", "for", "that", "this", "those", "these", "was", "were", "are", "had", "have", "has",
        "with", "from", "our", "your", "you", "they", "them", "she", "his", "her", "its", "can", "will", "would",
        "should", "could", "about", "into", "than", "then", "there", "what", "also", "just", "like", "basically",
        "know", "mean", "really", "okay", "well", "sorry", "actually", "instead", "rather", "scratch", "wait", "thing", "kind", "sort", "it's"]

    /// Cancellation cues the e4b prompt names. "forget that/it/the" only opens its own unit (#148): after the start, a
    /// . ! ? , ; : or newline, or a lead-in "actually"/"wait"/"no", like `spokenCancel`'s command. "I always forget the
    /// door code" and "don't forget the …" are dictation.
    static let cancelCue = try! NSRegularExpression(
        pattern: #"\b(?:scratch that|never ?mind)\b|(?:^|[.!?,;:\n]|\b(?:actually|wait|no))[ \t]*[,;:]?[ \t]*forget (?:that|it|the)\b"#,
        options: .caseInsensitive)

    /// Self-correction cues the v7 training data's prepass knew (#106; its `correctedSmall` step went in #190).
    /// `dropsContent` adds the training data's "I meant", "or rather" and "correction" (#150).
    static let correctionCues = #"actually|no|wait|sorry|i mean|make (?:that|it)"#
    nonisolated(unsafe) private static let correctionCue =
        try! Regex(#"(?i)\b(?:"# + correctionCues + #"|i meant|(?:or )?rather|correction)\b"#)
    /// A spoken list cue, as `Prompts` names it ("bullet", "bullet point"): rightly removed (#150).
    nonisolated(unsafe) private static let listCue = /(?i)\bbullet(?: point)?\b/

    /// True when the cleanup lost at least 3 content words and over 40% of them (#47, #137): the model kept
    /// only part of the dictation, e.g. its last sentence. Self-corrections and fillers lose 1–3: 2 never count, and 3
    /// count only past 40%, so "X no Y" with a 3-word X needs 8 content words to pass. Fitted on the invented
    /// training/fidelity_pairs.jsonl (#137); 35% catches more there but rejects that 3-of-8 self-correction.
    /// A word counts as kept if it appears anywhere in the output, so "fluid audio" → "FluidAudio" survives, and a
    /// number word counts as kept if the output has a digit ("nineteen ninety nine" → 1999). The correction markers
    /// ("actually", "instead", …) are `droppable`, so "X no Y instead" loses only X.
    /// ponytail: any digit keeps every number word; a reply that drops one number and keeps another passes on them.
    /// ponytail: a dropped sentence under 40% of a long dictation passes; tighten if that shows up in history.
    /// #102: a spoken cancellation drops what it cancels, so only what follows the last cue must stay.
    /// #150: a list cue isn't content, nor is a self-correction cue, and the up to 3 content words before one, in its
    /// sentence, are what it replaced, when a word of that sentence before them was kept.
    /// ponytail: those 3 are excused whether or not they were the replaced words; a longer correction needs the 40%.
    static func dropsContent(_ output: String, transcript: String) -> Bool {
        let ns = transcript as NSString
        let said = cancelCue.matches(in: transcript, range: NSRange(location: 0, length: ns.length)).last
            .map { ns.substring(from: NSMaxRange($0.range)) } ?? transcript
        let words = contentWords, kept = keptWords(in: output)
        let parts = said.replacing(listCue, with: " ").split(separator: correctionCue, omittingEmptySubsequences: false)
        var content = 0, lost = 0
        for (i, part) in parts.enumerated() {
            var w = words(part)
            content += w.count
            let sentence = i < parts.count - 1 ? words(part.split(separator: /[.!?\n]/, omittingEmptySubsequences: false).last!) : []
            let n = min(3, sentence.count - 1)
            if n > 0, sentence.dropLast(n).contains(where: kept) { w.removeLast(n) }
            lost += w.count { !kept($0) }
        }
        return lost >= 3 && Double(lost) > 0.4 * Double(content)
    }

    /// `s`'s words that `dropsContent` and `dropsCorrection` count: 3+ letters, lowercased, not `droppable`.
    private static func contentWords(_ s: Substring) -> [Substring] {
        s.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "'" }.filter { $0.count >= 3 && !droppable.contains(String($0)) }
    }

    /// Whether a content word counts as kept in `output`: anywhere in its letters and digits, so "fluid audio" →
    /// "FluidAudio" keeps both, or as a number word when it has a digit ("nineteen ninety nine" → 1999).
    private static func keptWords(in output: String) -> (Substring) -> Bool {
        let out = output.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "'" }
        let digits = out.contains(where: \.isNumber)
        return { out.contains($0) || digits && isNumberWord($0) }
    }

    /// True when the reply has none of the content words said after the last correction cue (#173): the model cut
    /// the dictation off at the cue and kept what the speaker corrected away ("Send an email to Tom, no, make that
    /// Mike" → "Send an email to Tom."). What follows the last cue is the speaker's final version, so a cleanup keeps
    /// it, and a cue word used as content ("it actually works") is followed by kept words too. Nothing after the cue
    /// (a tag "…, no?") or only short and filler words: never holds. Numbers count at any length ("12, no, make that
    /// 18"). `dropsContent` misses this when the fix is under 3 words.
    /// A spoken cancel at or after that cue is `dropsContent`'s: what follows "forget the" or "never mind that" can be
    /// what it cancels ("actually forget the blanket"), and `dropsContent` already counts only the words after it.
    /// ponytail: only a reply cut off at the cue; one that swaps back mid-sentence and keeps the rest ("Ask Lena, I
    /// mean Marcus, to review the slides" → "Ask Lena to review the slides.") passes. Add an aligned check if replay shows it.
    static func dropsCorrection(_ output: String, transcript: String) -> Bool {
        guard let cue = transcript.matches(of: correctionCue).last else { return false }
        let ns = transcript as NSString
        if let cancel = cancelCue.matches(in: transcript, range: NSRange(location: 0, length: ns.length)).last,
           NSMaxRange(cancel.range) > NSRange(cue.range, in: transcript).location { return false }
        let after = transcript[cue.range.upperBound...]
        let words = contentWords(after) + after.split { !$0.isNumber }.filter { $0.count < 3 }
        return !words.isEmpty && !words.contains(where: keptWords(in: output))
    }

    /// True when the cleanup lost a protected span (#61): the words of each ( … ), “ … ” or " … " in the
    /// transcript must appear in the output together and in order, ignoring case, punctuation and quote
    /// style. Also true when the output has fewer line breaks than the transcript ("new line", #48).
    static func dropsProtected(_ output: String, transcript: String) -> Bool {
        func words(_ s: some StringProtocol) -> String {
            " " + s.lowercased().replacing("’", with: "'").split { !$0.isLetter && !$0.isNumber && $0 != "'" }
                .map { $0.trimmingCharacters(in: ["'"]) }.filter { !$0.isEmpty }.joined(separator: " ") + " "
        }
        let out = words(output)
        if output.filter({ $0 == "\n" }).count < transcript.filter({ $0 == "\n" }).count { return true }
        return transcript.matches(of: /\(([^()]*)\)|“([^“”]*)”|"([^"]*)"/).contains { m in
            let span = words(m.1 ?? m.2 ?? m.3 ?? "")
            return span != "  " && !out.contains(span)
        }
    }

    /// Puts back marks the pre-pass made that the model changed (#75), before the fidelity guards:
    /// - straight quotes around a “ … ” span's words become curly again, and a , or . the model moved inside
    ///   goes back out (`"replace this with,"` → `“replace this with”,`);
    /// - a line break the model flattened goes back (`restoreBreaks`).
    /// - a list marker the model added to a single item goes (#77: v3 adds `- ` to some to-do-like sentences), unless the
    ///   transcript is a list: it says "bullet" or "first … second", has a line break, or starts with a marker.
    static func restoreMarks(_ output: String, transcript: String) -> String {
        func words(_ s: some StringProtocol) -> [String] { SpeechMetrics.words(String(s)) }
        var out = output
        if out.split(separator: "\n").filter({ $0.firstMatch(of: listMarker) != nil }).count == 1, let m = out.firstMatch(of: listMarker),
           !transcript.contains("\n"), transcript.firstMatch(of: listMarker) == nil,
           transcript.firstMatch(of: /(?i)\bbullet|\bfirst\b[\s\S]*\bsecond\b/) == nil {
            out.removeSubrange(m.range)
        }
        for m in transcript.matches(of: /“([^“”]*)”/) {
            let span = words(m.1)
            guard !span.isEmpty, let q = out.matches(of: /"([^"]*)"/).first(where: { words($0.1) == span }) else { continue }
            let inner = String(q.1).replacing(/[,.]+$/, with: "")
            out.replaceSubrange(q.range, with: "“\(inner)”" + q.1.dropFirst(inner.count))
        }
        return restoreBreaks(out, transcript: transcript)
    }

    /// A cue word opening the transcript, after any hesitation.
    nonisolated(unsafe) static let openingCue = /^\W*(?:(?:u+m+|u+h+)\b\W*)?(no|sorry|wait|actually)\b/.ignoresCase()

    /// Openers that start the transcript, with the marks between them: "so", "and", "but", "well", "okay", or an
    /// interjection followed by , . ! or ? ("great news" is no opener). Or a first word "like" with no mark or um/uh
    /// after it (#208: "like the blue one"); with a pause after it, or after another opener, it is filler.
    /// ponytail: a filler "like" said without a pause goes back too; training rows fix that if it shows up.
    nonisolated(unsafe) static let opener =
        /^(?:\W*like\b(?!\h*[,.!?]|\W*(?:u+m+|u+h+)\b)|(?:\W*(?:(?:so|and|but|well|okay|ok)\b|(?:oh|oops|great|yeah|yes|alright|anyway|by the way)(?=\h*[,.!?]))[,.!?]*)+)/.ignoresCase()

    /// `s` with its first word lowercased, unless it is "I" or an "I'" contraction, has more capitals (an acronym), or
    /// `text` capitalizes it mid-sentence (a name).
    static func lowercasingFirstWord(_ s: Substring, unlessNamedIn text: String) -> String {
        let word = s.prefix(while: { $0.isLetter || "'’".contains($0) })
        func named() -> Bool {
            text.ranges(of: word).contains { r in
                let before = text[..<r.lowerBound]
                guard text[r.upperBound...].first?.isLetter != true, before.last?.isLetter != true,
                      let p = before.last(where: { !$0.isWhitespace }) else { return false }
                return !".!?\n".contains(p)
            }
        }
        let keep = word.isEmpty || word == "I" || word.hasPrefix("I'") || word.hasPrefix("I’")
            || word.dropFirst().contains(where: \.isUppercase) || named()
        return keep ? String(s) : s.prefix(1).lowercased() + s.dropFirst()
    }

    /// #230: `s` replacing `selection`, its first letter in the selection's case: after a lowercase selection, its first
    /// word lowercased as `lowercasingFirstWord` allows (names checked in `names`); after a capital the selection's own
    /// first word would lose there (a sentence start, not "I", an acronym or a name), capitalized. As is otherwise.
    static func matchingCase(_ s: String, of selection: String, names: String) -> String {
        let sel = selection.drop(while: \.isWhitespace)
        guard let first = sel.first, first.isLetter else { return s }
        if first.isLowercase { return lowercasingFirstWord(s[...], unlessNamedIn: names) }
        return lowercasingFirstWord(sel, unlessNamedIn: names) == sel ? s : s.prefix(1).uppercased() + s.dropFirst()
    }

    /// `s` replacing `selection`, with a final period only if the selection has one: the recognizer ends even one word with
    /// a period. "?" and "!" stay, on either side. As is when `s` doesn't end in the last word `said`: then the model wrote
    /// the ending, maybe for a "period" said aloud. Nor is the period of "a.m." touched.
    static func matchingEndMark(_ s: String, of selection: String, said: String, adds: Bool = true) -> String {
        let last = { (s: String) in String(s.split(whereSeparator: \.isWhitespace).last ?? "") }
        guard let word = SpeechMetrics.words(s).last, word == SpeechMetrics.words(said).last else { return s }
        let was = selection.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'”’)]")))
        if s.hasSuffix("."), !s.hasSuffix(".."), !last(s).dropLast().contains("."), was.last.map({ !".!?…".contains($0) }) ?? false {
            return String(s.dropLast())
        }
        if adds, was.hasSuffix("."), !was.hasSuffix(".."), !last(was).dropLast().contains("."), selection.hasSuffix("."),
           s.last?.isLetter == true || s.last?.isNumber == true { return s + "." }
        return s
    }

    /// `s` with the spaces and line breaks around `selection`, so that it doesn't run into the text next to it.
    static func matchingEdges(_ s: String, of selection: String) -> String {
        guard selection.contains(where: { !$0.isWhitespace }) else { return s }
        let end = selection.reversed().prefix(while: \.isWhitespace).reversed()
        return String(selection.prefix(while: \.isWhitespace)) + s.trimmingCharacters(in: .whitespacesAndNewlines) + String(end)
    }

    /// `- `, `* `, `• `, `– ` or `1. ` / `1) ` at the start of a line.
    nonisolated(unsafe) static let listMarker = /^\h*(?:[-*•–]|\d{1,2}[.)])\h+/

    /// Removes reasoning blocks and echoed tags from a model reply, then undoes `Prompts.attr`'s escaping (#145).
    static func stripChatter(_ s: String) -> String {
        unescape(think.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: "")
            .trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The inverse of `Prompts.attr` (#145): the prompt shows "R&D" as "R&amp;D", and the model can copy that.
    /// &amp; goes last, so "&amp;lt;" stays a literal "&lt;".
    static func unescape(_ s: String) -> String {
        s.replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&amp;", with: "&")
    }

    /// A space before inserted text when the cursor follows a non-space, non-opening character.
    static func leadingSpace(_ c: ScreenSnapshot) -> String {
        let ns = c.text as NSString  // AX offsets are UTF-16
        guard let at = c.cursorOffset, at > 0, at <= ns.length else { return "" }
        return leadingSpace(after: Character(ns.substring(with: NSRange(location: at - 1, length: 1))))
    }

    /// A space unless `prev` is missing, whitespace, or an opening bracket/quote.
    static func leadingSpace(after prev: Character?) -> String {
        guard let prev else { return "" }
        return prev.isWhitespace || "([{\"'“‘".contains(prev) ? "" : " "
    }

    /// `s` as inserted at the cursor (#140): `leadingSpace`; its first word lowercased after a letter or comma (spaces
    /// aside, not mid-word), as `lowercasingFirstWord` allows, names checked in `transcript` and on screen; and a space after it
    /// when the field goes on with a letter or digit. Nothing without a cursor; no trailing space without the field's length.
    /// ponytail: a name said only at the start and not on screen is lowercased; check vocabulary terms if that shows up.
    static func fitToCursor(_ s: String, _ c: ScreenSnapshot, transcript: String) -> String {
        let ns = c.text as NSString  // AX offsets are UTF-16
        guard !c.cursorUnsure, let at = c.cursorOffset, at >= 0, at <= ns.length else { return s }
        let before = ns.substring(to: at), next = ns.substring(from: at).first
        let prev = before.last { !$0.isWhitespace || $0.isNewline }
        // A cursor inside a word ("re|ception") isn't a sentence going on.
        let midWord = before.last?.isLetter == true && next?.isLetter == true
        var out = !midWord && prev.map { $0.isLetter || $0 == "," } == true
            ? lowercasingFirstWord(s[...], unlessNamedIn: transcript + "\n" + c.text) : s
        if let end = c.fieldLength, at < min(end, ns.length), let next, next.isLetter || next.isNumber,
           out.last?.isWhitespace == false {
            out += " "
        }
        return leadingSpace(c) + out
    }
}
