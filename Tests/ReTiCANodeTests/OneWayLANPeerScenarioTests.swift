import Testing
import Foundation
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCATransport

// Field failure 2026-12-19, at the library tier: "a message I send arrives, once, though a LAN peer
// I can hear can no longer hear me."
//
// On home Wi-Fi the hub is an AutoInterface peer of the phone and the phone's routes run through it.
// If the phone's LAN datagrams stop being accepted by the hub (before 2026-12-21 the kernel chose
// their source address, and a peer authenticates the discovery token against the source and drops
// data from an address it has not peered with, RNS 1.6.0 AutoInterface.py:367-374, :613-615), the
// phone still hears the hub's multicast, keeps the hub as a peer and keeps routing through it, and
// every packet is dropped. The message shows "Trying again" and then "Not sent".
//
// The fault is modelled at the wire: `sendFromAnotherLinkLocal(alice)` makes every LAN datagram
// alice writes leave from an address her token does not name, so bob (a real AutoInterface) rejects
// her announces and drops her data, while alice hears bob. The driver fix (senders bound to the
// adopted address) is below this harness, which replaces the driver; it is tested by
// `AutoInterfaceDriverLiveTests.multicastAndUnicastSendsLeaveFromTheAdoptedAddress`. These scenarios
// test the defence above it: a LAN peer is offered to the host only while it shows it holds us
// (`AutoInterface.Peer.confirmed`), so a peer that cannot hear us stops being a route.
//
// Matrix (fault onset x send time x size):
//  - onset mid-session, send after the peer has dropped us (60 s): main run, `.tiny` (the
//    regression scenario); `.resource` comprehensive.
//  - onset mid-session, send at once (inside the window before the peer has dropped us): every size
//    comprehensive. The window is bounded by the two 22 s timeouts (bob evicts alice, then alice
//    withdraws bob), so the message must still arrive, later.
//  - onset before a relaunch (the saved route is on the LAN peer): comprehensive, every size.
//  - onset with the peer never having held us: covered at the endpoint tier
//    (`TransportEndpointAutoTests.aPeerThatHasOnlyAnnouncedIsNoInterfaceUntilItPeersBack`), since
//    MessagingWorld nodes always come online with a working LAN.
//  - the reverse fault (alice cannot HEAR bob, bob hears alice): none. Alice then never hears bob's
//    announces or data on the LAN, so no route runs through him; the reference behaves the same.
//
// What the harness does not model: the kernel's source selection itself; a hub that is a relay on
// the LAN (MessagingWorld's relay has uplinks only, so bob, a peer on both the LAN and the relay,
// stands in for it); the iOS background stop of AutoInterface.
private let oneWaySizes = mainRunSplit([MessageSize.tiny, .resource], keep: ["tiny"])

