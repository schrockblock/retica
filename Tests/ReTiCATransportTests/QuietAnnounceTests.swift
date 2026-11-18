import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCATransport
@testable import ReTiCA

// Quiet announces (announce-rate-limiting plan, Task 1). A quiet announce is our normal signed
// announce sent with context PATH_RESPONSE on ONE interface: a hub takes it into its path table and
// answers path requests from it, but does not rebroadcast it (reference RNS 1.6 Transport.py:1945
// gates the announce table on `context != PATH_RESPONSE`; proven live against a 1.6 hub in Task 0,
// 1d2ac5d). It must not rotate our ratchet ring: it carries the ratchet of the last full announce.

private let i0 = InterfaceID("i0")
private let i1 = InterfaceID("i1")
private let start = Date(timeIntervalSince1970: 1_700_000_000)

/// Everything a test looks at, in emission order: transmits with their interface, ratchet-ring
/// reports, and the two announce-heard reports.
private enum Logged: Equatable, Sendable {
    case transmit(InterfaceID, Data)
    case ratchetsChanged
    case pathLearned(Data, UInt8)
    case announceReceived(Data, isPathResponse: Bool, appData: Data?)
    case other
}

private typealias Log = LockIsolated<[Logged]>

private struct Observed: Reducer {
    typealias State = Transport.State
    typealias Action = Transport.Action
    let log: Log

    var body: some Reducer<State, Action> {
        Reduce<State, Action> { _, action in
            guard case let .delegate(d) = action else { return .none }
            let entry: Logged
            switch d {
            case let .transmit(id, raw): entry = .transmit(id, raw)
            case .ratchetsChanged: entry = .ratchetsChanged
            case let .pathLearned(h, hops): entry = .pathLearned(h, hops)
            case let .announceReceived(h, _, isPathResponse, appData):
                entry = .announceReceived(h, isPathResponse: isPathResponse, appData: appData)
            default: entry = .other
            }
            log.withValue { $0.append(entry) }
            return .none
        }
        Transport()
    }
}

@MainActor
private func makeStore(_ log: Log, now: LockIsolated<Date>, clock: TestClock<Duration> = TestClock(),
                       initial: Transport.State = Transport.State(),
                       generator: DestinationStampGenerator? = nil) -> TestStoreOf<Transport> {
    let store = TestStore(initialState: initial) { Observed(log: log) } withDependencies: {
        $0.continuousClock = clock
        $0.transportDate = DateGenerator { now.value }
        if let generator { $0.destinationStampGenerator = generator }
    }
    store.exhaustivity = .off
    return store
}

private func ownDestination(_ aspect: String = "quiet") -> Destination {
    Destination(kind: .single, direction: .in, appName: "retica", aspects: [aspect], identity: Identity())!
}

private func transmits(_ log: Log) -> [(InterfaceID, Packet)] {
    log.value.compactMap {
        guard case let .transmit(id, raw) = $0, let p = Packet(raw: raw) else { return nil }
        return (id, p)
    }
}

private func announces(_ log: Log) -> [(InterfaceID, Packet)] {
    transmits(log).filter { $0.1.packetType == .announce }
}

private func parsed(_ packet: Packet, _ dest: Destination) -> Announce.Parsed? {
    Announce.parse(payload: packet.payload, destinationHash: dest.hash, contextFlagSet: packet.contextFlag)
}

/// The emission time, in whole seconds, an announce's random blob carries.
private func emitted(_ packet: Packet, _ dest: Destination) -> UInt64? {
    parsed(packet, dest).map { Transport.announceEmitted($0.randomHash) }
}

private func pathRequest(for destHash: Data, tag: UInt8) -> Data {
    try! Packet(headerType: .header1, packetType: .data, transportType: .broadcast,
                destinationType: .plain, context: .none, contextFlag: false, hops: 0,
                destinationHash: Transport.pathRequestDestinationHash, transportId: nil,
                payload: destHash + Data(repeating: tag, count: 16)).packed()
}

/// A peer's announce as a real ReTiCA Transport sends it: `quiet` on `"up"`, or a full one.
@MainActor
private func peerAnnounce(_ dest: Destination, appData: Data, at time: Date, quiet: Bool) async throws -> Data {
    let log = Log([])
    let store = makeStore(log, now: LockIsolated(time))
    await store.send(.interfaceConnected(InterfaceID("up")))
    await store.send(.registerLocalDestination(dest))
    await store.send(.announce(destinationHash: dest.hash, appData: appData, interface: InterfaceID("up"), quiet: quiet))
    let raw = log.value.compactMap { entry -> Data? in
        guard case let .transmit(_, raw) = entry else { return nil }
        return raw
    }
    return try #require(raw.first)
}

@Suite @MainActor struct QuietAnnounceTests {
    // MARK: (a) sending

