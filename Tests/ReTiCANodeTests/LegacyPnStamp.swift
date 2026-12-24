import Foundation
import ReTiCA

/// A PN stamp worth at least `targetCost` over its 1000-round workblock and LESS over the transient
/// ID itself, so it is valid through its workblock only. LXMF 1.3.2's order checks the stamp over the
/// transient ID first, which takes no workblock, and at a test's low cost a legacy stamp passes that
/// check too often (1 in 16 at cost 4): a test that counts workblocks, or reads the value a stamp
/// was accepted at, needs a stamp that cannot.
func legacyOnlyPnStamp(transientId: Data, targetCost: Double) async -> Data {
    while true {
        let stamp = await LXStamper.generatePnStamp(transientId: transientId, targetCost: targetCost)!
        if NetworkStamp.value(stamp: stamp, material: transientId) < targetCost { return stamp }
    }
}

/// `LXMFPropagation.pack`, packed again until the entry's stamp is valid through its workblock only
/// (see `legacyOnlyPnStamp`). Each pack encrypts afresh, so each try is a new transient ID.
func legacyOnlyPack(message: LXMessage, recipientIdentity: Identity, timestamp: Double,
                    stampCost: Double) async -> (propagationPacked: Data, transientId: Data)? {
    while true {
        guard let packed = await LXMFPropagation.pack(message: message, recipientIdentity: recipientIdentity,
                                                      timestamp: timestamp, stampCost: stampCost),
              let entry = LXMFPropagation.parseContainer(packed.propagationPacked)?.entries.first
        else { return nil }
        let stamp = Data(entry.suffix(LXStamper.stampSize))
        if NetworkStamp.value(stamp: stamp, material: packed.transientId) < stampCost { return packed }
    }
}
