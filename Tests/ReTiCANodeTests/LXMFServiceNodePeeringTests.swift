import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCATransport
@testable import ReTiCAInterfaces

// The client half of propagation-node peering: `LXMFServiceNode` drives its `PNPeerTable` outward as a
// default lxmd does — auto-peering from announces heard through `Transport`, static peers, the 24 s
// peer-sync job, peering-key mining and caching, the `/offer` exchange and the sync transfer, and the
// persistence hooks. Each test drives ONE service node through its public actions and the endpoint
// delegates, and reads what it sends from the endpoint actions it emits. The two-node seam is in
// `LXMFServiceNodePeeringSliceTests`.

private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
private let ifID = InterfaceID("tcp")
private let offerPathHash = Crypto.truncatedHash(Data("/offer".utf8))

/// What the node sends, as these tests look for it.
private enum Out: Equatable, Sendable {
    /// `openLink`: a sync link (owned); `plainOpen`: a client link.
    case openLink(Data), plainOpen(Data), requestPath(Data), identify(Data)
    case request(link: Data, path: String, data: Data), resource(link: Data, data: Data)
    case closeLink(Data), tick, peersChanged, announce(Data)
    /// The content of a message the node's client delivered.
    case delivered(Data)
}

private struct Recorded: Reducer {
    typealias State = LXMFServiceNode.State
    typealias Action = LXMFServiceNode.Action
    let log: LockIsolated<[Out]>
    /// What the host is told to persist and to delete (`messagesStored`, `messagesPurged`).
    let stored: LockIsolated<[PropagationStore.Entry]>
    let purged: LockIsolated<[Data]>
    var body: some ReducerOf<Self> {
        Reduce { _, action in
            if case let .delegate(.messagesStored(entries)) = action { stored.withValue { $0 += entries } }
            if case let .delegate(.messagesPurged(ids)) = action { purged.withValue { $0 += ids } }
            let out: Out?
            switch action {
            case let .client(.endpoint(.openOwnedLink(dest, .propagationPeerSync))): out = .openLink(dest)
            case let .client(.endpoint(.openLink(dest))): out = .plainOpen(dest)
            case let .client(.endpoint(.requestPath(dest))): out = .requestPath(dest)
            case let .client(.endpoint(.identifyOverLink(link, _))): out = .identify(link)
            case let .client(.endpoint(.sendRequestOverLink(link, path, data, _))): out = .request(link: link, path: path, data: data)
            case let .client(.endpoint(.sendResourceOverLink(link, data))): out = .resource(link: link, data: data)
            case let .client(.endpoint(.closeLink(link))): out = .closeLink(link)
            case let .client(.endpoint(.announce(dest, _))): out = .announce(dest)
            case let .client(.delegate(.messageReceived(message, _, _))): out = .delivered(message.content)
            case .peerSyncTick: out = .tick
            case .delegate(.peersChanged): out = .peersChanged
            default: out = nil
            }
            if let out { log.withValue { $0.append(out) } }
            return .none
        }
        LXMFServiceNode()
    }
}

/// A seeded generator: `syncTick` picks `next() % pool.count`.
private struct Seeded: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state
    }
}

private func propagationHash(_ identity: Identity) -> Data {
    Destination.hash(identityHash: identity.hash, appName: LXMessage.appName, aspects: ["propagation"])
}

/// A peer's propagation announce. `peeringCost` 2 keeps a real key search instant; unstamped entries
/// (our store's cost is 0) are worth 0, which a peer asking 0 accepts.
private func pnAnnounce(timebase: Int = 1, nodeState: Bool = true, peeringCost: Double = 2,
                        perSyncLimit: Int? = 10240) -> PNAnnounce {
    PNAnnounce(timebase: timebase, nodeState: nodeState, perTransferLimit: 256, perSyncLimit: perSyncLimit ?? 10240,
               targetStampCost: 0, stampCostFlexibility: 0, peeringCost: peeringCost)
}

/// A raw `lxmf.propagation` announce from `identity`, `hops` on the wire.
private func announcePacket(_ identity: Identity, hops: UInt8, appData: Data, pathResponse: Bool = false,
                            emitted: UInt64) -> Data {
    let nameHash = Destination.nameHash(appName: LXMessage.appName, aspects: ["propagation"])
    let dest = propagationHash(identity)
    let randomHash = Announce.randomHash(now: emitted, randomPrefix: Data(repeating: UInt8(truncatingIfNeeded: emitted), count: 5))
    let payload = Announce.buildPayload(identity: identity, destinationHash: dest, nameHash: nameHash,
                                        randomHash: randomHash, appData: appData)
    let packet = Packet(headerType: .header1, packetType: .announce, transportType: .broadcast,
                        destinationType: .single, context: pathResponse ? .pathResponse : .none,
                        contextFlag: false, hops: hops, destinationHash: dest, transportId: nil, payload: payload)
    return try! packet.packed()
}

/// A synthetic propagation entry: our store's cost is 0, so it is accepted unstamped.
private func entry(_ byte: UInt8) -> Data { Data(repeating: byte, count: 120) }
private func tid(_ byte: UInt8) -> Data {
    LXMFPropagation.transientId(lxmfData: LXMFPropagation.strippedCore(lxmfData: entry(byte)))
}

private let clientLink = Data(repeating: 0xCC, count: 16)

private func nodeState(_ ours: Identity, peering: PNPeerTable.Config = .init(peeringCost: 8)) -> LXMFServiceNode.State {
    var s = LXMFServiceNode.State(identity: ours, endpoint: tcpDriverEndpoint(host: "h", port: 4242, reconnectOnDrop: false),
                                  targetStampCost: 0, peering: peering)
    s.nodeModeEnabled = true
    let served = propagationHash(ours)
    s.client.propagationDestinationHash = served
    s.client.linkDestinations[clientLink] = served
    return s
}

private final class Harness: @unchecked Sendable {
    let log = LockIsolated<[Out]>([])
    let stored = LockIsolated<[PropagationStore.Entry]>([])
    let purged = LockIsolated<[Data]>([])
    let now = LockIsolated(t0)
    let clock = TestClock()
    var emitted: UInt64 = 1_700_000_000
}

@MainActor
private func makeStore(_ state: LXMFServiceNode.State, _ h: Harness,
                       peeringKey: (@Sendable (Data, Double) async -> Data?)? = nil) async -> TestStoreOf<Recorded> {
    let store = TestStore(initialState: state) { Recorded(log: h.log, stored: h.stored, purged: h.purged) } withDependencies: {
        $0.continuousClock = h.clock
        $0.date = DateGenerator { h.now.value }
        $0.transportDate = DateGenerator { h.now.value }
        $0.uuid = .incrementing
        $0.withRandomNumberGenerator = WithRandomNumberGenerator(Seeded(state: 7))
        $0.tcpConnection = TCPConnection(open: { _, _ in AsyncStream { _ in } }, send: { _ in }, close: { })
        if let peeringKey {
            $0.lxmfStampGenerator = LXMFStampGenerator(deliveryStamp: { _, _ in nil },
                                                       propagationPack: { _, _, _, _, _ in nil },
                                                       peeringKey: peeringKey)
        }
    }
    store.exhaustivity = .off
    await store.send(.client(.endpoint(.transport(.interfaceConnected(ifID, .tcp)))))
    return store
}

@MainActor
private func hear(_ store: TestStoreOf<Recorded>, _ h: Harness, _ identity: Identity, hops: UInt8 = 0,
                  announce: PNAnnounce = pnAnnounce(), pathResponse: Bool = false) async {
    h.emitted += 1
    await store.send(.client(.endpoint(.transport(.received(ifID, announcePacket(identity, hops: hops,
        appData: announce.packed, pathResponse: pathResponse, emitted: h.emitted))))))
    await store.skipReceivedActions(strict: false)
}

/// A client's single-message upload on an unidentified link to our propagation destination.
@MainActor
private func upload(_ store: TestStoreOf<Recorded>, _ bytes: UInt8...) async {
    for b in bytes {
        await store.send(.client(.endpoint(.delegate(.resourceReceived(linkID: clientLink,
            data: LXMFPropagation.container(timestamp: 1_700_000_000, entries: [entry(b)]))))))
    }
    await store.skipReceivedActions(strict: false)
}

@MainActor
private func send(_ store: TestStoreOf<Recorded>, _ action: LXMFServiceNode.Action) async {
    await store.send(action)
    await store.skipReceivedActions(strict: false)
}

@MainActor
private func established(_ store: TestStoreOf<Recorded>, _ link: Data, _ peer: Data) async {
    await send(store, .client(.endpoint(.delegate(.ownedLinkEstablished(owner: .propagationPeerSync, linkID: link,
                                                                        destinationHash: peer)))))
}

@MainActor
private func respond(_ store: TestStoreOf<Recorded>, _ link: Data, _ value: MsgPackValue) async {
    await send(store, .client(.endpoint(.delegate(.responseReceived(linkID: link, requestID: Data([1]),
                                                                    data: MsgPack.encode(value))))))
}

private func opens(_ log: LockIsolated<[Out]>) -> [Data] {
    log.value.compactMap { if case let .openLink(d) = $0 { return d }; return nil }
}
private func offers(_ log: LockIsolated<[Out]>) -> [(link: Data, key: Data, ids: [Data])] {
    log.value.compactMap {
        guard case let .request(link, path, data) = $0, path == "/offer",
              case let .array(items)? = MsgPack.decodeValue(data), items.count == 2,
              case let .bin(key) = items[0], case let .array(ids) = items[1] else { return nil }
        return (link, key, ids.compactMap { if case let .bin(d) = $0 { return d }; return nil })
    }
}
private func resources(_ log: LockIsolated<[Out]>) -> [Data] {
    log.value.compactMap { if case let .resource(_, d) = $0 { return d }; return nil }
}
private func closes(_ log: LockIsolated<[Out]>) -> [Data] {
    log.value.compactMap { if case let .closeLink(d) = $0 { return d }; return nil }
}

