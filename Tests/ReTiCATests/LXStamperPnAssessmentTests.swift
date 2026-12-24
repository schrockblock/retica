import Testing
import Foundation
@testable import ReTiCA

// A propagation-node stamp that falls short is reported with what it IS worth, for a node's intake report.
// LXMF 1.3.2 senders make it over the transient ID itself (0 rounds), older ones over the 1000-round
// workblock, and the report cannot tell which was meant, so it gives the higher of the two values.
//
//   stamp made for      reported value
//   the new format      its value over the plain hash      (this test)
//   the legacy format   its value over the workblock       (the legacy value wins the max; unchanged)

@Suite struct LXStamperPnAssessmentTests {
    @Test func aShortNewFormatStampIsReportedWithItsOwnValue() throws {
        let lxmfData = Data((0..<200).map { UInt8($0 & 0xFF) })
        let transientId = Crypto.fullHash(lxmfData)
        let workblock = LXStamper.stampWorkblock(material: transientId,
                                                 expandRounds: LXStamper.workblockExpandRoundsPN)
        // A stamp worth at least 8 in the new format and less in the legacy one, as a 1.3.2 sender's
        // stamp almost always is: search counters until one is found.
        var found: (stamp: Data, plain: Double)?
        for counter in UInt64(0)..<2_000_000 {
            var stamp = Data(count: 32)
            withUnsafeBytes(of: counter.bigEndian) { stamp.replaceSubrange(24..<32, with: $0) }
            let plain = NetworkStamp.value(hash: Crypto.fullHash(transientId + stamp))
            let legacy = NetworkStamp.value(hash: Crypto.fullHash(workblock + stamp))
            if plain >= 8, plain > legacy + 1 { found = (stamp, plain); break }
        }
        let (stamp, plain) = try #require(found)

        let assessment = LXStamper.assessPnStamp(transientData: lxmfData + stamp, targetCost: 64)
        guard case let .underCost(value) = assessment else {
            Issue.record("a stamp short of 64 is under cost, got \(assessment)")
            return
        }
        #expect(value == plain)
    }
}
