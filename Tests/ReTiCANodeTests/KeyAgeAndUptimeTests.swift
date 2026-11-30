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
//
// The main run keeps one scenario per fixed regression: an old key on the shared segment
// (`d4fb807`, the bounded deep scan) and mail on the node after many rotations (`822a3ef`). The
// other topology, the deep scan's burst and relaunch twins and the two week-long documented limits
// are in the comprehensive run (docs/comprehensive-tests.md).
private let oldKeyTopologies = mainRunSplit([Topology.sharedSegment, .throughRelay], keep: ["sharedSegment"])

@Suite(.worldExclusive(minutes: 20)) @MainActor struct KeyAgeAndUptimeTests {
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

    @Test(.comprehensive, .tags(.comprehensive), arguments: oldKeyTopologies.family)
    func aSenderHoldingAnOldKeyOfOursStillGetsThroughFamily(topology: Topology) async {
        await aSenderHoldingAnOldKeyOfOursStillGetsThrough(topology: topology)
    }

    @Test(arguments: oldKeyTopologies.main)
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

    @Test(.comprehensive, .tags(.comprehensive)) func moreOldKeyMessagesThanTheBurstAllArriveEventually() async {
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

    /// This was a documented limit of the library's OWN relay: after a week in which no host
    /// announces, every route had expired at the clients AND at the relay, and the relay, holding
    /// none, forwards a path request for an unknown destination only with `recursivePathRequests`
    /// (off by default) and does not send such a search's answer back to the requester, so Alice's
    /// send failed. The relay limit is unchanged, but a CONNECTED ReTiCA client no longer reaches it:
    /// its announce probe asks the relay every 30 minutes once answered (`AnnounceProbe`), finds the
    /// relay silent within 30 minutes of the relay's path to it expiring, and repairs with one full
    /// announce, which the relay floods, so Alice holds a route to Bob again and the send arrives.
    @Test(.comprehensive, .tags(.comprehensive)) func afterAWeekWithoutHostAnnouncesThroughOurOwnRelayTheLibrarysRepairLetsASendArrive() async {
        let world = MessagingWorld()
        let (alice, bob, _) = await world.pair(on: .throughRelay)

        await world.advance(seconds: 240, step: 5)
        for client in [alice, bob] {
            #expect(client.store.state.announceProbes.values.allSatisfy { $0.echoed && $0.repairs == 0 })
            #expect(!client.store.state.announceProbes.isEmpty)
        }
        await world.advance(seconds: Int(Transport.pathExpiry) + 3600, step: 3600)
        for client in [alice, bob] {
            #expect(client.store.state.announceProbes.values.map(\.repairs) == [1],
                    "\(client.name): one repair, after the relay's path to it expired")
        }
        #expect(alice.hasPath(to: bob), "bob's repair reached alice through the relay")

        let sent = await alice.send(alice.text(.tiny, to: bob), to: bob)
        await world.advance(upTo: 120, until: { !alice.outcomes(of: sent).isEmpty })
        #expect(alice.outcomes(of: sent) == [.confirmed(sent)])
        #expect(bob.inbox.count == 1)

        await world.advance(seconds: 90, step: 5)
        #expect(alice.outcomes(of: sent) == [.confirmed(sent)])
        #expect(bob.inbox.count == 1)
        await world.shutDown()
    }

    /// What the host app does: both phones announce every ten hours, so every route is refreshed
    /// long before it can expire, and a send after the week finds the contact.
    @Test(.comprehensive, .tags(.comprehensive)) func afterAWeekInWhichPeersReannounceEveryTenHoursASendStillArrives() async {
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

    @Test(.comprehensive, .tags(.comprehensive)) func aRelaunchAfterManyRotationsStillOpensAMessageToAnOldKey() async {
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
