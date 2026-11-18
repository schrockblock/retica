import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCAInterfaces
@testable import ReTiCATransport

// What ships: two phones and a propagation node, all connected only to one relay. A phone that is
// off gets its mail from the node when it comes back, and a phone that is on gets it directly.

@Suite(.timeLimit(.minutes(15))) @MainActor struct ProductionTopologyTests {

    /// A message that fits one link packet but not one packet to the recipient's address goes over
    /// the link as a single packet, which carries no receipt.
    private static func sentAsOneLinkPacket(_ size: MessageSize) -> Bool {
        size.rawValue > MessageSize.fitsAnyHeader.rawValue && size.rawValue <= MessageSize.fillsALinkPacket.rawValue
    }

    @Test(arguments: MessageSize.allCases)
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

    /// The node has the message and so does the phone's direct copy: the app shows it once.
    @Test(arguments: [MessageSize.tiny, .resource])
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

    @Test(arguments: MessageSize.allCases)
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
        if Self.sentAsOneLinkPacket(size) {
            withKnownIssue("a message sent as one link packet is delivered but never confirmed (LXMFNode.swift:1572)") {
                #expect(outcomes == [.confirmed(sent)])
            }
            withKnownIssue("the unconfirmed one-link-packet copy falls back to the node, which stores it (LXMFNode.swift:1572)") {
                #expect(stored == 0)
            }
        } else {
            #expect(outcomes == [.confirmed(sent)])
            #expect(stored == 0)
        }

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
        withKnownIssue("a propagated send fails for good when the node is away while its link is being opened (LXMFRouter giveUp; mechanism to be established)") {
            #expect(outcomes == [.acceptedByPropagationNode(sent)])
            #expect(stored == 1)
        }

        await world.advance(seconds: 90, step: 5)
        #expect(alice.outcomes(of: sent) == outcomes, "nothing more was reported")
        #expect(node.storedCount == stored)
        await world.shutDown()
    }

    /// The node drops off after the phone's link to it is open and the upload has started; the phone
    /// retries and the node ends up holding the message once.
    @Test func aLinkToTheNodeThatDiesMidUploadIsRetriedAndTheMessageIsStoredOnce() async {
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
        withKnownIssue("a propagated upload that loses its node for longer than the retry budget (about 40 s) fails for good although the node comes back (LXMFRouter.swift:1416 retry ceiling; mechanism inferred from 20 s passing and 40 s failing)") {
            #expect(outcomes == [.acceptedByPropagationNode(sent)])
        }
        withKnownIssue("a propagated upload that loses its node for longer than the retry budget is never stored (LXMFRouter.swift:1416)") {
            #expect(stored == 1)
        }

        await world.advance(seconds: 90, step: 5)
        #expect(alice.outcomes(of: sent) == outcomes, "nothing more was reported")
        #expect(node.storedCount == stored)
        await world.shutDown()
    }

    @Test func afterSwitchingNodesMailGoesToTheNewOneAndOldMailIsStillCollectable() async {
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
