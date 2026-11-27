import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCATransport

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

@Test func kilobytesThatOverflowAreNoLimitNotATrap() {
    #expect(LXMFNode.bytes(kilobytes: 1000) == 1_000_000)
    #expect(LXMFNode.bytes(kilobytes: .max) == Int.max)
}
