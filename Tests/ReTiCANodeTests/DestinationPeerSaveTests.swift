import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCATransport

// Stage 2 of human-scale state: after LXMFNode stores a learned peer, it saves the peer row through
// `DestinationStore`; `destinationRecord(for:)` reads a destination's three rows from state.

private typealias Record = DestinationStore.Record

private let iface = InterfaceID("peer-save-iface")
private let sentAt: TimeInterval = 1_700_000_000.5

/// `peer`'s LXMF delivery announce (copied from LXMFNodeFirstSendStampTests).
private func deliveryAnnounce(of peer: Identity, stampCost: Double?) -> Data {
    let dest = Destination(kind: .single, direction: .in, appName: LXMessage.appName,
                           aspects: LXMessage.deliveryAspects, identity: peer)!
    let randomHash = Announce.randomHash(now: 1_700_000_000, randomPrefix: Data(repeating: 0x02, count: 5))
    let payload = Announce.buildPayload(identity: peer, destinationHash: dest.hash, nameHash: dest.nameHash,
                                        randomHash: randomHash,
                                        appData: LXMFAnnounceData.pack(displayName: "Peer", stampCost: stampCost))
    return try! Packet.announce(from: dest, payload: payload).packed()
}

@MainActor
private func makeNode(_ destinations: DestinationStore) async -> TestStoreOf<LXMFNode> {
    let store = TestStore(initialState: LXMFNode.State(identity: Identity(), endpoint: TransportEndpoint.State())) {
        LXMFNode()
    } withDependencies: {
        $0.continuousClock = TestClock()
        $0.date = .constant(Date(timeIntervalSince1970: sentAt))
        $0.uuid = .incrementing
        $0.destinationStore = destinations
    }
    store.exhaustivity = .off
    await store.send(.endpoint(.transport(.interfaceConnected(iface, .tcp))))
    return store
}

/// Hears the announce and waits until Transport has learned its path.
@MainActor
private func hearAnnounce(_ store: TestStoreOf<LXMFNode>, of peer: Identity, stampCost: Double?) async {
    await store.send(.endpoint(.transport(.received(iface, deliveryAnnounce(of: peer, stampCost: stampCost)))))
    await store.receive({ action in
        if case .endpoint(.delegate(.pathLearned)) = action { return true }
        return false
    }, timeout: .seconds(5))
    await store.skipReceivedActions(strict: false)
}

/// Saves run in effects; waits (real time, up to 2 s) until `done` holds.
@MainActor
private func waitUntil(_ done: @MainActor () async -> Bool) async {
    for _ in 0..<200 {
        if await done() { return }
        try? await Task.sleep(for: .milliseconds(10))
    }
}

@MainActor @Test func destinationSaveADeliveryAnnounceSavesThePeerRow() async {
    let saved = LockIsolated<[Record]>([])
    let store = await makeNode(DestinationStore(save: { r in saved.withValue { $0 += r } },
                                                load: { _ in [] }, expire: { _ in }, flush: {}))
    let peer = Identity()
    let h = LXMessage.deliveryHash(identityHash: peer.hash)
    await hearAnnounce(store, of: peer, stampCost: 8)
    await waitUntil { saved.value.contains { $0.peer != nil } }

    let compression = LXMFAnnounceData.parse(LXMFAnnounceData.pack(displayName: "Peer", stampCost: 8))!
        .supportsCompression
    let peerSaves = saved.value.filter { $0.peer != nil }
    #expect(peerSaves == [Record(hash: h, peer: DestinationStore.Peer(
        displayName: "Peer", stampCost: 8, supportsCompression: compression,
        learnedAt: Date(timeIntervalSince1970: sentAt)))])
}

@MainActor @Test func destinationSaveOneDeliveryAnnounceLeavesAllThreePartsInTheStore() async {
    let destinations = DestinationStore.inMemory()
    let store = await makeNode(destinations)
    let peer = Identity()
    let h = LXMessage.deliveryHash(identityHash: peer.hash)
    await hearAnnounce(store, of: peer, stampCost: 8)
    await waitUntil { await destinations.load([h]).first?.peer != nil }

    let held = await destinations.load([h])
    #expect(held == [store.state.destinationRecord(for: h)])
    #expect(held.first?.known == store.state.endpoint.transport.knownDestinations[h])
    #expect(held.first?.learned == store.state.endpoint.transport.learned[h])
    #expect(held.first?.known != nil)
    #expect(held.first?.learned != nil)
    #expect(held.first?.peer?.stampCost == 8)
    #expect(store.state.destinationRecord(for: Data(repeating: 0xEE, count: 16)).isEmpty)
}
