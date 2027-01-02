import Foundation

/// One stage or rule a request reached (#182): its `Pipeline.rules` name, whether it changed or decided anything,
/// its own seconds when timed, and a short code (never text). The opt-in history stores these; the replay counts them.
public struct StageRecord: Codable, Equatable, Sendable {
    public var name: String
    public var fired: Bool
    public var seconds: Double?
    public var note: String?

    public init(_ name: String, fired: Bool, seconds: Double? = nil, note: String? = nil) {
        (self.name, self.fired, self.seconds, self.note) = (name, fired, seconds, note)
    }

    /// Timing aside: two runs of one request are equal (`LivePreview.reusable`'s result against a fresh run).
    public static func == (a: StageRecord, b: StageRecord) -> Bool { (a.name, a.fired, a.note) == (b.name, b.fired, b.note) }
}

/// A named stage or rule of the pipeline (#182), in run order within its stage. `docs/guards.md` describes them.
public struct Rule: Equatable, Sendable {
    public enum Stage: String, Sendable { case hear, understand, gate, clean, check, fit, edit }
    /// command: executes a spoken command. normalise: rewrites the transcript. term: matches names and terms.
    /// repair / reject: fixes or refuses a model reply. gate: skips or bounds a stage. model: a model call.
    /// parse: reads an edit utterance or reply. fit: fits the text to where it goes. hygiene: bounds what the model sees.
    public enum Kind: String, Sendable { case command, normalise, term, repair, reject, gate, model, parse, fit, hygiene }
    public var name: String
    public var stage: Stage
    public var kind: Kind
    public var issues: [Int]

    init(_ name: String, _ stage: Stage, _ kind: Kind, _ issues: Int...) { (self.name, self.stage, self.kind, self.issues) = (name, stage, kind, issues) }
}

extension Pipeline {
    /// Every stage and rule from audio to inserted text, in order (#182). `guardNames` are the ones `--guards` turns off.
    public static let rules: [Rule] = [
        Rule("silence", .hear, .gate, 167),
        Rule("boostFilter", .hear, .term, 130, 138, 142),
        Rule("applyBoosts", .hear, .term, 70, 99, 132, 144, 169),
        Rule("splitFused", .hear, .term, 30),
        Rule("bestOfPick", .hear, .model, 164, 172),
        Rule("editPick", .hear, .parse),
        Rule("stripHesitations", .understand, .normalise, 135),
        Rule("recaseTerms", .understand, .term, 71, 75, 121, 138, 146),
        Rule("soundAlikeTerms", .understand, .term, 75),
        Rule("commandCue", .understand, .parse, 182),
        Rule("spokenFormatting", .understand, .command, 48, 69),
        Rule("spokenMarks", .understand, .command, 182),
        Rule("spokenCancel", .understand, .command, 98, 85),
        Rule("spokenNumbers", .understand, .normalise, 59, 125, 136),
        Rule("correctedUnit", .understand, .command, 182),
        Rule("commandTags", .understand, .parse, 182),
        Rule("spokenInstructions", .understand, .model),
        Rule("lexicon", .understand, .term, 206),
        Rule("verbatim", .gate, .gate, 96),
        Rule("skipGate", .gate, .gate, 75, 120, 122),
        Rule("shortScreen", .gate, .hygiene, 116, 143),
        Rule("cleanup", .clean, .model, 3, 31, 100),
        Rule("stripChatter", .check, .repair, 145),
        Rule("restoreMarks", .check, .repair, 75, 77),
        Rule("openingCue", .check, .repair, 105),
        Rule("opener", .check, .repair, 171),
        Rule("restoreSpoken", .check, .repair, 190),
        Rule("empty", .check, .reject),
        Rule("echoesContext", .check, .reject, 29, 116, 143),
        Rule("length", .check, .reject, 100),
        Rule("dropsContent", .check, .reject, 47, 102, 137, 148, 150),
        Rule("dropsCorrection", .check, .reject, 173),
        Rule("dropsProtected", .check, .reject, 61),
        Rule("swapsScreenTerm", .check, .reject, 190),
        Rule("fidelityProbe", .check, .model, 75),
        Rule("format", .fit, .fit, 170),
        Rule("fitToCursor", .fit, .fit, 140),
        Rule("literally", .edit, .parse),
        Rule("editSteps", .edit, .model),
        Rule("changeAsSpelled", .edit, .parse, 234),
        Rule("spelledWord", .edit, .parse, 50, 159, 211),
        Rule("replaceWith", .edit, .parse, 53, 157),
        Rule("changeToMarks", .edit, .parse),
        Rule("changeAsSaid", .edit, .parse, 233),
        Rule("changeBySound", .edit, .parse, 176, 218),
        Rule("homophone", .edit, .reject),
        Rule("removeByStep", .edit, .model),
        Rule("editModel", .edit, .model, 54, 145),
        Rule("asksToInsert", .edit, .parse),
        Rule("blankReplacement", .edit, .reject),
        Rule("spliceChange", .edit, .repair, 155, 188),
        Rule("keepsEveryX", .edit, .reject, 233),
        Rule("doublesSelection", .edit, .reject, 163),
        Rule("echoesInstruction", .edit, .reject, 188),
        Rule("keepsSpelling", .edit, .reject),
        Rule("rewritesRest", .edit, .reject),
        Rule("partSaidAgain", .edit, .reject),
        Rule("bareReplace", .edit, .repair, 185),
        Rule("insertDedupe", .edit, .repair),
        Rule("nearest", .edit, .parse),
        Rule("offer", .edit, .parse),
        Rule("others", .edit, .parse),
        Rule("editCheck", .edit, .model),
    ]
}
