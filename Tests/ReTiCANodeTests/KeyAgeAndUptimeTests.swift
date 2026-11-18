import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCAInterfaces
@testable import ReTiCATransport

// Time passing: a contact whose key of ours is long out of date, a route that went a week without
// being used, mail that waited on the node while our keys rotated, an app relaunched after many
// rotations.

@Suite(.timeLimit(.minutes(20))) @MainActor struct KeyAgeAndUptimeTests {
    private static let stale = Transport.ratchetShallowDepth + 4

    /// Alice holds an old key of Bob's: she was off the network while he rotated past the newest
    /// sixteen. She plugs back in without hearing a fresh announce, so her message is still sealed to
    /// the old key and Bob has to find it deep in his ring.
    private func aliceHoldingAnOldKey(_ topology: Topology, _ world: MessagingWorld)
        async -> (alice: Messenger, bob: Messenger)
    {
        let (alice, bob, _) = await world.pair(on: topology, ratchets: true)
        world.unplug(alice.port)
        await bob.rotateRatchets(Self.stale)
        #expect(bob.ratchetRingCount > Transport.ratchetShallowDepth)
        world.plug(alice.port)
        return (alice, bob)
    }

    @Test(arguments: [Topology.sharedSegment, .throughRelay])
    func aSenderHoldingAnOldKeyOfOursStillGetsThrough(topology: Topology) async {
        let world = MessagingWorld()
        let (alice, bob) = await aliceHoldingAnOldKey(topology, world)

        let sent = await alice.send(alice.text(.tiny, to: bob), to: bob)
        await world.advance(upTo: 120, until: { !alice.outcomes(of: sent).isEmpty })
        #expect(alice.outcomes(of: sent) == [.confirmed(sent)])
        #expect(bob.inbox.count == 1)

        await world.advance(seconds: 90, step: 5)
        #expect(alice.outcomes(of: sent) == [.confirmed(sent)])
        #expect(bob.inbox.count == 1)
        await world.shutDown()
    }

    @Test func moreOldKeyMessagesThanTheBurstAllArriveEventually() async {
        let world = MessagingWorld()
        let (alice, bob) = await aliceHoldingAnOldKey(.throughRelay, world)

        let count = Transport.ratchetDeepScanBurst + 3
        var sent: [Data] = []
        for i in 0..<count { sent.append(await alice.send("hi \(i)", to: bob)) }
        // A burst's worth is opened at once with the old key; the rest wait for a retry.
        let atOnce = sent.filter { alice.outcomes(of: $0) == [.confirmed($0)] }.count
        #expect(atOnce == Transport.ratchetDeepScanBurst)
        // The eventual-arrival half below is deliberately not tied to the deep scan: the retries
        // recover by learning Bob's fresh ratchet. The `atOnce` half is the mutation-sensitive one.
        await world.advance(upTo: 600, until: {
            sent.allSatisfy { alice.outcomes(of: $0) == [.confirmed($0)] }
        })
        for hash in sent { #expect(alice.outcomes(of: hash) == [.confirmed(hash)]) }
        #expect(bob.inbox.count == count)

        await world.advance(seconds: 90, step: 5)
        for hash in sent { #expect(alice.outcomes(of: hash) == [.confirmed(hash)]) }
        #expect(bob.inbox.count == count)
        await world.shutDown()
    }

    @Test func aMessageWaitingOnTheNodeOpensAfterManyKeyRotations() async {
        let world = MessagingWorld()
        let net = await world.production(ratchets: true)
        let (alice, bob) = (net.alice, net.bob)

        world.unplug(bob.port)
        let tiny = await alice.send(alice.text(.tiny, to: bob), to: bob, fallbackToPropagation: true)
        let big = await alice.send(alice.text(.resource, to: bob), to: bob, fallbackToPropagation: true)
        await world.advance(upTo: 600, until: {
            !alice.outcomes(of: tiny).isEmpty && !alice.outcomes(of: big).isEmpty
        })
        #expect(alice.outcomes(of: tiny) == [.acceptedByPropagationNode(tiny)])
        #expect(alice.outcomes(of: big) == [.acceptedByPropagationNode(big)])

        // Bob stays off the network while his keys rotate, so Alice's own attempts at him (which go
        // with the message) find nobody; what he reads comes from the node.
        await bob.rotateRatchets(Self.stale)
        #expect(bob.ratchetRingCount > Transport.ratchetShallowDepth)
        world.plug(bob.port)
        await bob.sync()
        await world.advance(upTo: 300, until: { bob.inbox.count >= 2 })
        #expect(bob.inbox.count == 2)
        #expect(bob.inbox.allSatisfy { $0.method == .propagated })
        #expect(Set(bob.inbox.map(\.content)).count == 2)

        await world.advance(seconds: 90, step: 5)
        #expect(bob.inbox.count == 2)
        #expect(alice.outcomes(of: tiny) == [.acceptedByPropagationNode(tiny)])
        #expect(alice.outcomes(of: big) == [.acceptedByPropagationNode(big)])
        await world.shutDown()
    }

    @Test func afterAWeekOfSilenceASendFindsTheContactAgain() async {
        let world = MessagingWorld()
        let (alice, bob, _) = await world.pair(on: .throughRelay)

        // Finely through the announce probe after the introductions, so the hub's answers land and
        // nobody repair-announces (see `MessagingWorld.advance(seconds:step:)`); then a silent week.
        await world.advance(seconds: 240, step: 5)
        await world.advance(seconds: Int(Transport.pathExpiry) + 3600, step: 3600)

        let sent = await alice.send(alice.text(.tiny, to: bob), to: bob)
        await world.advance(upTo: 120, until: { !alice.outcomes(of: sent).isEmpty })
        // A limitation of the library's own relay, not of a network whose hub is reference rnsd and
        // whose peers re-announce (see the sibling test): the relay forwards a path request for an
        // unknown destination only with `recursivePathRequests` (off by default, Transport.swift:1713)
        // and does not relay a path response back to the requester (Transport.swift:1608).
        let why: Comment = """
            a send to a contact silent for a week fails: the library's relay, its route expired too, \
            neither searches for an unknown destination by default nor relays the path response back
            """
        withKnownIssue(why) { #expect(alice.outcomes(of: sent) == [.confirmed(sent)]) }
        withKnownIssue(why) { #expect(bob.inbox.count == 1) }
        // `hadToLookForRecipient` only covers never-heard contacts (LXMFNode.swift:2038), so nothing
        // tells the host that the node had to look again after a path expired.

        let outcomes = alice.outcomes(of: sent)
        let received = bob.inbox.count
        await world.advance(seconds: 90, step: 5)
        #expect(alice.outcomes(of: sent) == outcomes)
        #expect(bob.inbox.count == received)
        await world.shutDown()
    }

    /// What the host app does: both phones announce every ten hours, so every route is refreshed
    /// long before it can expire, and a send after the week finds the contact.
    @Test func afterAWeekInWhichPeersReannounceEveryTenHoursASendStillArrives() async {
        let world = MessagingWorld()
        let (alice, bob, _) = await world.pair(on: .throughRelay)

        let tenHours = 10 * 3600
        var waited = 0
        while waited < Int(Transport.pathExpiry) + 3600 {
            // Finely through the announce probe after the last announces, then hours at a time.
            await world.advance(seconds: 240, step: 5)
            await world.advance(seconds: tenHours - 240, step: 3600)
            waited += tenHours
            await alice.announce()
            await bob.announce()
            await world.advance(seconds: 5)
        }

        let sent = await alice.send(alice.text(.tiny, to: bob), to: bob)
        await world.advance(upTo: 120, until: { !alice.outcomes(of: sent).isEmpty })
        #expect(alice.outcomes(of: sent) == [.confirmed(sent)])
        #expect(bob.inbox.count == 1)

        await world.advance(seconds: 90, step: 5)
        #expect(alice.outcomes(of: sent) == [.confirmed(sent)])
        #expect(bob.inbox.count == 1)
        await world.shutDown()
    }

    @Test func aRelaunchAfterManyRotationsStillOpensAMessageToAnOldKey() async {
        let world = MessagingWorld()
        let (alice, bob, _) = await world.pair(on: .sharedSegment, ratchets: true)

        world.unplug(alice.port)
        await bob.rotateRatchets(Self.stale)
        #expect(bob.ratchetRingCount > Transport.ratchetShallowDepth)
        let relaunched = await world.relaunch(bob, restoring: bob.saved())
        world.plug(alice.port)

        let sent = await alice.send(alice.text(.tiny, to: relaunched), to: relaunched)
        await world.advance(upTo: 120, until: { !alice.outcomes(of: sent).isEmpty })
        #expect(alice.outcomes(of: sent) == [.confirmed(sent)])
        #expect(relaunched.inbox.count == 1)

        await world.advance(seconds: 90, step: 5)
        #expect(alice.outcomes(of: sent) == [.confirmed(sent)])
        #expect(relaunched.inbox.count == 1)
        await world.shutDown()
    }
}
