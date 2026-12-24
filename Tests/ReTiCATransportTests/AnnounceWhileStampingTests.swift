import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCATransport
@testable import ReTiCA

// `announceWhileStamping`: with destination stamping on and no stamp yet, an announce or a path response
// goes out at once WITHOUT a stamp, and again WITH it once the stamp is found. RNS 1.6.2 nodes drop the
// unstamped copy and take the stamped one; nodes that ask for no stamp take the first. Off, both wait.
//
// Scenario matrix (stamping = `stampDestinations`, while = `announceWhileStamping`):
//
//   stamping  while  stamp held  event                    sent at once      sent when the stamp lands
//   off       on     -           announce                 1 unstamped       - (no search)
//   on        off    no          announce                 none              1 stamped        (DestinationStampTests)
//   on        on     no          announce                 1 unstamped       1 stamped, dated a later second
//   on        on     no          path request             1 unstamped resp  1 stamped resp
//   on        on     yes         announce                 1 stamped         - (no search)
//   on        on     no          search ends with nil     1 unstamped       none
//   on        on     no          3 announces, one target  3 unstamped       1 stamped (the queue key dedups)

private let i0 = InterfaceID("i0")

private final class Sent: Sendable {
    let transmits = LockIsolated<[(InterfaceID, Data)]>([])
    var announces: [Packet] {
        transmits.value.compactMap { Packet(raw: $0.1) }.filter { $0.packetType == .announce }
    }
}

@MainActor
private func makeStore(stamping: Bool = true, whileStamping: Bool = true, gate: SearchGate = SearchGate(),
                       sent: Sent, clock: LockIsolated<TimeInterval>? = nil) -> TestStore<Transport.State, Transport.Action> {
    var state = Transport.State()
    state.stampDestinations = stamping
    state.announceWhileStamping = whileStamping
    state.destinationValue = 8
    let store = TestStore(initialState: state) {
        CombineReducers {
            Reduce<Transport.State, Transport.Action> { _, action in
                if case let .delegate(.transmit(id, raw)) = action { sent.transmits.withValue { $0.append((id, raw)) } }
                return .none
            }
            Transport()
        }
    } withDependencies: {
        $0.continuousClock = TestClock()
        // Frozen: the unstamped and the stamped copy are built in the same wall-clock second.
        if let clock {
            $0.transportDate = DateGenerator { Date(timeIntervalSince1970: clock.value) }
        } else {
            $0.transportDate = .constant(Date(timeIntervalSince1970: 1000))
        }
        $0.destinationStampGenerator = gate.destination
    }
    store.exhaustivity = .off
    return store
}

private func newDestination() -> Destination {
    Destination(kind: .single, direction: .in, appName: "retica", aspects: ["while"], identity: Identity())!
}

private func material(_ dest: Destination) -> Data { dest.hash + dest.identity!.publicKey + dest.nameHash }

private func parsed(_ packet: Packet, _ dest: Destination) -> Announce.Parsed? {
    Announce.parse(payload: packet.payload, destinationHash: dest.hash, contextFlagSet: packet.contextFlag)
}

private func pathRequest(for dest: Data, tag: UInt8) -> Data {
    try! Packet(headerType: .header1, packetType: .data, transportType: .broadcast,
                destinationType: .plain, context: .none, contextFlag: false, hops: 0,
                destinationHash: Transport.pathRequestDestinationHash, transportId: nil,
                payload: dest + Data(repeating: 0x55, count: 16) + Data(repeating: tag, count: 16)).packed()
}

@MainActor
private func finish(_ store: TestStore<Transport.State, Transport.Action>) async {
    await store.send(.cancelDestinationStamps)
    await store.skipReceivedActions(strict: false)
    store.exhaustivity = .on
    await store.finish()
}

