import Testing
import Foundation
import CryptoKit
import ComposableArchitecture
@testable import ReTiCATransport
@testable import ReTiCA

// Fixtures shared by the working-set (stage 3) library tests. Modelled on DestinationSaveTests'
// private builders, which are not moved.

let wsT0 = Date(timeIntervalSince1970: 1_700_000_000)

/// A usable X25519 ratchet public key.
func wsRatchet() -> Data {
    Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
}

/// A raw HEADER_1 announce and its destination hash. With `deliveryName`, the destination is the
/// identity's `lxmf.delivery` destination and the app data is an LXMF announce blob carrying that
/// display name and `stampCost`; without it, an `app.svc` destination with app data "meta".
func wsAnnounce(identity: Identity, hops: UInt8 = 2, emitted: UInt64 = 100, ratchet: Data? = nil,
                deliveryName: String? = nil, stampCost: Double? = nil) -> (raw: Data, hash: Data) {
    let isDelivery = deliveryName != nil
    let appName = isDelivery ? "lxmf" : "app"
    let aspects = isDelivery ? ["delivery"] : ["svc"]
    let nameHash = Destination.nameHash(appName: appName, aspects: aspects)
    let destHash = Destination.hash(identityHash: identity.hash, appName: appName, aspects: aspects)
    let appData = isDelivery
        ? LXMFAnnounceData.pack(displayName: deliveryName, stampCost: stampCost, ratchet: ratchet != nil)
        : Data("meta".utf8)
    let randomHash = Announce.randomHash(now: emitted, randomPrefix: Data(repeating: 0xA5, count: 5))
    let payload = Announce.buildPayload(identity: identity, destinationHash: destHash, nameHash: nameHash,
                                        randomHash: randomHash, ratchet: ratchet, appData: appData)
    let packet = Packet(headerType: .header1, packetType: .announce, transportType: .broadcast,
                        destinationType: .single, context: .none, contextFlag: ratchet != nil, hops: hops,
                        destinationHash: destHash, transportId: nil, payload: payload)
    return (try! packet.packed(), destHash)
}

/// The ingest for `raw` as the reducer would build it, on interface "i1".
func wsIngest(_ raw: Data, at receivedAt: Date = wsT0, required: Double = 0,
              enforce: Bool = false) -> AnnounceIngest {
    AnnounceIngest(raw: raw, interfaceID: InterfaceID("i1"), requiredStampValue: required,
                   enforceStamp: enforce, receivedAt: receivedAt)
}

/// A stored record for `identity`'s `app.svc` destination: a learned row at `emitted`/`hops` and a
/// known row carrying `ratchet` received at `ratchetReceived`, all heard at `wsT0`.
func wsStored(identity: Identity, hash: Data, emitted: UInt64, hops: UInt8,
              ratchet: Data? = nil, ratchetReceived: Date? = nil) -> DestinationStore.Record {
    DestinationStore.Record(
        hash: hash,
        known: KnownDestination(identity: identity, appData: Data("meta".utf8), lastHeard: wsT0,
                                ratchet: ratchet, ratchetReceived: ratchetReceived),
        learned: LearnedDestination(identity: identity, appData: Data("meta".utf8),
                                    interfaceID: InterfaceID("i1"), hops: hops, nextHop: hash,
                                    announceEmitted: emitted, learnedAt: wsT0))
}
