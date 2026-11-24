import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCAInterfaces
@testable import ReTiCATransport

/// An announce costs the same whether the routing tables hold no rows or tens of thousands
/// (2026-11-24).
///
/// Every announce writes one row into each of seven tables on state: `learned`,
/// `knownDestinations`, `announceBlobs` and `announceCache` in the transport, `learnedPeers` in
/// the node, `knownIdentities` and `knownPaths` in the router. Under `@ObservableState` a keyed
/// write copies the whole table (the macro's accessors keep the old value alive during the
/// write), so on a device that had heard 40 000 destinations each announce took tens of
/// milliseconds of main thread. The tables are now split into 256 pieces (`SplitDictionary`,
/// `SplitSet`) and a write copies one piece.
///
/// The test compares the same run of announces against empty tables and against full ones. The
/// bound is a ratio, so a machine under load moves both sides.

private let rows = 40_000
private let announces = 200
private let injectedNow = Date(timeIntervalSince1970: 1_700_000_000)
private let interface = InterfaceID("tcp:hub.example:4242")

private func randomKey() -> Data { Data((0..<16).map { _ in UInt8.random(in: 0...255) }) }

/// One `lxmf.delivery` announce from a fresh identity, packed. Private copy of the
/// `makeAnnouncePacket` helper in `TransportTests.swift`.
private func deliveryAnnounce() -> Data {
    let identity = Identity()
    let nameHash = Destination.nameHash(appName: "lxmf", aspects: ["delivery"])
    let destHash = Destination.hash(identityHash: identity.hash, appName: "lxmf", aspects: ["delivery"])
    let randomHash = Announce.randomHash(now: 1_700_000_000, randomPrefix: Data(repeating: 0xA5, count: 5))
    let payload = Announce.buildPayload(identity: identity, destinationHash: destHash,
                                        nameHash: nameHash, randomHash: randomHash,
                                        appData: Data("Peer".utf8))
    let packet = Packet(headerType: .header1, packetType: .announce, transportType: .broadcast,
                        destinationType: .single, context: .none, contextFlag: false, hops: 2,
                        destinationHash: destHash, transportId: nil, payload: payload)
    return try! packet.packed()
}

/// A node whose seven tables each hold `rows` rows under random 16-byte keys, built before the
/// store exists. Each table is filled through a local and written back once.
@MainActor
private func makeStore(rows: Int) -> TestStore<LXMFNode.State, LXMFNode.Action> {
    let ep = TCPEndpoint.State(host: "h", port: 4242, reconnectOnDrop: false)
    var node = LXMFNode.State(identity: Identity(), endpoint: ep)
    let identity = Identity()

    var learned = node.endpoint.transport.learned
    var known = node.endpoint.transport.knownDestinations
    var blobs = node.endpoint.transport.announceBlobs
    var cache = node.endpoint.transport.announceCache
    var peers = node.learnedPeers
    var identities = node.router.knownIdentities
    var paths = node.router.knownPaths
    for i in 0..<rows {
        learned[randomKey()] = LearnedDestination(
            identity: identity, appData: Data(repeating: 0x81, count: 40), interfaceID: interface,
            hops: 2, nextHop: Data(repeating: 1, count: 16), announceEmitted: UInt64(i), learnedAt: injectedNow)
        known[randomKey()] = KnownDestination(
            identity: identity, appData: Data(repeating: 0x81, count: 40), lastHeard: injectedNow,
            linkCost: 12, stampValue: nil, ratchet: Data(repeating: 7, count: 32), ratchetReceived: injectedNow)
        blobs[randomKey()] = RingSet(capacity: Transport.announceBlobRingSize)
        cache[randomKey()] = Transport.State.CachedAnnounce(payload: Data([1]), contextFlag: false)
        peers[randomKey()] = LXMFNode.LearnedPeer(displayName: "Peer \(i)", stampCost: 8,
                                                  supportsCompression: true, learnedAt: injectedNow)
        identities[randomKey()] = identity
        paths.insert(randomKey())
    }
    node.endpoint.transport.learned = learned
    node.endpoint.transport.knownDestinations = known
    node.endpoint.transport.announceBlobs = blobs
    node.endpoint.transport.announceCache = cache
    node.learnedPeers = peers
    node.router.knownIdentities = identities
    node.router.knownPaths = paths

    let store = TestStore(initialState: node) { LXMFNode() } withDependencies: {
        $0.date = .constant(injectedNow)
        $0.transportDate = .constant(injectedNow)
        $0.continuousClock = TestClock()
        $0.uuid = .incrementing
        $0.tcpConnection = TCPConnection(open: { _, _ in AsyncStream { _ in } }, send: { _ in }, close: { })
    }
    store.exhaustivity = .off
    return store
}

@MainActor
private func timed(_ body: @MainActor () async -> Void) async -> Duration {
    let clock = ContinuousClock()
    let start = clock.now
    await body()
    return start.duration(to: clock.now)
}

@MainActor @Test func announceScaleAReduceAt40000RowsStaysFlat() async {
    let small = makeStore(rows: 0)
    let large = makeStore(rows: rows)
    let first = (0..<announces).map { _ in deliveryAnnounce() }      // built outside the timing
    let second = (0..<announces).map { _ in deliveryAnnounce() }
    let baseline = await timed {
        for raw in first { await small.send(.endpoint(.transport(.received(interface, raw)))) }
    }
    let took = await timed {
        for raw in second { await large.send(.endpoint(.transport(.received(interface, raw)))) }
    }
    await large.skipReceivedActions(strict: false)
    // Every announce took the whole path: transport, node and router all wrote.
    #expect(large.state.endpoint.transport.learned.count == rows + announces)
    #expect(large.state.endpoint.transport.knownDestinations.count == rows + announces)
    #expect(large.state.learnedPeers.count == rows + announces)
    #expect(large.state.router.knownIdentities.count == rows + announces)
    #expect(large.state.router.knownPaths.count == rows + announces)
    #expect(took < baseline * 5, "\(announces) announces: \(took) at \(rows) rows, \(baseline) at none")
}
