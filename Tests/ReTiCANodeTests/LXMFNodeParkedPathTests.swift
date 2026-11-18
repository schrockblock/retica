import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCATransport

/// A destination parked in `.awaitingPath` must leave the park once Transport holds a usable route
/// to it, even when no `.pathLearned` ever comes: the answers to its path requests are usually a
/// hub's cached copy of the very announce that route came from, which never beats it. Seen on a
/// device (2026-11-11): the propagation node was parked at launch, before the saved paths loaded,
/// then re-requested five times and gave up, so every fallback copy failed with a good route held.
/// A route a link has just FAILED on is the exception: the router does not retry it.

private let iface = InterfaceID("parked-path-iface")

@MainActor
private func makeNode(_ me: Identity, _ clock: TestClock<Duration>,
                      now: LockIsolated<Date> = LockIsolated(Date(timeIntervalSince1970: 1700000000)))
    -> TestStoreOf<LXMFNode> {
    let store = TestStore(initialState: LXMFNode.State(identity: me, endpoint: TransportEndpoint.State())) {
        LXMFNode()
    } withDependencies: {
        $0.continuousClock = clock
        $0.date = DateGenerator { now.value }
        $0.uuid = .incrementing
    }
    store.exhaustivity = .off
    return store
}

private func route(to peer: Identity) -> [Data: LearnedDestination] {
    let dest = LXMessage.deliveryHash(identityHash: peer.hash)
    return [dest: LearnedDestination(identity: peer, appData: nil, ratchet: nil, interfaceID: iface, hops: 1,
                                     nextHop: dest, announceEmitted: 0, learnedAt: Date(timeIntervalSince1970: 0))]
}

/// The announce a peer's `lxmf.delivery` destination emits, heard directly (hops 0). A later
/// `emitted` with another `blob` byte is a fresh announce; the defaults are the first one.
private func deliveryAnnounce(of peer: Identity, emitted: UInt64 = 1_700_000_000, blob: UInt8 = 0x02,
                              name: String = "Peer", stampCost: Double? = nil) -> Data {
    let dest = Destination(kind: .single, direction: .in, appName: LXMessage.appName,
                           aspects: LXMessage.deliveryAspects, identity: peer)!
    let randomHash = Announce.randomHash(now: emitted, randomPrefix: Data(repeating: blob, count: 5))
    let payload = Announce.buildPayload(identity: peer, destinationHash: dest.hash, nameHash: dest.nameHash,
                                        randomHash: randomHash,
                                        appData: LXMFAnnounceData.pack(displayName: name, stampCost: stampCost))
    return try! Packet.announce(from: dest, payload: payload).packed()
}

/// A hub's answer to a path request: the announce it cached, resent as a path response one hop on
/// (RNS Transport.py:928). Same payload, so the same random blob the route was learned from.
private func hubPathResponse(replaying originalRaw: Data) -> Data {
    let orig = Packet(raw: originalRaw)!
    let p = Packet(headerType: .header2, packetType: .announce, transportType: .transport,
                   destinationType: orig.destinationType, context: .pathResponse,
                   contextFlag: orig.contextFlag, hops: 1, destinationHash: orig.destinationHash,
                   transportId: Data(repeating: 0x77, count: 16), payload: orig.payload)
    return try! p.packed()
}

/// Hand the router a direct message for `dest`, as `LXMFNode` does after stamping.
@MainActor
private func routerSend(_ store: TestStoreOf<LXMFNode>, from me: Identity, to dest: Data) async {
    let message = LXMessage.create(source: me, destinationHash: dest, timestamp: 1700000000,
                                   title: Data(), content: Data("hi".utf8))
    await store.send(.router(.send(message: message, desiredMethod: .direct)))
    await store.skipReceivedActions(strict: false)
}

