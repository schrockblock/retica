import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCAInterfaces
@testable import ReTiCATransport

// lib F-2: on a paced radio, how long a sender holds on to a receiver that goes silent while its
// Resource is TRANSFERRING (TRANSFERRING lasts from the first part request to the last,
// Resource.py:1015-1016).
//
// Three timers could end it, in both implementations:
//  - the sender's TRANSFERRING timer, senderRTT·6·16 + 10 s + 68 s (ResourceTransfer.swift;
//    reference Resource.py:648-649, :1011-1013): not first in either cell (the link closed first);
//  - the link's watchdog: STALE at last_inbound + stale_time, closed rtt·4 + 5 s later (RNS 1.6.0
//    Link.py:831-853; KEEPALIVE_TIMEOUT_FACTOR 4, STALE_GRACE 5, :84, :88; stale_time = 2·keepalive,
//    :883-884, 720 s on LongFast and MeshCore). ReTiCA's `LinkSession` closes at last inbound +
//    `staleTime`;
//  - LXMF's link inactivity: `clean_links`, every PROCESSING_INTERVAL 4 s (LXMRouter.py:38, :968,
//    :988), tears down a direct link whose `no_data_for` is over LINK_MAX_INACTIVITY 600 s (:45,
//    :1056-1064). `last_data` moves on every non-keepalive packet RECEIVED (Link.py:1029-1030) and
//    on the handful of packets the link sends through `had_outbound` (Link.py:738-741, called at
//    :407, :460, :474, :524, :556, :746: the link request, its proofs, the RTT, identify, the
//    teardown), but not on a Resource part, which `Packet.send` stamps only as
//    `last_outbound` (Packet.py:302). So reference's clock starts at bob's last request. ReTiCA's
//    router closes after `LXMFDelivery.linkMaxInactivitySeconds`, 600 s, re-armed by the link
//    activity it is told of (LXMFRouter.swift, `idleTimer`), here bob's request too.
// The verdict (F-2) said the stale time ends it, about 12 min on LongFast. It does not, in either:
// the 600 s inactivity comes first, 120 s or more before the stale watchdog.
//
// The row: a 2000 B incompressible message (5 parts; the first window of 4 leaves one to ask for)
// from alice to bob on LongFast and on MeshCore; bob goes silent as soon as his first part request
// arrives. What alice sees: the link closes, the transfer with it, and nothing is confirmed, when
// reference would give up: 600 to 604 s after bob's last packet (the stale watchdog, 757 s on
// LongFast and 739 s on MeshCore here, would come later). Measured (`SILENT` lines): 600 s on both.
// Alice's last part aired 96 s (LongFast) and 39 s (MeshCore) after the request, which neither
// implementation counts. Wall time about 2 s a cell.
//
// Comprehensive (docs/comprehensive-tests.md): a documented limit on the paced media, not a fixed
// regression.

@Suite(.comprehensive, .tags(.comprehensive), .worldExclusive(minutes: 30)) @MainActor struct SilentReceiverMidTransferTests {

    @Test(arguments: [Medium.meshtastic(preset: .longFast), .meshCore])
    func aReceiverSilentWhileTransferringIsGivenUpWhenReferenceGivesUp(on medium: Medium) async throws {
        let world = MessagingWorld()
        let (alice, bob, _) = await world.pair(onlyOn: medium)
        let sent = await alice.send(content: alice.content(packing: MessageSize.resource.rawValue, .incompressible,
                                                           to: bob), to: bob)

        func senderTransfer() -> (link: LinkSession.State, transfer: ResourceTransfer.State)? {
            for link in alice.store.state.endpoint.linkPlane.links where link.destinationHash == bob.address {
                if let t = link.transfers.first(where: { $0.role == .sender }) { return (link, t) }
            }
            return nil
        }
        let transferring = await world.advance(upTo: 1800, until: { senderTransfer()?.transfer.status == .transferring })
        let (link, _) = try #require(senderTransfer(), "a transfer to bob")
        #expect(transferring, "the premise: alice's Resource reached TRANSFERRING")
        world.silence(bob, on: medium)
        let silencedAt = world.elapsed
        let lastInbound = try #require(link.lastInbound)
        let rtt = try #require(link.timingRTT)
        let linkID = link.linkID
        let staleBound = link.staleTime + rtt * 4 + 5

        let closed = await world.advance(upTo: Int(staleBound) + 300, until: {
            !alice.store.state.endpoint.linkPlane.links.contains { $0.linkID == linkID && $0.status != .closed }
        })
        let sinceLastInbound = world.now.timeIntervalSince1970 - lastInbound
        // Alice's last part on the air (printed: neither implementation's clock counts it).
        let lastPart = world.airedPackets(by: alice, on: medium, since: silencedAt).filter {
            $0.packet?.destinationHash == linkID && $0.packet?.context == .resource
        }.map(\.at).max() ?? silencedAt
        let partAfterRequest = Double((lastPart - silencedAt).components.seconds)
        // Reference gives up at the first `clean_links` pass 600 s after bob's last packet, or by the
        // stale watchdog if that is sooner.
        let referenceEarliest = min(600, staleBound)
        let referenceLatest = min(604, staleBound)
        print("SILENT \(medium): link closed \(String(format: "%.1f", sinceLastInbound)) s after bob's last packet; alice's last part \(String(format: "%.1f", partAfterRequest)) s after it; reference gives up \(String(format: "%.1f", referenceEarliest))-\(String(format: "%.1f", referenceLatest)) s after it (stale bound \(String(format: "%.1f", staleBound)) s: stale time \(link.staleTime) s, rtt \(String(format: "%.2f", rtt)) s)")

        #expect(closed, "the link to the silent bob closed")
        #expect(sinceLastInbound >= referenceEarliest - 1 && sinceLastInbound <= referenceLatest + 1,
                "given up when reference gives up: \(sinceLastInbound) s against \(referenceEarliest)-\(referenceLatest) s")
        #expect(senderTransfer() == nil || senderTransfer()?.link.linkID != linkID, "the transfer ended with the link")
        #expect(!alice.outcomes(of: sent).contains(.confirmed(sent)), "nothing was confirmed")
        await world.shutDown()
    }
}
