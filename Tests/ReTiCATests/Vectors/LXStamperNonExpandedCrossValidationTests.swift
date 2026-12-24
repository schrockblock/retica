import Testing
import Foundation
@testable import ReTiCA

/// LXMF 1.3.2 stamps and propagation node announces (generate_lxmf_non_expanded_stamp_fixtures.py, run
/// against genuine RNS 1.6.2 / LXMF 1.3.2).
///
/// 1.3.2 makes delivery, propagation and peering stamps over the material itself (no HKDF workblock) and
/// checks that format before the older expanded one (LXMessage.py:295-309, LXStamper.py:29-58). Each
/// fixture stamp meets cost 12 only in the new format (its expanded value is below 12), so accepting it
/// proves the new format is checked, not an accidental expanded pass. The ReTiCA-side workblock
/// generation is unchanged: every LXMF release accepts the expanded format, and 1.3.0 accepts no other.
///
/// 1.3.2 also refuses a propagation node announce whose metadata lacks an implementation name and a
/// version (LXMF.py:260-261).

private struct MessageCase: Decodable {
    let packed: String
    let hash: String
    let stamp: String
    let non_expanded_value: Double
    let expanded_value: Double
    let reference_validate_stamp: Bool
}

private struct PNCase: Decodable {
    let lxm_data: String
    let transient_id: String
    let stamp: String
    let non_expanded_value: Double
    let expanded_value: Double
    let reference_validate_pn_stamp_accepts: Bool
}

private struct PeeringCase: Decodable {
    let peering_id: String
    let stamp: String
    let expanded_value: Double
    let reference_validate_peering_key: Bool
}

private struct AnnounceCase: Decodable {
    let app_data: String
    let reference_valid: Bool
}

private struct Fixtures: Decodable {
    let versions: [String: String]
    let cost: Double
    let message: MessageCase
    let pn: PNCase
    let peering: PeeringCase
    let announce_with_metadata: AnnounceCase
    let announce_without_metadata: AnnounceCase

    static func load() throws -> Fixtures {
        let url = Bundle.module.url(forResource: "lxmf_non_expanded_stamp_fixtures", withExtension: "json")!
        return try JSONDecoder().decode(Fixtures.self, from: Data(contentsOf: url))
    }
}

private func hex(_ s: String) -> Data { Data(hexString: s)! }

/// All three validators accept the new-format stamp at the cost it was made for, as LXMF 1.3.2 does, and
/// refuse it one step above its value.
@Test func nonExpandedStampsAcceptedLikeLXMF132() throws {
    let f = try Fixtures.load()
    #expect(f.versions["lxmf"] == "1.3.2")
    #expect(f.cost == 12)
    // Reference verdicts, recorded by the generator.
    #expect(f.message.reference_validate_stamp)
    #expect(f.pn.reference_validate_pn_stamp_accepts)
    #expect(f.peering.reference_validate_peering_key)
    // The expanded value is below the cost, so acceptance can only come from the new format.
    #expect(f.message.expanded_value < f.cost)
    #expect(f.pn.expanded_value < f.cost)
    #expect(f.peering.expanded_value < f.cost)

    // Delivery stamp, on a message unpacked from the reference's bytes.
    let unpacked = try #require(LXMessage.unpack(hex(f.message.packed)))
    #expect(unpacked.hash == hex(f.message.hash))
    let stamped = unpacked.withStamp(hex(f.message.stamp))
    #expect(stamped.validateStamp(targetCost: f.cost))
    #expect(stamped.validateStamp(targetCost: f.cost, tickets: [Data(repeating: 1, count: 16)]))
    #expect(!stamped.validateStamp(targetCost: f.message.non_expanded_value + 1.0 / 256))

    // Propagation-node stamp: accepted, with the value reference reports (the new format's).
    let transient = hex(f.pn.lxm_data) + hex(f.pn.stamp)
    let validated = try #require(LXStamper.validatePnStamp(transientData: transient, targetCost: f.cost))
    #expect(validated.transientId == hex(f.pn.transient_id))
    #expect(validated.value == f.pn.non_expanded_value)
    #expect(LXStamper.validatePnStamp(transientData: transient, targetCost: f.pn.non_expanded_value + 1.0 / 256) == nil)

    // Peering key.
    #expect(LXStamper.validatePeeringKey(peeringId: hex(f.peering.peering_id),
                                         peeringKey: hex(f.peering.stamp), targetCost: f.cost))
}

/// The same stamps are NOT valid against the expanded workblock at the cost, so the acceptance above is
/// the new format's, and the expanded check alone (what we did before 1.3.2) would refuse them.
@Test func fixtureStampsFailTheExpandedWorkblock() throws {
    let f = try Fixtures.load()
    #expect(!LXStamper.stampValid(stamp: hex(f.message.stamp), targetCost: f.cost,
                                  workblock: LXStamper.stampWorkblock(material: hex(f.message.hash))))
    #expect(!LXStamper.stampValid(stamp: hex(f.pn.stamp), targetCost: f.cost,
                                  workblock: LXStamper.stampWorkblock(material: hex(f.pn.transient_id),
                                                                      expandRounds: LXStamper.workblockExpandRoundsPN)))
    #expect(!LXStamper.stampValid(stamp: hex(f.peering.stamp), targetCost: f.cost,
                                  workblock: LXStamper.stampWorkblock(material: hex(f.peering.peering_id),
                                                                      expandRounds: LXStamper.workblockExpandRoundsPeering)))
    #expect(Crypto.fullHash(hex(f.pn.lxm_data)) == hex(f.pn.transient_id))
}

/// Our propagation node announce, with the metadata our nodes send, is byte for byte the one LXMF 1.3.2's
/// `pn_announce_data_is_valid` accepted; without metadata it is the one it refused.
@Test func ourPropagationAnnounceIsOneLXMF132Accepts() throws {
    let f = try Fixtures.load()
    #expect(f.announce_with_metadata.reference_valid)
    #expect(!f.announce_without_metadata.reference_valid)
    func announce(_ metadata: MsgPackValue) -> Data {
        PNAnnounce(timebase: 1700000000, nodeState: true, perTransferLimit: 256, perSyncLimit: 10240,
                   targetStampCost: 16, stampCostFlexibility: 3, peeringCost: 18, metadata: metadata).packed
    }
    #expect(announce(PNAnnounce.implementationMetadata) == hex(f.announce_with_metadata.app_data))
    #expect(announce(.map([])) == hex(f.announce_without_metadata.app_data))
    #expect(PNAnnounce.parse(hex(f.announce_with_metadata.app_data))?.metadata == PNAnnounce.implementationMetadata)
}
