import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCAInterfaces
@testable import ReTiCATransport

// A hub that misbehaves the way rnsd does: it accepts a phone's connection and silently drops
// everything the phone writes for a while (its transport identity has not loaded), or it restarts
// and forgets every route it held.

@Suite(.timeLimit(.minutes(10))) @MainActor struct HubFaultTests {

    /// Both phones online behind the hub; the hub ignored everything alice wrote for her first
    /// minute, so it never heard her launch announce. Bob announced normally. Ninety seconds in.
    private func aHubThatMissedAlicesLaunchAnnounce(_ world: MessagingWorld) async -> (alice: Messenger, bob: Messenger) {
        let alice = world.messenger("alice", on: [.uplink])
        let bob = world.messenger("bob", on: [.uplink])
        let relay = world.relay()
        await relay.comeOnline()
        world.hubIsDeaf(to: alice.port, forSeconds: 60)
        await alice.comeOnline()
        await bob.comeOnline()
        await bob.announce()
        await world.advance(seconds: 90, step: 5)
        return (alice, bob)
    }

    /// Alice's launch announce went nowhere: the hub has no route to her, so bob does not either
    /// until something finds her. The app papered over this with a ten-hour re-announce.
    @Test func aPhoneWhoseLaunchAnnounceTheHubMissedCanStillBeMessaged() async {
        let world = MessagingWorld()
        let (alice, bob) = await aHubThatMissedAlicesLaunchAnnounce(world)
        #expect(!bob.hasPath(to: alice))
        #expect(alice.hasPath(to: bob))

        let hash = await bob.send("hi", to: alice)
        await world.advance(upTo: 180, until: { !bob.outcomes(of: hash).isEmpty })
        withKnownIssue("a hub that missed a phone's launch announce never learns her and does not search for unknown destinations (Transport.swift:1713: recursivePathRequests is off and set nowhere, as for rnsd's full-mode interfaces); the library has no re-announce of its own, so a send to her fails") {
            #expect(bob.outcomes(of: hash) == [.confirmed(hash)])
            #expect(alice.inbox.map(\.content) == ["hi"])
        }

        await world.advance(seconds: 90, step: 5)
        withKnownIssue("same: the hub never learns her, so the sender stays failed and nothing is delivered") {
            #expect(alice.inbox.count == 1)
            #expect(bob.outcomes(of: hash) == [.confirmed(hash)])
        }
        await world.shutDown()
    }

    @Test func aPhoneWhoseLaunchAnnounceTheHubMissedCanStillSend() async {
        let world = MessagingWorld()
        let (alice, bob) = await aHubThatMissedAlicesLaunchAnnounce(world)

        let big = alice.text(.resource, to: bob)
        let small = await alice.send("hi", to: bob)
        let large = await alice.send(big, to: bob)
        await world.advance(upTo: 180, until: {
            !alice.outcomes(of: small).isEmpty && !alice.outcomes(of: large).isEmpty
        })
        #expect(alice.outcomes(of: small) == [.confirmed(small)])
        #expect(alice.outcomes(of: large) == [.confirmed(large)])
        #expect(bob.inbox.map(\.content) == ["hi", big])

        await world.advance(seconds: 90, step: 5)
        #expect(bob.inbox.count == 2)
        #expect(alice.outcomes(of: small) == [.confirmed(small)])
        #expect(alice.outcomes(of: large) == [.confirmed(large)])
        await world.shutDown()
    }

    /// The hub's process restarts with the same identity and no memory; the phones reconnect and
    /// nobody announces.
    @Test func afterTheHubRestartsMessagesFlowAgain() async {
        let world = MessagingWorld()
        let (alice, bob, relay) = await world.pair(on: .throughRelay, reconnectingUplinks: true)
        let first = await alice.send("first", to: bob)
        await world.advance(upTo: 60, until: { !alice.outcomes(of: first).isEmpty })
        #expect(alice.outcomes(of: first) == [.confirmed(first)])

        await world.quiet()
        _ = await world.restartRelay(relay!)
        await world.advance(seconds: 30, step: 5)

        let big = alice.text(.resource, to: bob)
        let small = await alice.send("second", to: bob)
        let large = await alice.send(big, to: bob)
        await world.advance(upTo: 300, until: {
            !alice.outcomes(of: small).isEmpty && !alice.outcomes(of: large).isEmpty
        })
        withKnownIssue("a restarted hub holds no route to bob and drops alice's packets for him (Transport.swift:1736); alice keeps her route through it and nobody re-announces, so both sends fail") {
            #expect(alice.outcomes(of: small) == [.confirmed(small)])
            #expect(alice.outcomes(of: large) == [.confirmed(large)])
            #expect(bob.inbox.map(\.content) == ["first", "second", big])
        }

        await world.advance(seconds: 90, step: 5)
        withKnownIssue("same: the restarted hub never learns bob again") {
            #expect(bob.inbox.count == 3)
            #expect(alice.outcomes(of: small) == [.confirmed(small)])
            #expect(alice.outcomes(of: large) == [.confirmed(large)])
        }
        await world.shutDown()
    }
}
