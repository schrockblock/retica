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
    /// minute, so it never heard her launch announce. Bob announced normally. Seventy seconds in:
    /// the hub hears her again, and her library has not yet asked it whether it heard her (75 s).
    private func aHubThatMissedAlicesLaunchAnnounce(_ world: MessagingWorld) async -> (alice: Messenger, bob: Messenger) {
        let alice = world.messenger("alice", on: [.uplink])
        let bob = world.messenger("bob", on: [.uplink])
        let relay = world.relay()
        await relay.comeOnline()
        world.hubIsDeaf(to: alice.port, forSeconds: 60)
        await alice.comeOnline()
        await bob.comeOnline()
        await bob.announce()
        await world.advance(seconds: 70, step: 5)
        return (alice, bob)
    }

    /// Alice's launch announce went nowhere: the hub has no route to her, so bob does not either
    /// until something finds her. The app papered over this with a ten-hour re-announce.
    @Test func aPhoneWhoseLaunchAnnounceTheHubMissedCanStillBeMessaged() async {
        let world = MessagingWorld()
        let (alice, bob) = await aHubThatMissedAlicesLaunchAnnounce(world)
        #expect(!bob.hasPath(to: alice))
        #expect(alice.hasPath(to: bob))

        let text = bob.text(.tiny, to: alice)
        let hash = await bob.send(text, to: alice)
        await world.advance(upTo: 180, until: { !bob.outcomes(of: hash).isEmpty })
        #expect(bob.outcomes(of: hash) == [.confirmed(hash)])
        #expect(alice.inbox.map(\.content) == [text])

        await world.advance(seconds: 90, step: 5)
        #expect(alice.inbox.count == 1)
        #expect(bob.outcomes(of: hash) == [.confirmed(hash)])
        await world.shutDown()
    }

    @Test func aPhoneWhoseLaunchAnnounceTheHubMissedCanStillSend() async {
        let world = MessagingWorld()
        let (alice, bob) = await aHubThatMissedAlicesLaunchAnnounce(world)

        let tiny = alice.text(.tiny, to: bob)
        let big = alice.text(.resource, to: bob)
        let small = await alice.send(tiny, to: bob)
        let large = await alice.send(big, to: bob)
        await world.advance(upTo: 180, until: {
            !alice.outcomes(of: small).isEmpty && !alice.outcomes(of: large).isEmpty
        })
        #expect(alice.outcomes(of: small) == [.confirmed(small)])
        #expect(alice.outcomes(of: large) == [.confirmed(large)])
        #expect(bob.inbox.map(\.content) == [tiny, big])

        await world.advance(seconds: 90, step: 5)
        #expect(bob.inbox.count == 2)
        #expect(alice.outcomes(of: small) == [.confirmed(small)])
        #expect(alice.outcomes(of: large) == [.confirmed(large)])
        await world.shutDown()
    }

    /// The hub's process restarts with the same identity and no memory; the phones reconnect and
    /// their apps announce on the new connection, as ReTiCAMsgr does.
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
        #expect(alice.outcomes(of: small) == [.confirmed(small)])
        #expect(alice.outcomes(of: large) == [.confirmed(large)])
        #expect(bob.inbox.map(\.content) == ["first", "second", big])

        await world.advance(seconds: 90, step: 5)
        #expect(bob.inbox.count == 3)
        #expect(alice.outcomes(of: small) == [.confirmed(small)])
        #expect(alice.outcomes(of: large) == [.confirmed(large)])
        await world.shutDown()
    }

    /// The same restart with hosts that announce nothing on reconnect. The new hub holds nothing at
    /// first: a third phone that arrives after the restart asks for bob and gets no answer. The
    /// library does not leave it there: 75 s after each reconnect it asks the hub for a path to
    /// itself, gets no answer within 15 s, and announces on that connection (`LXMFNode.AnnounceProbe`).
    /// From then on bob is found and reached with nobody's host announcing.
    @Test func afterTheHubRestartsASilentHostIsCutOffOnlyUntilTheLibraryRepairsItsAnnounce() async {
        let world = MessagingWorld()
        let alice = world.messenger("alice", on: [.uplink], reconnectingUplinks: true, announcesOnReconnect: false)
        let bob = world.messenger("bob", on: [.uplink], reconnectingUplinks: true, announcesOnReconnect: false)
        let carol = world.messenger("carol", on: [.uplink])
        let relay = world.relay()
        await relay.comeOnline()
        await world.bringOnline(alice, bob)
        let first = await alice.send("first", to: bob)
        await world.advance(upTo: 60, until: { !alice.outcomes(of: first).isEmpty })
        #expect(alice.outcomes(of: first) == [.confirmed(first)])

        await world.quiet()
        _ = await world.restartRelay(relay)
        await world.advance(seconds: 30, step: 5)

        await carol.comeOnline()
        await carol.lookUp(bob)
        await world.advance(seconds: 30, step: 5)
        #expect(!carol.hasPath(to: bob), "the new hub holds nothing yet")

        // The redial was 5 s after the restart: the probe goes at 80 s, the repair at 95 s.
        await world.advance(seconds: 45, step: 5)
        await carol.lookUp(bob)
        await world.advance(seconds: 10, step: 5)
        #expect(carol.hasPath(to: bob), "bob's library announced again; his host did not")

        let big = alice.text(.resource, to: bob)
        let small = await alice.send("second", to: bob)
        let large = await alice.send(big, to: bob)
        await world.advance(upTo: 300, until: {
            !alice.outcomes(of: small).isEmpty && !alice.outcomes(of: large).isEmpty
        })
        #expect(alice.outcomes(of: small) == [.confirmed(small)])
        #expect(alice.outcomes(of: large) == [.confirmed(large)])
        #expect(bob.inbox.map(\.content) == ["first", "second", big])

        await world.advance(seconds: 90, step: 5)
        #expect(bob.inbox.count == 3)
        #expect(alice.outcomes(of: small) == [.confirmed(small)])
        #expect(alice.outcomes(of: large) == [.confirmed(large)])
        await world.shutDown()
    }

    /// What rnsd does: it accepts the phones' new connections and drops everything for its first
    /// minute. Each phone's announce on reconnect is lost.
    @Test func afterTheHubRestartsAndIsDeafForItsFirstMinuteMessagesFlowAgain() async {
        let world = MessagingWorld()
        let (alice, bob, relay) = await world.pair(on: .throughRelay, reconnectingUplinks: true)
        let first = await alice.send("first", to: bob)
        await world.advance(upTo: 60, until: { !alice.outcomes(of: first).isEmpty })
        #expect(alice.outcomes(of: first) == [.confirmed(first)])

        await world.quiet()
        _ = await world.restartRelay(relay!)
        world.hubIsDeaf(to: alice.port, forSeconds: 60)
        world.hubIsDeaf(to: bob.port, forSeconds: 60)
        await world.advance(seconds: 90, step: 5)

        let big = alice.text(.resource, to: bob)
        let small = await alice.send(alice.text(.tiny, to: bob), to: bob)
        let large = await alice.send(big, to: bob)
        await world.advance(upTo: 300, until: {
            !alice.outcomes(of: small).isEmpty && !alice.outcomes(of: large).isEmpty
        })
        #expect(alice.outcomes(of: small) == [.confirmed(small)])
        #expect(alice.outcomes(of: large) == [.confirmed(large)])
        #expect(bob.inbox.map(\.content) == ["first", "hi", big])

        await world.advance(seconds: 90, step: 5)
        #expect(bob.inbox.count == 3)
        #expect(alice.outcomes(of: small) == [.confirmed(small)])
        #expect(alice.outcomes(of: large) == [.confirmed(large)])
        await world.shutDown()
    }
}
