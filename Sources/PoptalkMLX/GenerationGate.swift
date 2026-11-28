import Foundation

/// One per loaded model (#75): a decision unloads the LoRA adapter for a moment, so it must never overlap a token loop
/// on the same model. `complete`'s loop runs in its own task, outside `container.perform`'s serialisation, so it
/// registers here; `exclusive` cancels speculative registrants (live previews), waits out the rest, and holds new ones
/// until its body is done. `prefill` and `yesNoScore` don't register: all their model work runs synchronously inside
/// one `container.perform`, already serialised with a body that changes the adapter inside one `perform` too.
actor GenerationGate {
    private var running: [UUID: (speculative: Bool, cancel: @Sendable () -> Void)] = [:]
    private var held = false
    /// `exclusive` callers waiting for `running` to empty; `begin` and `exclusive` callers waiting for `held` to clear.
    private var idle: [CheckedContinuation<Void, Never>] = [], open: [CheckedContinuation<Void, Never>] = []

    /// Waits while an `exclusive` body runs. `cancel` stops the registrant's generation; called only if `speculative`.
    // ponytail: the wait ignores task cancellation; a decision is short, so a timed-out caller waits it out.
    func begin(speculative: Bool, cancel: @Sendable @escaping () -> Void) async -> UUID {
        while held { await withCheckedContinuation { open.append($0) } }
        let id = UUID()
        running[id] = (speculative, cancel)
        return id
    }

    func end(_ id: UUID) {
        running[id] = nil
        if running.isEmpty { resume(&idle) }
    }

    /// Runs `body` with no generation in flight and none starting, one `exclusive` at a time.
    func exclusive<T: Sendable>(_ body: @Sendable () async throws -> T) async rethrows -> T {
        while held { await withCheckedContinuation { open.append($0) } }
        held = true
        defer { held = false; resume(&open) }
        if running.values.contains(where: { !$0.speculative }) { MLXProvider.timing.info("decider waited for generation") }
        for r in running.values where r.speculative { r.cancel() }
        while !running.isEmpty { await withCheckedContinuation { idle.append($0) } }
        return try await body()
    }

    private func resume(_ waiters: inout [CheckedContinuation<Void, Never>]) {
        let w = waiters
        waiters = []
        for c in w { c.resume() }
    }
}

/// Cancels a task that may not exist yet: `complete` registers before `container.perform` builds its generation task,
/// so a cancel in between lands when `set` hands the task over.
final class LateCancel: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?, _cancelled = false
    var cancelled: Bool { lock.withLock { _cancelled } }

    func cancel() { lock.withLock { _cancelled = true; return task }?.cancel() }
    func set(_ t: Task<Void, Never>) { if lock.withLock({ task = t; return _cancelled }) { t.cancel() } }
}
