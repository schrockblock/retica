import Testing

// One world at a time in a process (lib F-4, ruling S38).
//
// Every job of every `MessagingWorld`, and every proof-of-work search in the process, runs on ONE main
// serial queue (WorldQuiet.swift), and a world's `quiet()` waits for 16 idle turns of it. Worlds that
// run side by side therefore take turns on that queue: each one's wall time grows with its neighbours,
// and the per-world determinism guards (`WorldDeterminismTests`) do not cover how two worlds'
// jobs interleave. A plain `swift test` of the package ran every world suite at once and was red with
// about 30 tests over their time limit that each pass alone.
//
// `.worldExclusive` on a suite runs each of its test cases holding one process-wide gate, so no two
// world cases run at once, whichever suites they are in, and the cases of one parameterized test take
// turns too. Tests without the trait still run beside a world. Apply it to every suite that builds a
// `MessagingWorld`. The interface transition matrix (`InterfaceTransitionsFrom*`,
// `InterfaceTransitionsChangeNetwork*`) does not carry it: it runs one process per suite with
// `Scripts/transition-matrix/run.sh`, `WORKERS` cases at once, the configuration its CELL lines were
// measured repeatable in (two runs, 0 lines differ); `WORKERS=1` runs it one world at a time.

/// Holds `WorldGate.shared` around each test case of the suite it is applied to (see the header).
struct WorldExclusive: SuiteTrait, TestTrait, TestScoping {
    /// The process's gate; a test of the trait passes its own.
    var gate: WorldGate = .shared
    /// The longest a case may run once it holds the gate, in real time. It replaces a suite's
    /// `.timeLimit`, which Swift Testing applies OUTSIDE this scope, so it would count the wait at the
    /// gate: in a plain `swift test` the 5-minute suites ran out of time queueing behind other worlds
    /// (measured). On running out the case is cancelled and an Issue recorded, as `.timeLimit` does.
    var limit: Duration? = nil
    var isRecursive: Bool { true }

    func provideScope(for test: Test, testCase: Test.Case?,
                      performing function: @Sendable () async throws -> Void) async throws {
        guard testCase != nil else { try await function(); return }
        await gate.acquire()
        do {
            // The task group below awaits every child before it returns, so the body never
            // outlives this call.
            try await withoutActuallyEscaping(function) { try await run($0) }
        } catch {
            await gate.release()
            throw error
        }
        await gate.release()
    }

    private func run(_ function: @Sendable @escaping () async throws -> Void) async throws {
        guard let limit else { try await function(); return }
        let finished = try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask { try await function(); return true }
            group.addTask { try await Task.sleep(for: limit); return false }
            let first = try await group.next() ?? true
            group.cancelAll()
            return first
        }
        if !finished {
            Issue.record("Time limit was exceeded: \(limit), counted from when the case held the world gate (WorldExclusive)")
        }
    }
}

extension Trait where Self == WorldExclusive {
    /// One world at a time in the process (`WorldExclusive`).
    static var worldExclusive: Self { WorldExclusive() }
    /// One world at a time, each case limited to `minutes` once it runs (see `WorldExclusive.limit`).
    static func worldExclusive(minutes: Int) -> Self { WorldExclusive(limit: .seconds(minutes * 60)) }
}

/// A FIFO async mutex: one holder; the others wait in the order they asked.
actor WorldGate {
    static let shared = WorldGate()
    private var held = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    /// The most holders ever seen at once (1 unless the gate is broken), for `WorldExclusiveTests`.
    private(set) var inside = 0
    private(set) var mostInside = 0
    var isHeld: Bool { held }

    func acquire() async {
        if held {
            await withCheckedContinuation { waiting.append($0) }
        } else {
            held = true
        }
        inside += 1
        mostInside = max(mostInside, inside)
    }

    func release() {
        inside -= 1
        if waiting.isEmpty {
            held = false
        } else {
            waiting.removeFirst().resume()
        }
    }
}
