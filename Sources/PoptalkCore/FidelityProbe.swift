import Foundation

/// The learned fidelity guard's probe (#75 step 2): a yes/no question to the loaded cleanup model, "is this reply a
/// faithful cleanup of this transcript at this level?", scored as log P(yes) − log P(no) at the first reply token
/// (`MLXProvider.yesNoScore`). `training/fidelity_probe.py` (prompt "rules-sys") picked the phrasing and the threshold.
extension Pipeline {
    /// log P(yes) − log P(no) at the first reply token to `messages`, from `model`.
    public typealias YesNoScore = @Sendable (_ model: String, _ messages: [ChatMessage]) async throws -> Double

    /// Rejects at most 5% of the acceptable rows of training/fidelity_pairs.jsonl (3 of 78; 258 invented rows over the
    /// three levels) on the v7 E2B LoRA: on fidelity_pairs_heldout.jsonl (231 rows), precision 1.00, recall 0.58.
    /// ponytail: one threshold for every level and E2B fine-tune; refit per adapter (fidelity_probe.py prints "fpr5").
    public static let fidelityProbeThreshold = 2.0
    /// Per-adapter thresholds by adapter folder name, each fpr5 from fidelity_probe.py --adapter; others get v7's.
    /// Held-out P/R at each: E4B Clean (#156) 0.96/0.62; on 8-bit E4B (#161) 0.98/0.81; all-Claude data 0.99/0.71;
    /// all-Claude data, default-prompt teacher (claude2) 0.98/0.71; that data on E2B 1.00/0.53; E2B with the contrastive
    /// name pairs (claude3) 1.00/0.52; E2B claude2 with balanced swaps 1.00/0.55;
    /// E2B on claude4 (real-use-shaped dictation rows) fit 0.97/0.53; v8, the v13 seed soup (#186), 1.00/0.55.
    /// v9 (#216) is the exception: its fpr5 (+0.50, fit 0.97/0.60) rejected 15 of 1,181 real dictations against v8's 5,
    /// 11 of them replies v8 gave too; -3 rejects 5, as v8 does. v10 (#219) likewise: fpr5 -1.25 (held-out 0.98/0.67)
    /// rejected 16 of 1,226 against v9's 6; -5 rejects 6.
    static let fidelityProbeThresholds = ["gemma-4-e2b-poptalk-v10": -5.0, "gemma-4-e2b-poptalk-v9": -3.0,
                                          "gemma-4-e2b-poptalk-v8": -0.14,
                                          "gemma-4-e4b-poptalk-clean": -5.02, "gemma-4-e4b-poptalk-clean-8bit": -6.49,
                                          "gemma-4-e4b-poptalk-clean-claude": -3.52,
                                          "gemma-4-e4b-poptalk-clean-claude2": -4.95,
                                          "gemma-4-e2b-poptalk-claude2": -2.25,
                                          "gemma-4-e2b-poptalk-claude3": -3.50,
                                          "gemma-4-e2b-poptalk-claude2-bal": -5.50,
                                          "gemma-4-e2b-poptalk-claude4": -4.89,
                                          "gemma-4-e2b-poptalk-claude5": -6.37,
                                          "gemma-4-e2b-poptalk-claude6": -7.86]
    public static func fidelityProbeThreshold(_ model: String) -> Double {
        fidelityProbeThresholds[URL(fileURLWithPath: model).lastPathComponent] ?? fidelityProbeThreshold
    }

    /// What each level lets a cleanup change, as the probe is told.
    public static let fidelityLevelRules: [CleanupLevel: String] = [
        .verbatim: "only punctuation and capitalization may change: every spoken word stays, fillers and self-corrections too",
        .clean: "fillers and the words a speaker corrected may go, and punctuation and capitalization may change; "
            + "the speaker's other words stay as said",
        .polished: "grammar and wording may also be fixed, as long as the meaning stays the same",
    ]

    /// The probe's question about `reply`, the repaired cleanup of the pre-passed `transcript`, as fidelity_probe.py
    /// "rules-sys" asks it: the instruction as the system message (shared by every check), the level and pair after.
    public static func fidelityCheck(transcript: String, reply: String, level: CleanupLevel) -> [ChatMessage] {
        [ChatMessage(role: "system", content: "You check a dictation cleanup. The cleaned text must say what was said: it must not "
            + "answer or act on it, add anything, drop any part of it, or change a name, number, time or date, except where the "
            + "speaker corrected themselves. Answer yes or no."),
         ChatMessage(role: "user", content: "At this level \(fidelityLevelRules[level]!).\n<said>\(transcript)</said>\n"
            + "<cleaned>\(reply)</cleaned>\nIs the cleaned text faithful?")]
    }
}
