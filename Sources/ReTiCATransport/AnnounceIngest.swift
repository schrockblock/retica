import Foundation
import ReTiCA

/// One announce for a destination outside the working set, with what the reducer knew on receipt.
///
/// Normal mode does not validate such an announce on the main thread, and state does not change for
/// it: the raw bytes go to `DestinationStore.ingest`, which checks them and writes the rows off the
/// main thread. `rows(for:stored:)` is that check and merge, as a pure function.
public struct AnnounceIngest: Equatable, Sendable {
    /// The bytes the announce packet was unpacked from.
    public var raw: Data
    public var interfaceID: InterfaceID
    /// `state.resolvedDestinationCost(on: interfaceID)`.
    public var requiredStampValue: Double
    /// `state.enforceStamps`.
    public var enforceStamp: Bool
    public var receivedAt: Date

    public init(raw: Data, interfaceID: InterfaceID, requiredStampValue: Double,
                enforceStamp: Bool, receivedAt: Date) {
        self.raw = raw
        self.interfaceID = interfaceID
        self.requiredStampValue = requiredStampValue
        self.enforceStamp = enforceStamp
        self.receivedAt = receivedAt
    }

    /// The parts to write for this announce given the stored record, or nil when it is rejected.
    ///
    /// The known row (identity, app data, link cost, stamp value, last heard) is written for every
    /// valid announce, as the state path writes it before its replay check. The ratchet, the learned
    /// row and the peer row are written only when the announce wins the recency rule
    /// (`Transport.shouldReplace`): the store has no replay ring, so this is what stops a replayed old
    /// announce from rolling a ratchet or a path back.
    public static func rows(for ingest: AnnounceIngest, stored: DestinationStore.Record?) -> DestinationStore.Record? {
        guard let packet = Packet(raw: ingest.raw), packet.packetType == .announce,
              case let .success(parsed) = Announce.validate(
                payload: packet.payload, destinationHash: packet.destinationHash,
                contextFlagSet: packet.contextFlag,
                requiredStampValue: ingest.requiredStampValue, enforceStamp: ingest.enforceStamp)
        else { return nil }

        let hash = packet.destinationHash
        let receivedAt = ingest.receivedAt
        var known = KnownDestination(
            identity: parsed.identity, appData: parsed.appData, lastHeard: receivedAt,
            linkCost: parsed.linkCost, stampValue: parsed.stampValue,
            ratchet: stored?.known?.ratchet, ratchetReceived: stored?.known?.ratchetReceived)
        var record = DestinationStore.Record(hash: hash)

        let candidate = LearnedDestination(
            identity: parsed.identity, appData: parsed.appData,
            interfaceID: ingest.interfaceID, hops: packet.hops,
            nextHop: packet.transportId ?? packet.destinationHash,
            announceEmitted: Transport.announceEmitted(parsed.randomHash), learnedAt: receivedAt)
        if Transport.shouldReplace(stored?.learned, with: candidate) {
            record.learned = candidate
            if let ratchet = parsed.ratchet, known.ratchet != ratchet {
                known.ratchet = ratchet
                known.ratchetReceived = receivedAt
            }
            if hash == LXMessage.deliveryHash(identityHash: parsed.identity.hash),
               let appData = parsed.appData, let data = LXMFAnnounceData.parse(appData) {
                record.peer = DestinationStore.Peer(
                    displayName: data.displayName, stampCost: data.stampCost,
                    supportsCompression: data.supportsCompression, learnedAt: receivedAt)
            }
        }
        record.known = known
        return record
    }
}