@Suite(.worldExclusive(minutes: 10)) @MainActor struct OneWayLANPeerScenarioTests {

    @Test(arguments: oneWaySizes.main)
    func aLANPeerThatCanNoLongerHearMeStopsBeingMyRoute(size: MessageSize) async throws {
        try await peerDropsUsThenWeSend(size: size)
    }

    @Test(.comprehensive, .tags(.comprehensive), arguments: oneWaySizes.family)
    func aLANPeerThatCanNoLongerHearMeStopsBeingMyRouteFamily(size: MessageSize) async throws {
        try await peerDropsUsThenWeSend(size: size)
    }

    @Test(.comprehensive, .tags(.comprehensive), arguments: [MessageSize.tiny, .resource])
    func aMessageSentAsMyLANPeerStopsHearingMeStillArrivesOnce(size: MessageSize) async throws {
        let world = MessagingWorld()
        let net = await world.production(clientMedia: [.uplink, .lan])
        await world.quiet()
        let (alice, bob) = (net.alice, net.bob)
        try #require(world.routeMedium(from: alice, to: bob) == .lan)

        world.sendFromAnotherLinkLocal(alice)
        let mark = bob.arrivalMark
        let start = world.elapsed
        let sent = await alice.send(alice.text(size, to: bob), to: bob)
        let held = await world.advance(upTo: 180, until: { alice.outcomes(of: sent).contains(.confirmed(sent)) })
        let took = world.elapsed - start
        print("MEASURE oneWayLANSendAtOnset \(size) took \(held ? "\(took)" : "never") outcomes \(alice.outcomes(of: sent))")
        // The window: bob evicts alice 22-26 s after her last accepted announce, and alice withdraws
        // bob 22-26 s after his last reverse announce, so bob leaves her routes within about 52 s;
        // the next attempt after that finds the hub. 90 s allows for the retry spacing.
        #expect(held, "confirmed")
        #expect(took <= .seconds(90), "took \(took)")
        #expect(bob.inbox.count == 1)
        #expect(bob.arrivalMedia(since: mark) == [.uplink], "it travelled by the hub")
        await world.advance(seconds: 90, step: 5)
        #expect(bob.inbox.count == 1, "once")
        #expect(!alice.outcomes(of: sent).contains(.failed(sent)))
        await world.shutDown()
    }

    @Test(.comprehensive, .tags(.comprehensive), arguments: [MessageSize.tiny, .resource])
    func afterARelaunchALANPeerThatCannotHearMeIsNotMyRoute(size: MessageSize) async throws {
        let world = MessagingWorld()
        let net = await world.production(clientMedia: [.uplink, .lan])
        await world.quiet()
        let (alice, bob) = (net.alice, net.bob)
        try #require(world.routeMedium(from: alice, to: bob) == .lan)
        let saved = alice.saved()
        try #require(saved.paths[bob.address]?.interfaceID.rawValue.hasPrefix("auto:") == true,
                     "the saved route is on bob's LAN peer")

        world.sendFromAnotherLinkLocal(alice)
        await world.advance(seconds: 60, step: 5)
        let fresh = await world.relaunch(alice, restoring: saved)
        let mark = bob.arrivalMark
        let start = world.elapsed
        let sent = await fresh.send(fresh.text(size, to: bob), to: bob)
        let held = await world.advance(upTo: 120, until: { fresh.outcomes(of: sent).contains(.confirmed(sent)) })
        let took = world.elapsed - start
        print("MEASURE oneWayLANAfterRelaunch \(size) took \(held ? "\(took)" : "never") outcomes \(fresh.outcomes(of: sent))")
        #expect(held, "confirmed")
        #expect(took <= .seconds(5), "took \(took)")
        #expect(bob.inbox.count == 1)
        #expect(bob.arrivalMedia(since: mark) == [.uplink], "it travelled by the hub")
        #expect(world.pathRequestsSent(by: fresh, for: bob.address, since: start) <= 2)
        await world.advance(seconds: 90, step: 5)
        #expect(bob.inbox.count == 1, "once")
        #expect(fresh.store.state.endpoint.auto?.peerInterfaces.isEmpty == true,
                "bob, heard but not hearing, is never an interface")
        await world.shutDown()
    }

    private func peerDropsUsThenWeSend(size: MessageSize) async throws {
        let world = MessagingWorld()
        let net = await world.production(clientMedia: [.uplink, .lan])
        await world.quiet()
        let (alice, bob) = (net.alice, net.bob)
        try #require(world.routeMedium(from: alice, to: bob) == .lan)

        world.sendFromAnotherLinkLocal(alice)
        // Bob evicts alice 22-26 s after her last accepted announce and stops reverse-announcing to
        // her; alice withdraws bob 22-26 s after his last reverse announce.
        await world.advance(seconds: 60, step: 5)
        #expect(alice.store.state.endpoint.auto?.peerInterfaces.isEmpty == true,
                "bob, still heard, is no longer one of alice's interfaces")

        let mark = bob.arrivalMark
        let start = world.elapsed
        let sent = await alice.send(alice.text(size, to: bob), to: bob)
        let held = await world.advance(upTo: 120, until: { alice.outcomes(of: sent).contains(.confirmed(sent)) })
        let took = world.elapsed - start
        print("MEASURE oneWayLANAfterDrop \(size) took \(held ? "\(took)" : "never") outcomes \(alice.outcomes(of: sent))")
        // As after any lost route (IS-30): no path, so it asks at once; the hub answers at once and
        // the message goes on the next 4 s outbound pass.
        #expect(held, "confirmed")
        #expect(took <= .seconds(5), "took \(took)")
        #expect(bob.inbox.count == 1)
        #expect(bob.arrivalMedia(since: mark) == [.uplink], "it travelled by the hub")
        // The cost guard: one path request for bob, not a stream of them.
        #expect(world.pathRequestsSent(by: alice, for: bob.address, since: start) <= 2)
        await world.advance(seconds: 90, step: 5)
        #expect(bob.inbox.count == 1, "once")
        #expect(!alice.outcomes(of: sent).contains(.failed(sent)))
        await world.shutDown()
    }
}
