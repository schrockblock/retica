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

/// A key whose first byte is fixed, so every such key lands in the same piece of a split table.
private func keyInOnePiece() -> Data {
    var key = randomKey()
    key[0] = 0x5A
    return key
}

/// A node whose seven tables each hold `rows` rows under 16-byte keys from `key`. Each table is
/// filled through a local and written back once.
private func makeNode(rows: Int, key: () -> Data = randomKey) -> LXMFNode.State {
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
        learned[key()] = LearnedDestination(
            identity: identity, appData: Data(repeating: 0x81, count: 40), interfaceID: interface,
            hops: 2, nextHop: Data(repeating: 1, count: 16), announceEmitted: UInt64(i), learnedAt: injectedNow)
        known[key()] = KnownDestination(
            identity: identity, appData: Data(repeating: 0x81, count: 40), lastHeard: injectedNow,
            linkCost: 12, stampValue: nil, ratchet: Data(repeating: 7, count: 32), ratchetReceived: injectedNow)
        blobs[key()] = RingSet(capacity: Transport.announceBlobRingSize)
        cache[key()] = Transport.State.CachedAnnounce(payload: Data([1]), contextFlag: false)
        peers[key()] = LXMFNode.LearnedPeer(displayName: "Peer \(i)", stampCost: 8,
                                            supportsCompression: true, learnedAt: injectedNow)
        identities[key()] = identity
        paths.insert(key())
    }
    node.endpoint.transport.learned = learned
    node.endpoint.transport.knownDestinations = known
    node.endpoint.transport.announceBlobs = blobs
    node.endpoint.transport.announceCache = cache
    node.learnedPeers = peers
    node.router.knownIdentities = identities
    node.router.knownPaths = paths
    return node
}

/// The same node in a store, built before the store exists.
@MainActor
private func makeStore(rows: Int) -> TestStore<LXMFNode.State, LXMFNode.Action> {
    let store = TestStore(initialState: makeNode(rows: rows)) { LXMFNode() } withDependencies: {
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

/// One table of the seven: how an announce writes a row into it, and how many rows it holds.
private struct TableWrite {
    let name: String
    let write: (inout LXMFNode.State, Data) -> Void
    let count: (LXMFNode.State) -> Int
}

private func timeWrites(_ table: TableWrite, into node: inout LXMFNode.State, keys: [Data]) -> Duration {
    let clock = ContinuousClock()
    let start = clock.now
    for key in keys { table.write(&node, key) }
    return start.duration(to: clock.now)
}

/// Each table by itself: a keyed write at 40 000 rows costs no more than one into a table that
/// holds a single piece's share of those rows.
///
/// The test above times a whole announce, which costs about 8 ms in a debug build with empty
/// tables, against roughly 10 ms for each flat table's copy at 40 000 rows. Its bound of 5 would
/// therefore still hold with two or three of the seven tables flat again. This one writes each
/// table directly on a bare `LXMFNode.State`, through the same `@ObservableState` accessors the
/// reducers go through, so one flat table fails its own line.
///
/// The baseline is not an empty table. A write copies the piece it lands in, which at 40 000
/// rows holds about `rows / 256` of them, and against an empty table that copy alone measured
/// 1.6 to 3.2 times the cost, as much as the bound. So the baseline holds `rows / 256` rows, all
/// in one piece, and takes its writes in that piece. A flat table copies every row on each write
/// and comes out many times over the bound.
///
/// Not on the main actor: the test above is, and it suspends at every send, so a second
/// main-actor test would run inside its timings.
@Test func announceScaleAKeyedWriteIntoEachTableStaysFlat() {
    let writes = 1_000
    let identity = Identity()
    let learned = LearnedDestination(
        identity: identity, appData: Data(repeating: 0x81, count: 40), interfaceID: interface,
        hops: 2, nextHop: Data(repeating: 1, count: 16), announceEmitted: 1, learnedAt: injectedNow)
    let known = KnownDestination(
        identity: identity, appData: Data(repeating: 0x81, count: 40), lastHeard: injectedNow,
        linkCost: 12, stampValue: nil, ratchet: Data(repeating: 7, count: 32), ratchetReceived: injectedNow)
    let blobs = RingSet(capacity: Transport.announceBlobRingSize)
    let cached = Transport.State.CachedAnnounce(payload: Data([1]), contextFlag: false)
    let peer = LXMFNode.LearnedPeer(displayName: "Peer", stampCost: 8, supportsCompression: true,
                                    learnedAt: injectedNow)
    let tables = [
        TableWrite(name: "learned", write: { $0.endpoint.transport.learned[$1] = learned },
                   count: { $0.endpoint.transport.learned.count }),
        TableWrite(name: "knownDestinations", write: { $0.endpoint.transport.knownDestinations[$1] = known },
                   count: { $0.endpoint.transport.knownDestinations.count }),
        TableWrite(name: "announceBlobs", write: { $0.endpoint.transport.announceBlobs[$1] = blobs },
                   count: { $0.endpoint.transport.announceBlobs.count }),
        TableWrite(name: "announceCache", write: { $0.endpoint.transport.announceCache[$1] = cached },
                   count: { $0.endpoint.transport.announceCache.count }),
        TableWrite(name: "learnedPeers", write: { $0.learnedPeers[$1] = peer },
                   count: { $0.learnedPeers.count }),
        TableWrite(name: "knownIdentities", write: { $0.router.knownIdentities[$1] = identity },
                   count: { $0.router.knownIdentities.count }),
        TableWrite(name: "knownPaths", write: { $0.router.knownPaths.insert($1) },
                   count: { $0.router.knownPaths.count }),
    ]
    let share = rows / 256
    var small = makeNode(rows: share, key: keyInOnePiece)
    var large = makeNode(rows: rows)
    for table in tables {
        let first = (0..<writes).map { _ in keyInOnePiece() }         // built outside the timing
        let second = (0..<writes).map { _ in randomKey() }
        let baseline = timeWrites(table, into: &small, keys: first)
        let took = timeWrites(table, into: &large, keys: second)
        #expect(table.count(small) == share + writes, "\(table.name)")
        #expect(table.count(large) == rows + writes, "\(table.name)")
        #expect(took < baseline * 3,
                "\(table.name): \(writes) writes took \(took) at \(rows) rows, \(baseline) at \(share)")
    }
}