/// A peer in the table with a cached key worth 10 (its announce asks 2), as a relaunch hands it back.
private func cachedPeer(_ dest: Data, announce: PNAnnounce = pnAnnounce(), handled: Set<Data> = [],
                        unhandled: Set<Data>, key: Data = Data(repeating: 0x4B, count: 32)) -> PNPeerTable.Peer {
    PNPeerTable.Peer(destinationHash: dest, peeringTimebase: announce.timebase, alive: true, lastHeard: t0,
                     announce: announce, peeringKey: key, peeringKeyValue: 10, handled: handled, unhandled: unhandled)
}

// MARK: - Auto-peering from announces

/// An announce heard through `Transport` autopeers within `autopeerMaxDepth` (6) as reference counts
/// hops: one more than the on-wire count, as reference increments on receipt (Transport.py:2028). So
/// on-wire 5 (depth 6) peers and on-wire 6 (depth 7) does not — the same conversion the inbound-sync
/// auto-peer uses.
@MainActor @Test func announceAtDepth6PeersAt7DoesNot() async {
    let h = Harness()
    let store = await makeStore(nodeState(Identity()), h)
    let near = Identity(), far = Identity()
    await hear(store, h, near, hops: 5)
    await hear(store, h, far, hops: 6)
    #expect(store.state.peering.peers[propagationHash(near)] != nil)
    #expect(store.state.peering.peers[propagationHash(near)]?.announce == pnAnnounce())
    #expect(store.state.peering.peers[propagationHash(far)] == nil)
}

/// Peering is evaluated only in node mode (Handlers.py:56), and only for `lxmf.propagation`
/// destinations: the same app data announced on another aspect peers nothing.
@MainActor @Test func announceOutsideNodeModeOrOffAspectDoesNotPeer() async {
    let h = Harness()
    var off = nodeState(Identity())
    off.nodeModeEnabled = false
    let store = await makeStore(off, h)
    let peer = Identity()
    await hear(store, h, peer, hops: 0)
    #expect(store.state.peering.peers.isEmpty)

    let on = await makeStore(nodeState(Identity()), h)
    let other = Identity()
    let nameHash = Destination.nameHash(appName: LXMessage.appName, aspects: ["delivery"])
    let dest = Destination.hash(identityHash: other.hash, appName: LXMessage.appName, aspects: ["delivery"])
    let payload = Announce.buildPayload(identity: other, destinationHash: dest, nameHash: nameHash,
                                        randomHash: Announce.randomHash(now: 5, randomPrefix: Data(repeating: 1, count: 5)),
                                        appData: pnAnnounce().packed)
    let raw = try! Packet(headerType: .header1, packetType: .announce, transportType: .broadcast,
                          destinationType: .single, context: .none, contextFlag: false, hops: 0,
                          destinationHash: dest, transportId: nil, payload: payload).packed()
    await send(on, .client(.endpoint(.transport(.received(ifID, raw)))))
    #expect(on.state.client.endpoint.learned[dest] != nil)
    #expect(on.state.peering.peers.isEmpty)
}

/// A path response never autopeers (Handlers.py:89, `not is_path_response`), but it feeds a static
/// peer that has never been heard (:76-86). `setStaticPeers` adds the entry with its costs unknown
/// and requests a path to it (LXMRouter.py:728-737).
@MainActor @Test func pathResponseDoesNotAutopeerButFeedsAStaticPeer() async {
    let h = Harness()
    let store = await makeStore(nodeState(Identity()), h)
    let stranger = Identity(), fixed = Identity()
    let fixedHash = propagationHash(fixed)
    await send(store, .setStaticPeers([fixedHash]))
    #expect(h.log.value.contains(.requestPath(fixedHash)))
    #expect(store.state.peering.peers[fixedHash]?.announce == nil)

    await hear(store, h, stranger, hops: 0, pathResponse: true)
    #expect(store.state.peering.peers[propagationHash(stranger)] == nil)

    await hear(store, h, fixed, hops: 3, pathResponse: true)
    #expect(store.state.peering.peers[fixedHash]?.announce == pnAnnounce())
    #expect(store.state.peering.peers[fixedHash]?.lastHeard == t0)
}

// MARK: - The sync job

/// Reference `sync()` mines the key before any link (LXMPeer.py:285-288): the first tick starts the
/// search and opens nothing; the key is kept; the next tick opens exactly one link.
@MainActor @Test func syncTickOpensOneLinkAfterKeyReady() async {
    let h = Harness()
    let searches = LockIsolated(0)
    let searchedIDs = LockIsolated<[Data]>([])
    // The key is the subject: the live search, at the peer's cost of 2 (a few rounds).
    let store = await makeStore(nodeState(Identity()), h, peeringKey: { id, cost in
        searches.withValue { $0 += 1 }
        searchedIDs.withValue { $0.append(id) }
        return await LXMFStampGenerator.liveValue.peeringKey(id, cost)
    })
    let peer = Identity(), dest = propagationHash(peer)
    await hear(store, h, peer)
    await upload(store, 1)
    #expect(store.state.peering.peers[dest]?.unhandled == [tid(1)])

    await store.send(.peerSyncTick)
    await store.receive(\.peeringKeyReady, timeout: .seconds(10))
    await store.skipReceivedActions(strict: false)
    #expect(opens(h.log).isEmpty)
    #expect(searches.value == 1)
    let p = store.state.peering.peers[dest]
    #expect(p?.peeringKey != nil)
    #expect((p?.peeringKeyValue ?? 0) >= 2)
    // The key is over the peer's identity hash followed by ours. At cost 2 a key over any other id
    // validates one time in four, so the id the search was asked for is checked as well.
    let ours = store.state.client.identity
    #expect(searchedIDs.value == [peer.hash + ours.hash])
    #expect(LXStamper.validatePeeringKey(peeringId: peer.hash + ours.hash, peeringKey: p?.peeringKey ?? Data(),
                                         targetCost: 2))

    await send(store, .peerSyncTick)
    #expect(opens(h.log) == [dest])
    #expect(searches.value == 1)
}

/// On an established link the node identifies, then offers with the CACHED key only the stored ids the
/// peer has not handled (LXMPeer.py:339-395); no key is mined.
@MainActor @Test func offerGoesOutWithCachedKeyAndOnlyUnhandledIds() async {
    let h = Harness()
    let searches = LockIsolated(0)
    let store = await makeStore(nodeState(Identity()), h, peeringKey: { _, _ in searches.withValue { $0 += 1 }; return nil })
    let peer = Identity(), dest = propagationHash(peer)
    await hear(store, h, peer)
    await upload(store, 1, 2)
    let key = Data(repeating: 0x4B, count: 32)
    await send(store, .rehydrate(entries: [], peers: [cachedPeer(dest, handled: [tid(1)], unhandled: [tid(2)], key: key)]))

    await send(store, .peerSyncTick)
    #expect(opens(h.log) == [dest])
    let link = Data(repeating: 0x11, count: 16)
    await established(store, link, dest)
    let identifyIndex = h.log.value.firstIndex(of: .identify(link))
    let offerIndex = h.log.value.firstIndex { if case .request(link, "/offer", _) = $0 { return true }; return false }
    #expect(identifyIndex != nil && offerIndex != nil && identifyIndex! < offerIndex!)
    #expect(offers(h.log).count == 1)
    #expect(offers(h.log).first?.key == key)
    #expect(offers(h.log).first?.ids == [tid(2)])
    #expect(searches.value == 0)
}

@MainActor
private func peerWithOfferOut(_ h: Harness, unhandled: [UInt8] = [2]) async -> (TestStoreOf<Recorded>, Data, Data) {
    let store = await makeStore(nodeState(Identity()), h, peeringKey: { _, _ in nil })
    let peer = Identity(), dest = propagationHash(peer)
    await hear(store, h, peer)
    for b in unhandled { await upload(store, b) }
    await send(store, .rehydrate(entries: [], peers: [cachedPeer(dest, unhandled: Set(unhandled.map(tid)))]))
    await send(store, .peerSyncTick)
    let link = Data(repeating: 0x11, count: 16)
    await established(store, link, dest)
    #expect(offers(h.log).count == 1)
    return (store, dest, link)
}

/// `ERROR_NO_IDENTITY`: identify again and offer again on the SAME link (LXMPeer.py:413-418).
@MainActor @Test func noIdentityResponseReidentifiesAndReoffersOnSameLink() async {
    let h = Harness()
    let (store, dest, link) = await peerWithOfferOut(h)
    await respond(store, link, .uint(LXMFPropagation.errorNoIdentity))
    #expect(h.log.value.filter { $0 == .identify(link) }.count == 2)
    #expect(offers(h.log).count == 2)
    #expect(offers(h.log).allSatisfy { $0.link == link })
    #expect(opens(h.log) == [dest])
    #expect(closes(h.log).isEmpty)
    #expect(store.state.peering.peers[dest]?.state == .requestSent)
}

/// `ERROR_NO_ACCESS`: the peer is unpeered (LXMPeer.py:421-424), and its link closed.
@MainActor @Test func noAccessUnpeers() async {
    let h = Harness()
    let (store, dest, link) = await peerWithOfferOut(h)
    await respond(store, link, .uint(LXMFPropagation.errorNoAccess))
    #expect(store.state.peering.peers[dest] == nil)
    #expect(closes(h.log) == [link])
}

/// `ERROR_THROTTLED`: no sync attempt for `PN_STAMP_THROTTLE` (300 s, LXMPeer.py:426-430).
@MainActor @Test func throttledPostpones300s() async {
    let h = Harness()
    let (store, dest, link) = await peerWithOfferOut(h)
    await respond(store, link, .uint(LXMFPropagation.errorThrottled))
    #expect(closes(h.log) == [link])
    #expect(store.state.peering.peers[dest]?.nextSyncAttempt == t0 + 300)
    await send(store, .client(.endpoint(.delegate(.linkClosed(linkID: link, reason: .initiatorClosed)))))
    h.now.setValue(t0 + 299)
    await send(store, .peerSyncTick)
    #expect(opens(h.log) == [dest])
    h.now.setValue(t0 + 301)
    await send(store, .peerSyncTick)
    #expect(opens(h.log) == [dest, dest])
}