    /// The quiet announce is a signed announce with context PATH_RESPONSE, on the one interface
    /// named, carrying the ratchet the last full announce carried, although a rotation is due by
    /// then; its emission time is later than that full announce's.
    @Test func aQuietAnnounceIsAPathResponseOnOneInterfaceThatKeepsTheLastFullAnnouncesRatchet() async throws {
        let dest = ownDestination()
        let log = Log([])
        let now = LockIsolated(start)
        let store = makeStore(log, now: now)
        await store.send(.interfaceConnected(i0))
        await store.send(.interfaceConnected(i1))
        await store.send(.registerLocalDestination(dest))
        await store.send(.enableRatchets(destinationHash: dest.hash, ring: []))
        await store.send(.announce(destinationHash: dest.hash, appData: Data([0x01])))
        let full = try #require(announces(log).first?.1)
        #expect(full.context == .none)
        let fullRatchet = try #require(parsed(full, dest)?.ratchet)
        let ringAfterFull = try #require(store.state.ownRatchets[dest.hash]?.ring)
        #expect(log.value.filter { $0 == .ratchetsChanged }.count == 1)

        // Past `ratchetInterval`: a full announce now would rotate.
        now.setValue(start.addingTimeInterval(Transport.ratchetInterval + 60))
        log.setValue([])
        await store.send(.announce(destinationHash: dest.hash, appData: nil, interface: i0, quiet: true))

        let sent = announces(log)
        try #require(sent.count == 1, "one quiet announce, and on i0 only")
        let (id, quiet) = sent[0]
        #expect(id == i0)
        #expect(quiet.context == .pathResponse)
        #expect(quiet.headerType == .header1 && quiet.hops == 0)
        let quietParsed = try #require(parsed(quiet, dest), "signed and verifiable like any announce")
        #expect(quietParsed.ratchet == fullRatchet, "the last full announce's ratchet")
        #expect(quietParsed.appData == Data([0x01]), "sticky app data, as for a full announce")
        #expect(!log.value.contains(.ratchetsChanged), "no rotation reported")
        #expect(store.state.ownRatchets[dest.hash]?.ring == ringAfterFull, "the ring is unchanged")
        #expect(store.state.ownRatchets[dest.hash]?.lastRotation == start)
        // A hub keeps the announce whose blob is newer than the one it holds (Task 0).
        let fullEmitted = try #require(emitted(full, dest))
        let quietEmitted = try #require(emitted(quiet, dest))
        #expect(quietEmitted > fullEmitted)

        // Control: the rotation really was due, so the quiet announce declined it.
        log.setValue([])
        await store.send(.announce(destinationHash: dest.hash, appData: nil, interface: i0))
        #expect(log.value.contains(.ratchetsChanged))
        let next = try #require(announces(log).first?.1)
        #expect(next.context == .none)
        #expect(parsed(next, dest)?.ratchet != fullRatchet)
    }

    /// A quiet announce is for one hub: with no interface it is ignored, and on an interface that is
    /// not connected it sends nothing, as a targeted full announce does.
    @Test func aQuietAnnounceWithoutAConnectedInterfaceSendsNothingAndCapturesNothing() async throws {
        let dest = ownDestination()
        let log = Log([])
        let store = makeStore(log, now: LockIsolated(start))
        await store.send(.interfaceConnected(i0))
        await store.send(.registerLocalDestination(dest))
        await store.send(.enableRatchets(destinationHash: dest.hash, ring: []))

        await store.send(.announce(destinationHash: dest.hash, appData: Data([0x07]), interface: nil, quiet: true))
        #expect(transmits(log).isEmpty, "quiet with no interface goes nowhere")
        #expect(store.state.localAppData[dest.hash] == nil, "its app data is not captured")
        #expect(store.state.ownRatchets[dest.hash]?.ring.isEmpty == true, "and nothing rotated")

        await store.send(.announce(destinationHash: dest.hash, appData: nil, interface: InterfaceID("gone"),
                                   quiet: true))
        #expect(transmits(log).isEmpty)
    }

    /// With stamping on and no stamp yet, a quiet announce waits for it, keyed apart from a full
    /// announce for the same interface: it replaces neither the full announce whose search runs (i0)
    /// nor one still queued (i1), and the stamp releases all four, each with its own context.
    @Test func aStampedQuietAnnounceWaitsBesideAFullOneAndIsReleasedQuiet() async throws {
        let dest = ownDestination()
        let log = Log([])
        var initial = Transport.State()
        initial.stampDestinations = true
        initial.destinationValue = 0
        let neverFinds = DestinationStampGenerator { _, _ in
            try? await Task.sleep(for: .seconds(86_400))
            return nil
        }
        let store = makeStore(log, now: LockIsolated(start), initial: initial, generator: neverFinds)
        await store.send(.interfaceConnected(i0))
        await store.send(.interfaceConnected(i1))
        await store.send(.registerLocalDestination(dest))
        await store.send(.announce(destinationHash: dest.hash, appData: nil, interface: i0))   // its search runs
        await store.send(.announce(destinationHash: dest.hash, appData: nil, interface: i1))   // queued
        await store.send(.announce(destinationHash: dest.hash, appData: nil, interface: i0, quiet: true))
        await store.send(.announce(destinationHash: dest.hash, appData: nil, interface: i1, quiet: true))
        #expect(store.state.pendingStampedAnnounces.map(\.kind)
                == [.announce(appData: nil, interface: i0), .announce(appData: nil, interface: i1),
                    .announce(appData: nil, interface: i0, quiet: true),
                    .announce(appData: nil, interface: i1, quiet: true)])
        #expect(transmits(log).isEmpty)

