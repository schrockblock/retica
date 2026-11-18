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

        let text = bob.text(.tiny, to: alice)
        let hash = await bob.send(text, to: alice)
        await world.advance(upTo: 180, until: { !bob.outcomes(of: hash).isEmpty })
        let why: Comment = "a hub that missed a phone's launch announce never learns her and does not search for unknown destinations (Transport.swift:1713: recursivePathRequests is off and set nowhere, as for rnsd's full-mode interfaces); the library has no re-announce of its own, so the host is unreachable through that hub until its next announce, which in the app means the ten-hour tick, a reconnect or a relaunch"
        withKnownIssue(why) { #expect(bob.outcomes(of: hash) == [.confirmed(hash)]) }
        withKnownIssue(why) { #expect(alice.inbox.map(\.content) == [text]) }

        await world.advance(seconds: 90, step: 5)
        withKnownIssue(why) { #expect(alice.inbox.count == 1) }
        withKnownIssue(why) { #expect(bob.outcomes(of: hash) == [.confirmed(hash)]) }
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

    /// The same restart with hosts that announce nothing on reconnect: the library does not
    /// re-announce for them, so the new hub never learns them and a send through it fails until
    /// someone announces. A third phone that arrives after the restart asks for bob and gets no
    /// answer: the new hub holds nothing.
    @Test func afterTheHubRestartsAHostThatStaysSilentIsCutOffUntilSomeoneAnnounces() async {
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
        #expect(!carol.hasPath(to: bob))

        let big = alice.text(.resource, to: bob)
        let small = await alice.send("second", to: bob)
        let large = await alice.send(big, to: bob)
        await world.advance(upTo: 300, until: {
            !alice.outcomes(of: small).isEmpty && !alice.outcomes(of: large).isEmpty
        })
        #expect(alice.outcomes(of: small) == [.failed(small)])
        #expect(alice.outcomes(of: large) == [.failed(large)])
        #expect(bob.inbox.map(\.content) == ["first"])

        await alice.announce()
        await bob.announce()
        await world.advance(seconds: 10)
        let third = await alice.send("third", to: bob)
        await world.advance(upTo: 120, until: { !alice.outcomes(of: third).isEmpty })
        #expect(alice.outcomes(of: third) == [.confirmed(third)])
        #expect(bob.inbox.map(\.content) == ["first", "third"])

        await world.advance(seconds: 90, step: 5)
        #expect(bob.inbox.count == 2)
        #expect(alice.outcomes(of: small) == [.failed(small)])
        #expect(alice.outcomes(of: third) == [.confirmed(third)])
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
        let why: Comment = "an announce lost while the hub was deaf is never re-sent: the host is unreachable through that hub until its next announce (the app's ten-hour tick, a reconnect or a relaunch)"
        withKnownIssue(why) { #expect(alice.outcomes(of: small) == [.confirmed(small)]) }
        withKnownIssue(why) { #expect(alice.outcomes(of: large) == [.confirmed(large)]) }
        withKnownIssue(why) { #expect(bob.inbox.map(\.content) == ["first", "hi", big]) }

        await world.advance(seconds: 90, step: 5)
        withKnownIssue(why) { #expect(bob.inbox.count == 3) }
        withKnownIssue(why) { #expect(alice.outcomes(of: small) == [.confirmed(small)]) }
        withKnownIssue(why) { #expect(alice.outcomes(of: large) == [.confirmed(large)]) }
        await world.shutDown()
    }
}