/// After a concluded transfer the sent ids are handled, the rate is measured, the link closes, and with
/// unhandled ids left (one arrived meanwhile) the persistent strategy syncs again at once
/// (LXMPeer.py:497-529).
@MainActor @Test func concludedTransferResyncsWhenUnhandledRemain() async throws {
    let h = Harness()
    let (store, dest, link) = await peerWithOfferOut(h)
    await respond(store, link, .bool(true))
    #expect(resources(h.log).count == 1)
    let container = try #require(resources(h.log).first)
    #expect(LXMFPropagation.parseContainer(container)?.1 == [entry(2)])

    await upload(store, 3)       // arrives during the transfer
    h.now.setValue(t0 + 2)
    let resourceHash = Data(repeating: 0x5E, count: 32)
    await send(store, .client(.endpoint(.delegate(.resourceProgress(linkID: link, resourceHash: resourceHash, role: .sender,
                                                                    bytesDone: 400, bytesTotal: 400, segment: 1, segments: 1)))))
    await send(store, .client(.endpoint(.delegate(.resourceConcluded(linkID: link, resourceHash: resourceHash)))))
    let p = store.state.peering.peers[dest]
    #expect(p?.handled.contains(tid(2)) == true)
    #expect(p?.unhandled == [tid(3)])
    let rate: Double = 400 * 8 / 2      // bytes * 8 / seconds (LXMPeer.py:515)
    #expect(p?.syncTransferRate == rate)
    #expect(closes(h.log) == [link])
    #expect(opens(h.log) == [dest, dest])
}

/// A link that never establishes: the peer is marked not alive and waits out the backoff `syncTick`
/// added when it opened the link (12 min, LXMPeer.py:302-306, :326-328).
@MainActor @Test func linkFailedBacksOff720sAndMarksNotAlive() async {
    let h = Harness()
    let store = await makeStore(nodeState(Identity()), h, peeringKey: { _, _ in nil })
    let peer = Identity(), dest = propagationHash(peer)
    await hear(store, h, peer)
    await upload(store, 2)
    await send(store, .rehydrate(entries: [], peers: [cachedPeer(dest, unhandled: [tid(2)])]))
    await send(store, .peerSyncTick)
    #expect(opens(h.log) == [dest])
    // The client's own link to the same destination failing is not ours.
    await send(store, .client(.endpoint(.delegate(.linkFailed(destinationHash: dest, reason: .establishmentTimedOut)))))
    #expect(store.state.peering.peers[dest]?.state == .linkEstablishing)
    await send(store, .client(.endpoint(.delegate(.ownedLinkFailed(owner: .propagationPeerSync, destinationHash: dest,
                                                                   reason: .establishmentTimedOut)))))
    let p = store.state.peering.peers[dest]
    #expect(p?.alive == false)
    #expect(p?.state == .idle)
    #expect(p?.nextSyncAttempt == t0 + 720)
    h.now.setValue(t0 + 719)
    await send(store, .peerSyncTick)
    #expect(opens(h.log) == [dest])
    h.now.setValue(t0 + 721)
    await send(store, .peerSyncTick)
    #expect(opens(h.log) == [dest, dest])
}

/// With no path the node requests one and waits `PATH_REQUEST_GRACE` (7.5 s) before giving up the way a
/// failed link does (LXMPeer.py:297-306); a path that arrives within the grace gets the link.
@MainActor @Test func noPathRequestsOneThenOpensOrFailsAfterGrace() async {
    let h = Harness()
    let store = await makeStore(nodeState(Identity()), h, peeringKey: { _, _ in nil })
    let peer = Identity(), dest = propagationHash(peer)
    await upload(store, 2)
    await send(store, .rehydrate(entries: [], peers: [cachedPeer(dest, unhandled: [tid(2)])]))
    await send(store, .peerSyncTick)
    #expect(h.log.value.contains(.requestPath(dest)))
    #expect(opens(h.log).isEmpty)
    await h.clock.advance(by: .seconds(7))
    await store.skipReceivedActions(strict: false)
    #expect(store.state.peering.peers[dest]?.state == .linkEstablishing)
    await h.clock.advance(by: .seconds(0.5))
    await store.skipReceivedActions(strict: false)
    #expect(opens(h.log).isEmpty)
    #expect(store.state.peering.peers[dest]?.alive == false)
    #expect(store.state.peering.peers[dest]?.state == .idle)
    #expect(store.state.peering.peers[dest]?.nextSyncAttempt == t0 + 720)

    // Again past the backoff, and this time the path response lands within the grace.
    h.now.setValue(t0 + 721)
    await send(store, .peerSyncTick)
    await hear(store, h, peer, pathResponse: true)
    await h.clock.advance(by: .seconds(7.5))
    await store.skipReceivedActions(strict: false)
    #expect(opens(h.log) == [dest])
}

// MARK: - Review Focus 5

/// Node mode off in the middle of a sync, with a key search running for one peer and an offer out to
/// another: the 24 s job stops, the search is cancelled, the open sync link is closed, no `/offer` or
/// Resource goes out afterwards, and nothing is unpeered (ruling 6b).
@MainActor @Test func nodeModeOffMidSyncStopsJobCancelsKeyAndSendsNothing() async {
    let h = Harness()
    let cancelled = LockIsolated(false)
    let store = await makeStore(nodeState(Identity()), h, peeringKey: { _, _ in
        while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
        cancelled.setValue(true)
        return nil
    })
    await send(store, .setNodeMode(true))         // starts the job
    let offering = Identity(), mining = Identity()
    let offeringHash = propagationHash(offering), miningHash = propagationHash(mining)
    await hear(store, h, offering)
    await hear(store, h, mining)
    await upload(store, 2)
    await send(store, .rehydrate(entries: [], peers: [cachedPeer(offeringHash, unhandled: [tid(2)])]))

    // The job ticks every 24 s; each tick syncs one peer: the keyed one gets a link (established here
    // and offered to), the other a key search.
    let link = Data(repeating: 0x11, count: 16)
    for _ in 0..<12 {
        await h.clock.advance(by: .seconds(24))
        await store.skipReceivedActions(strict: false)
        if store.state.peering.peers[offeringHash]?.state == .linkEstablishing {
            await established(store, link, offeringHash)
        }
        if offers(h.log).count == 1, store.state.peering.peers[miningHash]?.state == .keyPending { break }
    }
    #expect(h.log.value.filter { $0 == .tick }.count >= 2)
    #expect(opens(h.log) == [offeringHash])
    #expect(offers(h.log).count == 1)
    #expect(store.state.peering.peers[offeringHash]?.state == .requestSent)
    #expect(store.state.peering.peers[miningHash]?.state == .keyPending)

    await send(store, .setNodeMode(false))
    for _ in 0..<200 where !cancelled.value { try? await Task.sleep(for: .milliseconds(5)) }
    #expect(cancelled.value)
    #expect(store.state.peering.peers[miningHash]?.state == .idle)
    #expect(closes(h.log) == [link])
    let peersBefore = Set(store.state.peering.peers.keys)
    #expect(peersBefore == [offeringHash, miningHash])
    let sentBefore = h.log.value.count

    // A late answer to the offer, more job time, a manual tick: nothing goes out.
    await respond(store, link, .bool(true))
    let ticks = h.log.value.filter { $0 == .tick }.count
    await h.clock.advance(by: .seconds(72))
    await store.skipReceivedActions(strict: false)
    #expect(h.log.value.filter { $0 == .tick }.count == ticks)
    await send(store, .peerSyncTick)
    let after = h.log.value.dropFirst(sentBefore)
    #expect(!after.contains { if case .request = $0 { return true }; if case .resource = $0 { return true }; return false })
    #expect(!after.contains { if case .openLink = $0 { return true }; return false })
    #expect(Set(store.state.peering.peers.keys) == peersBefore)
}

// MARK: - Review Focus 3

/// A node-mode relaunch: ONE `.rehydrate` hands back 500 stored entries and 3 persisted peers, so the
/// store is full before the peers are pruned to it (the order cannot be got wrong, I4). No entry may
/// become unhandled for any peer, so the first sync offers only what was unhandled before; a store
/// chunk rehydrated later distributes nothing either.
@MainActor @Test func rehydrateStoreThenPeersMarksNothingUnhandled() async {
    let h = Harness()
    let store = await makeStore(nodeState(Identity()), h, peeringKey: { _, _ in nil })
    let entries = (0..<500).map { i in Data([UInt8(i & 0xFF), UInt8(i >> 8)]) + Data(repeating: 0xE0, count: 118) }
    let tids = entries.map { LXMFPropagation.transientId(lxmfData: LXMFPropagation.strippedCore(lxmfData: $0)) }

    let identities = [Identity(), Identity(), Identity()]
    for identity in identities { await hear(store, h, identity) }
    let persisted = identities.enumerated().map { i, identity in
        cachedPeer(propagationHash(identity), handled: Set(tids[(i * 100)..<(i * 100 + 50)]),
                   unhandled: Set(tids[(i * 100 + 50)..<(i * 100 + 53)]))
    }
    await send(store, .rehydrate(entries: entries, peers: persisted))
    #expect(store.state.pn.store.count == 500)
    for p in persisted {
        #expect(store.state.peering.peers[p.destinationHash]?.unhandled == p.unhandled)
        #expect(store.state.peering.peers[p.destinationHash]?.handled == p.handled)
    }

    let late = (0..<10).map { i in Data([0xF0, UInt8(i)]) + Data(repeating: 0xE1, count: 118) }
    await send(store, .rehydrate(entries: late, peers: []))
    #expect(store.state.pn.store.count == 510)
    for p in persisted {
        #expect(store.state.peering.peers[p.destinationHash]?.unhandled == p.unhandled)
        #expect(store.state.peering.peers[p.destinationHash]?.handled == p.handled)
    }

    await send(store, .peerSyncTick)
    let opened = opens(h.log)
    #expect(opened.count == 1)
    guard let first = opened.first, let p = persisted.first(where: { $0.destinationHash == first }) else { return }
    await established(store, Data(repeating: 0x11, count: 16), first)
    #expect(Set(offers(h.log).first?.ids ?? []) == p.unhandled)
}