@Suite @MainActor struct LXMFNodeParkedPathTests {
    /// The device trace: parked before the saved paths loaded, the route restored meanwhile, and the
    /// next park deadline must open the link rather than ask again.
    @Test func aParkedDestinationConnectsOnceTransportHoldsARoute() async {
        let me = Identity(), peer = Identity(), clock = TestClock()
        let dest = LXMessage.deliveryHash(identityHash: peer.hash)
        let store = makeNode(me, clock)
        await store.send(.endpoint(.transport(.interfaceConnected(iface, .tcp))))
        await routerSend(store, from: me, to: dest)
        #expect(store.state.router.directLinks[dest] == .awaitingPath, "no route yet: parked")
        await store.send(.endpoint(.transport(.rehydrateLearnedDestinations(route(to: peer)))))
        await clock.advance(by: .seconds(LXMFDelivery.pathRequestWaitSeconds))
        await store.skipReceivedActions(strict: false)
        #expect(store.state.router.directLinks[dest] == .establishing)
    }

    /// A route whose link just timed out is not handed straight back to the router.
    @Test func aRouteALinkJustFailedOnIsNotRetried() async {
        let me = Identity(), peer = Identity(), clock = TestClock()
        let dest = LXMessage.deliveryHash(identityHash: peer.hash)
        let store = makeNode(me, clock)
        await store.send(.endpoint(.transport(.interfaceConnected(iface, .tcp))))
        await store.send(.endpoint(.transport(.rehydrateLearnedDestinations(route(to: peer)))))
        await routerSend(store, from: me, to: dest)
        #expect(store.state.router.directLinks[dest] == .establishing)
        await store.send(.endpoint(.delegate(.linkFailed(destinationHash: dest, reason: .establishmentTimedOut))))
        await store.skipReceivedActions(strict: false)
        #expect(store.state.router.directLinks[dest] == .awaitingPath)
        await clock.advance(by: .seconds(LXMFDelivery.pathRequestWaitSeconds))
        await store.skipReceivedActions(strict: false)
        #expect(store.state.router.directLinks[dest] == .awaitingPath, "still waiting for a different route")
    }

    /// The device trace (2026-11-17): a link to the propagation node timed out, the router parked
    /// and asked for a path, and the hub answered within a second with the announce the route came
    /// from. That answer is the network standing by the route, so the park ends and the link is
    /// retried, within the establishment budget. Dropped as a replay instead, the park ran out five
    /// times per send for hours, until the node's next announce.
    @Test func aHubsAnswerToTheParksPathRequestReopensTheLink() async {
        let me = Identity(), peer = Identity(), clock = TestClock()
        let dest = LXMessage.deliveryHash(identityHash: peer.hash)
        let announce = deliveryAnnounce(of: peer)
        let store = makeNode(me, clock)
        await store.send(.endpoint(.transport(.interfaceConnected(iface, .tcp))))
        await store.send(.endpoint(.transport(.received(iface, announce))))
        await store.skipReceivedActions(strict: false)
        await routerSend(store, from: me, to: dest)
        #expect(store.state.router.directLinks[dest] == .establishing)
        await store.send(.endpoint(.delegate(.linkFailed(destinationHash: dest, reason: .establishmentTimedOut))))
        await store.skipReceivedActions(strict: false)
        #expect(store.state.router.directLinks[dest] == .awaitingPath)

        await store.send(.endpoint(.transport(.received(iface, hubPathResponse(replaying: announce)))))
        await store.skipReceivedActions(strict: false)
        #expect(store.state.router.directLinks[dest] == .establishing, "the hub's answer ends the park")
    }

