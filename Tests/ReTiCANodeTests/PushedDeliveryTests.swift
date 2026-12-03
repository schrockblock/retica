import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCAInterfaces
@testable import ReTiCATransport

// A phone whose socket to the hub is closed is sent single packets by the hub's push service; when
// the app wakes it hands them to the node, possibly before its own socket to the hub is up. Only
// single packets are pushed: a long message needs a link, so it goes to the propagation node.
//
// "Before the socket is up" is a statement about the library: delivery is registered with no
// interface up and the packets are handed over on an interface id that has no slot. The shipped
// app's own sequence differs: it registers delivery at the first interface-connected event and
// defers the inbox drain until then (ReTiCAMsgr AppFeature.swift:1343, 1616-1624).
//
// The main run keeps `aPushedMessageToAnOldKeyIsShown`, the regression scenario of `1d2ec1b` (pushed
// packets opened with the whole ratchet ring). The others are no fix's regression scenario and are
// in the comprehensive run, by the user's decision of 2026-12-03 (docs/comprehensive-tests.md).

@Suite(.worldExclusive(minutes: 20)) @MainActor struct PushedDeliveryTests {

    @Test(.comprehensive, .tags(.comprehensive)) func aPushedMessageIsShownBeforeTheSocketIsUp() async {
        let world = MessagingWorld()
        let net = await world.production(ratchets: true)
        let (alice, bob) = (net.alice, net.bob)

        world.unplug(bob.port)
        let text = alice.text(.tiny, to: bob)
        let sent = await alice.send(text, to: bob)
        await world.advance(seconds: 5)

        let woken = await world.wake(bob, restoring: bob.saved())
        let pushed = world.pushedPackets(for: bob)
        #expect(!pushed.isEmpty)
        await woken.drainPushInbox(pushed)
        #expect(woken.inbox.map(\.content) == [text])

        await world.connect(woken)
        await world.advance(upTo: 120, until: { !alice.outcomes(of: sent).isEmpty })
        #expect(alice.outcomes(of: sent) == [.confirmed(sent)])
        #expect(woken.inbox.count == 1)

        await world.advance(seconds: 90, step: 5)
        #expect(woken.inbox.map(\.content) == [text])
        #expect(alice.outcomes(of: sent) == [.confirmed(sent)])
        await world.shutDown()
    }

    /// The 2026-11-17 device case: the sender holds an old key of the phone's, so the pushed packet
    /// is sealed to a ratchet deep in its ring.
    @Test func aPushedMessageToAnOldKeyIsShown() async {
        let world = MessagingWorld()
        let net = await world.production(ratchets: true)
        let (alice, bob) = (net.alice, net.bob)

        world.unplug(alice.port)
        await bob.rotateRatchets(Transport.ratchetShallowDepth + 4)
        #expect(bob.ratchetRingCount > Transport.ratchetShallowDepth)
        world.plug(alice.port)
        world.unplug(bob.port)

        let text = alice.text(.tiny, to: bob)
        let sent = await alice.send(text, to: bob)
        await world.advance(seconds: 5)

        let woken = await world.wake(bob, restoring: bob.saved())
        let pushed = world.pushedPackets(for: bob)
        #expect(!pushed.isEmpty)
        await woken.drainPushInbox(pushed)
        #expect(woken.inbox.map(\.content) == [text])

        // Her retry then arrives over the socket and is not shown a second time.
        await world.connect(woken)
        await world.advance(upTo: 120, until: { !alice.outcomes(of: sent).isEmpty })
        #expect(alice.outcomes(of: sent) == [.confirmed(sent)])
        #expect(woken.inbox.count == 1)

        await world.advance(seconds: 90, step: 5)
        #expect(woken.inbox.map(\.content) == [text])
        #expect(alice.outcomes(of: sent) == [.confirmed(sent)])
        await world.shutDown()
    }

    @Test(.comprehensive, .tags(.comprehensive)) func aPushedMessageIsNotShownAgainWhenTheSocketDeliversARetry() async {
        let world = MessagingWorld()
        let net = await world.production(ratchets: true)
        let (alice, bob) = (net.alice, net.bob)

        world.unplug(bob.port)
        let text = alice.text(.tiny, to: bob)
        let sent = await alice.send(text, to: bob)
        await world.advance(seconds: 5)

        let woken = await world.wake(bob, restoring: bob.saved())
        await woken.drainPushInbox(world.pushedPackets(for: bob))
        #expect(woken.inbox.map(\.content) == [text])

        await world.connect(woken)
        await world.advance(upTo: 120, until: { !alice.outcomes(of: sent).isEmpty })
        #expect(woken.inbox.count == 1)
        #expect(alice.outcomes(of: sent) == [.confirmed(sent)])

        await world.advance(seconds: 90, step: 5)
        #expect(woken.inbox.count == 1)
        #expect(alice.outcomes(of: sent) == [.confirmed(sent)])
        await world.shutDown()
    }

    @Test(.comprehensive, .tags(.comprehensive)) func aLongMessageToASleepingPhoneGoesToTheNodeNotThePush() async {
        let world = MessagingWorld()
        let net = await world.production(ratchets: true)
        let (alice, bob) = (net.alice, net.bob)

        world.unplug(bob.port)
        let text = alice.text(.resource, to: bob)
        let sent = await alice.send(text, to: bob, fallbackToPropagation: true)
        await world.advance(upTo: 600, until: { !alice.outcomes(of: sent).isEmpty })
        #expect(alice.outcomes(of: sent) == [.acceptedByPropagationNode(sent)])

        // Nothing pushed to the phone opens to the long message.
        let woken = await world.wake(bob, restoring: bob.saved())
        await woken.drainPushInbox(world.pushedPackets(for: bob))
        #expect(!woken.inbox.map(\.content).contains(text))

        // Alice is gone by the time the phone is back, so only the node can hand it over.
        // A new process names its propagation node again, as the host does at every launch.
        await woken.usePropagationNode(net.node)
        world.unplug(alice.port)
        await world.connect(woken)
        await woken.sync()
        await world.advance(upTo: 300, until: { woken.inbox.count >= 1 })
        #expect(woken.inbox == [Received(content: text, from: alice.address, validated: true, method: .propagated)])

        await world.advance(seconds: 90, step: 5)
        #expect(woken.inbox.count == 1)
        #expect(alice.outcomes(of: sent) == [.acceptedByPropagationNode(sent)])
        await world.shutDown()
    }
}