// MARK: - Persistence signal

/// `peersChanged` carries the whole persisted table, once per action that changed it however many
/// mutations that action made, and never for an action that changed nothing.
@MainActor @Test func peersChangedEmittedOncePerMutatingAction() async {
    let h = Harness()
    let store = await makeStore(nodeState(Identity()), h, peeringKey: { _, _ in nil })
    let a = propagationHash(Identity()), b = propagationHash(Identity())
    let captured = LockIsolated<[PNPeerTable.Peer]?>(nil)
    await store.send(.setStaticPeers([a, b]))          // two inserts, one action
    await store.receive { action in
        if case let .delegate(.peersChanged(peers)) = action { captured.setValue(peers); return true }
        return false
    }
    await store.skipReceivedActions(strict: false)
    #expect(h.log.value.filter { $0 == .peersChanged }.count == 1)
    #expect(captured.value == store.state.peering.persisted)
    #expect(captured.value?.count == 2)

    await send(store, .peerSyncTick)                    // nothing to sync: no change
    await send(store, .setAutopeer(false))              // config only
    #expect(h.log.value.filter { $0 == .peersChanged }.count == 1)

    await upload(store, 1)                              // distributes to both peers
    #expect(h.log.value.filter { $0 == .peersChanged }.count == 2)
}

// MARK: - Fix round 1: link ownership, request routing, stall bound

/// Probe A: with the `/offer` out under a known request id, an answer to some other request on the link
/// (the client's `/get` list, `[]`, which reads as "wants none") changes nothing: the offered id stays
/// unhandled and the link open. The offer's own answer is then taken.
@MainActor @Test func offerAnswerIsMatchedByRequestID() async {
    let h = Harness()
    let (store, dest, link) = await peerWithOfferOut(h)
    let offerID = Data(repeating: 0x0F, count: 16)
    await send(store, .client(.endpoint(.delegate(.requestSent(linkID: link, requestID: offerID, path: "/offer")))))
    await send(store, .client(.endpoint(.delegate(.responseReceived(linkID: link, requestID: Data(repeating: 0x0E, count: 16),
                                                                    data: MsgPack.encode(.array([])))))))
    await send(store, .client(.endpoint(.delegate(.requestFailed(linkID: link, requestID: Data(repeating: 0x0D, count: 16))))))
    #expect(store.state.peering.peers[dest]?.state == .requestSent)
    #expect(store.state.peering.peers[dest]?.unhandled == [tid(2)])
    #expect(closes(h.log).isEmpty)
    await send(store, .client(.endpoint(.delegate(.responseReceived(linkID: link, requestID: offerID,
                                                                    data: MsgPack.encode(.bool(true)))))))
    #expect(resources(h.log).count == 1)
}

/// I2: a sync link is the service node's alone. Its establishment is never recorded as the client's
/// link to that node (so the router neither arms its idle timer on it nor sends over it), its failure
/// leaves the client's own link to the node alone, and the client's link failing is not taken as ours.
@MainActor @Test func syncLinkNeverEntersTheClientsLinkBookkeeping() async {
    let h = Harness()
    let store = await makeStore(nodeState(Identity()), h, peeringKey: { _, _ in nil })
    let peer = Identity(), dest = propagationHash(peer)
    await hear(store, h, peer)
    await upload(store, 2)
    await send(store, .rehydrate(entries: [], peers: [cachedPeer(dest, unhandled: [tid(2)])]))
    // The client's own link to the same node, already up.
    let clientLinkToPeer = Data(repeating: 0x22, count: 16)
    await send(store, .client(.endpoint(.delegate(.linkEstablished(linkID: clientLinkToPeer, destinationHash: dest)))))
    #expect(store.state.client.directLinks[dest] == clientLinkToPeer)

    await send(store, .peerSyncTick)
    #expect(opens(h.log) == [dest])
    #expect(!h.log.value.contains(.plainOpen(dest)))
    // A stale attempt of ours fails: the client's link is untouched.
    await send(store, .client(.endpoint(.delegate(.ownedLinkFailed(owner: .propagationPeerSync, destinationHash: dest,
                                                                   reason: .establishmentTimedOut)))))
    #expect(store.state.client.directLinks[dest] == clientLinkToPeer)
    #expect(store.state.client.router.directLinks[dest] == .active(linkID: clientLinkToPeer))

    h.now.setValue(t0 + 721)
    await send(store, .peerSyncTick)
    let syncLink = Data(repeating: 0x11, count: 16)
    await established(store, syncLink, dest)
    #expect(offers(h.log).first?.link == syncLink)
    #expect(store.state.client.directLinks[dest] == clientLinkToPeer)
    #expect(store.state.client.linkDestinations[syncLink] == nil)
    #expect(store.state.client.router.directLinks[dest] == .active(linkID: clientLinkToPeer))
}

/// Probe C / the stall bound: a slow sync keeps its link while the transfer moves (sender progress every
/// 100 s, far past the router's 600 s idle timer, which never applies to a sync link), and a sync that
/// stops moving is closed after `peerLinkStallTimeout` (720 s) and its peer idled.
@MainActor @Test func slowSyncKeepsItsLinkAndAStalledOneIsClosed() async {
    let h = Harness()
    let (store, dest, link) = await peerWithOfferOut(h)
    await respond(store, link, .bool(true))
    #expect(resources(h.log).count == 1)
    let hash = Data(repeating: 0x5E, count: 32)
    for step in 1...9 {
        await h.clock.advance(by: .seconds(100))
        await send(store, .client(.endpoint(.delegate(.resourceProgress(linkID: link, resourceHash: hash, role: .sender,
                                                                        bytesDone: step * 10, bytesTotal: 100,
                                                                        segment: 1, segments: 1)))))
    }
    #expect(closes(h.log).isEmpty)
    #expect(store.state.peering.peers[dest]?.state == .transferring)

    await h.clock.advance(by: .seconds(719))
    await store.skipReceivedActions(strict: false)
    #expect(closes(h.log).isEmpty)
    await h.clock.advance(by: .seconds(1))
    await store.skipReceivedActions(strict: false)
    #expect(closes(h.log) == [link])
    #expect(store.state.peering.peers[dest]?.state == .idle)
    #expect(store.state.peering.peers[dest]?.unhandled == [tid(2)])
    // Final review minor 3: the stalled sync is retried after a backoff step, not on the next tick.
    #expect(store.state.peering.peers[dest]?.nextSyncAttempt == t0 + PNPeerTable.syncBackoffStep)
}

/// M1: after node mode off and on, a link left over from before establishes alongside the new one: the
/// first to establish becomes the sync link and the other is closed, and the stale attempt failing does
/// not fail the current one.
@MainActor @Test func aStaleSyncLinkAfterNodeModeOffOnIsClosedNotKept() async {
    let h = Harness()
    let store = await makeStore(nodeState(Identity()), h, peeringKey: { _, _ in nil })
    let peer = Identity(), dest = propagationHash(peer)
    await hear(store, h, peer)
    await upload(store, 2)
    await send(store, .rehydrate(entries: [], peers: [cachedPeer(dest, unhandled: [tid(2)])]))
    await send(store, .peerSyncTick)                       // attempt 1
    await send(store, .setNodeMode(false))
    await send(store, .setNodeMode(true))
    h.now.setValue(t0 + 721)
    await send(store, .peerSyncTick)                       // attempt 2
    await send(store, .peerSyncTick)                       // attempt 3 is not made: one is establishing
    #expect(opens(h.log) == [dest, dest])
    #expect(store.state.peering.peers[dest]?.state == .linkEstablishing)

    // One of the two attempts fails: the other is still awaited.
    await send(store, .client(.endpoint(.delegate(.ownedLinkFailed(owner: .propagationPeerSync, destinationHash: dest,
                                                                   reason: .establishmentTimedOut)))))
    #expect(store.state.peering.peers[dest]?.state == .linkEstablishing)
    // Both then establish (a late stale one included): the first is used, the second closed.
    let first = Data(repeating: 0x11, count: 16), second = Data(repeating: 0x12, count: 16)
    await established(store, first, dest)
    await established(store, second, dest)
    #expect(offers(h.log).map(\.link) == [first])
    #expect(closes(h.log) == [second])
}

/// M2: a peer unpeered while its key search runs (here it announces its node disabled) has the search
/// cancelled, not left mining to completion for nobody.
@MainActor @Test func unpeeringAMiningPeerCancelsItsKeySearch() async {
    let h = Harness()
    let cancelled = LockIsolated(false)
    let store = await makeStore(nodeState(Identity()), h, peeringKey: { _, _ in
        while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
        cancelled.setValue(true)
        return nil
    })
    let peer = Identity(), dest = propagationHash(peer)
    await hear(store, h, peer)
    await upload(store, 2)
    await send(store, .peerSyncTick)
    #expect(store.state.peering.peers[dest]?.state == .keyPending)
    await hear(store, h, peer, announce: pnAnnounce(timebase: 2, nodeState: false))
    #expect(store.state.peering.peers[dest] == nil)
    for _ in 0..<200 where !cancelled.value { try? await Task.sleep(for: .milliseconds(5)) }
    #expect(cancelled.value)
}

/// M3: a rehydrate that replaces a peer in the middle of a sync closes the link that peer held, instead
/// of forgetting it open.
@MainActor @Test func rehydrateMidSyncClosesTheReplacedPeersLink() async {
    let h = Harness()
    let (store, dest, link) = await peerWithOfferOut(h)
    await send(store, .rehydrate(entries: [], peers: [cachedPeer(dest, unhandled: [tid(2)])]))
    #expect(closes(h.log) == [link])
    #expect(store.state.peering.peers[dest]?.state == .idle)
    #expect(store.state.peering.peers[dest]?.linkID == nil)
}

// MARK: - Final fix wave (final-review.md I1, I2, I3, minors 1-3)

