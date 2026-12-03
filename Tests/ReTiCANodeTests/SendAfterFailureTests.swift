import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCAInterfaces
@testable import ReTiCATransport

// A send after something went wrong: a link that died, an app that was relaunched, a contact who
// vanished and came back, a connection that dropped. Each of these reached users as a message that
// sat on "Looking for them" or was marked failed with the route in hand.
//
// The main run keeps one scenario per fixed regression (`7a00261`: the next stored message after the
// node's link died; `4d1d775` with `1b7cbd3`: a 400 B send after a relaunch, `.tiny` being the
// control case that never parks; `00cd77e`, `c004603`: a contact who is gone). The other sizes and
// topologies, and the twin scenarios of the same fixes, are the family, in the comprehensive run
// (docs/comprehensive-tests.md). So, by the user's decision of 2026-12-03, are the scenarios that are
// no fix's regression scenario, every case of them.
/// Both halves are comprehensive since 2026-12-03; the split keeps the tests' names.
private let contactLinkTopologies = mainRunSplit([Topology.sharedSegment, .throughRelay], keep: ["sharedSegment"])
private let relaunchSizes = mainRunSplit([MessageSize.tiny, .oneOverAnyHeader, .resource], keep: ["oneOverAnyHeader (400)"])
/// Both halves are comprehensive since 2026-12-03; the split keeps the tests' names.
private let recipientRelaunchSizes = mainRunSplit([MessageSize.tiny, .resource], keep: ["tiny"])

