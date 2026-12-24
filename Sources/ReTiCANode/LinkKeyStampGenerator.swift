import Foundation
import Dependencies
import ReTiCA

/// The search for a stamped link-request key: an X25519 key whose public half, after `material`
/// (destination hash + our fresh Ed25519 public key), meets `cost` (`NetworkStamp.generateKey`,
/// Link.py:355-361). `LinkPlane` runs it when it opens a link to a destination with a link cost, or
/// with none known while `alwaysStampLinkRequests` is on.
///
/// A dependency so that a harness can see the search: a scenario world counts a search as work in
/// progress, and one it cannot see is cut short when the world goes quiet, its link timing out on the
/// world's clock instead.
public struct LinkKeyStampGenerator: Sendable {
    public var generate: @Sendable (_ material: Data, _ cost: Double) async -> (privateKey: Data, publicKey: Data)?

    public init(generate: @escaping @Sendable (_ material: Data, _ cost: Double) async
                    -> (privateKey: Data, publicKey: Data)?) {
        self.generate = generate
    }
}

extension LinkKeyStampGenerator: DependencyKey {
    public static let liveValue = LinkKeyStampGenerator { material, cost in
        await NetworkStamp.generateKey(material: material, cost: cost).map { ($0.privateKey, $0.publicKey) }
    }
    /// The real search, unlike the other stamp generators' unimplemented test values: before this
    /// dependency existed `LinkPlane` searched directly, and its tests were written against that.
    public static let testValue = liveValue
}

extension DependencyValues {
    /// The link-request key search `LinkPlane` uses (see `LinkKeyStampGenerator`).
    public var linkKeyStampGenerator: LinkKeyStampGenerator {
        get { self[LinkKeyStampGenerator.self] }
        set { self[LinkKeyStampGenerator.self] = newValue }
    }
}