/// I1: an `/offer` answer listing one id 500 times (17 KB of msgpack) gets a container with that entry
/// ONCE, not 500 times (the review's probe built a 2 MB container from it). Ids we never offered are
/// ignored. Reference sends one copy per listed id (LXMPeer.py:455-457); the divergence is deliberate.
@MainActor @Test func anAnswerRepeatingAnIdGetsItOnce() async throws {
    let h = Harness()
    let (store, dest, link) = await peerWithOfferOut(h)
    let stranger = Data(repeating: 0x99, count: 32)
    let answer = MsgPackValue.array(Array(repeating: .bin(tid(2)), count: 500) + [.bin(stranger)])
    await respond(store, link, answer)
    #expect(resources(h.log).count == 1)
    let container = try #require(resources(h.log).first)
    #expect(LXMFPropagation.parseContainer(container)?.entries == [entry(2)])
    #expect(store.state.peering.peers[dest]?.transferring == [tid(2)])
}

/// I2: a redundant `setNodeMode(true)` does not restart the 24 s sync job. The review's probe: an
/// enable every 20 s for 100 s gave 0 ticks; the job must tick at 24, 48, 72 and 96 s. Every enable
/// still re-announces, as reference's `enable_propagation` does (LXMRouter.py:780). After off and on
/// again the job runs again.
@MainActor @Test func redundantEnablesDoNotRestartTheSyncJob() async {
    let h = Harness()
    var initial = nodeState(Identity())
    initial.nodeModeEnabled = false
    let store = await makeStore(initial, h)
    let served = propagationHash(store.state.client.identity)
    await send(store, .setNodeMode(true))
    for _ in 0..<5 {
        await h.clock.advance(by: .seconds(20))
        await store.skipReceivedActions(strict: false)
        await send(store, .setNodeMode(true))
    }
    let ticks = h.log.value.filter { $0 == .tick }.count
    #expect(ticks == 4, "ticks at 24, 48, 72 and 96 s")
    #expect(h.log.value.filter { $0 == .announce(served) }.count == 6, "each enable re-announces")

    await send(store, .setNodeMode(false))
    await h.clock.advance(by: .seconds(48))
    await store.skipReceivedActions(strict: false)
    #expect(h.log.value.filter { $0 == .tick }.count == ticks, "no job while off")
    await send(store, .setNodeMode(true))
    await h.clock.advance(by: .seconds(24))
    await store.skipReceivedActions(strict: false)
    #expect(h.log.value.filter { $0 == .tick }.count == ticks + 1, "the job again after off and on")
}

/// Minor 1: one re-identify per link. A peer answering `ERROR_NO_IDENTITY` again on the same link
/// gets its link closed and is idled, instead of an identify + `/offer` loop for as long as it likes.
@MainActor @Test func aSecondNoIdentityOnOneLinkEndsTheSync() async {
    let h = Harness()
    let (store, dest, link) = await peerWithOfferOut(h)
    await respond(store, link, .uint(LXMFPropagation.errorNoIdentity))
    #expect(offers(h.log).count == 2)
    #expect(closes(h.log).isEmpty)
    await respond(store, link, .uint(LXMFPropagation.errorNoIdentity))
    #expect(offers(h.log).count == 2, "no third offer")
    #expect(h.log.value.filter { $0 == .identify(link) }.count == 2)
    #expect(closes(h.log) == [link])
    #expect(store.state.peering.peers[dest]?.state == .idle)
    #expect(store.state.peering.peers[dest]?.unhandled == [tid(2)])

    // A NEW link gets its own re-identify.
    h.now.setValue(t0 + 30)
    await send(store, .client(.endpoint(.delegate(.linkClosed(linkID: link, reason: .initiatorClosed)))))
    await send(store, .peerSyncTick)
    let second = Data(repeating: 0x12, count: 16)
    await established(store, second, dest)
    await respond(store, second, .uint(LXMFPropagation.errorNoIdentity))
    #expect(offers(h.log).filter { $0.link == second }.count == 2)
    #expect(!closes(h.log).contains(second))
}

/// Minor 2: at most one peering-key search at a time. With one running, a tick that picks another
/// peer needing a key starts no second search and leaves that peer idle (unpenalised); once the first
/// search ends, a later tick starts the other's.
@MainActor @Test func oneKeySearchAtATime() async {
    let h = Harness()
    let released = LockIsolated(false)
    let searches = LockIsolated<[Data]>([])
    let store = await makeStore(nodeState(Identity()), h, peeringKey: { id, cost in
        searches.withValue { $0.append(id) }
        while !released.value && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
        return await LXStamper.generatePeeringKey(peeringId: id, targetCost: cost)
    })
    let a = Identity(), b = Identity()
    let aHash = propagationHash(a), bHash = propagationHash(b)
    await hear(store, h, a)
    await hear(store, h, b)
    await upload(store, 1)

    await send(store, .peerSyncTick)
    let first = store.state.peering.peers[aHash]?.state == .keyPending ? aHash : bHash
    let other = first == aHash ? bHash : aHash
    #expect(store.state.peering.peers[first]?.state == .keyPending)
    // Tick until the other peer has been picked at least once.
    for i in 1...20 where store.state.peering.peers[other]?.lastSyncAttempt == nil {
        h.now.setValue(t0 + Double(i))
        await send(store, .peerSyncTick)
    }
    #expect(store.state.peering.peers[other]?.lastSyncAttempt != nil, "the other peer was picked")
    #expect(store.state.peering.peers[other]?.state == .idle)
    #expect(store.state.peering.peers[other]?.nextSyncAttempt == PNPeerTable.never, "deferred, not backed off")

    // The positive event: the first search ends and its key is taken. A second search started by
    // any of the ticks above began before this, and released too, so it would be counted here.
    released.setValue(true)
    await store.receive(\.peeringKeyReady, timeout: .seconds(10))
    await store.skipReceivedActions(strict: false)
    #expect(searches.value.count == 1, "no second search while one runs")
    #expect(store.state.peering.peers[first]?.peeringKey != nil)
    for i in 21...60 where searches.value.count < 2 {
        h.now.setValue(t0 + Double(i))
        await send(store, .peerSyncTick)
        for _ in 0..<10 where searches.value.count < 2 { try? await Task.sleep(for: .milliseconds(2)) }
    }
    #expect(searches.value == [first, other].map { peer in
        let identity = peer == aHash ? a : b
        return identity.hash + store.state.client.identity.hash
    }, "the deferred peer's search starts once the first ended")
}

/// Minor 3: a failed sync transfer backs the peer off one `SYNC_BACKOFF_STEP` (12 min) instead of
/// resending the whole container on the next 24 s tick; so does its link closing mid-transfer.
@MainActor @Test func aFailedTransferBacksThePeerOff() async {
    for closeInstead in [false, true] {
        let h = Harness()
        let (store, dest, link) = await peerWithOfferOut(h)
        await respond(store, link, .bool(true))
        #expect(resources(h.log).count == 1)
        if closeInstead {
            await send(store, .client(.endpoint(.delegate(.linkClosed(linkID: link, reason: .initiatorClosed)))))
        } else {
            await send(store, .client(.endpoint(.delegate(.resourceFailed(linkID: link, resourceHash: Data(repeating: 0x5E, count: 32),
                                                                          rejected: false)))))
        }
        #expect(store.state.peering.peers[dest]?.state == .idle)
        #expect(store.state.peering.peers[dest]?.nextSyncAttempt == t0 + PNPeerTable.syncBackoffStep)
        for s in [24.0, 48, 72, 719] {
            h.now.setValue(t0 + s)
            await send(store, .peerSyncTick)
        }
        #expect(opens(h.log) == [dest], "no new sync link inside the backoff (closeInstead \(closeInstead))")
        h.now.setValue(t0 + 721)
        await send(store, .peerSyncTick)
        #expect(opens(h.log) == [dest, dest])
    }
}

/// I3, one node: a propagated message for THIS node's delivery destination, synced in by a peer, is
/// delivered locally (method PROPAGATED, through the same path a `/get` download takes), and neither
/// stored nor queued for any other peer; our router records it as downloaded (LXMRouter.py:2852-2866).
/// Its id joins no peer's sets, the sender's included: reference queues it as handled for the sender
/// (:2783-2784) and then drops it, because the store does not hold it (`add_handled_message`,
/// LXMPeer.py:611-615); kept here, nothing would ever take it out again. A second copy is not
/// delivered again.
@MainActor @Test func aPeerSyncedMessageForUsIsDeliveredNotStored() async throws {
    let h = Harness()
    let ours = Identity()
    var initial = nodeState(ours)
    let ourDelivery = LXMessage.deliveryHash(identityHash: ours.hash)
    initial.client.deliveryDestinationHash = ourDelivery
    let store = await makeStore(initial, h)
    let sender = Identity(), from = Identity(), other = Identity()
    let fromHash = propagationHash(from), otherHash = propagationHash(other)
    await hear(store, h, from)
    await hear(store, h, other)
    await send(store, .client(.endpoint(.delegate(.linkIdentified(linkID: clientLink, remoteIdentity: from)))))

    let content = Data("for this device".utf8)
    let message = LXMessage.create(source: sender, destinationHash: ourDelivery, timestamp: 1_700_000_000,
                                   title: Data("t".utf8), content: content)
    let (container, transientID) = try #require(await LXMFPropagation.pack(message: message, recipientIdentity: ours,
                                                                           timestamp: 1_700_000_000, stampCost: 1))
    // Alongside it, one message for someone else, which is stored and distributed as before.
    let foreign = LXMFPropagation.container(timestamp: 1_700_000_000, entries: [entry(7)])
    await send(store, .client(.endpoint(.delegate(.resourceReceived(linkID: clientLink, data: container)))))
    await send(store, .client(.endpoint(.delegate(.resourceReceived(linkID: clientLink, data: foreign)))))

    #expect(h.log.value.filter { $0 == .delivered(content) }.count == 1)
    #expect(!store.state.pn.store.contains(transientId: transientID), "not stored")
    #expect(store.state.pn.store.contains(transientId: tid(7)))
    #expect(store.state.peering.peers[otherHash]?.unhandled == [tid(7)], "only the foreign one is for the other peer")
    #expect(store.state.peering.peers[fromHash]?.handled == [tid(7)],
            "the sender has handled the stored one; the id of the one never stored is not kept")
    #expect(store.state.client.router.downloadedTransientIds.contains(transientID))

    await send(store, .client(.endpoint(.delegate(.resourceReceived(linkID: clientLink, data: container)))))
    // (The router's message-hash dedup also stops this one; `aDownloadedOwnEntryIsNotDeliveredAgain`
    // pins the node's own guard, `startIntake`'s and `applyIntake`'s.)
    #expect(h.log.value.filter { $0 == .delivered(content) }.count == 1, "a second copy is not delivered again")
    #expect(!store.state.pn.store.contains(transientId: transientID))
}

