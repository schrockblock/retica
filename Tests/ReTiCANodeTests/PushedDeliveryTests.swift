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

@Suite(.timeLimit(.minutes(20))) @MainActor struct PushedDeliveryTests {

    @Test func aPushedMessageIsShownBeforeTheSocketIsUp() async {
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

        await world.advance(seconds: 90, step: 5)
        #expect(woken.inbox.map(\.content) == [text])
        #expect(alice.outcomes(of: sent).count <= 1)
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

        await world.advance(seconds: 90, step: 5)
        #expect(woken.inbox.map(\.content) == [text])
        #expect(alice.outcomes(of: sent).count <= 1)
        await world.shutDown()
    }

    @Test func aPushedMessageIsNotShownAgainWhenTheSocketDeliversARetry() async {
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

    @Test func aLongMessageToASleepingPhoneGoesToTheNodeNotThePush() async {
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

        await world.connect(woken)
        await woken.sync()
        await world.advance(upTo: 300, until: { woken.inbox.count >= 1 })
        #expect(woken.inbox.map(\.content) == [text])

        // Alice's own attempts at the phone go on while the node holds the copy, so it may also
        // reach him directly once he is back; either way he is shown it once.
        let outcomes = alice.outcomes(of: sent)
        await world.advance(seconds: 90, step: 5)
        #expect(woken.inbox.count == 1)
        #expect(alice.outcomes(of: sent) == outcomes)
        #expect(outcomes.first == .acceptedByPropagationNode(sent))
        #expect(!outcomes.contains(.failed(sent)))
        await world.shutDown()
    }
}
