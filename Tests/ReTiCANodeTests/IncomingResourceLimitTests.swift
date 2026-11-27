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
    #expect(client.endpoint.linkPlane.initiatorResourceLimit == 1000)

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

/// The delivery limit also holds on a link WE open: reference makes our direct link a delivery link
/// once a message has gone over it (backchannel identification, LXMRouter.py:3069-3081 →
/// `delivery_link_established`, ACCEPT_APP with the delivery limit), so a peer's message back over
/// it is refused over the limit. Every initiator link is created with the node's delivery limit.
@MainActor @Test func aLinkWeOpenRefusesOverTheDeliveryLimitToo() async {
    var state = LXMFNode.State(identity: Identity(), endpoint: endpoint())
    state.deliveryTransferLimitKB = 70
    var plane = state.endpoint.linkPlane
    #expect(plane.initiatorResourceLimit == 70_000)
    plane.links = []
    let store = TestStore(initialState: plane) { LinkPlane() } withDependencies: {
        $0.continuousClock = TestClock()
        $0.date = .constant(Date(timeIntervalSince1970: 1700000000.5))
        $0.uuid = .incrementing
    }
    store.exhaustivity = .off
    await store.send(.openLink(initiatorTo: Identity(), destinationHash: Data(repeating: 0xD1, count: 16),
                               interfaceID: InterfaceID("tcp"), relayNextHop: nil))
    #expect(store.state.links.count == 1)
    #expect(store.state.links.first?.role == .initiator)
    #expect(store.state.links.first?.incomingResourceLimit == 70_000)
    await store.skipInFlightEffects(strict: false)
}

@Test func kilobytesThatOverflowAreNoLimitNotATrap() {
    #expect(LXMFNode.bytes(kilobytes: 1000) == 1_000_000)
    #expect(LXMFNode.bytes(kilobytes: .max) == Int.max)
}