/// A node state whose store enforces PN stamps at `cost`, with our delivery destination registered.
private func stampedNodeState(_ ours: Identity, cost: Double) -> LXMFServiceNode.State {
    var s = LXMFServiceNode.State(identity: ours, endpoint: tcpDriverEndpoint(host: "h", port: 4242, reconnectOnDrop: false),
                                  targetStampCost: cost, peering: .init(peeringCost: 8))
    s.nodeModeEnabled = true
    let served = propagationHash(ours)
    s.client.propagationDestinationHash = served
    s.client.linkDestinations[clientLink] = served
    s.client.deliveryDestinationHash = LXMessage.deliveryHash(identityHash: ours.hash)
    return s
}

/// Final re-review, I3 test gap: with the store enforcing PN stamps (cost 8), an entry addressed to us
/// whose stamp is invalid is neither delivered nor recorded as downloaded (reference delivers only
/// `validated_messages`, LXMRouter.py:2741); the same message with its valid stamp is (the control).
@MainActor @Test func anOwnEntryWithAnInvalidStampIsNotDelivered() async throws {
    let h = Harness()
    let ours = Identity()
    let store = await makeStore(stampedNodeState(ours, cost: 8), h)
    let content = Data("stamped for us".utf8)
    let message = LXMessage.create(source: Identity(), destinationHash: LXMessage.deliveryHash(identityHash: ours.hash),
                                   timestamp: 1_700_000_000, title: Data("t".utf8), content: content)
    let (valid, transientID) = try #require(await LXMFPropagation.pack(message: message, recipientIdentity: ours,
                                                                       timestamp: 1_700_000_000, stampCost: 8))
    let entry = try #require(LXMFPropagation.parseContainer(valid)?.entries.first)
    let core = Data(entry.dropLast(LXStamper.stampSize))
    let badTail = try #require((0...255).lazy.map { Data(repeating: UInt8($0), count: LXStamper.stampSize) }
        .first { LXStamper.validatePnStamp(transientData: core + $0, targetCost: 8) == nil })
    let invalid = LXMFPropagation.container(timestamp: 1_700_000_000, entries: [core + badTail])

    await send(store, .client(.endpoint(.delegate(.resourceReceived(linkID: clientLink, data: invalid)))))
    #expect(!h.log.value.contains(.delivered(content)), "an invalid stamp is not delivered")
    #expect(!store.state.client.router.downloadedTransientIds.contains(transientID))
    #expect(store.state.pn.store.count == 0)

    await send(store, .client(.endpoint(.delegate(.resourceReceived(linkID: clientLink, data: valid)))))
    #expect(h.log.value.filter { $0 == .delivered(content) }.count == 1, "control: the valid stamp is")
    #expect(store.state.client.router.downloadedTransientIds.contains(transientID))
}

/// The node's own dedup, not the router's: an entry whose transient id we already downloaded (here
/// restored by `rehydrateDedup`, with an empty message-hash ring, so the router would deliver it) is
/// not delivered again, at store cost 0 (the post-validation guard) and at cost 8 (the preflight
/// guard, ahead of the workblock), and is not stored.
@MainActor @Test func aDownloadedOwnEntryIsNotDeliveredAgain() async throws {
    for cost in [0.0, 8] {
        let h = Harness()
        let ours = Identity()
        let store = await makeStore(stampedNodeState(ours, cost: cost), h)
        let content = Data("already downloaded".utf8)
        let message = LXMessage.create(source: Identity(), destinationHash: LXMessage.deliveryHash(identityHash: ours.hash),
                                       timestamp: 1_700_000_000, title: Data("t".utf8), content: content)
        let (container, transientID) = try #require(await LXMFPropagation.pack(message: message, recipientIdentity: ours,
                                                                               timestamp: 1_700_000_000, stampCost: 8))
        await send(store, .client(.router(.rehydrateDedup(seenHashes: [], downloadedTransientIds: [transientID]))))
        await send(store, .client(.endpoint(.delegate(.resourceReceived(linkID: clientLink, data: container)))))
        #expect(!h.log.value.contains(.delivered(content)), "cost \(cost): already downloaded")
        #expect(store.state.pn.store.count == 0, "cost \(cost)")
    }
}

// MARK: - Launch restore
//
// A relaunch hands the stored entries back with `.restore`, built by the host away from the reducer:
// entries that were persisted with their stamp value go straight into the store, and the ids of the
// ones persisted without it (rows from before the value was kept) are `pending` until the host has
// admitted each and sends `.restoreBackfilled`.
//
// | restore carries                  | then                         | expected                                              | test |
// |----------------------------------|------------------------------|-------------------------------------------------------|------|
// | entries with values, peers       | first sync                   | 0 workblocks in the reducer; the offer (ids, order, key) is the one before the restart; nothing reported stored | restoreDerivesNoStampWorkblockAndOffersAsBeforeTheRestart |
// | the same bytes via `.rehydrate`  | (control)                    | one workblock per entry                               | same |
// | entries, pending ids, peers      | a sync, an eviction          | pending ids are not in the store, not offered, and stay in the peers' sets | pendingEntriesStayWithThePeersUntilTheyJoin |
// | pending ids                      | `.restoreBackfilled`         | they join and are offered; a refused id is forgotten  | backfilledEntriesJoinAndARefusedOneIsForgotten |
// | pending ids                      | a peer offers one            | not wanted (LXMFServiceNodeOfferTests.anOfferOfAPendingEntryIsNotWanted) | there |
// | more than the storage limit      | n/a                          | the oldest are evicted and reported purged            | restoreOverTheLimitReportsThePurge |
// | a peer in the middle of a sync   | n/a                          | its link is closed, as `.rehydrate` does              | restoreMidSyncClosesTheReplacedPeersLink |
// | nothing                          | n/a                          | no change, nothing reported                           | anEmptyRestoreChangesNothing |

/// A peer's announce asking for PN stamps worth 4.
private let asksFour = PNAnnounce(timebase: 1, nodeState: true, perTransferLimit: 256, perSyncLimit: 10240,
                                  targetStampCost: 4, stampCostFlexibility: 0, peeringCost: 2)

/// A propagation entry for somebody else with a PN stamp worth at least 4.
private func stampedEntry(_ label: String) async -> (bytes: Data, tid: Data) {
    let core = Data(repeating: 0xD7, count: 16) + Data(label.utf8) + Data(repeating: 0x5E, count: LXMessage.lxmfOverhead)
    let tid = LXMFPropagation.transientId(lxmfData: core)
    // Valid through its workblock only: the tests here count workblocks (`legacyOnlyPnStamp`).
    let stamp = await legacyOnlyPnStamp(transientId: tid, targetCost: 4)
    return (core + stamp, tid)
}

/// What the host keeps of an entry it was told to store.
private func row(_ e: PropagationStore.Entry) -> PropagationStore.Entry {
    PropagationStore.Entry(transientId: e.transientId, destinationHash: e.destinationHash, lxmfData: e.lxmfData,
                           stampValue: e.stampValue, receivedAt: e.receivedAt)
}

/// A synthetic entry as a cost-0 store admits it, received `seconds` after `t0`.
private func admitted(_ byte: UInt8, at seconds: Double = 0) -> PropagationStore.Entry {
    PropagationStore.admit(lxmfData: entry(byte), receivedAt: t0.addingTimeInterval(seconds), targetStampCost: 0)!
}

@MainActor
private func counted(_ body: @MainActor () async -> Void) async -> Int {
    let counter = LXStamper.WorkblockCounter()
    await LXStamper.$workblockCounter.withValue(counter) { await body() }
    return counter.count
}