    /// The same answer, ten minutes after the contact was last heard. It confirms the route, so the
    /// park still ends, but it is the hub's cached copy of an old announce, not the contact speaking:
    /// what the contact list shows (when last heard, name, stamp cost) stays as it was. Reported as
    /// an announce instead, a send to a contact who had switched off made them look just heard.
    @Test func aHubsAnswerToTheParkEndsItWithoutRefreshingTheContact() async {
        let me = Identity(), peer = Identity(), clock = TestClock()
        let now = LockIsolated(Date(timeIntervalSince1970: 1_700_000_000))
        let dest = LXMessage.deliveryHash(identityHash: peer.hash)
        let announce = deliveryAnnounce(of: peer, stampCost: 8)
        let store = makeNode(me, clock, now: now)
        await store.send(.endpoint(.transport(.interfaceConnected(iface, .tcp))))
        await store.send(.endpoint(.transport(.received(iface, announce))))
        await store.skipReceivedActions(strict: false)
        let heard = store.state.learnedPeers[dest]
        #expect(heard?.learnedAt == Date(timeIntervalSince1970: 1_700_000_000))
        #expect(heard?.displayName == "Peer")
        #expect(heard?.stampCost == 8)
        await routerSend(store, from: me, to: dest)
        await store.send(.endpoint(.delegate(.linkFailed(destinationHash: dest, reason: .establishmentTimedOut))))
        await store.skipReceivedActions(strict: false)
        #expect(store.state.router.directLinks[dest] == .awaitingPath)

        now.setValue(Date(timeIntervalSince1970: 1_700_000_600))
        await store.send(.endpoint(.transport(.received(iface, hubPathResponse(replaying: announce)))))
        await store.skipReceivedActions(strict: false)
        #expect(store.state.router.directLinks[dest] == .establishing, "the hub's answer still ends the park")
        #expect(store.state.learnedPeers[dest] == heard, "a replayed announce is not the contact being heard")
    }

    /// The hub keeps answering for a route that stays dead (the contact switched off): each answer
    /// ends the park and costs one link attempt from the establishment budget, so the cycle "link
    /// fails, park, the hub answers, link again" stops at `LXMFDelivery.maxAttempts` attempts and
    /// the router gives up on the destination.
    @Test func aRouteThatStaysDeadIsTriedOnlyUntilTheEstablishmentBudgetIsSpent() async {
        let me = Identity(), peer = Identity(), clock = TestClock()
        let dest = LXMessage.deliveryHash(identityHash: peer.hash)
        let announce = deliveryAnnounce(of: peer)
        let store = makeNode(me, clock)
        await store.send(.endpoint(.transport(.interfaceConnected(iface, .tcp))))
        await store.send(.endpoint(.transport(.received(iface, announce))))
        await store.skipReceivedActions(strict: false)
        await routerSend(store, from: me, to: dest)
        var linkAttempts = 0
        for _ in 0..<(LXMFDelivery.maxAttempts + 3) {
            guard store.state.router.directLinks[dest] == .establishing else { break }
            linkAttempts += 1
            await store.send(.endpoint(.delegate(.linkFailed(destinationHash: dest, reason: .establishmentTimedOut))))
            await store.skipReceivedActions(strict: false)
            await store.send(.endpoint(.transport(.received(iface, hubPathResponse(replaying: announce)))))
            await store.skipReceivedActions(strict: false)
        }
        #expect(linkAttempts == LXMFDelivery.maxAttempts)
        #expect(store.state.router.directLinks[dest] == nil, "the router gave up on the destination")
        #expect(store.state.router.outboundQueue[dest] == nil, "and failed what was queued for it")
    }

