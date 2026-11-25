import Testing
import Foundation
import CryptoKit
import ComposableArchitecture
@testable import ReTiCATransport
@testable import ReTiCA

// Stage 2 of human-scale state: after an announce changes a destination's rows, Transport saves
// those rows, as state holds them, through `DestinationStore`.

private typealias Record = DestinationStore.Record

private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

/// A raw HEADER_1 announce (copied from TransportTests' file-private builder, with a ratchet).
private func announce(identity: Identity, hops: UInt8, emitted: UInt64, ratchet: Data? = nil,
                      randomPrefix: Data = Data(repeating: 0xA5, count: 5)) -> (Data, Data) {
    let nameHash = Destination.nameHash(appName: "app", aspects: ["svc"])
    let destHash = Destination.hash(identityHash: identity.hash, appName: "app", aspects: ["svc"])
    let randomHash = Announce.randomHash(now: emitted, randomPrefix: randomPrefix)
    let payload = Announce.buildPayload(identity: identity, destinationHash: destHash, nameHash: nameHash,
                                        randomHash: randomHash, ratchet: ratchet, appData: Data("meta".utf8))
    let packet = Packet(headerType: .header1, packetType: .announce, transportType: .broadcast,
                        destinationType: .single, context: .none, contextFlag: ratchet != nil, hops: hops,
                        destinationHash: destHash, transportId: nil, payload: payload)
    return (try! packet.packed(), destHash)
}

/// A hub's path response replaying `originalRaw` (copied from TransportTests).
private func hubPathResponse(replaying originalRaw: Data, hops: UInt8) -> Data {
    let orig = Packet(raw: originalRaw)!
    let p = Packet(headerType: .header2, packetType: .announce, transportType: .transport,
                   destinationType: orig.destinationType, context: .pathResponse,
                   contextFlag: orig.contextFlag, hops: hops, destinationHash: orig.destinationHash,
                   transportId: Data(repeating: 0x77, count: 16), payload: orig.payload)
    return try! p.packed()
}

/// A store that records every save.
private func recordingStore(_ saved: LockIsolated<[Record]>) -> DestinationStore {
    DestinationStore(save: { records in saved.withValue { $0 += records } },
                     load: { _ in [] }, expire: { _ in }, flush: {})
}

@MainActor
private func makeTransport(_ saved: LockIsolated<[Record]>, _ now: LockIsolated<Date>) -> TestStoreOf<Transport> {
    let store = TestStore(initialState: Transport.State()) { Transport() } withDependencies: {
        $0.destinationStore = recordingStore(saved)
        $0.transportDate = DateGenerator { now.value }
    }
    store.exhaustivity = .off
    return store
}

@MainActor @Test func destinationSaveAFreshAnnounceSavesItsKnownRowAndItsPath() async {
    let saved = LockIsolated<[Record]>([])
    let now = LockIsolated(t0)
    let store = makeTransport(saved, now)
    let (raw, dest) = announce(identity: Identity(), hops: 1, emitted: 100)
    await store.send(.interfaceConnected(InterfaceID("i1")))
    await store.send(.received(InterfaceID("i1"), raw))
    await store.finish()

    #expect(saved.value == [Record(hash: dest, known: store.state.knownDestinations[dest],
                                   learned: store.state.learned[dest])])
    #expect(saved.value.first?.known != nil)
    #expect(saved.value.first?.learned != nil)
}

@MainActor @Test func destinationSaveAReplayedAnnounceSavesTheKnownRowWithoutAPath() async {
    let saved = LockIsolated<[Record]>([])
    let now = LockIsolated(t0)
    let store = makeTransport(saved, now)
    let (raw, _) = announce(identity: Identity(), hops: 1, emitted: 100)
    await store.send(.interfaceConnected(InterfaceID("i1")))
    await store.send(.received(InterfaceID("i1"), raw))
    now.setValue(t0 + 5)
    await store.send(.received(InterfaceID("i1"), raw))
    await store.finish()

    #expect(saved.value.count == 2)
    #expect(saved.value.count == 2 ? saved.value[1].learned == nil : false)
    #expect(saved.value.count == 2 ? saved.value[1].known?.lastHeard == t0 + 5 : false)
}