@Suite(.worldExclusive(minutes: 15)) @MainActor struct SendAfterFailureTests {

    /// The phone's link to the propagation node died; the next message for an absent contact must
    /// still be stored with the node (2026-11-17: the hub's answer to the path request was dropped
    /// as a replay, so the phone never looked at the route it held).
    @Test func afterTheLinkToTheNodeDiesTheNextStoredMessageStillReachesIt() async {
        let world = MessagingWorld()
        let net = await world.production()
        let (alice, bob, node) = (net.alice, net.bob, net.node)

        world.unplug(bob.port)
        let first = await alice.send("first", to: bob, fallbackToPropagation: true)
        await world.advance(upTo: 600, until: { !alice.outcomes(of: first).isEmpty })
        #expect(alice.outcomes(of: first) == [.acceptedByPropagationNode(first)])
        #expect(node.storedCount == 1)

        await world.quiet()
        await world.killLinks(through: node.port) { alice.isLinked(to: node.address) }

        // The phone's connection is dead without its knowing (a resumed socket): the first link
        // request to the node goes nowhere, and the connection is back a moment later.
        world.unplug(alice.port)
        let second = await alice.send("second", to: bob, fallbackToPropagation: true)
        let sentAt = world.elapsed
        let tried = await world.advance(upTo: 600, until: { alice.isLinked(to: node.address) })
        #expect(tried)
        world.plug(alice.port)
        // Two minutes from the send, not from the reconnect.
        let left = max(1, 120 - Int((world.elapsed - sentAt).components.seconds))
        await world.advance(upTo: left, until: { !alice.outcomes(of: second).isEmpty })
        #expect(alice.outcomes(of: second) == [.acceptedByPropagationNode(second)])
        #expect(node.storedCount == 2)

        await world.advance(seconds: 90, step: 5)
        #expect(alice.outcomes(of: first) == [.acceptedByPropagationNode(first)])
        #expect(alice.outcomes(of: second) == [.acceptedByPropagationNode(second)])
        #expect(node.storedCount == 2)
        await world.shutDown()
    }

    @Test(.comprehensive, .tags(.comprehensive), arguments: contactLinkTopologies.family)
    func afterTheLinkToAContactDiesTheNextLongMessageStillArrivesFamily(topology: Topology) async {
        await afterTheLinkToAContactDiesTheNextLongMessageStillArrives(topology: topology)
    }

    @Test(.comprehensive, .tags(.comprehensive), arguments: contactLinkTopologies.main)
    func afterTheLinkToAContactDiesTheNextLongMessageStillArrives(topology: Topology) async {
        let world = MessagingWorld()
        let (alice, bob, _) = await world.pair(on: topology)

        let first = await alice.send(alice.text(.resource, to: bob), to: bob)
        await world.advance(upTo: 120, until: { !alice.outcomes(of: first).isEmpty })
        #expect(alice.outcomes(of: first) == [.confirmed(first)])

        await world.quiet()
        await world.killLinks(through: bob.port) { alice.isLinked(to: bob.address) }

        let second = await alice.send(alice.text(.resource, to: bob), to: bob)
        await world.advance(upTo: 120, until: { !alice.outcomes(of: second).isEmpty })
        #expect(alice.outcomes(of: second) == [.confirmed(second)])
        #expect(bob.inbox.count == 2)

        await world.advance(seconds: 90, step: 5)
        #expect(bob.inbox.count == 2)
        #expect(alice.outcomes(of: first) == [.confirmed(first)])
        #expect(alice.outcomes(of: second) == [.confirmed(second)])
        await world.shutDown()
    }

    /// The app named its propagation node before it handed back the paths it had saved
    /// (ReTiCAMsgr, 2026-11-11): the node was parked at launch, then the route to it appeared.
    @Test(.comprehensive, .tags(.comprehensive)) func aNodeNamedBeforeTheSavedPathsLoadIsStillReached() async {
        let world = MessagingWorld()
        let net = await world.production()
        let (alice, bob, node) = (net.alice, net.bob, net.node)

        let saved = alice.saved()
        await world.quiet()
        let fresh = await world.relaunch(alice, restoring: saved, namingNodeFirst: node)
        // The launch's sync is the node link's only work, and a completed sync closes its link at
        // once (`LXMFRouter.Action.syncFinished`), so the link may already be gone when this looks:
        // the completed sync is the evidence that the node was reached.
        #expect(await world.advance(upTo: 10, until: { fresh.syncReports.contains { $0.state == .complete } }),
                "the node is reached at the first park deadline, from the route Transport already holds")

        world.unplug(bob.port)
        let sent = await fresh.send("hi", to: bob, fallbackToPropagation: true)
        await world.advance(upTo: 120, until: { !fresh.outcomes(of: sent).isEmpty })
        #expect(fresh.outcomes(of: sent) == [.acceptedByPropagationNode(sent)])
        #expect(node.storedCount == 1)

        await world.advance(seconds: 90, step: 5)
        #expect(fresh.outcomes(of: sent) == [.acceptedByPropagationNode(sent)])
        #expect(node.storedCount == 1)
        await world.shutDown()
    }

    /// After a relaunch the saved paths are enough: the first send goes out at once and the app
    /// never shows "Looking for them".
    /// `.tiny` is the control case: an opportunistic send never goes through the router's park.
    @Test(.comprehensive, .tags(.comprehensive), arguments: relaunchSizes.family)
    func afterARelaunchASendGoesOutWithoutLookingFamily(size: MessageSize) async {
        await afterARelaunchASendGoesOutWithoutLooking(size: size)
    }

    @Test(arguments: relaunchSizes.main)
    func afterARelaunchASendGoesOutWithoutLooking(size: MessageSize) async {
        let world = MessagingWorld()
        let (alice, bob, _) = await world.pair(on: .throughRelay)

        let saved = alice.saved()
        await world.quiet()
        let fresh = await world.relaunch(alice, restoring: saved)

        let text = fresh.text(size, to: bob)
        let sentAt = world.elapsed
        let sent = await fresh.send(text, to: bob)
        await world.advance(upTo: 60, until: { !bob.inbox.isEmpty })
        let arrivedAfter = world.elapsed - sentAt
        #expect(arrivedAfter < .seconds(3), "the message went out at once, over the route the app had saved")
        await world.advance(upTo: 60, until: { !fresh.outcomes(of: sent).isEmpty })

        #expect(!fresh.hadToLookForRecipient(of: sent))
        #expect(bob.inbox == [Received(content: text, from: fresh.address, validated: true,
                                       method: size.expectedMethod)])
        let outcomes = fresh.outcomes(of: sent)
        #expect(outcomes == [.confirmed(sent)])

        await world.advance(seconds: 90, step: 5)
        #expect(bob.inbox.count == 1)
        #expect(fresh.outcomes(of: sent) == outcomes, "nothing more was reported")
        await world.shutDown()
    }

    /// The contact switched off. The hub still remembers them, but the send must fail, and the
    /// contact list must not claim they were heard from just now.
    @Test func aContactWhoIsGoneFailsEvenThoughTheHubStillRemembersThem() async {
        let world = MessagingWorld()
        let (alice, bob, _) = await world.pair(on: .throughRelay)

        let heard = alice.lastHeard(bob)
        #expect(heard != nil)
        await world.quiet()
        await world.quit(bob)

        let sent = await alice.send(alice.text(.resource, to: bob), to: bob)
        await world.advance(upTo: 1800, until: { !alice.outcomes(of: sent).isEmpty })
        #expect(alice.outcomes(of: sent) == [.failed(sent)])
        let heardAfterFailure = alice.lastHeard(bob)
        #expect(heardAfterFailure == heard, "a failed send did not refresh when bob was last heard")

        await world.advance(seconds: 90, step: 5)
        #expect(alice.outcomes(of: sent) == [.failed(sent)])
        #expect(alice.lastHeard(bob) == heardAfterFailure, "nothing more refreshed it")
        await world.shutDown()
    }

    /// Alice heard bob over the LAN, and the hub has the same announce. Bob switches off, so the
    /// LAN route goes with him. A send to bob moves alice's route onto the hub's copy, and fails as
    /// he is gone; neither makes the contact list claim bob was just heard.
    @Test(.comprehensive, .tags(.comprehensive)) func aContactWhoseOnlyRouteDroppedIsNotShownAsFreshlyHeardWhenTheHubRemembersThem() async {
        let world = MessagingWorld()
        let alice = world.messenger("alice", on: [.uplink, .lan])
        let bob = world.messenger("bob", on: [.uplink, .lan])
        let relay = world.relay()
        await relay.comeOnline()
        await world.bringOnline(alice, bob)

        let heard = alice.lastHeard(bob)
        #expect(heard != nil)
        let heardOver = alice.store.state.endpoint.transport.learned[bob.address]?.interfaceID.rawValue
        #expect(heardOver?.hasPrefix("auto:") == true, "alice's route to bob is on the LAN")
        await world.quiet()
        await world.quit(bob)
        await world.advance(seconds: 60, step: 5)   // the LAN forgets bob (peering timeout 22 s)

        // A long message: it needs a link, and the link's path request is what the hub answers.
        let sent = await alice.send(alice.text(.resource, to: bob), to: bob)
        await world.advance(upTo: 1800, until: { !alice.outcomes(of: sent).isEmpty })
        #expect(alice.outcomes(of: sent) == [.failed(sent)])
        let route = alice.store.state.endpoint.transport.learned[bob.address]?.interfaceID.rawValue
        #expect(route?.hasPrefix("auto:") == false, "the route moved onto the hub's copy of bob's announce")
        #expect(alice.lastHeard(bob) == heard, "a copy of an announce alice already had is not bob being heard")
        await world.shutDown()
    }

    @Test(.comprehensive, .tags(.comprehensive)) func aContactWhoComesBackAfterAFailedSendIsReachableAgain() async {
        let world = MessagingWorld()
        let (alice, bob, _) = await world.pair(on: .throughRelay)

        let bobSaved = bob.saved()
        await world.quiet()
        await world.quit(bob)
        let first = await alice.send(alice.text(.resource, to: bob), to: bob)
        await world.advance(upTo: 1800, until: { !alice.outcomes(of: first).isEmpty })
        #expect(alice.outcomes(of: first) == [.failed(first)])

        let back = await world.relaunch(bob, restoring: bobSaved)
        let text = alice.text(.resource, to: back)
        let second = await alice.send(text, to: back)
        await world.advance(upTo: 120, until: { !alice.outcomes(of: second).isEmpty })
        #expect(alice.outcomes(of: second) == [.confirmed(second)])
        #expect(back.inbox == [Received(content: text, from: alice.address, validated: true, method: .direct)])

        await world.advance(seconds: 90, step: 5)
        #expect(back.inbox.count == 1)
        #expect(alice.outcomes(of: first) == [.failed(first)])
        #expect(alice.outcomes(of: second) == [.confirmed(second)])
        await world.shutDown()
    }

    /// The phone's connection to the hub drops while it sends; the message waits and goes out when
    /// the connection is back, with nobody announcing in between.
    @Test(.comprehensive, .tags(.comprehensive)) func aSendParkedWhileTheSocketWasDownGoesOutWhenItReconnects() async {
        let world = MessagingWorld()
        // A silent host: the point is that the send goes out although nobody announces.
        let (alice, bob, _) = await world.pair(on: .throughRelay, reconnectingUplinks: true,
                                               announcesOnReconnect: false)

        let first = await alice.send("first", to: bob)
        await world.advance(upTo: 60, until: { !alice.outcomes(of: first).isEmpty })
        #expect(alice.outcomes(of: first) == [.confirmed(first)])

        await world.quiet()
        world.dropSocket(of: alice.port)
        await world.run(until: { false }, timeout: .milliseconds(50))

        let text = alice.text(.resource, to: bob)
        let second = await alice.send(text, to: bob)
        await world.advance(upTo: 120, until: { !alice.outcomes(of: second).isEmpty })
        #expect(alice.outcomes(of: second) == [.confirmed(second)])
        #expect(bob.inbox.map(\.content) == ["first", text])

        await world.advance(seconds: 90, step: 5)
        #expect(bob.inbox.count == 2)
        #expect(alice.outcomes(of: second) == [.confirmed(second)])
        await world.shutDown()
    }

    /// The node was away long enough for the first message to give up; once it is back the next
    /// message reaches it, though the node announces nothing.
    @Test(.comprehensive, .tags(.comprehensive)) func aSendToTheNodeAfterItsParkGaveUpStillGoesOutOnceTheNodeIsBack() async {
        let world = MessagingWorld()
        let net = await world.production()
        let (alice, bob, node) = (net.alice, net.bob, net.node)

        world.unplug(bob.port)
        world.unplug(node.port)
        let first = await alice.send("first", to: bob, fallbackToPropagation: true)
        await world.advance(upTo: 1800, until: { !alice.outcomes(of: first).isEmpty })
        #expect(alice.outcomes(of: first) == [.failed(first)])

        world.plug(node.port)
        let second = await alice.send("second", to: bob, fallbackToPropagation: true)
        await world.advance(upTo: 120, until: { !alice.outcomes(of: second).isEmpty })
        #expect(alice.outcomes(of: second) == [.acceptedByPropagationNode(second)])
        #expect(node.storedCount == 1)

        await world.advance(seconds: 90, step: 5)
        #expect(alice.outcomes(of: first) == [.failed(first)])
        #expect(alice.outcomes(of: second) == [.acceptedByPropagationNode(second)])
        #expect(node.storedCount == 1)
        await world.shutDown()
    }

    /// The app is told a message was confirmed only after it reached the recipient's app, and a
    /// recipient who relaunches afterwards is not shown it again.
    @Test(.comprehensive, .tags(.comprehensive), arguments: recipientRelaunchSizes.family)
    func aConfirmedMessageIsStillThereAfterTheRecipientRelaunchesFamily(size: MessageSize) async {
        await aConfirmedMessageIsStillThereAfterTheRecipientRelaunches(size: size)
    }

    @Test(.comprehensive, .tags(.comprehensive), arguments: recipientRelaunchSizes.main)
    func aConfirmedMessageIsStillThereAfterTheRecipientRelaunches(size: MessageSize) async {
        let world = MessagingWorld()
        let (alice, bob, _) = await world.pair(on: .throughRelay)

        let text = alice.text(size, to: bob)
        let sent = await alice.send(text, to: bob)
        await world.advance(upTo: 120, promptly: true, until: { alice.outcomes(of: sent) == [.confirmed(sent)] })
        #expect(alice.outcomes(of: sent) == [.confirmed(sent)])
        #expect(bob.inbox.count == 1, "confirmed never precedes delivery to the app")

        let saved = bob.saved()
        let fresh = await world.relaunch(bob, restoring: saved)
        await world.advance(seconds: 120, step: 5)

        #expect(fresh.inbox.isEmpty, "the relaunched app is not shown the message again")
        #expect(alice.outcomes(of: sent) == [.confirmed(sent)])
        await world.shutDown()
    }
}