@Suite @MainActor struct AnnounceWhileStampingTests {
    @Test func anAnnounceGoesOutUnstampedAtOnceThenStampedInALaterSecond() async throws {
        let dest = newDestination()
        let stamp = try #require(await NetworkStamp.generate(material: material(dest), cost: 8)).stamp
        let gate = SearchGate(stamp: stamp, value: 8)
        let sent = Sent()
        let store = makeStore(gate: gate, sent: sent)
        await store.send(.interfaceConnected(i0))
        await store.send(.registerLocalDestination(dest))
        await store.send(.announce(destinationHash: dest.hash, appData: Data([0xA1])))

        try #require(sent.announces.count == 1, "the unstamped copy goes out before the search ends")
        let first = try #require(parsed(sent.announces[0], dest))
        #expect(first.stamp == nil)
        #expect(first.appData == Data([0xA1]))
        #expect(store.state.stampingDestinations == [dest.hash], "and the search still runs")

        await gate.waitForStarts(1)
        gate.finish(material(dest))
        await store.receive({ if case .destinationStampSearchEnded = $0 { return true }; return false },
                            timeout: .seconds(10))
        try #require(sent.announces.count == 2)
        let second = try #require(Announce.parse(payload: sent.announces[1].payload, destinationHash: dest.hash,
                                                 contextFlagSet: sent.announces[1].contextFlag,
                                                 requiredStampValue: 8))
        #expect(second.stamp == stamp)
        #expect(second.appData == Data([0xA1]))
        // A relay keeps the first of two announces dated the same second, so the stamped copy must be later.
        #expect(Transport.announceEmitted(second.randomHash) > Transport.announceEmitted(first.randomHash))
        await finish(store)
    }

    @Test func aPathRequestDuringTheSearchIsAnsweredUnstampedThenStamped() async throws {
        let dest = newDestination()
        let gate = SearchGate()
        let sent = Sent()
        let store = makeStore(gate: gate, sent: sent)
        await store.send(.interfaceConnected(i0))
        await store.send(.registerLocalDestination(dest))
        await store.send(.received(i0, pathRequest(for: dest.hash, tag: 1)))
        try #require(sent.announces.count == 1, "answered at once")
        #expect(sent.announces[0].context == .pathResponse)
        #expect(parsed(sent.announces[0], dest)?.stamp == nil)

        await store.send(.destinationStampSearchEnded(destinationHash: dest.hash, stamp: gate.stamp, value: 100))
        try #require(sent.announces.count == 2)
        #expect(sent.announces[1].context == .pathResponse)
        #expect(Data(sent.announces[1].payload.suffix(18).dropFirst(2).prefix(14)) == gate.stamp)
        await finish(store)
    }

    @Test func withAStampHeldOnlyTheStampedAnnounceGoesOut() async throws {
        let dest = newDestination()
        let stamp = try #require(await NetworkStamp.generate(material: material(dest), cost: 8)).stamp
        let gate = SearchGate()
        let sent = Sent()
        let store = makeStore(gate: gate, sent: sent)
        await store.send(.interfaceConnected(i0))
        await store.send(.registerLocalDestination(dest))
        await store.send(.rehydrateDestinationStamp(destinationHash: dest.hash, stamp: stamp))
        await store.send(.announce(destinationHash: dest.hash, appData: nil))
        try #require(sent.announces.count == 1)
        #expect(Announce.parse(payload: sent.announces[0].payload, destinationHash: dest.hash,
                               contextFlagSet: sent.announces[0].contextFlag, requiredStampValue: 8)?.stamp == stamp)
        #expect(store.state.stampingDestinations.isEmpty)
        #expect(gate.started.value.isEmpty)
        await finish(store)
    }

    @Test func withoutDestinationStampingTheFlagChangesNothing() async throws {
        let dest = newDestination()
        let gate = SearchGate()
        let sent = Sent()
        let store = makeStore(stamping: false, gate: gate, sent: sent)
        await store.send(.interfaceConnected(i0))
        await store.send(.registerLocalDestination(dest))
        await store.send(.announce(destinationHash: dest.hash, appData: nil))
        #expect(sent.announces.count == 1)
        #expect(sent.announces[0].payload.count == 148, "no extension")
        #expect(store.state.stampingDestinations.isEmpty)
        await finish(store)
    }

    @Test func aSearchThatEndsWithoutAStampLeavesOnlyTheUnstampedCopy() async throws {
        let dest = newDestination()
        let sent = Sent()
        let store = makeStore(sent: sent)
        await store.send(.interfaceConnected(i0))
        await store.send(.registerLocalDestination(dest))
        await store.send(.announce(destinationHash: dest.hash, appData: nil))
        await store.send(.destinationStampSearchEnded(destinationHash: dest.hash, stamp: nil, value: 0))
        #expect(sent.announces.count == 1)
        #expect(store.state.pendingStampedAnnounces.isEmpty)
        await finish(store)
    }

    /// The wall clock stepping back between two unstamped copies must not let the stamped copy be dated
    /// at or before the FIRST one, which a relay already holds and would keep over it.
    @Test func aClockSteppingBackDoesNotDateTheStampedCopyBeforeAnEarlierUnstampedOne() async throws {
        let dest = newDestination()
        let gate = SearchGate()
        let sent = Sent()
        let clock = LockIsolated<TimeInterval>(1000)
        let store = makeStore(gate: gate, sent: sent, clock: clock)
        await store.send(.interfaceConnected(i0))
        await store.send(.registerLocalDestination(dest))
        await store.send(.announce(destinationHash: dest.hash, appData: Data([1])))
        clock.setValue(990)
        await store.send(.announce(destinationHash: dest.hash, appData: Data([2])))
        try #require(sent.announces.count == 2)
        let firstEmitted = try Transport.announceEmitted(#require(parsed(sent.announces[0], dest)).randomHash)

        await store.send(.destinationStampSearchEnded(destinationHash: dest.hash, stamp: gate.stamp, value: 100))
        try #require(sent.announces.count == 3)
        let stamped = try #require(parsed(sent.announces[2], dest))
        #expect(stamped.stamp == gate.stamp)
        #expect(Transport.announceEmitted(stamped.randomHash) > firstEmitted)
        await finish(store)
    }

    /// The cost guard: each announce during the search sends one unstamped copy (what an unstamped host
    /// sends anyway), and the stamp releases ONE stamped copy per target, not one per announce.
    @Test func repeatedAnnouncesDuringTheSearchReleaseOneStampedCopy() async throws {
        let dest = newDestination()
        let gate = SearchGate()
        let sent = Sent()
        let store = makeStore(gate: gate, sent: sent)
        await store.send(.interfaceConnected(i0))
        await store.send(.registerLocalDestination(dest))
        for byte: UInt8 in [1, 2, 3] {
            await store.send(.announce(destinationHash: dest.hash, appData: Data([byte])))
        }
        #expect(sent.announces.count == 3)
        await store.send(.destinationStampSearchEnded(destinationHash: dest.hash, stamp: gate.stamp, value: 100))
        try #require(sent.announces.count == 4)
        #expect(Data(sent.announces[3].payload.dropFirst(148).dropLast(18)) == Data([3]), "the newest app data")
        await finish(store)
    }
}
