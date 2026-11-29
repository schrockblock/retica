import Testing
import Foundation
import ComposableArchitecture
import ReTiCA
@testable import ReTiCANode
@testable import ReTiCATransport

// MARK: - A step ends on quiet, not on a pause in real time
//
// `MessagingWorld.settle` ends a virtual step only when nothing the world started for this instant
// is still going (Task 11e, review F-1). Before, a step ended after four idle passes 300 µs apart
// in REAL time, and work still in flight then ran after the clock had moved on: the 23
// `meshCore→lan` stored cells varied from run to run.
//
// Three things make that true, and each was needed (each was measured missing):
//
// 1. One thread, one queue. Every job of every node runs on the main serial executor
//    (`uncheckedUseMainSerialExecutor`: global-executor jobs go to the main actor's queue), so the
//    world's own passes and the nodes' work take turns in one FIFO order, and how fast the machine
//    is cannot change that order. `TestStore` turns it on, but each store puts back the setting it
//    found when it is released, and a store made while it was off turns it off again mid-run; so
//    the world turns it on before it makes a store, and `quiet()` checks it on every turn
//    (`MainSerial.keep`). A turn that finds it off restarts the idle count (the turns before it
//    may have run work off the main queue, so they show nothing) and records an Issue, so a
//    non-serial window is loud in every process, not only on matrix WALL lines. Once the first
//    world is made the setting stays on for the rest of the process: nothing turns it back off
//    except a store made before that world, when it is released.
//
// 2. Quiet is judged by what the world sees, never by elapsed real time. `WorldActivity.quiet()`
//    yields its turn on the main actor's queue (each yield lets every job queued before it run)
//    until `WorldActivity.idleTurns` turns in a row pass in which no node of the world reduced an
//    action, called a driver, or started or ended a sleep on the world clock, and no stamp search
//    of the world is running. A chain of work that does none of these for that many turns would be
//    cut, the same way on every run. TCA's own chains between two such events are a turn or two
//    (an effect's start, its `send`).
//
// 3. Work done in real time is waited for. A stamp search (LXMF delivery or propagation stamp,
//    peering key, path request or destination stamp) runs through the world's wrapper of its
//    generator (`Wiring.apply`), which counts it while it runs; `quiet()` does not return while one
//    is running. So a search takes no virtual time and ends inside the instant it began. Before,
//    it ended at whatever virtual time the clock had reached (measured: 691.4 s in one run, 692.0 s
//    in another, for a search begun at 691.0 s), and that alone flipped the cell's outcome.
//
// And the clock moves from one pending deadline to the next (`WorldClock.advance`), with quiet at
// each, so what one deadline's sleepers start ends before the clock reaches the next one.
//
// Repeatability alone does not show that the quiet is complete. Under the one serial FIFO order,
// any fixed turn count repeats exactly, including a count that cuts work short: the determinism
// test `theCellThatVariedRunsTheSameWayEveryTime` passed even at `idleTurns = 1` (review of
// fe4386c, F-1). Two guards stand for completeness:
// (a) `WorldActivity` keeps the longest chain that stayed unseen for some turns and then acted
//     again (`longestUnseen`), and `MessagingWorld.shutDown` records an Issue when it reaches
//     `idleTurns / 2` (`reportLongChain`). Measured: 4 turns at most (review of fe4386c at 8
//     turns; the whole matrix at 16; the sensitive cell at 16 and at 128); `idleTurns` is 16, so
//     the Issue is at 8. `aChainUnseenForHalfTheQuietIsReported` shows the tripwire fires.
//     Its limit: (a) measures only a chain that acts within the window it started in. A chain
//     longer than one window is cut, and is measured again from the start of the window in
//     which it finally acts, or not at all. Probe (review of fe4386c..7193460, R-1): a 20-turn
//     chain reads as 4, today's normal value, and an 80-turn chain as 0. So (a) catches a chain
//     that grows by a few turns at a time, not one that jumps past the window.
// (b) `aLongerQuietChangesNothing` runs the sensitive cell at `idleTurns` and at 8 × `idleTurns`.
//     It requires identical records, and in the long run it requires `longestUnseen` below half
//     of `idleTurns`, the base count, not the long one. A chain from 8 up to 127 turns acts
//     within the 128-turn window, so it is measured there in full and fails this check, whether
//     or not cutting it changes what is carried. That makes (b) the guard for a jump past the
//     window, on this cell. The record comparison alone is weaker: at `idleTurns = 1` the
//     records at 1 and 8 turns were still identical (`settle` re-runs its pass until nothing is
//     carried, so cut work usually lands in the next pass of the same instant).
//     Neither guard sees a chain of 128 turns or more, or a long chain in a path this cell does
//     not take.
//
// What this does not cover:
// - Two worlds in one process. They share the one main serial queue, so each one's wall time and
//   the interleaving of their jobs depend on the other; repeatability is measured for a world alone
//   on the queue. Suites that build worlds carry `.worldExclusive` (WorldExclusive.swift), so a
//   plain `swift test` runs one world at a time; the matrix runs `WORKERS` per process (run.sh).
// - Work that is not a Swift job on the main serial executor (a `DispatchQueue` block, a thread, a
//   real `Task.sleep`, whose wake runs on a dispatch thread). The library's reducers use none in a
//   world.
// - Two stamp searches call their generator directly, not through a dependency, so the world does
//   not count them: a link stamp search (`LinkPlane.swift:464`, `NetworkStamp.generateKey`, link
//   cost > 0) and a propagation node's peering key (`PNNode.swift:300`,
//   `LXStamper.generatePeeringKey`). No world scenario sets a link cost, and no world uses PNNode.
// - No timer fires during a stamp search. A search takes no virtual time in a world, so a cancel
//   or re-stamp during the search, a path expiring, a retry or a link timeout can never land
//   mid-search. On a device a search at production cost takes seconds and timers run meanwhile.
//   The held-generator unit tests (`LXMFStampQueueTests` and others) cover that, not the worlds.
// - Ordering races between tasks. Every job runs in one serial FIFO order, so a race that depends
//   on which of two tasks runs first cannot happen in a world: for example the TCA
//   `cancelInFlight` registration race, where an older effect cancels a newer one because its
//   cancel id registers when its task starts. Under FIFO the older effect always registers first.
// - `quiet()` has no bound: a stamp search that never ends hangs the suite. A real-time watchdog
//   (`WorldActivity.watchdog`, 120 s of wall time for a single `quiet()`) records an Issue so the
//   hang is named, but it never ends the step, so the order of work is the same with or without
//   it. Why 120 s: a single `quiet()` is a few thousand main-queue turns at most, and a whole
//   matrix cell, hundreds of quiets, takes seconds of wall time even under load 380; the slowest
//   wait a world starts on purpose is the 300 ms search in `aStepDoesNotEndWhileAStampSearchRuns`.
//   120 s is far above any of that and below the point where a hung run is mistaken for a slow
//   one.

