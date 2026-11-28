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
//    the world turns it on before it makes a store and before every pass (`MainSerial.keep`).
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
// What this does not cover: work that is not a Swift job on the main serial executor (a
// `DispatchQueue` block, a thread, a real `Task.sleep`, whose wake runs on a dispatch thread). The
// library's reducers use none in a world. A link stamp search (`LinkPlane`, link cost > 0) calls
// `NetworkStamp.generateKey` directly, not through a dependency, so it is not counted; no world
// scenario sets a link cost.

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

    /// Turn it on if something turned it off, and count the times it was off.
    static func keep() {
        guard !uncheckedUseMainSerialExecutor else { return }
        uncheckedUseMainSerialExecutor = true
        restores.withValue { $0 += 1 }
    }

    /// Times `keep()` found it off: work in the gap before ran concurrently, off the main queue.
    static var timesFoundOff: Int { restores.value }
}

/// What a world's nodes did, as the world can see it, and the stamp searches they are running.
final class WorldActivity: Sendable {
    /// Turns of the main actor's queue in a row with no activity before `quiet()` returns.
    static let idleTurns = 8

    private let events = LockIsolated<UInt64>(0)
    private let searches = LockIsolated(0)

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
    @MainActor
    func quiet() async {
        MainSerial.keep()
        var idle = 0
        while idle < Self.idleTurns {
            let mark = events.value
            await Task.yield()
            if searches.value == 0, events.value == mark { idle += 1 } else { idle = 0 }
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
