import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCATransport
@testable import ReTiCAInterfaces

// The limits a node applies to an incoming Resource, per local destination, kept in the link
// plane (`LinkPlane.State.incomingResourceLimits`). Reference: `lxmf.delivery` refuses over
// `delivery_per_transfer_limit` (LXMF 1.3.0 LXMRouter.py:2313-2320), `lxmf.propagation` over
// `propagation_per_sync_limit` (:2555-2559), which is never below the per-transfer limit (:185-186).

private func endpoint() -> TransportEndpoint.State {
    .tcp(TCPEndpoint.State(host: "h", port: 4242, reconnectOnDrop: false))
}

@Test func theDeliveryDestinationRefusesOverTheDeliveryLimit() {
    let identity = Identity()
    let delivery = LXMessage.deliveryHash(identityHash: identity.hash)
    var state = LXMFNode.State(identity: identity, endpoint: endpoint())
    #expect(state.deliveryTransferLimitKB == 1000)
    #expect(state.endpoint.linkPlane.incomingResourceLimits == [delivery: 1_000_000])
    state.deliveryTransferLimitKB = 70
    #expect(state.endpoint.linkPlane.incomingResourceLimits == [delivery: 70_000])
}

@Test func thePropagationDestinationRefusesOverTheSyncLimit() {
    let identity = Identity()
    let propagation = Destination.hash(identityHash: identity.hash, appName: LXMessage.appName, aspects: ["propagation"])
    var state = LXMFServiceNode.State(identity: identity, endpoint: endpoint())
    #expect(state.propagationTransferLimitKB == 256 && state.propagationSyncLimitKB == 10_240)
    #expect(state.client.endpoint.linkPlane.incomingResourceLimits[propagation] == 10_240_000)
    state.propagationTransferLimitKB = 64
    state.propagationSyncLimitKB = 70
    #expect(state.client.endpoint.linkPlane.incomingResourceLimits[propagation] == 70_000)
    // Never below the per-transfer limit, as reference raises it.
    state.propagationSyncLimitKB = 16
    #expect(state.effectivePropagationSyncLimitKB == 64)
    #expect(state.client.endpoint.linkPlane.incomingResourceLimits[propagation] == 64_000)
}

/// A 0 (or, for the node, a negative) limit is never stored, applied or announced: it is raised to
/// 1 KB. Announcing 0 makes a reference peer mark every message handled and drop it for good
/// (LXMPeer.py:370-378); a 0 delivery limit would refuse every delivery and make a node serve this
/// client nothing (LXMRouter.py:1765).
@MainActor @Test func aZeroOrNegativeLimitIsRaisedToOneKilobyteEverywhere() async throws {
    let identity = Identity()
    let delivery = LXMessage.deliveryHash(identityHash: identity.hash)
    var client = LXMFNode.State(identity: identity, endpoint: endpoint())
    client.deliveryTransferLimitKB = 0
    #expect(client.deliveryTransferLimitKB == 1)
    #expect(client.endpoint.linkPlane.incomingResourceLimits[delivery] == 1000)

    let propagation = Destination.hash(identityHash: identity.hash, appName: LXMessage.appName, aspects: ["propagation"])
    var node = LXMFServiceNode.State(identity: identity, endpoint: endpoint(), targetStampCost: 1)
    node.propagationTransferLimitKB = 0
    node.propagationSyncLimitKB = -5
    #expect(node.propagationTransferLimitKB == 1 && node.propagationSyncLimitKB == 1)
    #expect(node.client.endpoint.linkPlane.incomingResourceLimits[propagation] == 1000)

    // What goes on the wire, parsed back out of the announce.
    node.nodeModeEnabled = true
    let store = TestStore(initialState: node) { LXMFServiceNode() } withDependencies: {
        $0.continuousClock = TestClock()
        $0.date = .constant(Date(timeIntervalSince1970: 1700000000.5))
        $0.uuid = .incrementing
        $0.tcpConnection = TCPConnection(open: { _, _ in AsyncStream { _ in } }, send: { _ in }, close: { })
    }
    store.exhaustivity = .off
    let captured = LockIsolated<Data?>(nil)
    await store.send(.registerPropagation)
    await store.receive { action in
        if case let .client(.endpoint(.announce(_, appData))) = action { captured.setValue(appData); return true }
        return false
    }
    let announced = try #require(PNAnnounce.parse(captured.value ?? Data()))
    #expect(announced.perTransferLimit == 1 && announced.perSyncLimit == 1)
}

// MARK: Links we open
//
// Reference makes the direct link it opened to an `lxmf.delivery` destination a delivery link once
// it has delivered (backchannel identification, LXMRouter.py:3069-3081 → `delivery_link_established`,
// ACCEPT_APP with the delivery limit), so a plain Resource back over it is refused over the limit.
// Every other link an app opens keeps the strategy the app gives it: an app pushing large blobs as
// plain Resources over its own link (Nbhd's `nbhd.sync`, up to 26 MB) must not inherit LXMF's limit.
// Each test runs the three real pieces in turn: LXMFNode asks for the link, LinkPlane creates it, and
// the created link session meets an advertisement.

private let linkKey = Data(repeating: 0x07, count: 64)
private let ourLinkID = Data(repeating: 0xA7, count: 16)