/// Where a run's record goes (`WorldDeterminismTests`): bound around a run, every world made inside
/// it records what it carries (`MessagingWorld.trace`), and every matrix CELL line (`cellLine`).
enum WorldRecording {
    @TaskLocal static var sink: LockIsolated<[String]>?
}

/// Print a matrix CELL line, and record it while a recording is on (`WorldRecording`).
func cellLine(_ line: String) {
    print(line)
    WorldRecording.sink?.withValue { $0.append(line) }
}

/// Keeps the main serial executor on (see the top of this file).
enum MainSerial {
    private static let restores = LockIsolated(0)

    /// Turn it on if something turned it off, and count the times it was off. True if it was off.
    @discardableResult
    static func keep() -> Bool {
        guard !uncheckedUseMainSerialExecutor else { return false }
        uncheckedUseMainSerialExecutor = true
        restores.withValue { $0 += 1 }
        return true
    }

    /// Times `keep()` found it off: work in the gap before ran concurrently, off the main queue.
    static var timesFoundOff: Int { restores.value }
}

/// What a world's nodes did, as the world can see it, and the stamp searches they are running.
final class WorldActivity: Sendable {
    /// Turns of the main actor's queue in a row with no activity before `quiet()` returns.
    static let idleTurns = 16
    /// The count in force: `idleTurns`, or what a test binds around a run (`aLongerQuietChangesNothing`).
    @TaskLocal static var turns = idleTurns
    /// Wall time one `quiet()` may take before it records an Issue (the header says why). It never
    /// ends the step.
    static let watchdog: Duration = .seconds(120)

    private let events = LockIsolated<UInt64>(0)
    private let searches = LockIsolated(0)
    private let longest = LockIsolated(0)
    private let reported = LockIsolated(false)
    /// Test seam: called at the end of each turn of `quiet()` with the turn's number (from 1),
    /// before the next turn checks anything (`aStoreReleasedMidQuietIsCaught`).
    let afterTurn = LockIsolated<(@MainActor @Sendable (Int) -> Void)?>(nil)

    /// The longest chain of work this world's `quiet()` saw stay unseen for some turns and then act
    /// again: how close a chain came to being cut.
    var longestUnseen: Int { longest.value }

    /// Where a run's worlds report `longestUnseen` at `shutDown` (the most over them), while a test
    /// binds one (`aLongerQuietChangesNothing`).
    @TaskLocal static var longestSink: LockIsolated<Int>?

    /// Record an Issue, once, if a chain stayed unseen for half the quiet or more: a chain a few
    /// awaits longer would be cut, the same way on every run (the header's guard (a)). Also reports
    /// `longestUnseen` to `longestSink`.
    func reportLongChain() {
        let chain = longest.value, turns = Self.turns
        Self.longestSink?.withValue { $0 = max($0, chain) }
        guard chain * 2 >= turns, chain > 0 else { return }
        let first = reported.withValue { done -> Bool in
            defer { done = true }
            return !done
        }
        guard first else { return }
        Issue.record("""
            WorldActivity: a chain of work stayed unseen for \(chain) turns and then acted again; a quiet waits \
            \(turns), so it is within \(turns - chain) turns of being cut. Raise idleTurns or make the chain \
            visible (WorldQuiet.swift).
            """)
    }

