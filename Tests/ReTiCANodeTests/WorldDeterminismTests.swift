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
@MainActor
@Suite(.serialized) struct WorldDeterminismTests {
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

    @Test func theCellThatVariedRunsTheSameWayEveryTime() async throws {
        let cell = try #require(TransitionMatrix.media.flatMap { TransitionMatrix.cells(first: $0) }
            .first { $0.testDescription == Self.sensitive })
        var records: [[String]] = []
        for _ in 0..<Self.runs {
            let sink = LockIsolated<[String]>([])
            await WorldRecording.$sink.withValue(sink) {
                await TransitionScenario.run(cell)
            }
            records.append(Self.normalized(sink.value))
        }
        let first = records[0]
        #expect(first.contains { $0.hasPrefix("CELL \(Self.sensitive) stored") }, "the cell ran to its stored check")
        #expect(first.contains { $0.hasPrefix("CELL \(Self.sensitive) collected") }, "the cell ran to its collected check")
        #expect(first.count > 100, "the world recorded what it carried: \(first.count) lines")
        for (index, record) in records.enumerated().dropFirst() {
            let differs = zip(first, record).enumerated().first { $0.element.0 != $0.element.1 }?.offset
                ?? (first.count == record.count ? nil : min(first.count, record.count))
            #expect(differs == nil, """
                run \(index + 1) differs from run 1 at line \(differs.map(String.init) ?? "-") of \(first.count): \
                \(differs.map { $0 < first.count ? first[$0] : "(end)" } ?? "") / \(differs.map { $0 < record.count ? record[$0] : "(end)" } ?? "")
                """)
        }
        let cells = records.map { $0.filter { $0.hasPrefix("CELL") } }
        #expect(Set(cells.map { $0.joined(separator: "\n") }).count == 1, "CELL lines per run: \(cells)")
    }

    /// A stamp search runs in real time, for as long as it takes; a step must not end while one
    /// runs. Here each of alice's searches takes at least 300 ms of real time (a real search at
    /// cost 8 after a 300 ms wait, so its length does not depend on luck). On the shared segment a
    /// stamped message is sent, proved and confirmed with no virtual time passing, so the settle
    /// after each send must see it confirmed.
    @Test func aStepDoesNotEndWhileAStampSearchRuns() async {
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
