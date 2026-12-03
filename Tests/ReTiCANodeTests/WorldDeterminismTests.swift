import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode

/// The world runs the same way every time (Task 11e, review F-1, rule 7 of docs/testing-philosophy.md:
/// until a run repeats, a difference between two matrix runs is evidence of nothing).
///
/// The cell is the one whose result varied before: `meshCore→lan take asleepUnregistered 2000` was
/// stored at 21-32 s over 8 runs and collected direct in 4 and propagated in the other 4, because a
/// step ended after four idle passes 300 µs apart in real time and bob's LAN interface came up
/// before or after his sync by chance. Run several times in one process, it must carry the same
/// frames at the same virtual times and print the same CELL lines every time. Identities are random
/// in each run, as in every world; only sizes, times, senders and receivers are compared. Within one
/// instant the frames are compared as a set: the order in which a node writes to several peers at
/// one instant follows production's own Dictionary order, which the world leaves to vary (S25; a
/// Dictionary's order differs between two instances even in one process).
///
/// The two four-run repeats of the sensitive cell (about 60 s each) are comprehensive
/// (docs/comprehensive-tests.md); the main run keeps the quiet's tripwires, which take a second.
/// The stamp-search step check builds a world with two messengers and is comprehensive too, by the
/// user's decision of 2026-12-03.
@MainActor
@Suite(.serialized, .worldExclusive) struct WorldDeterminismTests {
    static let sensitive = "meshCore→lan take asleepUnregistered 2000"
    static let runs = 4

    /// `record` with the lines of each instant sorted (a CELL line is an instant of its own).
    static func normalized(_ record: [String]) -> [String] {
        var out: [String] = []
        var group: [String] = []
        var instant: Substring?
        func flush() {
            out += group.sorted()
            group = []
        }
        for line in record {
            let time = line.hasPrefix("CELL") ? nil : line.split(separator: " ").first
            if time == nil || time != instant { flush() }
            instant = time
            group.append(line)
            if time == nil { flush() }
        }
        flush()
        return out
    }

