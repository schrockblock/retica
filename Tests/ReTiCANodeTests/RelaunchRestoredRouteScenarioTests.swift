import Testing
import Foundation
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCATransport

// IS-30 at the library tier: "after a relaunch, a message I send reaches the recipient by the
// interface that reaches them now, as soon as it would after a fresh start."
//
// The host saved its tables while alice's LAN route to bob was live, then the process ended without
// a stop (a Mac quit, a kill, a crash), so the saved path table still holds a route on bob's
// AutoInterface peer `auto:…`. MessagingWorld's own `quit` stops the endpoint (which culls the route),
// so the scenario takes `saved()` BEFORE the quit: what the host hands back is what it held while
// the LAN route was live, as the app's database holds after a quit without a stop. Bob left the LAN
// before alice came back, and is on the hub throughout.
//
// Matrix: the size dimension is the two delivery mechanisms (opportunistic, link Resource); the
// interface dimension is the two kinds of saved route:
//  - spawned (the LAN peer, `auto:`): this suite;
//  - configured (the hub uplink): `SendAfterFailureTests.afterARelaunchASendGoesOutWithoutLooking`
//    (the saved route is used at once, the other side of the boundary);
//  - a reissued `tcpserver:N` id: not expressible here, because a relaunched MessagingWorld node keeps
//    its listener but the world numbers accepted connections globally; covered by the Transport
//    test `aHubsOlderCopyIsTakenWhenTheRestoredRouteWasOnAConnectionIdIssuedAgain` and the app matrix
//    (orphanKilledReusedConn, orphanKilledCarolFirst).

//
// The main run keeps `.tiny`, IS-30's regression scenario (the orphan resend was late); `.resource`
// is the family, in the comprehensive run (docs/comprehensive-tests.md).
private let restoredRouteSizes = mainRunSplit([MessageSize.tiny, .resource], keep: ["tiny"])

@Suite(.worldExclusive(minutes: 10)) @MainActor struct RelaunchRestoredRouteScenarioTests {

    @Test(.comprehensive, .tags(.comprehensive), arguments: restoredRouteSizes.family)
    func afterARelaunchASavedRouteOnALANPeerThatIsGoneDoesNotDelayTheMessageFamily(size: MessageSize) async throws {
        try await afterARelaunchASavedRouteOnALANPeerThatIsGoneDoesNotDelayTheMessage(size: size)
    }

    @Test(arguments: restoredRouteSizes.main)
    func afterARelaunchASavedRouteOnALANPeerThatIsGoneDoesNotDelayTheMessage(size: MessageSize) async throws {
        let world = MessagingWorld()
        let net = await world.production(clientMedia: [.uplink, .lan])
        await world.quiet()
        let (alice, bob) = (net.alice, net.bob)
        try #require(world.routeMedium(from: alice, to: bob) == .lan)

        let saved = alice.saved()
        try #require(saved.paths[bob.address]?.interfaceID.rawValue.hasPrefix("auto:") == true,
                     "the saved route is on bob's LAN peer")
        world.leaveLAN(bob)
        await world.advance(seconds: 60, step: 5)
        let fresh = await world.relaunch(alice, restoring: saved)
        #expect(fresh.store.state.endpoint.transport.learned[bob.address]?.interfaceID.rawValue.hasPrefix("auto:") != true,
                "the relaunched app restored the route on the LAN peer that no longer exists")
        #expect(fresh.store.state.endpoint.transport.knownDestinations[bob.address] != nil,
                "bob is still known after the relaunch")

        let mark = bob.arrivalMark
        let start = world.elapsed
        let sent = await fresh.send(fresh.text(size, to: bob), to: bob)
        let held = await world.advance(upTo: 120, until: { fresh.outcomes(of: sent).contains(.confirmed(sent)) })
        let took = world.elapsed - start
        print("MEASURE afterARelaunchASavedLANRoute \(size) took \(held ? "\(took)" : "never") outcomes \(fresh.outcomes(of: sent))")
        // The bound is reference's: it loaded no path for the absent interface (RNS 1.6.0
        // Transport.py:555, :565), so the send has no path and asks at once (LXMF 1.3.0
        // LXMRouter.py:2105-2108); the hub answers at once and the message goes on the next 4 s
        // outbound pass (`PROCESSING_INTERVAL`, :38; `attempt_due`, :2014). At most about 5 s.
        // Unfixed, the tiny copy went into the dead route and was rediscovered only at its third
        // attempt (17-23 s in the app).
        #expect(held, "confirmed")
        #expect(took <= .seconds(5), "took \(took)")
        #expect(bob.inbox.count == 1)
        #expect(bob.arrivalMedia(since: mark) == [.uplink], "it travelled by the hub")
        // The cost guard: one path request for bob, not a stream of them.
        #expect(world.pathRequestsSent(by: fresh, for: bob.address, since: start) <= 2)

        await world.advance(seconds: 90, step: 5)
        #expect(bob.inbox.count == 1, "once")
        #expect(!fresh.outcomes(of: sent).contains(.failed(sent)))
        await world.shutDown()
    }
}