/// A node with a delivery limit of `limitKB` that has heard `peer` as both an `lxmf.delivery`
/// destination and an app's own `nbhd.sync` destination.
@MainActor
private func nodeThatHeard(_ peer: Identity, limitKB: UInt64) -> (TestStoreOf<LXMFNode>, delivery: Data, app: Data) {
    let delivery = LXMessage.deliveryHash(identityHash: peer.hash)
    let app = Destination.hash(identityHash: peer.hash, appName: "nbhd", aspects: ["sync"])
    var state = LXMFNode.State(identity: Identity(), endpoint: endpoint())
    state.deliveryTransferLimitKB = limitKB
    for hash in [delivery, app] {
        state.endpoint.transport.learned[hash] = LearnedDestination(
            identity: peer, appData: nil, ratchet: nil, interfaceID: InterfaceID("tcp"),
            hops: 1, nextHop: nil, announceEmitted: 0)
    }
    let store = TestStore(initialState: state) { LXMFNode() } withDependencies: {
        $0.continuousClock = TestClock()
        $0.date = .constant(Date(timeIntervalSince1970: 1700000000.5))
        $0.uuid = .incrementing
        $0.tcpConnection = TCPConnection(open: { _, _ in AsyncStream { _ in } }, send: { _ in }, close: { })
    }
    store.exhaustivity = .off
    return (store, delivery, app)
}

/// The link `plane` creates for `.openLink` to `destination`, made active, as a session store.
@MainActor
private func openedLink(_ plane: LinkPlane.State, to destination: Data, peer: Identity) async
    -> (LinkPlane.State, TestStoreOf<LinkSession>) {
    var start = plane
    start.links = []
    let planeStore = TestStore(initialState: start) { LinkPlane() } withDependencies: {
        $0.continuousClock = TestClock()
        $0.date = .constant(Date(timeIntervalSince1970: 1700000000.5))
        $0.uuid = .incrementing
    }
    planeStore.exhaustivity = .off
    await planeStore.send(.openLink(initiatorTo: peer, destinationHash: destination,
                                    interfaceID: InterfaceID("tcp"), relayNextHop: nil))
    var link = planeStore.state.links.first!
    #expect(link.role == .initiator)
    link.status = .active
    link.sessionKey = linkKey
    link.linkID = ourLinkID
    link.rtt = 1
    let session = TestStore(initialState: link) { LinkSession() } withDependencies: {
        $0.continuousClock = TestClock()
        $0.date = .constant(Date(timeIntervalSince1970: 0))
        $0.uuid = .incrementing
    }
    session.exhaustivity = .off
    let after = planeStore.state
    await planeStore.skipInFlightEffects(strict: false)
    return (after, session)
}

/// A peer's advertisement of a plain Resource of `size` bytes ('x', so it is quick to build).
private func advertisement(of size: Int) -> (packet: Data, hash: Data) {
    let sender = ResourceTransfer.State(sending: Data(repeating: 0x78, count: size), linkID: ourLinkID,
                                        sessionKey: linkKey, interfaceID: InterfaceID("tcp"),
                                        prefix: Data([0, 1, 2, 3]), randomHash: Data([4, 5, 6, 7]), sdu: 464)
    let p = Packet(headerType: .header1, packetType: .data, transportType: .broadcast,
                   destinationType: .link, context: .resourceAdvertisement, contextFlag: false, hops: 0,
                   destinationHash: ourLinkID, transportId: nil,
                   payload: Link.encrypt(sender.advertisement!.pack(), sessionKey: linkKey))
    return (try! p.packed(), sender.resourceHash)
}

@MainActor @Test func theDirectLinkLXMFOpensToADeliveryDestinationRefusesOverTheDeliveryLimit() async {
    let peer = Identity()
    let (node, delivery, _) = nodeThatHeard(peer, limitKB: 70)
    await node.send(.router(.delegate(.requestLink(destinationHash: delivery))))
    #expect(node.state.endpoint.linkPlane.initiatorResourceLimits[delivery] == 70_000)
    let (plane, session) = await openedLink(node.state.endpoint.linkPlane, to: delivery, peer: peer)
    #expect(session.state.incomingResourceLimit == 70_000)
    #expect(plane.initiatorResourceLimits[delivery] == nil, "consumed by the link it was for")
    let (packet, hash) = advertisement(of: 70_001)
    await session.send(.received(packet))
    #expect(session.state.transfers.isEmpty, "refused")
    await session.receive { action in
        guard case let .delegate(.transmit(_, raw)) = action, let p = Packet(raw: raw) else { return false }
        return p.context == .resourceReceiverCancel && Link.decrypt(p.payload, sessionKey: linkKey) == hash
    }
}

@MainActor @Test func aLinkTheAppOpensToItsOwnDestinationAcceptsAResourceOverOneMegabyte() async {
    let peer = Identity()
    let (node, delivery, app) = nodeThatHeard(peer, limitKB: 1000)
    // The app's own link (Nbhd opens `nbhd.sync` this way), after LXMF has linked to the same peer.
    await node.send(.router(.delegate(.requestLink(destinationHash: delivery))))
    await node.send(.endpoint(.openLink(destinationHash: app)))
    #expect(node.state.endpoint.linkPlane.initiatorResourceLimits[app] == nil)
    let (_, session) = await openedLink(node.state.endpoint.linkPlane, to: app, peer: peer)
    #expect(session.state.incomingResourceLimit == nil)
    let (packet, _) = advertisement(of: 1_040_000)
    await session.send(.received(packet))
    #expect(session.state.transfers.count == 1, "a 1.04 MB plain Resource on the app's own link is accepted")
    if let id = session.state.transfers.first?.id {
        await session.send(.transfer(.element(id: id, action: .cancel)))
    }
}

@Test func kilobytesThatOverflowAreNoLimitNotATrap() {
    #expect(LXMFNode.bytes(kilobytes: 1000) == 1_000_000)
    #expect(LXMFNode.bytes(kilobytes: .max) == Int.max)
}