    static func sensitiveCell() throws -> TransitionCell {
        try #require(TransitionMatrix.media.flatMap { TransitionMatrix.cells(first: $0) }
            .first { $0.testDescription == Self.sensitive })
    }

    /// The sensitive cell's record (`normalized`), run once.
    static func record(_ cell: TransitionCell) async -> [String] {
        let sink = LockIsolated<[String]>([])
        await WorldRecording.$sink.withValue(sink) {
            await TransitionScenario.run(cell)
        }
        return normalized(sink.value)
    }

    /// Expect `records` all equal to the first, naming the first line that differs.
    static func expectSame(_ records: [[String]], _ label: (Int) -> String) {
        let first = records[0]
        #expect(first.contains { $0.hasPrefix("CELL \(Self.sensitive) stored") }, "the cell ran to its stored check")
        #expect(first.contains { $0.hasPrefix("CELL \(Self.sensitive) collected") }, "the cell ran to its collected check")
        #expect(first.count > 100, "the world recorded what it carried: \(first.count) lines")
        for (index, record) in records.enumerated().dropFirst() {
            let differs = zip(first, record).enumerated().first { $0.element.0 != $0.element.1 }?.offset
                ?? (first.count == record.count ? nil : min(first.count, record.count))
            #expect(differs == nil, """
                \(label(index)) differs from \(label(0)) at line \(differs.map(String.init) ?? "-") of \(first.count): \
                \(differs.map { $0 < first.count ? first[$0] : "(end)" } ?? "") / \(differs.map { $0 < record.count ? record[$0] : "(end)" } ?? "")
                """)
        }
        let cells = records.map { $0.filter { $0.hasPrefix("CELL") } }
        #expect(Set(cells.map { $0.joined(separator: "\n") }).count == 1, "CELL lines per run: \(cells)")
    }

    @Test(.comprehensive, .tags(.comprehensive)) func theCellThatVariedRunsTheSameWayEveryTime() async throws {
        let cell = try Self.sensitiveCell()
        var records: [[String]] = []
        for _ in 0..<Self.runs { records.append(await Self.record(cell)) }
        Self.expectSame(records) { "run \($0 + 1)" }
    }

    /// Repeating is not being complete: under one serial order a quiet that cuts work short cuts it
    /// the same way every run, so the test above passes even at `idleTurns = 1` (review F-1). A
    /// quiet eight times as long would let cut work land in its own instant, so the record would
    /// differ. The same cell, at `idleTurns` and at 8 × `idleTurns`, must carry the same frames at
    /// the same times and print the same CELL lines.
    ///
    /// And the guard for a chain that jumps past the window (WorldQuiet.swift, guard (b), review
    /// R-1): a chain cut by the base quiet is measured from a later window, so the tripwire can
    /// read it as 4. In the long run it acts within one window and is measured in full, so the
    /// long run's `longestUnseen` must stay below half of the BASE count.
    @Test(.comprehensive, .tags(.comprehensive)) func aLongerQuietChangesNothing() async throws {
        let cell = try Self.sensitiveCell()
        let counts = [WorldActivity.idleTurns, 8 * WorldActivity.idleTurns]
        var records: [[String]] = []
        var longest: [Int] = []
        for turns in counts {
            let sink = LockIsolated(0)
            records.append(await WorldActivity.$turns.withValue(turns) {
                await WorldActivity.$longestSink.withValue(sink) { await Self.record(cell) }
            })
            longest.append(sink.value)
        }
        Self.expectSame(records) { "the run at \(counts[$0]) idle turns" }
        #expect(longest[1] > 0, "the long run's worlds reported at shutDown: \(longest)")
        #expect(longest[1] * 2 < WorldActivity.idleTurns, """
            in the run at \(counts[1]) idle turns a chain stayed unseen for \(longest[1]) turns, half of \
            the base \(WorldActivity.idleTurns) or more: the base quiet cuts it (longest per run: \(longest))
            """)
    }

    /// The tripwire of guard (a) (WorldQuiet.swift) fires: a chain that yields 10 times unseen and
    /// then acts is seen by a quiet of 16 turns, and is half of it or more.
    @Test func aChainUnseenForHalfTheQuietIsReported() async {
        let world = MessagingWorld()
        let activity = world.activity
        Task { @MainActor in
            for _ in 0..<10 { await Task.yield() }
            activity.note()
        }
        await activity.quiet()
        #expect(activity.longestUnseen >= 8 && activity.longestUnseen < WorldActivity.turns,
                "the chain's unseen turns: \(activity.longestUnseen) of \(WorldActivity.turns)")
        withKnownIssue("the tripwire's own Issue") {
            activity.reportLongChain()
        }
        await world.shutDown()
    }

    /// Guard F-2 (WorldQuiet.swift, item 1): a TestStore made while the main serial executor was off
    /// puts "off" back when it is released. Released in the middle of a quiet, the next turn must
    /// find it off, turn it back on and record an Issue. The store is released at the end of turn 3
    /// (`afterTurn`), so no other job runs between the release and the next turn's check; a world in
    /// another test cannot see the executor off. The quiet is pinned to 16 turns so that this guard
    /// depends on the per-turn check alone, not on `idleTurns`.
    @Test func aStoreReleasedMidQuietIsCaught() async {
        let world = MessagingWorld()
        let box = StoreBox()
        uncheckedUseMainSerialExecutor = false
        box.store = TestStore(initialState: 0) { Reduce<Int, Bool> { _, _ in .none } }
        #expect(uncheckedUseMainSerialExecutor, "a TestStore turns it on when it is made")
        world.activity.afterTurn.setValue { turn in
            if turn == 3 { box.store = nil }
        }
        await withKnownIssue("the F-2 Issue") {
            await WorldActivity.$turns.withValue(16) { await world.activity.quiet() }
        }
        world.activity.afterTurn.setValue(nil)
        #expect(box.store == nil, "the store was released mid-quiet")
        #expect(uncheckedUseMainSerialExecutor, "the quiet turned the main serial executor back on")
        MainSerial.keep()
        await world.shutDown()
    }

    /// A stamp search runs in real time, for as long as it takes; a step must not end while one
    /// runs. Here each of alice's searches takes at least 300 ms of real time (a real search at
    /// cost 8 after a 300 ms wait, so its length does not depend on luck). On the shared segment a
    /// stamped message is sent, proved and confirmed with no virtual time passing, so the settle
    /// after each send must see it confirmed.
    @Test(.comprehensive, .tags(.comprehensive)) func aStepDoesNotEndWhileAStampSearchRuns() async {
        let world = MessagingWorld()
        let live = LXMFStampGenerator.liveValue
        world.stampGenerator = LXMFStampGenerator(
            deliveryStamp: { id, cost in
                try? await Task.sleep(for: .milliseconds(300))
                return await live.deliveryStamp(id, cost)
            },
            propagationPack: live.propagationPack, peeringKey: live.peeringKey)
        let alice = world.messenger("alice")
        let bob = world.messenger("bob") { state in
            state.deliveryStampCost = 8
            state.enforceDeliveryStamps = true
        }
        await world.bringOnline(alice, bob)
        for n in 1...3 {
            let start = world.elapsed
            let sent = await alice.send("stamped \(n)", to: bob)
            await world.settle()
            #expect(alice.outcomes(of: sent) == [.confirmed(sent)], "message \(n) confirmed within the step it was sent in")
            #expect(world.elapsed == start, "no virtual time passed")
        }
        #expect(bob.inbox.map(\.content) == ["stamped 1", "stamped 2", "stamped 3"])
        await world.shutDown()
    }
}

/// Holds a store so a turn hook can release it (`aStoreReleasedMidQuietIsCaught`).
@MainActor
final class StoreBox: Sendable {
    var store: TestStoreOf<Reduce<Int, Bool>>?
}
