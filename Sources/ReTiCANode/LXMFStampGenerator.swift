import Foundation
import ComposableArchitecture
import ReTiCA

/// The LXMF stamp searches `LXMFNode` runs from its stamp queue. Live, `deliveryStamp` is
/// `LXStamper.generateStamp` and `propagationPack` is `LXMFPropagation.pack`. A test replaces them to
/// hold a search open, or end it, when it chooses: a real search's duration is random, so asserting
/// the order searches end in against real ones is a race.
///
/// Contract: return the stamp (or the packed container) or nil, and return promptly once the
/// enclosing task is cancelled.
public struct LXMFStampGenerator: Sendable {
    /// A delivery stamp for `messageID` at `cost`.
    public var deliveryStamp: @Sendable (_ messageID: Data, _ cost: Double) async -> Data?
    /// `message` packed for its propagation node: encrypted to `recipient` (and `ratchet` when given),
    /// with a propagation stamp at `cost`. The container bytes.
    public var propagationPack: @Sendable (_ message: LXMessage, _ recipient: Identity, _ ratchet: Data?,
                                           _ timestamp: Double, _ cost: Double) async -> Data?
    /// A peering key over `peeringID` (the peer's identity hash ‖ ours) at `cost`, as
    /// `LXMFServiceNode` mines one for each peer it syncs to. Live: `LXStamper.generatePeeringKey`.
    public var peeringKey: @Sendable (_ peeringID: Data, _ cost: Double) async -> Data?

    public init(deliveryStamp: @escaping @Sendable (_ messageID: Data, _ cost: Double) async -> Data?,
                propagationPack: @escaping @Sendable (_ message: LXMessage, _ recipient: Identity, _ ratchet: Data?,
                                                      _ timestamp: Double, _ cost: Double) async -> Data?,
                peeringKey: @escaping @Sendable (_ peeringID: Data, _ cost: Double) async -> Data? = { id, cost in
                    await LXStamper.generatePeeringKey(peeringId: id, targetCost: cost)
                }) {
        self.deliveryStamp = deliveryStamp
        self.propagationPack = propagationPack
        self.peeringKey = peeringKey
    }
}

extension LXMFStampGenerator: DependencyKey {
    public static let liveValue = LXMFStampGenerator(
        deliveryStamp: { messageID, cost in
            await LXStamper.generateStamp(messageId: messageID, targetCost: cost)
        },
        propagationPack: { message, recipient, ratchet, timestamp, cost in
            await LXMFPropagation.pack(message: message, recipientIdentity: recipient, ratchet: ratchet,
                                       timestamp: timestamp, stampCost: cost)?.propagationPacked
        },
        peeringKey: { id, cost in
            await LXStamper.generatePeeringKey(peeringId: id, targetCost: cost)
        })
    /// No search: a test names the generator it wants, `LXMFStampGenerator.liveValue` where the stamp
    /// is the subject and a controlled one where it is incidental. A test that reaches a search
    /// without naming one fails with an issue that says so: a real search would spend real seconds
    /// of CPU in a test that is not about it, and a quiet nil or fixed bytes would change what a
    /// receiver validates without telling anyone.
    public static let testValue = LXMFStampGenerator(
        deliveryStamp: unimplemented(
            "LXMFStampGenerator.deliveryStamp: this test names no stamp generator. Set $0.lxmfStampGenerator to .liveValue where the stamp is the subject, or to a controlled generator where it is incidental",
            placeholder: nil),
        propagationPack: unimplemented(
            "LXMFStampGenerator.propagationPack: this test names no stamp generator. Set $0.lxmfStampGenerator to .liveValue where the stamp is the subject, or to a controlled generator where it is incidental",
            placeholder: nil),
        peeringKey: unimplemented(
            "LXMFStampGenerator.peeringKey: this test names no stamp generator. Set $0.lxmfStampGenerator to .liveValue where the key is the subject, or to a controlled generator where it is incidental",
            placeholder: nil))
}

extension DependencyValues {
    /// The LXMF stamp searches `LXMFNode` uses (see `LXMFStampGenerator`).
    public var lxmfStampGenerator: LXMFStampGenerator {
        get { self[LXMFStampGenerator.self] }
        set { self[LXMFStampGenerator.self] = newValue }
    }
}
