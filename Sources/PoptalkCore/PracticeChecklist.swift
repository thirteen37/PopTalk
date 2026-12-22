/// A gesture tried in the setup window's practice field (#243).
public enum PracticeStep: String, CaseIterable, Sendable {
    case dictate, undo, editSelection, editLast, raw
}

/// What has been tried in the practice field, ticked from the outcomes PopTalk applied there.
public struct PracticeChecklist: Equatable, Sendable {
    public private(set) var done: Set<PracticeStep> = []

    public init() {}

    public var isComplete: Bool { done.count == PracticeStep.allCases.count }

    public mutating func record(_ step: PracticeStep) { done.insert(step) }

    /// An outcome applied in the field: a dictation, an edit of the selection, either one raw (⇧). Raw over a selection
    /// replaces it as heard: raw, not a voice edit.
    public mutating func applied(_ outcome: Outcome, asHeard: Bool) {
        switch outcome {
        case .insert: record(.dictate); if asHeard { record(.raw) }
        case .replaceSelection: record(asHeard ? .raw : .editSelection)
        case .insertBefore, .insertAfter: record(.editSelection)
        case .nothing, .error: break
        }
    }
}