        await store.send(.rehydrateDestinationStamp(destinationHash: dest.hash, stamp: Data(repeating: 0x11, count: 14)))
        let sent = announces(log).map { "\($0.0.rawValue):\($0.1.context)" }
        #expect(sent == ["i0:none", "i1:none", "i0:pathResponse", "i1:pathResponse"])
    }

    // MARK: (b) relaying

    /// A relay takes a quiet announce into its path table, pointed at the interface it came in on,
    /// and transmits nothing for it on any interface; a full announce of the same peer before it was
    /// rebroadcast as today.
    @Test func aRelayRePointsItsPathOnAQuietAnnounceAndRebroadcastsNothing() async throws {
        let peer = ownDestination("peer")
        let fullRaw = try await peerAnnounce(peer, appData: Data([0xA1]), at: start, quiet: false)
        let quietRaw = try await peerAnnounce(peer, appData: Data([0xA2]), at: start.addingTimeInterval(120), quiet: true)

        let log = Log([])
        let clock = TestClock<Duration>()
        let relay = makeStore(log, now: LockIsolated(start.addingTimeInterval(200)), clock: clock)
        let a = InterfaceID("a"), b = InterfaceID("b"), c = InterfaceID("c")
        await relay.send(.interfaceConnected(a))
        await relay.send(.interfaceConnected(b))
        await relay.send(.interfaceConnected(c))
        await relay.send(.setTransportIdentity(Identity()))

        // Full announce: learned on a, and rebroadcast (HEADER_2) after the jitter.
        await relay.send(.received(a, fullRaw))
        await clock.advance(by: .seconds(60))
        #expect(relay.state.learned[peer.hash]?.interfaceID == a)
        let rebroadcast = announces(log).filter { $0.1.headerType == .header2 && $0.1.destinationHash == peer.hash }
        #expect(!rebroadcast.isEmpty, "a full announce is rebroadcast as today")

        // Quiet announce on b: the path moves to b, and nothing at all goes out for it.
        log.setValue([])
        await relay.send(.received(b, quietRaw))
        await clock.advance(by: .seconds(600))
        #expect(relay.state.learned[peer.hash]?.interfaceID == b)
        #expect(relay.state.announceTable[peer.hash] == nil)
        #expect(transmits(log).isEmpty, "no rebroadcast of a quiet announce, on any interface")
    }

    // MARK: (c) reporting

    /// A heard quiet announce is reported as an announce, flagged as a path response (as reference
    /// hands path responses to handlers that opt in, and both LXMF handlers do), and the table keeps
    /// what a hub needs to answer path requests: identity, app data, the announce itself.
    @Test func aHeardQuietAnnounceIsReportedAsAPathResponseAndAnswersPathRequests() async throws {
        let peer = ownDestination("peer")
        let quietRaw = try await peerAnnounce(peer, appData: Data([0xB2]), at: start, quiet: true)
        let quietPacket = try #require(Packet(raw: quietRaw))
        let quietParsed = try #require(parsed(quietPacket, peer))

        let log = Log([])
        let relay = makeStore(log, now: LockIsolated(start.addingTimeInterval(5)))
        let a = InterfaceID("a"), c = InterfaceID("c")
        await relay.send(.interfaceConnected(a))
        await relay.send(.interfaceConnected(c))
        await relay.send(.setTransportIdentity(Identity()))
        await relay.send(.received(a, quietRaw))

        #expect(log.value.contains(.pathLearned(peer.hash, 0)))
        #expect(log.value.contains(.announceReceived(peer.hash, isPathResponse: true, appData: Data([0xB2]))))
        let entry = try #require(relay.state.learned[peer.hash])
        #expect(entry.identity.hash == peer.identity!.hash)
        #expect(entry.appData == Data([0xB2]))
        #expect(relay.state.knownDestinations[peer.hash]?.appData == Data([0xB2]))

        // A path request on c is answered from it.
        log.setValue([])
        await relay.send(.received(c, pathRequest(for: peer.hash, tag: 0x42)))
        let answer = try #require(announces(log).first)
        #expect(answer.0 == c)
        #expect(answer.1.context == .pathResponse)
        let answered = try #require(parsed(answer.1, peer))
        #expect(answered.randomHash == quietParsed.randomHash, "the quiet announce itself, replayed")
        #expect(answered.appData == Data([0xB2]))
    }
}
