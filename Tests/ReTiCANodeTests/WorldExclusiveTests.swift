import Testing
import Foundation
import ConcurrencyExtras

// `.worldExclusive` holds its gate around every test case (WorldExclusive.swift). Checked on a gate
// of the test's own, so the check does not wait behind the process's worlds:
//  - the trait's scope holds the gate while the case runs, and releases it after, also when the
//    case throws;
//  - while the gate is held, a second holder waits until it is released.

private struct Thrown: Error {}

@Suite struct WorldExclusiveTests {
    @Test func theTraitHoldsTheGateWhileTheCaseRunsAndReleasesItAfter() async throws {
        let gate = WorldGate()
        let trait = WorldExclusive(gate: gate)
        let test = try #require(Test.current)
        let testCase = try #require(Test.Case.current)
        let heldInside = LockIsolated<Bool?>(nil)
        try await trait.provideScope(for: test, testCase: testCase) {
            let held = await gate.isHeld
            heldInside.setValue(held)
        }
        #expect(heldInside.value == true, "the gate is held while the case runs")
        #expect(await gate.isHeld == false, "and released after it")
        await #expect(throws: Thrown.self) {
            try await trait.provideScope(for: test, testCase: testCase) { throw Thrown() }
        }
        #expect(await gate.isHeld == false, "released after a case that throws")
    }

    /// N-2: a case that hangs inside the gate is reported by name once it is `margin` past its limit,
    /// and the gate is released, so the next case runs and passes while the hung one is still running.
    @Test(.timeLimit(.minutes(1))) func aCaseHungInsideTheGateIsReportedByNameAndTheNextCaseRuns() async throws {
        let gate = WorldGate()
        let trait = WorldExclusive(gate: gate, limit: .milliseconds(100), margin: .milliseconds(100))
        let test = try #require(Test.current)
        let testCase = try #require(Test.Case.current)
        let hold = LockIsolated<CheckedContinuation<Void, Never>?>(nil)
        let named = LockIsolated(false)
        let hung = Task {
            try await withKnownIssue("the hung case's time limit and the gate report are expected") {
                try await trait.provideScope(for: test, testCase: testCase) {
                    // Hangs, ignoring cancellation (a checked continuation is not cancellable), until
                    // the test lets it go.
                    await withCheckedContinuation { hold.setValue($0) }
                }
            } matching: { issue in
                let text = issue.comments.map(\.rawValue).joined()
                if text.contains("held the world gate"), text.contains(test.name) { named.setValue(true) }
                return true
            }
        }
        // The hung case holds the gate first.
        while hold.value == nil { await Task.yield() }
        let ranNext = LockIsolated(false)
        try await trait.provideScope(for: test, testCase: testCase) { ranNext.setValue(true) }
        #expect(ranNext.value, "the next case ran while the hung one still held its scope")
        #expect(named.value, "the hung case was reported by name")
        hold.withValue { $0?.resume(); $0 = nil }
        try await hung.value
        let held = await gate.isHeld
        #expect(held == false)
    }

    @Test func aSecondHolderWaitsUntilTheFirstReleases() async {
        let gate = WorldGate()
        await gate.acquire()
        let entered = LockIsolated(false)
        let second = Task {
            await gate.acquire()
            entered.setValue(true)
            await gate.release()
        }
        for _ in 0..<200 { await Task.yield() }
        #expect(entered.value == false, "the second holder waits while the gate is held")
        await gate.release()
        await second.value
        #expect(entered.value == true, "and enters once it is released")
        #expect(await gate.mostInside == 1)
    }
}
