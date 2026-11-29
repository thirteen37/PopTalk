import Foundation
import Testing
@testable import PoptalkMLX

// #75: a decision (which unloads the LoRA adapter) never overlaps a token loop on the same model. Fake generations
// only: a task that sleeps until cancelled stands in for the token loop.

private actor Events {
    var all: [String] = []
    func add(_ e: String) { all.append(e) }
}

private struct Boom: Error {}

@Suite(.timeLimit(.minutes(1)))
struct GenerationGateTests {
    @Test func exclusiveCancelsSpeculative() async {
        let gate = GenerationGate(), events = Events()
        let generation = Task { try? await Task.sleep(for: .seconds(30)) }
        let id = await gate.begin(speculative: true) { generation.cancel() }
        let finished = Task {
            await generation.value
            await events.add("end")
            await gate.end(id)
        }
        await gate.exclusive { await events.add("body") }
        await finished.value
        #expect(generation.isCancelled)
        #expect(await events.all == ["end", "body"])
    }

    @Test func exclusiveWaitsForNonSpeculative() async throws {
        let gate = GenerationGate(), events = Events()
        let cancelled = LateCancel()
        let id = await gate.begin(speculative: false) { cancelled.cancel() }
        let decision = Task { await gate.exclusive { await events.add("body") } }
        try await Task.sleep(for: .milliseconds(50))
        await events.add("end")
        await gate.end(id)
        await decision.value
        #expect(!cancelled.cancelled)
        #expect(await events.all == ["end", "body"])
    }

    @Test func beginWaitsDuringExclusive() async {
        let gate = GenerationGate(), events = Events()
        let begun = await gate.exclusive {
            let t = Task {
                let id = await gate.begin(speculative: false) {}
                await events.add("begun")
                await gate.end(id)
            }
            try? await Task.sleep(for: .milliseconds(50))
            await events.add("body done")
            return t
        }
        await begun.value
        #expect(await events.all == ["body done", "begun"])
    }

    @Test func exclusiveReleasesOnThrow() async {
        let gate = GenerationGate()
        await #expect(throws: Boom.self) { try await gate.exclusive { throw Boom() } }
        let id = await gate.begin(speculative: false) {}
        await gate.end(id)
        #expect(await gate.exclusive { 1 } == 1)
    }

    // A cancel that arrives before `complete`'s generation task exists lands on it once set.
    @Test func lateCancelLandsOnTheTaskSetAfter() async {
        let c = LateCancel()
        c.cancel()
        let t = Task { _ = try? await Task.sleep(for: .seconds(30)) }
        c.set(t)
        await t.value
        #expect(t.isCancelled && c.cancelled)
    }
}
