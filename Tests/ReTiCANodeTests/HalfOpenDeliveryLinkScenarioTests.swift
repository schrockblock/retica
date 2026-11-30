import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCAInterfaces
@testable import ReTiCATransport

// IS-32: a message sent into a delivery link the recipient has forgotten is delivered, once, on a
// new link, on every medium.
//
// Bob's app restarts while alice's delivery link to him is still up: his new process has no such
// link, so a link packet alice sends on it is dropped there and no proof comes back. Reference
// times the link packet's receipt out at max(rtt·6, 5 ms) (RNS 1.6.0 Packet.py:430, Link.py:81-82),
// tears the link down (`__link_packet_timed_out`, LXMF 1.3.0 LXMessage.py:638-643), and its next
// outbound pass finds the link CLOSED, drops it and opens a new one (LXMRouter.py:3190-3207,
// :3211-3226), which delivers. It never has two sends of one message outstanding: a message on an
// active link is sent again only once its receipt set it back to OUTBOUND (:3177-3181).
//
// ReTiCA's receipt waits 6·rtt + 11.25 s (LinkSession.swift, `.sendWithReceipt`) and its router
// resends on its own timer, max(10, 16000/bitrate) s (`LXMFDelivery`), so on a fast medium the
// resend always comes before the first send's receipt runs out. The teardown used to follow only
// the LATEST send's lost proof, which on a fast medium never came first: all five sends went into
// the half-open link and the message failed at about 50 s, before the 60 s stale time reaped the
// link. The teardown now follows any send's lost proof (IS-32).
//
// The family: every interface kind the library has (`Medium.everyKind`, Meshtastic on ShortTurbo)
// plus Meshtastic on LongFast, the slowest preset the matrix runs. The message is 431 B
// (`MessageSize.fillsALinkPacket`), the largest that goes as one link packet. What the person sees:
// confirmed, shown once, before the router's attempts run out. The cost guard: one new link, and
// into the half-open link at most the send and the resends made before its receipt ran out
// (1 + ⌊receipt / retry wait⌋, from the link's own timings).
//
// Measured before the fix (fix reverted, `HALFOPEN` lines): hub, uplink, LAN, BLE, ShortTurbo and
// RNode FAILED at 50 s after 5 sends and no new link; the listener (bob dials alice, so his relaunch
// ends the accepted connection and alice's link packets are written nowhere) FAILED at 50 s too;
// MeshCore (receipt 32.0 s, retry 34 s) and LongFast (59.7 s, 80 s) were confirmed at 47 s and
// 100 s, as there the first lost proof was the latest send's. After it: confirmed at 20 s on every
// fast medium, 21 s on ShortTurbo, 33 s on RNode, 47 s and 100 s as before.

private let halfOpenMedia: [Medium] = Medium.everyKind + [.meshtastic(preset: .longFast)]

// The main run keeps the hub (FAILED at 50 s before the fix); every other medium is the family, in
// the comprehensive run (docs/comprehensive-tests.md).
private let halfOpenSplit = mainRunSplit(halfOpenMedia, keep: ["hub"])