    /// The contact was heard over a radio that has since gone; a hub still caches the same announce.
    /// A send to them parks (the only route is on the gone radio), and the hub's answer moves the
    /// route onto the hub: the send leaves the park and opens a link over the hub. The answer is the
    /// announce already taken from the radio, so what the contact list shows stays as it was.
    @Test func aHubsCopyOfAnAnnounceFromAGoneInterfaceReleasesTheSendWithoutRefreshingTheContact() async {
        let me = Identity(), peer = Identity(), clock = TestClock()
        let radio = InterfaceID("parked-path-radio")
        let now = LockIsolated(Date(timeIntervalSince1970: 1_700_000_000))
        let dest = LXMessage.deliveryHash(identityHash: peer.hash)
        let announce = deliveryAnnounce(of: peer, stampCost: 8)
        let store = makeNode(me, clock, now: now)
        await store.send(.endpoint(.transport(.interfaceConnected(radio, .tcp))))
        await store.send(.endpoint(.transport(.interfaceConnected(iface, .tcp))))
        await store.send(.endpoint(.transport(.received(radio, announce))))
        await store.skipReceivedActions(strict: false)
        let heard = store.state.learnedPeers[dest]
        #expect(heard?.learnedAt == Date(timeIntervalSince1970: 1_700_000_000))
        await store.send(.endpoint(.transport(.interfaceDisconnected(radio))))
        await store.skipReceivedActions(strict: false)
        await routerSend(store, from: me, to: dest)
        #expect(store.state.router.directLinks[dest] == .awaitingPath, "the only route is on the gone radio")

        now.setValue(Date(timeIntervalSince1970: 1_700_000_600))
        await store.send(.endpoint(.transport(.received(iface, hubPathResponse(replaying: announce)))))
        await store.skipReceivedActions(strict: false)
        #expect(store.state.endpoint.transport.learned[dest]?.interfaceID == iface, "the route moved to the hub")
        #expect(store.state.router.directLinks[dest] == .establishing, "the hub's copy ends the park")
        #expect(store.state.endpoint.links.contains { $0.destinationHash == dest && $0.interfaceID == iface },
                "and the link goes out over the hub")
        #expect(store.state.learnedPeers[dest] == heard, "a copy of an announce already taken is not the contact being heard")
    }

    /// The same, but the contact announces again and that reaches us over the hub: it is the
    /// contact speaking, so the contact list is refreshed.
    @Test func aFreshAnnounceOverANewInterfaceRefreshesTheContact() async {
        let me = Identity(), peer = Identity(), clock = TestClock()
        let radio = InterfaceID("parked-path-radio")
        let now = LockIsolated(Date(timeIntervalSince1970: 1_700_000_000))
        let dest = LXMessage.deliveryHash(identityHash: peer.hash)
        let store = makeNode(me, clock, now: now)
        await store.send(.endpoint(.transport(.interfaceConnected(radio, .tcp))))
        await store.send(.endpoint(.transport(.interfaceConnected(iface, .tcp))))
        await store.send(.endpoint(.transport(.received(radio, deliveryAnnounce(of: peer, stampCost: 8)))))
        await store.skipReceivedActions(strict: false)
        await store.send(.endpoint(.transport(.interfaceDisconnected(radio))))
        await store.skipReceivedActions(strict: false)

        now.setValue(Date(timeIntervalSince1970: 1_700_000_600))
        let fresh = deliveryAnnounce(of: peer, emitted: 1_700_000_600, blob: 0x03, name: "Peer, renamed", stampCost: 12)
        await store.send(.endpoint(.transport(.received(iface, hubPathResponse(replaying: fresh)))))
        await store.skipReceivedActions(strict: false)
        #expect(store.state.endpoint.transport.learned[dest]?.interfaceID == iface)
        #expect(store.state.learnedPeers[dest]?.learnedAt == Date(timeIntervalSince1970: 1_700_000_600))
        #expect(store.state.learnedPeers[dest]?.displayName == "Peer, renamed")
        #expect(store.state.learnedPeers[dest]?.stampCost == 12)
    }

    /// A fresh announce from the contact (a new random blob, emitted later) still updates what the
    /// contact list shows.
    @Test func aFreshAnnounceStillRefreshesTheContact() async {
        let me = Identity(), peer = Identity(), clock = TestClock()
        let now = LockIsolated(Date(timeIntervalSince1970: 1_700_000_000))
        let dest = LXMessage.deliveryHash(identityHash: peer.hash)
        let store = makeNode(me, clock, now: now)
        await store.send(.endpoint(.transport(.interfaceConnected(iface, .tcp))))
        await store.send(.endpoint(.transport(.received(iface, deliveryAnnounce(of: peer, stampCost: 8)))))
        await store.skipReceivedActions(strict: false)
        #expect(store.state.learnedPeers[dest]?.learnedAt == Date(timeIntervalSince1970: 1_700_000_000))

        now.setValue(Date(timeIntervalSince1970: 1_700_000_600))
        let fresh = deliveryAnnounce(of: peer, emitted: 1_700_000_600, blob: 0x03, name: "Peer, renamed", stampCost: 12)
        await store.send(.endpoint(.transport(.received(iface, fresh))))
        await store.skipReceivedActions(strict: false)
        #expect(store.state.learnedPeers[dest] == LXMFNode.LearnedPeer(
            displayName: "Peer, renamed", stampCost: 12,
            supportsCompression: store.state.learnedPeers[dest]?.supportsCompression ?? false,
            learnedAt: Date(timeIntervalSince1970: 1_700_000_600)))
    }
}
