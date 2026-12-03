import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCAInterfaces
@testable import ReTiCATransport

// What ships: two phones and a propagation node, all connected only to one relay. A phone that is
// off gets its mail from the node when it comes back, and a phone that is on gets it directly.
//
// The main run keeps one scenario per fixed regression: a tiny message to a phone that is on
// (`0ea2a3f`, a relay returns single-packet proofs), the link to the node dying while it opens
// (`cc05764`, `3409554`, `f2585c5`), and the third link request's hand-off for a link-packet message
// (R58). The rest is the family, in the comprehensive run (docs/comprehensive-tests.md), and so are
// the scenarios that are no fix's regression scenario (a message arriving both ways is shown once;
// switching nodes), by the user's decision of 2026-12-03.
private let onSizes = mainRunSplit(MessageSize.allCases, keep: ["tiny"])
private let thirdRequestSizes = mainRunSplit([MessageSize.fillsALinkPacket, .resource], keep: ["fillsALinkPacket (431)"])
/// Both halves are comprehensive since 2026-12-03; the split keeps the tests' names.
private let bothWaysSizes = mainRunSplit([MessageSize.tiny, .resource], keep: ["tiny"])

@Suite(.worldExclusive(minutes: 15)) @MainActor struct ProductionTopologyTests {

    @Test(.comprehensive, .tags(.comprehensive), arguments: MessageSize.allCases)
    func aMessageToAPhoneThatIsOffIsLeftWithTheNodeAndCollected(size: MessageSize) async {
        let world = MessagingWorld()
        let net = await world.production()
        let (alice, bob, node) = (net.alice, net.bob, net.node)

        world.unplug(bob.port)
        let text = alice.text(size, to: bob)
        let sent = await alice.send(text, to: bob, fallbackToPropagation: true)
        await world.advance(upTo: 600, until: { !alice.outcomes(of: sent).isEmpty })

        #expect(alice.outcomes(of: sent) == [.acceptedByPropagationNode(sent)])
        #expect(node.storedCount == 1)
        #expect(bob.inbox.isEmpty)

        await world.advance(seconds: 300, step: 10)
        #expect(alice.outcomes(of: sent) == [.acceptedByPropagationNode(sent)], "nothing more was reported")
        #expect(node.storedCount == 1)

        world.plug(bob.port)
        await bob.sync()
        await world.advance(upTo: 120, until: { !bob.inbox.isEmpty })
        #expect(bob.inbox == [Received(content: text, from: alice.address, validated: true, method: .propagated)])

        await world.advance(seconds: 90, step: 5)
        #expect(bob.inbox.count == 1)
        #expect(alice.outcomes(of: sent) == [.acceptedByPropagationNode(sent)])
        await world.shutDown()
    }

    /// Ruling R58 (review round 3, I1): with the recipient off and the connection stable, the node
    /// accepts the message about 22 s after the send, as before fix round 3. The delivery copy's
    /// third link request hands off as it goes on the wire; waiting for that request's outcome (the
    /// 15 s establishment timeout) made it 37 s. Router trace: link request 1 s, park 15 s, third
    /// request 22 s. (A tiny message goes opportunistically, counted by its timer: 20 s, unchanged.)
    @Test(.comprehensive, .tags(.comprehensive), arguments: thirdRequestSizes.family)
    func aMessageToAPhoneThatIsOffReachesTheNodeAtTheThirdLinkRequestFamily(size: MessageSize) async {
        await aMessageToAPhoneThatIsOffReachesTheNodeAtTheThirdLinkRequest(size: size)
    }

    @Test(arguments: thirdRequestSizes.main)
    func aMessageToAPhoneThatIsOffReachesTheNodeAtTheThirdLinkRequest(size: MessageSize) async {
        let world = MessagingWorld()
        let net = await world.production()
        let (alice, bob) = (net.alice, net.bob)
        world.unplug(bob.port)
        let start = world.elapsed
        let sent = await alice.send(alice.text(size, to: bob), to: bob, fallbackToPropagation: true)
        await world.advance(upTo: 120, promptly: true, until: { !alice.outcomes(of: sent).isEmpty })
        let at = (world.elapsed - start).components.seconds
        #expect(alice.outcomes(of: sent) == [.acceptedByPropagationNode(sent)])
        #expect(at >= 21 && at <= 23, "accepted by the node \(at) s after the send")
        await world.shutDown()
    }

    /// Review round 3, M2: "the link never returns" through the real stack, not a router test fed its
    /// closes by hand. Alice has a live link to bob; bob is unplugged; her next message goes out on
    /// that link and is never proved. The transfer fails and the router closes that link (it is
    /// replaced about 5 s after the send, long before any keepalive could notice), every link request
    /// after it dies by its establishment deadline, and each outcome reaches the router, so the copy,
    /// which counts only what goes on the wire (R55), still ends: failed, by the destination's
    /// establishment budget (the give-up after its fifth request), the copy at 4 attempts.
    @Test(.comprehensive, .tags(.comprehensive)) func aMessageOnALinkThatNeverReturnsStillFails() async {
        let world = MessagingWorld()
        let net = await world.production()
        let (alice, bob) = (net.alice, net.bob)
        let first = await alice.send(alice.text(.fillsALinkPacket, to: bob), to: bob)
        await world.advance(upTo: 60, until: { !alice.outcomes(of: first).isEmpty })
        #expect(alice.outcomes(of: first) == [.confirmed(first)])
        world.unplug(bob.port)
        await world.advance(seconds: 2)                    // a later timestamp: a different message
        let start = world.elapsed
        let second = await alice.send(alice.text(.resource, to: bob), to: bob)
        // Watch the copy wait, due, for a link that is being re-requested (the path that depends on
        // every link request's outcome reaching the router).
        var waitedDue = false
        let ended = await world.advance(upTo: 1800, until: {
            if alice.store.state.router.dueAwaitingLink.contains(.delivery(second)) { waitedDue = true }
            return !alice.outcomes(of: second).isEmpty
        })
        let at = (world.elapsed - start).components.seconds
        #expect(ended, "no outcome in 30 minutes")
        #expect(waitedDue, "the copy never waited for its link")
        // Measured: the link dies with the failed transfer, the link requests time out by their 15 s
        // deadline, and the copy fails 72 s after the send (the destination's give-up).
        #expect(alice.outcomes(of: second) == [.failed(second)], "after \(at) s")
        #expect(at <= 90, "failed after \(at) s")
        await world.shutDown()
    }

    /// The node has the message and so does the phone's direct copy: the app shows it once.
    @Test(.comprehensive, .tags(.comprehensive), arguments: bothWaysSizes.family)
    func aMessageThatArrivesBothWaysIsShownOnceFamily(size: MessageSize) async {
        await aMessageThatArrivesBothWaysIsShownOnce(size: size)
    }

    @Test(.comprehensive, .tags(.comprehensive), arguments: bothWaysSizes.main)
    func aMessageThatArrivesBothWaysIsShownOnce(size: MessageSize) async {
        let world = MessagingWorld()
        let net = await world.production()
        let (alice, bob) = (net.alice, net.bob)

        world.unplug(bob.port)
        let text = alice.text(size, to: bob)
        let sent = await alice.send(text, to: bob, fallbackToPropagation: true)
        // Bob comes back the moment the node has the message, while the direct copy is still retrying.
        await world.advance(upTo: 600, promptly: true, until: { !alice.outcomes(of: sent).isEmpty })
        #expect(alice.outcomes(of: sent) == [.acceptedByPropagationNode(sent)])
        #expect(bob.inbox.isEmpty)

        world.plug(bob.port)
        let arrivedDirectly = await world.advance(upTo: 300, until: { !bob.inbox.isEmpty })
        #expect(arrivedDirectly, "the direct copy still reached bob")
        #expect(bob.inbox == [Received(content: text, from: alice.address, validated: true,
                                       method: size.expectedMethod)], "the direct copy arrived first")

        let downloadedBefore = bob.saved().downloadedTransientIds.count
        await bob.sync()
        await world.advance(seconds: 120)

        #expect(bob.saved().downloadedTransientIds.count == downloadedBefore + 1,
                "the copy waiting at the node was downloaded")
        #expect(bob.inbox.count == 1, "and not shown a second time")
        #expect(bob.inbox.first?.content == text)
        let outcomes = alice.outcomes(of: sent)
        #expect(outcomes.contains(.acceptedByPropagationNode(sent)))
        #expect(!outcomes.contains(.failed(sent)))

        await world.advance(seconds: 90, step: 5)
        #expect(bob.inbox.count == 1)
        #expect(alice.outcomes(of: sent) == outcomes, "nothing more was reported")
        await world.shutDown()
    }

    @Test(.comprehensive, .tags(.comprehensive), arguments: onSizes.family)
    func aMessageToAPhoneThatIsOnGoesStraightThereFamily(size: MessageSize) async {
        await aMessageToAPhoneThatIsOnGoesStraightThere(size: size)
    }

    @Test(arguments: onSizes.main)
    func aMessageToAPhoneThatIsOnGoesStraightThere(size: MessageSize) async {
        let world = MessagingWorld()
        let net = await world.production()
        let (alice, bob, node) = (net.alice, net.bob, net.node)

        let text = alice.text(size, to: bob)
        let sent = await alice.send(text, to: bob, fallbackToPropagation: true)
        await world.advance(upTo: 120, until: { !alice.outcomes(of: sent).isEmpty })

        #expect(bob.inbox == [Received(content: text, from: alice.address, validated: true,
                                       method: size.expectedMethod)])
        let outcomes = alice.outcomes(of: sent)
        let stored = node.storedCount
        #expect(outcomes == [.confirmed(sent)])
        #expect(stored == 0)

        await world.advance(seconds: 90, step: 5)
        #expect(bob.inbox.count == 1)
        #expect(alice.outcomes(of: sent) == outcomes, "nothing more was reported")
        #expect(node.storedCount == stored)
        await world.shutDown()
    }

    /// The node drops off the moment the phone starts opening a link to it; the phone retries and the
    /// node ends up holding the message once.
    @Test func aLinkToTheNodeThatDiesWhileOpeningIsRetriedAndTheMessageIsStoredOnce() async {
        let world = MessagingWorld()
        let net = await world.production()
        let (alice, bob, node) = (net.alice, net.bob, net.node)

        world.unplug(bob.port)
        let text = alice.text(.resource, to: bob)
        let sent = await alice.send(text, to: bob, fallbackToPropagation: true)
        let linked = await world.advance(upTo: 600, promptly: true, until: {
            alice.isLinked(to: node.address) || !alice.outcomes(of: sent).isEmpty
        })
        #expect(linked)
        #expect(alice.outcomes(of: sent).isEmpty, "the upload had not finished when the node dropped")
        world.unplug(node.port)
        await world.advance(seconds: 60)
        world.plug(node.port)
        await world.advance(upTo: 900, until: { !alice.outcomes(of: sent).isEmpty })

        let outcomes = alice.outcomes(of: sent)
        let stored = node.storedCount
        #expect(outcomes == [.acceptedByPropagationNode(sent)])
        #expect(stored == 1)

        await world.advance(seconds: 90, step: 5)
        #expect(alice.outcomes(of: sent) == outcomes, "nothing more was reported")
        #expect(node.storedCount == stored)
        await world.shutDown()
    }

    /// The node drops off after the phone's link to it is open and the upload has started; the phone
    /// retries and the node ends up holding the message once.
    @Test(.comprehensive, .tags(.comprehensive)) func aLinkToTheNodeThatDiesMidUploadIsRetriedAndTheMessageIsStoredOnce() async {
        let world = MessagingWorld()
        let net = await world.production()
        let (alice, bob, node) = (net.alice, net.bob, net.node)

        world.unplug(bob.port)
        let text = alice.text(.resource, to: bob)
        let sent = await alice.send(text, to: bob, fallbackToPropagation: true)
        let uploading = await world.advance(upTo: 600, promptly: true, until: {
            alice.isTransferring(to: node.address) || !alice.outcomes(of: sent).isEmpty
        })
        #expect(uploading)
        #expect(alice.hasActiveLink(to: node.address), "the link was open when the node dropped")
        #expect(alice.outcomes(of: sent).isEmpty, "the upload had not finished when the node dropped")
        world.unplug(node.port)
        await world.advance(seconds: 60)
        world.plug(node.port)
        await world.advance(upTo: 900, until: { !alice.outcomes(of: sent).isEmpty })

        let outcomes = alice.outcomes(of: sent)
        let stored = node.storedCount
        #expect(outcomes == [.acceptedByPropagationNode(sent)])
        #expect(stored == 1)

        await world.advance(seconds: 90, step: 5)
        #expect(alice.outcomes(of: sent) == outcomes, "nothing more was reported")
        #expect(node.storedCount == stored)
        await world.shutDown()
    }

    @Test(.comprehensive, .tags(.comprehensive)) func afterSwitchingNodesMailGoesToTheNewOneAndOldMailIsStillCollectable() async {
        let world = MessagingWorld()
        let alice = world.messenger("alice", on: [.uplink], ratchets: true)
        let bob = world.messenger("bob", on: [.uplink], ratchets: true)
        let node = world.propagationHost("node", on: [.uplink])
        let node2 = world.propagationHost("node2", on: [.uplink])
        let relay = world.relay()
        await relay.comeOnline()
        await world.bringOnline(alice, bob)
        await node.comeOnline()
        await node2.comeOnline()
        await world.advance(seconds: 5)
        await alice.usePropagationNode(node)
        await bob.usePropagationNode(node)

        world.unplug(bob.port)
        let first = await alice.send("first", to: bob, fallbackToPropagation: true)
        await world.advance(upTo: 600, until: { !alice.outcomes(of: first).isEmpty })
        #expect(alice.outcomes(of: first) == [.acceptedByPropagationNode(first)])
        #expect(node.storedCount == 1)

        await alice.usePropagationNode(node2)
        let second = await alice.send("second", to: bob, fallbackToPropagation: true)
        await world.advance(upTo: 600, until: { !alice.outcomes(of: second).isEmpty })
        #expect(alice.outcomes(of: second) == [.acceptedByPropagationNode(second)])
        #expect(node2.storedCount == 1)
        #expect(node.storedCount == 1)

        world.plug(bob.port)
        await bob.sync()
        await world.advance(upTo: 120, until: { bob.inbox.count == 1 })
        #expect(bob.inbox.map(\.content) == ["first"])

        await bob.usePropagationNode(node2)
        await bob.sync()
        await world.advance(upTo: 120, until: { bob.inbox.count == 2 })
        #expect(bob.inbox.map(\.content) == ["first", "second"])
        #expect(bob.inbox.allSatisfy { $0.method == .propagated && $0.from == alice.address })

        // Bob is back, so the direct copy of the second may still reach him and be confirmed; that
        // is not a failure, and it must not make the message show twice. Let it finish first.
        await world.advance(seconds: 300, step: 10)
        let firstOutcomes = alice.outcomes(of: first)
        let secondOutcomes = alice.outcomes(of: second)
        #expect(firstOutcomes == [.acceptedByPropagationNode(first)])
        #expect(secondOutcomes == [.acceptedByPropagationNode(second)]
                || secondOutcomes == [.acceptedByPropagationNode(second), .confirmed(second)])

        await world.advance(seconds: 90, step: 5)
        #expect(bob.inbox.count == 2)
        #expect(alice.outcomes(of: first) == firstOutcomes, "nothing more was reported")
        #expect(alice.outcomes(of: second) == secondOutcomes, "nothing more was reported")
        #expect(node.storedCount == 1)
        #expect(node2.storedCount == 1)
        await world.shutDown()
    }
}