@Suite(.worldExclusive(minutes: 30)) @MainActor struct HalfOpenDeliveryLinkScenarioTests {

    @Test(.comprehensive, .tags(.comprehensive), arguments: halfOpenSplit.family)
    func aMessageIntoALinkTheRecipientForgotIsDeliveredOnceOnANewLinkFamily(on medium: Medium) async throws {
        try await aMessageIntoALinkTheRecipientForgotIsDeliveredOnceOnANewLink(on: medium)
    }

    @Test(arguments: halfOpenSplit.main)
    func aMessageIntoALinkTheRecipientForgotIsDeliveredOnceOnANewLink(on medium: Medium) async throws {
        let world = MessagingWorld()
        let (alice, bob, _) = await world.pair(onlyOn: medium)
        // 431 B each, distinct contents.
        let firstContent = alice.content(packing: MessageSize.fillsALinkPacket.rawValue, .compressible, to: bob,
                                         fill: UInt8(ascii: "x"))
        let secondContent = alice.content(packing: MessageSize.fillsALinkPacket.rawValue, .compressible, to: bob,
                                          fill: UInt8(ascii: "y"))
        let text = String(decoding: secondContent, as: UTF8.self)

        // The first message opens the delivery link, as one link packet, and is confirmed on it.
        let first = await alice.send(content: firstContent, to: bob)
        let opened = await world.advance(upTo: 900, until: { !alice.outcomes(of: first).isEmpty })
        #expect(opened && alice.outcomes(of: first) == [.confirmed(first)], "the first message: \(alice.outcomes(of: first))")
        guard case let .active(linkID)? = alice.store.state.router.directLinks[bob.address] else {
            Issue.record("no delivery link after the first message on \(medium)"); return
        }

        // Bob's app restarts. His new process holds no link; alice's link is still up.
        let fresh = await world.relaunch(bob, restoring: bob.saved())
        #expect(alice.store.state.router.directLinks[bob.address] == .active(linkID: linkID),
                "the premise: alice still holds the link bob forgot")
        #expect(!fresh.store.state.endpoint.linkPlane.links.contains { $0.linkID == linkID },
                "the premise: bob's new process has no such link")

        // The bounds, from the production timings on this link: the receipt of a link packet waits
        // 6·rtt + 11.25 s (`LinkSession`, `.sendWithReceipt`), the router resends every `retryWait`
        // (`LXMFDelivery.retryWait`, kept per destination as `nextHopRetryWaits`).
        let rtt = alice.store.state.endpoint.linkPlane.links.first { $0.linkID == linkID }?.timingRTT ?? 0
        let receipt = rtt * 6 + 11.25
        let retryWait = Double(alice.store.state.router.nextHopRetryWaits[bob.address] ?? LXMFDelivery.retryWaitSeconds)
        // Into the half-open link go the send and the resends made before its receipt runs out.
        let sendsBound = 1 + Int(receipt / retryWait)

        await world.advance(seconds: 5)
        let mark = alice.linkRequestMark
        let start = world.elapsed
        let second = await alice.send(content: secondContent, to: fresh)
        let ended = await world.advance(upTo: 1800, until: { !alice.outcomes(of: second).isEmpty })
        let took = world.elapsed - start
        let oldLinkSends = world.linkPacketsWritten(by: alice, on: medium, link: linkID, since: start)
        let links = alice.linkRequestsSent(to: bob.address, since: mark)
        print("HALFOPEN \(medium): \(alice.outcomes(of: second)) after \(took), link requests \(links), old-link sends \(oldLinkSends) (bound \(sendsBound); receipt \(receipt) s, retry wait \(retryWait) s)")

        #expect(ended && alice.outcomes(of: second) == [.confirmed(second)],
                "confirmed, not failed: \(alice.outcomes(of: second)) after \(took)")
        #expect(fresh.inbox.map(\.content) == [text], "shown once")
        #expect(links == 1, "one new link: \(links)")
        #expect(oldLinkSends <= sendsBound,
                "sends into the half-open link end at the first lost proof: \(oldLinkSends), bound \(sendsBound)")
        // Before the router's attempts run out (`LXMFDelivery.maxAttempts` sends a retry wait apart),
        // where the message used to fail.
        #expect(took < .seconds(retryWait * Double(LXMFDelivery.maxAttempts)),
                "confirmed in \(took), within the \(LXMFDelivery.maxAttempts) attempts")

        await world.advance(seconds: 120, step: 5)
        #expect(fresh.inbox.map(\.content) == [text], "never shown twice")
        #expect(alice.outcomes(of: second) == [.confirmed(second)], "nothing more was reported")
        await world.shutDown()
    }
}

extension MessagingWorld {
    /// DATA packets with no context `node` wrote on `linkID` on `medium` (link packets: a message and
    /// its resends).
    func linkPacketsWritten(by node: Messenger, on medium: Medium, link linkID: Data, since: Duration) -> Int {
        let packets: [Packet] = medium.isPaced
            ? airedPackets(by: node, on: medium, since: since).compactMap(\.packet)
            : packetsWritten(by: node.port, since: since)
        return packets.filter { $0.destinationHash == linkID && $0.packetType == .data && $0.context == .none }.count
    }
}