/// The regression (library level). Before: a relaunch sent every stored entry through `ingest` in the
/// reducer, one stamp workblock each. Now a node that stored three stamped entries and had offered
/// them to a peer is relaunched from what its host persisted, and the reducer derives no workblock,
/// the store holds the same entries with the same values and times, and the first sync offers the
/// peer the same ids in the same order with the cached key.
@MainActor @Test func restoreDerivesNoStampWorkblockAndOffersAsBeforeTheRestart() async {
    let ours = Identity(), peer = Identity(), dest = propagationHash(peer)
    let entries = [await stampedEntry("one"), await stampedEntry("two!"), await stampedEntry("three")]
    let key = Data(repeating: 0x4B, count: 32)

    // Before the restart: three uploads, three days apart, then a sync twelve days in (inside the
    // fourteen a peer stays reachable).
    let syncTime = t0.addingTimeInterval(12 * 86_400)
    let h1 = Harness()
    let before = await makeStore(stampedNodeState(ours, cost: 4), h1, peeringKey: { _, _ in nil })
    for (i, e) in entries.enumerated() {
        h1.now.setValue(t0.addingTimeInterval(Double(i) * 3 * 86_400))
        await send(before, .client(.endpoint(.delegate(.resourceReceived(linkID: clientLink,
            data: LXMFPropagation.container(timestamp: 1_700_000_000, entries: [e.bytes]))))))
    }
    #expect(before.state.pn.store.count == 3)
    #expect(h1.stored.value.map(\.transientId) == entries.map(\.tid))
    h1.now.setValue(syncTime)
    await hear(before, h1, peer, announce: asksFour)
    await send(before, .rehydrate(entries: [], peers: [cachedPeer(dest, announce: asksFour,
                                                                  unhandled: Set(entries.map(\.tid)), key: key)]))
    let rows = h1.stored.value.map(row)
    let peers = before.state.peering.persisted
    await send(before, .peerSyncTick)
    await established(before, Data(repeating: 0x11, count: 16), dest)
    let offeredBefore = offers(h1.log).first
    #expect(offeredBefore?.ids.count == 3)
    #expect(offeredBefore?.ids != entries.map(\.tid), "weighted by age: not ingest order")

    // The seam is live, and this is the defect: the same rows through `.rehydrate` cost a workblock each.
    let h0 = Harness()
    let old = await makeStore(stampedNodeState(ours, cost: 4), h0, peeringKey: { _, _ in nil })
    #expect(await counted { await send(old, .rehydrate(entries: rows.map(\.lxmfData), peers: peers)) } == 3)

    // After the restart.
    let h2 = Harness()
    h2.now.setValue(syncTime)
    let after = await makeStore(stampedNodeState(ours, cost: 4), h2, peeringKey: { _, _ in nil })
    await hear(after, h2, peer, announce: asksFour)
    let restore = LXMFServiceNode.Restore(entries: rows, peers: peers)   // built in the host's effect
    #expect(restore.entryCount == 3 && restore.pendingCount == 0 && restore.peerHashes == [dest])
    #expect(await counted { await send(after, .restore(restore)) } == 0)

    let ids = entries.map(\.tid)
    #expect(after.state.pn.store.transientIds == before.state.pn.store.transientIds)
    #expect(after.state.pn.store.entries(forTransientIds: ids).map(row)
            == before.state.pn.store.entries(forTransientIds: ids).map(row))
    #expect(after.state.pn.store.entries(forDestination: Data(repeating: 0xD7, count: 16)).map(\.lxmfData)
            == entries.map(\.bytes), "what a client's /get is served from")
    #expect(h2.stored.value.isEmpty, "nothing is reported stored again")
    #expect(h2.purged.value.isEmpty)
    #expect(after.state.restorePending.isEmpty)
    #expect(after.state.peering.peers[dest]?.unhandled == Set(ids))

    await send(after, .peerSyncTick)
    await established(after, Data(repeating: 0x11, count: 16), dest)
    #expect(offers(h2.log).count == 1)
    #expect(offers(h2.log).first?.ids == offeredBefore?.ids)
    #expect(offers(h2.log).first?.key == key)
}

/// Entries the host is still admitting are not in the store, so they are neither served nor offered;
/// but their ids stay in each peer's handled and unhandled sets through a sync (which drops unhandled
/// ids the store lacks) and through a prune (which an eviction triggers), so they are offered once
/// they join.
@MainActor @Test func pendingEntriesStayWithThePeersUntilTheyJoin() async {
    let h = Harness()
    var state = nodeState(Identity())
    state.pn.store.storageLimitBytes = 3 * 120
    let store = await makeStore(state, h, peeringKey: { _, _ in nil })
    let peer = Identity(), dest = propagationHash(peer)
    await hear(store, h, peer)

    // Rows 1 and 2 had values; rows 3, 4, 5 did not. The peer had handled 1 and 3; 2, 4, 5 were
    // unhandled. Id 9 is in no row at all.
    let persisted = cachedPeer(dest, handled: [tid(1), tid(3)], unhandled: [tid(2), tid(4), tid(5), tid(9)])
    await send(store, .restore(.init(entries: [admitted(1), admitted(2, at: 1)], pending: [tid(3), tid(4), tid(5)],
                                     peers: [persisted])))
    #expect(store.state.pn.store.transientIds == [tid(1), tid(2)])
    #expect(store.state.restorePending == [tid(3), tid(4), tid(5)])
    #expect(store.state.peering.peers[dest]?.handled == [tid(1), tid(3)])
    #expect(store.state.peering.peers[dest]?.unhandled == [tid(2), tid(4), tid(5)], "pruned to stored and pending")

    // A sync during the back-fill offers what is in the store and leaves the pending ids unhandled.
    await send(store, .peerSyncTick)
    let link = Data(repeating: 0x11, count: 16)
    await established(store, link, dest)
    #expect(offers(h.log).map(\.ids) == [[tid(2)]])
    #expect(store.state.peering.peers[dest]?.unhandled == [tid(2), tid(4), tid(5)])
    await respond(store, link, .bool(false))            // the peer has it
    #expect(store.state.peering.peers[dest]?.unhandled == [tid(4), tid(5)])

    // An eviction during the back-fill (two uploads take the store past three entries) prunes the
    // peers to the store; the pending ids survive it.
    h.now.setValue(t0.addingTimeInterval(10))
    await upload(store, 6, 7)
    #expect(h.purged.value == [tid(1)])
    #expect(store.state.peering.peers[dest]?.handled == [tid(2), tid(3)])
    #expect(store.state.peering.peers[dest]?.unhandled.isSuperset(of: [tid(4), tid(5)]) == true)
}

/// A back-filled batch joins the store where its received time puts it, leaves the pending set, and
/// is offered at the next sync; an id the host could not admit is forgotten by the peers.
@MainActor @Test func backfilledEntriesJoinAndARefusedOneIsForgotten() async {
    let h = Harness()
    let store = await makeStore(nodeState(Identity()), h, peeringKey: { _, _ in nil })
    let peer = Identity(), dest = propagationHash(peer)
    await hear(store, h, peer)
    let persisted = cachedPeer(dest, handled: [tid(3)], unhandled: [tid(4), tid(5), tid(6)])
    await send(store, .restore(.init(entries: [admitted(2, at: 50)], pending: [tid(3), tid(4), tid(5), tid(6)],
                                     peers: [persisted])))
    let changesBefore = h.log.value.filter { $0 == .peersChanged }.count

    // Batch one: 4 joins (it was received before 2). Nothing else moves.
    await send(store, .restoreBackfilled(.init([admitted(4, at: 10)]), refused: []))
    #expect(store.state.pn.store.transientIds == [tid(4), tid(2)])
    #expect(store.state.restorePending == [tid(3), tid(5), tid(6)])
    #expect(h.log.value.filter { $0 == .peersChanged }.count == changesBefore, "a join does not touch the peers")
    #expect(h.stored.value.isEmpty, "a join is not reported stored")

    // Batch two: 3 and 5 join, 6 was refused (its stamp did not validate).
    await send(store, .restoreBackfilled(.init([admitted(5, at: 20), admitted(3, at: 5)]), refused: [tid(6)]))
    #expect(store.state.pn.store.transientIds == [tid(3), tid(4), tid(5), tid(2)])
    #expect(store.state.restorePending.isEmpty)
    #expect(store.state.peering.peers[dest]?.handled == [tid(3)])
    #expect(store.state.peering.peers[dest]?.unhandled == [tid(4), tid(5)])
    #expect(h.log.value.filter { $0 == .peersChanged }.count == changesBefore + 1, "the refused id left a peer")

    await send(store, .peerSyncTick)
    await established(store, Data(repeating: 0x11, count: 16), dest)
    #expect(Set(offers(h.log).first?.ids ?? []) == [tid(4), tid(5)])
}

@MainActor @Test func restoreOverTheLimitReportsThePurge() async {
    let h = Harness()
    var state = nodeState(Identity())
    state.pn.store.storageLimitBytes = 2 * 120
    let store = await makeStore(state, h, peeringKey: { _, _ in nil })
    let peer = Identity(), dest = propagationHash(peer)
    await hear(store, h, peer)
    let rows = [admitted(1), admitted(2, at: 1), admitted(3, at: 2)]
    await send(store, .restore(.init(entries: rows, peers: [cachedPeer(dest, handled: [tid(1)], unhandled: [tid(2)])])))
    #expect(store.state.pn.store.transientIds == [tid(2), tid(3)])
    #expect(h.purged.value == [tid(1)], "the host deletes the evicted row")
    #expect(store.state.peering.peers[dest]?.handled == [])
    #expect(store.state.peering.peers[dest]?.unhandled == [tid(2)])
}

@MainActor @Test func restoreMidSyncClosesTheReplacedPeersLink() async {
    let h = Harness()
    let (store, dest, link) = await peerWithOfferOut(h)
    await send(store, .restore(.init(entries: [], peers: [cachedPeer(dest, unhandled: [tid(2)])])))
    #expect(closes(h.log) == [link])
    #expect(store.state.peering.peers[dest]?.state == .idle)
    #expect(store.state.peering.peers[dest]?.linkID == nil)
    #expect(store.state.peering.peers[dest]?.unhandled == [], "pruned to what the restore brought")
}

@MainActor @Test func anEmptyRestoreChangesNothing() async {
    let h = Harness()
    let store = await makeStore(nodeState(Identity()), h, peeringKey: { _, _ in nil })
    let peer = Identity()
    await hear(store, h, peer)
    await upload(store, 1)
    let was = store.state
    let logged = h.log.value
    await send(store, .restore(.init(entries: [], peers: [])))
    await send(store, .restoreBackfilled(.init([]), refused: []))
    #expect(store.state == was)
    #expect(h.log.value == logged)
    #expect(h.purged.value.isEmpty)
}

// MARK: - Purges and the peer table
//
// A peer's handled and unhandled sets hold only ids the store holds or a relaunch has still to put
// back. Reference gets that for nothing (the lists are fields of the store entries); here the node
// keeps it by naming the ids concerned at each point one can leave the store or enter a set without
// being in it, never by going through the whole store: with the store at its limit every message
// stored evicts one, and a purge that sorted the store and intersected every peer's sets with it
// held the main thread for 0.3 s at 40,000 entries and 20 peers (release build).
//
// | what happens                                         | the id                        | expected                                   | test |
// |------------------------------------------------------|-------------------------------|--------------------------------------------|------|
// | a client confirms a delivery (purge)                 | in peers' sets                | leaves every peer; no other id moves       | aPurgedEntryLeavesEveryPeerAndNothingElseDoes |
// | an upload evicts the oldest entry                    | in a peer's handled set       | leaves it; pending ids stay                | pendingEntriesStayWithThePeersUntilTheyJoin, restoreOverTheLimitReportsThePurge |
// | a purge is reported for an id the store holds again  | stored / pending              | no peer loses it                           | aPurgeReportForAnEntryStillHeldTouchesNoPeer |
// | a peer syncs us a message for this device            | never stored                  | joins no peer's sets                       | aPeerSyncedMessageForUsIsDeliveredNotStored |
// | a peer answers an offer after an offered entry went  | purged since the offer        | does not come back as handled              | anOfferAnswerDoesNotBringBackAPurgedEntry |
// | the same, the peer wants nothing                     | purged since the offer        | none: `offerResponse` marks only ids still unhandled, and the purge took it out |
// | a transfer concludes after a sent entry went         | purged during the transfer    | does not come back as handled              | aConcludedTransferDoesNotBringBackAPurgedEntry |
// | a purge, store of 500 entries or of 32,000           | in no peer's sets             | the same work                              | aPurgeCostsTheSameInALargeStoreAsInASmallOne |
// | a purge, the id in a peer's sets                     | in peers' sets                | none: each set that held it is copied once (the table is a value in observed state), so the cost follows those sets, not the store |
//
// Not modelled: the host's persistence of the table (the app's), and real links (the endpoint's
// delegate actions are sent by hand).