@MainActor @Test func destinationSaveAnAnnounceThatLosesThePathStillSavesItsRatchet() async {
    let saved = LockIsolated<[Record]>([])
    let now = LockIsolated(t0)
    let store = makeTransport(saved, now)
    let identity = Identity()
    let ratchet = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
    let (first, dest) = announce(identity: identity, hops: 1, emitted: 200)
    // A fresh announce (a new random blob) emitted earlier than the path's: `shouldReplace` keeps
    // the newer emission, so this one loses the path, but its ratchet is still taken.
    let (older, _) = announce(identity: identity, hops: 1, emitted: 100, ratchet: ratchet,
                              randomPrefix: Data(repeating: 0x5A, count: 5))
    await store.send(.interfaceConnected(InterfaceID("i1")))
    await store.send(.received(InterfaceID("i1"), first))
    await store.send(.received(InterfaceID("i1"), older))
    await store.finish()

    #expect(saved.value.count == 2)
    #expect(saved.value.count == 2 ? saved.value[1].learned == nil : false)
    #expect(saved.value.count == 2 ? saved.value[1].known?.ratchet == ratchet : false)
    #expect(store.state.learned[dest]?.announceEmitted == 200)        // the first path stands
}

@MainActor @Test func destinationSaveAStrandedRouteAdoptedFromASeenAnnounceSavesThePath() async {
    let saved = LockIsolated<[Record]>([])
    let now = LockIsolated(t0)
    let store = makeTransport(saved, now)
    let radio = InterfaceID("meshtastic:radio")
    let tcp = InterfaceID("tcp:hub")
    let (raw, dest) = announce(identity: Identity(), hops: 0, emitted: 100)
    await store.send(.interfaceConnected(radio))
    await store.send(.interfaceConnected(tcp))
    await store.send(.received(radio, raw))
    await store.send(.interfaceDisconnected(radio))
    await store.send(.received(tcp, hubPathResponse(replaying: raw, hops: 1)))
    await store.finish()

    #expect(saved.value.last?.learned?.interfaceID == tcp)
    #expect(saved.value.last?.learned == store.state.learned[dest])
}

@MainActor @Test func destinationSaveAnAnnounceForOurOwnDestinationSavesNothing() async {
    let saved = LockIsolated<[Record]>([])
    let now = LockIsolated(t0)
    let store = makeTransport(saved, now)
    let identity = Identity()
    let own = Destination(kind: .single, direction: .in, appName: "app", aspects: ["svc"], identity: identity)!
    let (raw, _) = announce(identity: identity, hops: 1, emitted: 100)
    await store.send(.interfaceConnected(InterfaceID("i1")))
    await store.send(.registerLocalDestination(own))
    await store.send(.received(InterfaceID("i1"), raw))
    await store.finish()

    #expect(saved.value.isEmpty)
}

@MainActor @Test func destinationSaveARefusedAnnounceSavesNothing() async {
    let saved = LockIsolated<[Record]>([])
    let now = LockIsolated(t0)
    let store = makeTransport(saved, now)
    var (raw, _) = announce(identity: Identity(), hops: 1, emitted: 100)
    raw[raw.count - 1] ^= 0xFF          // one app-data byte flipped: the signature no longer holds
    await store.send(.interfaceConnected(InterfaceID("i1")))
    await store.send(.received(InterfaceID("i1"), raw))
    await store.finish()

    #expect(saved.value.isEmpty)
}

@MainActor @Test func destinationSaveRehydratingSavesNothing() async {
    let saved = LockIsolated<[Record]>([])
    let now = LockIsolated(t0)
    let store = makeTransport(saved, now)
    let identity = Identity()
    let hash = Data(repeating: 0xA1, count: 16)
    await store.send(.rehydrateKnownDestinations(
        [hash: KnownDestination(identity: identity, appData: nil, lastHeard: t0)]))
    await store.send(.rehydrateLearnedDestinations(
        [hash: LearnedDestination(identity: identity, appData: nil, interfaceID: InterfaceID("i1"),
                                  hops: 1, nextHop: nil, announceEmitted: 1, learnedAt: t0)]))
    await store.finish()

    #expect(saved.value.isEmpty)
}