    /// Something happened: an action, a driver call, a sleep begun or ended.
    func note() { events.withValue { $0 &+= 1 } }

    /// Every activity noted so far.
    var count: UInt64 { events.value }

    /// Run a stamp search, counted while it runs.
    func searching<T>(_ search: () async -> T) async -> T {
        searches.withValue { $0 += 1 }
        note()
        let result = await search()
        searches.withValue { $0 -= 1 }
        note()
        return result
    }

    /// Returns once no stamp search is running and `idleTurns` turns of the main actor's queue in a
    /// row have passed with nothing noted.
    /// Every turn checks the main serial executor first (`MainSerial.keep`): found off, the idle
    /// count restarts and an Issue is recorded. Past `watchdog` of wall time it records an Issue,
    /// once, and goes on waiting.
    @MainActor
    func quiet() async {
        let turns = Self.turns
        let started = ContinuousClock.now
        var watched = false
        var idle = 0
        var turn = 0
        while idle < turns {
            if MainSerial.keep() {
                Issue.record("""
                    MainSerial: the main serial executor was off during a world's quiet (a TestStore made before \
                    the world was released?); work in the turns before ran off the main queue, so the idle count \
                    restarts (WorldQuiet.swift).
                    """)
                idle = 0
            }
            let mark = events.value
            await Task.yield()
            if searches.value == 0, events.value == mark {
                idle += 1
            } else {
                if idle > 0, events.value != mark {
                    let chain = idle
                    longest.withValue { $0 = max($0, chain) }
                }
                idle = 0
            }
            if !watched, ContinuousClock.now - started > Self.watchdog {
                watched = true
                Issue.record("""
                    WorldActivity: one quiet() has run \(Self.watchdog) of wall time (searches running: \
                    \(searches.value)); a stamp search that never ends? The step goes on waiting.
                    """)
            }
            turn += 1
            if let hook = afterTurn.value { hook(turn) }
        }
    }

    /// The node's stamp searches through `activity` (see `searching`).
    static func counting(_ generator: LXMFStampGenerator, _ activity: WorldActivity) -> LXMFStampGenerator {
        LXMFStampGenerator(
            deliveryStamp: { id, cost in await activity.searching { await generator.deliveryStamp(id, cost) } },
            propagationPack: { message, recipient, ratchet, timestamp, cost in
                await activity.searching { await generator.propagationPack(message, recipient, ratchet, timestamp, cost) }
            },
            peeringKey: { id, cost in await activity.searching { await generator.peeringKey(id, cost) } })
    }

    static func counting(_ generator: PathRequestStampGenerator, _ activity: WorldActivity) -> PathRequestStampGenerator {
        PathRequestStampGenerator { material, cost in await activity.searching { await generator.generate(material, cost) } }
    }

    static func counting(_ generator: DestinationStampGenerator, _ activity: WorldActivity) -> DestinationStampGenerator {
        DestinationStampGenerator { material, cost in await activity.searching { await generator.generate(material, cost) } }
    }
}

// MARK: - A clock that knows who sleeps on it

/// The world's clock as the nodes see it: the world's `TestClock`, with every pending sleep's
/// deadline on record, so the world can move time from one deadline to the next and let all that
/// woke at one instant finish (`WorldActivity.quiet()`) before time moves on (`advance(to:)`).
/// `TestClock.advance` alone wakes the sleepers one after the other with a fixed number of yields
/// between them, so work started at an earlier deadline could still be running when the clock
/// had reached a later one. A sleep begun or ended is activity.
struct WorldClock: Clock {
    typealias Instant = TestClock<Duration>.Instant
    typealias Duration = Swift.Duration

    let base: TestClock<Duration>
    let activity: WorldActivity
    private let pending = LockIsolated<(next: Int, deadlines: [Int: Instant])>((0, [:]))

    init(base: TestClock<Duration>, activity: WorldActivity) {
        self.base = base
        self.activity = activity
    }

    var now: Instant { base.now }
    var minimumResolution: Duration { base.minimumResolution }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        let id = pending.withValue { pending -> Int in
            pending.next += 1
            pending.deadlines[pending.next] = deadline
            return pending.next
        }
        activity.note()
        defer {
            _ = pending.withValue { $0.deadlines.removeValue(forKey: id) }
            activity.note()
        }
        try await base.sleep(until: deadline, tolerance: tolerance)
    }

    /// The earliest deadline any task is sleeping until.
    var earliestDeadline: Instant? { pending.value.deadlines.values.min() }

    /// Move time to `target`, one pending deadline at a time: at each, the sleepers due wake and
    /// everything they start runs to quiet before time moves on.
    @MainActor
    func advance(to target: Instant) async {
        var wakes = 0
        while let next = earliestDeadline, next <= target {
            await base.advance(to: next)
            await activity.quiet()
            wakes += 1
            if wakes > 100_000 {
                Issue.record("WorldClock: over 100 000 wakes before \(target); a timer re-arms at no delay?")
                break
            }
        }
        await base.advance(to: target)
        await activity.quiet()
    }

    @MainActor
    func advance(by duration: Duration) async { await advance(to: base.now.advanced(by: duration)) }
}
