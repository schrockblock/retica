import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCAInterfaces
@testable import ReTiCATransport

// A long message to a sleeping phone is sent over a link, so what the hub writes for the phone, and
// its push service pushes, is the sender's LINK REQUEST (ReTiCAPush `docs/server-contract.md` §2).
// By the time the phone wakes and drains its push inbox the sender has long given up on that link
// and handed the message to the propagation node. The replayed request must not stop the phone from
// collecting the message from the node, or from sending anything else.

/// When the pushed packets reach Transport, relative to the phone's hub socket.
enum PushReplayOrder: CaseIterable, Sendable, CustomTestStringConvertible {
    /// A push wake: a new process, the packets handed over before the socket is up.
    case beforeSocket
    /// A new process, socket up first, then the packets.
    case afterSocket
    /// ReTiCAMsgr's foreground sequence: the same process redials its closed hub socket and then
    /// drains the inbox onto the hub slot without waiting. In this world the redial's `.connected`
    /// is reduced before the first packet, so the packets land just after the socket is back up,
    /// not while it is connecting (that window is covered by `TCPWriterWedgeTests`).
    case rightAfterARedialInTheSameProcess

    var testDescription: String {
        switch self {
        case .beforeSocket: "beforeSocket"
        case .afterSocket: "afterSocket"
        case .rightAfterARedialInTheSameProcess: "rightAfterARedialInTheSameProcess"
        }
    }
}

// The main run keeps the push wake (`beforeSocket`), the regression scenario of `dbf878c` (a pushed
// packet that is not DATA is ignored); the other two replay orders are the family, in the
// comprehensive run (docs/comprehensive-tests.md).
private let replayOrders = mainRunSplit(PushReplayOrder.allCases, keep: ["beforeSocket"])

@Suite(.worldExclusive(minutes: 20)) @MainActor struct PushedLinkRequestTests {

    @Test(.comprehensive, .tags(.comprehensive), arguments: replayOrders.family)
    func afterReplayingAPushedLinkRequestTheNodeCanStillSendAndCollectItsMailFamily(order: PushReplayOrder) async {
        await afterReplayingAPushedLinkRequestTheNodeCanStillSendAndCollectItsMail(order: order)
    }

    @Test(arguments: replayOrders.main)
    func afterReplayingAPushedLinkRequestTheNodeCanStillSendAndCollectItsMail(order: PushReplayOrder) async {
        let world = MessagingWorld()
        let net = await world.production(ratchets: true)
        let (alice, node) = (net.alice, net.node)
        var bob = net.bob

        // bob's app is asleep: his socket to the hub is closed.
        await bob.background()
        let text = alice.text(.resource, to: bob)
        let sent = await alice.send(text, to: bob, fallbackToPropagation: true)
        await world.advance(upTo: 600, until: { !alice.outcomes(of: sent).isEmpty })
        #expect(alice.outcomes(of: sent) == [.acceptedByPropagationNode(sent)])
        let pushed = world.pushedPackets(for: bob, includingLinkRequests: true)
        let linkRequests = pushed.filter { Packet(raw: $0)?.packetType == .linkRequest }
        #expect(!linkRequests.isEmpty)

        // Only the node can hand the message over now.
        world.unplug(alice.port)
        switch order {
        case .beforeSocket:
            bob = await world.wake(bob, restoring: bob.saved())
            await bob.drainPushInbox(pushed, on: bob.relaySlotID)
            await world.connect(bob)
        case .afterSocket:
            bob = await world.wake(bob, restoring: bob.saved())
            await world.connect(bob)
            await bob.drainPushInbox(pushed, on: bob.relaySlotID)
        case .rightAfterARedialInTheSameProcess:
            await bob.foreground(injecting: pushed)
        }

        // The stale requests opened nothing: no half-open responder link on bob's delivery destination.
        #expect(!bob.store.state.endpoint.linkPlane.links.contains {
            $0.role == .responder && $0.destinationHash == bob.address
        })

        await bob.usePropagationNode(node)
        await bob.sync()
        await world.advance(upTo: 300, until: { bob.inbox.count >= 1 })
        #expect(bob.inbox == [Received(content: text, from: alice.address, validated: true, method: .propagated)])

        // Independent of the propagation path: bob can still send.
        world.plug(alice.port)
        let reply = await bob.send("back", to: alice)
        await world.advance(upTo: 120, until: { !bob.outcomes(of: reply).isEmpty })
        #expect(bob.outcomes(of: reply) == [.confirmed(reply)])

        await world.advance(seconds: 30, step: 5)
        #expect(bob.inbox.count == 1)
        await world.shutDown()
    }
}