/// A client confirming a delivery, which is one of the three ways an entry leaves the store.
@MainActor
private func purge(_ store: TestStoreOf<Recorded>, _ bytes: UInt8...) async {
    await send(store, .pn(.messagesDelivered(transientIds: bytes.map(tid))))
}

@MainActor @Test func aPurgedEntryLeavesEveryPeerAndNothingElseDoes() async {
    let h = Harness()
    let store = await makeStore(nodeState(Identity()), h, peeringKey: { _, _ in nil })
    let a = propagationHash(Identity()), b = propagationHash(Identity())
    await upload(store, 1, 2, 3)
    await send(store, .rehydrate(entries: [], peers: [
        cachedPeer(a, handled: [tid(1), tid(2)], unhandled: [tid(3)]),
        cachedPeer(b, unhandled: [tid(1), tid(2), tid(3)]),
    ]))
    let changesBefore = h.log.value.filter { $0 == .peersChanged }.count

    await purge(store, 1)
    #expect(h.purged.value == [tid(1)], "the host deletes its row")
    #expect(store.state.pn.store.transientIds == [tid(2), tid(3)])
    #expect(store.state.peering.peers[a]?.handled == [tid(2)])
    #expect(store.state.peering.peers[a]?.unhandled == [tid(3)])
    #expect(store.state.peering.peers[b]?.handled == [])
    #expect(store.state.peering.peers[b]?.unhandled == [tid(2), tid(3)])
    #expect(h.log.value.filter { $0 == .peersChanged }.count == changesBefore + 1, "the host is told once")
}

/// The report is handled after the removal, as an action of its own. An entry that has joined the
/// store again by then (or one named that a relaunch has still to put back) is held, and its id
/// stays with every peer.
@MainActor @Test func aPurgeReportForAnEntryStillHeldTouchesNoPeer() async {
    let h = Harness()
    let store = await makeStore(nodeState(Identity()), h, peeringKey: { _, _ in nil })
    let dest = propagationHash(Identity())
    let persisted = cachedPeer(dest, handled: [tid(1), tid(4)], unhandled: [tid(2), tid(5)])
    await send(store, .restore(.init(entries: [admitted(1), admitted(2, at: 1)], pending: [tid(4), tid(5)],
                                     peers: [persisted])))
    let changesBefore = h.log.value.filter { $0 == .peersChanged }.count

    await send(store, .pn(.delegate(.purged(transientIds: [tid(1), tid(2), tid(4), tid(5)]))))
    #expect(store.state.peering.peers[dest]?.handled == [tid(1), tid(4)])
    #expect(store.state.peering.peers[dest]?.unhandled == [tid(2), tid(5)])
    #expect(h.log.value.filter { $0 == .peersChanged }.count == changesBefore, "nothing changed for the host to write")
}

/// An entry purged between our offer and the peer's answer: the answer marks every offered id the
/// peer did not ask for as handled, and that must not put the purged one back into the peer's set,
/// where nothing would take it out again.
@MainActor @Test func anOfferAnswerDoesNotBringBackAPurgedEntry() async {
    let h = Harness()
    let (store, dest, link) = await peerWithOfferOut(h, unhandled: [2, 3])
    #expect(Set(offers(h.log).first?.ids ?? []) == [tid(2), tid(3)])

    await purge(store, 2)
    #expect(store.state.peering.peers[dest]?.unhandled == [tid(3)])
    await respond(store, link, .array([.bin(tid(3))]))      // the peer wants 3; it has 2
    #expect(store.state.peering.peers[dest]?.handled == [], "2 is not held: not kept as handled")
    #expect(store.state.peering.peers[dest]?.unhandled == [tid(3)])
    let container = resources(h.log).first
    #expect(container.flatMap { LXMFPropagation.parseContainer($0)?.1 } == [entry(3)], "the transfer goes on")
}

/// The same for an entry purged while its transfer was under way: a concluded transfer marks every
/// id it sent as handled.
@MainActor @Test func aConcludedTransferDoesNotBringBackAPurgedEntry() async {
    let h = Harness()
    let (store, dest, link) = await peerWithOfferOut(h, unhandled: [2, 3])
    await respond(store, link, .bool(true))                 // the peer wants both
    #expect(resources(h.log).count == 1)

    await purge(store, 3)
    let resourceHash = Data(repeating: 0x5E, count: 32)
    await send(store, .client(.endpoint(.delegate(.resourceConcluded(linkID: link, resourceHash: resourceHash)))))
    #expect(store.state.peering.peers[dest]?.state == .idle, "the transfer concluded")
    #expect(store.state.peering.peers[dest]?.handled == [tid(2)], "3 is not held: not kept as handled")
    #expect(store.state.peering.peers[dest]?.unhandled == [])
}

/// The service node, with the main thread's CPU time for each purge report it handles.
private struct PurgeTimed: Reducer {
    typealias State = LXMFServiceNode.State
    typealias Action = LXMFServiceNode.Action
    let nanoseconds: LockIsolated<[UInt64]>

    func reduce(into state: inout State, action: Action) -> Effect<Action> {
        guard case .pn(.delegate(.purged)) = action else { return LXMFServiceNode().reduce(into: &state, action: action) }
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let effect = LXMFServiceNode().reduce(into: &state, action: action)
        let spent = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) &- start
        nanoseconds.withValue { $0.append(spent) }
        return effect
    }
}

/// A node restored with `count` entries and four peers that hold every id but those of the first
/// `loose` entries (half handled, half unhandled), and those loose ids.
@MainActor
private func restoredNode(entries count: Int, loose: Int,
                          timings: LockIsolated<[UInt64]>) -> (StoreOf<PurgeTimed>, [Data]) {
    let rows = (0..<count).map { i -> PropagationStore.Entry in
        var bytes = Data(repeating: 0xE1, count: 120)
        withUnsafeBytes(of: UInt32(i).bigEndian) { bytes.replaceSubrange(16..<20, with: $0) }
        return PropagationStore.admit(lxmfData: bytes, receivedAt: t0.addingTimeInterval(Double(i)), targetStampCost: 0)!
    }
    let ids = rows.map(\.transientId)
    let held = Array(ids.dropFirst(loose))
    let peers = (0..<4).map { p -> PNPeerTable.Peer in
        let split = held.count / 2
        return cachedPeer(Data(repeating: UInt8(0xA0 + p), count: 16),
                          handled: Set(held.prefix(split)), unhandled: Set(held.dropFirst(split)))
    }
    let store = Store(initialState: nodeState(Identity())) { PurgeTimed(nanoseconds: timings) } withDependencies: {
        $0.continuousClock = TestClock()
        $0.date = DateGenerator { t0 }
        $0.transportDate = DateGenerator { t0 }
        $0.uuid = .incrementing
        $0.tcpConnection = TCPConnection(open: { _, _ in AsyncStream { _ in } }, send: { _ in }, close: { })
    }
    store.send(.restore(.init(entries: rows, peers: peers)))
    return (store, Array(ids.prefix(loose)))
}

/// The regression's cost guard. Before: each purge sorted the whole store, built a set of its ids and
/// intersected both sets of every peer with it, so its cost grew with the store (64 times the entries,
/// at least 64 times the work). Now a purge of entries no peer holds does the same work whatever the
/// store holds.
///
/// Measured as the main thread's CPU time inside the reducer call that handles the purge report, the
/// least of twelve purges for each store, the two stores taking turns. CPU time for the same work
/// moves by two or three times on a loaded machine, so the bound is 8 against a ratio of about 1 now
/// and of 64 or more before.
@MainActor @Test func aPurgeCostsTheSameInALargeStoreAsInASmallOne() async {
    let purges = 12
    let smallTimes = LockIsolated<[UInt64]>([]), largeTimes = LockIsolated<[UInt64]>([])
    let (small, smallLoose) = restoredNode(entries: 500, loose: purges, timings: smallTimes)
    let (large, largeLoose) = restoredNode(entries: 32_000, loose: purges, timings: largeTimes)
    #expect(small.withState(\.pn.store.count) == 500)
    #expect(large.withState(\.pn.store.count) == 32_000)
    #expect(large.withState { $0.peering.persisted.map { $0.handled.count + $0.unhandled.count } }
            == Array(repeating: 32_000 - purges, count: 4))

    for i in 0..<purges {
        small.send(.pn(.messagesDelivered(transientIds: [smallLoose[i]])))
        large.send(.pn(.messagesDelivered(transientIds: [largeLoose[i]])))
    }
    #expect(smallTimes.value.count == purges && largeTimes.value.count == purges, "every purge was reported")
    #expect(large.withState(\.pn.store.count) == 32_000 - purges)
    let least = (small: Double(smallTimes.value.min() ?? 0), large: Double(largeTimes.value.min() ?? 0))
    print(String(format: "purge report, least of %d: %.1f µs with 500 entries, %.1f µs with 32,000; ratio %.2f",
                 purges, least.small / 1e3, least.large / 1e3, least.large / max(least.small, 1)))
    #expect(least.large < least.small * 8, "a purge's cost must not follow the size of the store")
}
