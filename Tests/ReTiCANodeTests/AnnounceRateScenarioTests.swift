import Testing
import Foundation
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCATransport

// The announce governor end to end (`LXMFNode.fullAnnounceMinInterval`). Production topology: two
// phones and a propagation node on one relay hub, and an observer phone on a second relay ("outer")
// that is connected to the first: the rest of the network, which hears of alice only what is flooded.
// Alice's host announces on every reconnect, as ReTiCAMsgr does, and allows quiet announces on her
// hub uplink (a hub that binds path responses).

/// The network of these scenarios.
private struct RateNetwork {
    let alice: Messenger, bob: Messenger, observer: Messenger
    let node: PropagationHost, relay: RelayHub, outer: RelayHub
}

@MainActor
private func rateNetwork(_ world: MessagingWorld, ratchets: Bool = true) async -> RateNetwork {
    let alice = world.messenger("alice", on: [.uplink], ratchets: ratchets, reconnectingUplinks: true,
                                quietAnnounces: true)
    let bob = world.messenger("bob", on: [.uplink], ratchets: ratchets)
    let node = world.propagationHost("node", on: [.uplink])
    let observer = world.messenger("observer", on: [.uplink], via: "outer", ratchets: ratchets)
    let outer = world.relay("outer", uplinkTo: "relay")
    let relay = world.relay()
    await relay.comeOnline()
    await outer.comeOnline()
    await node.comeOnline()
    await observer.comeOnline()
    await bob.comeOnline()
    await world.advance(seconds: 5)
    await alice.comeOnline()
    // Past the relays' rebroadcasts and every launch's announce probe, finely (the probe hazard).
    await world.advance(seconds: 120, step: 5)
    await alice.usePropagationNode(node)
    await bob.usePropagationNode(node)
    world.observer = observer
    return RateNetwork(alice: alice, bob: bob, observer: observer, node: node, relay: relay, outer: outer)
}

// The main run keeps `twentyReconnectsInTenMinutesFloodOneAnnounce`, the announce governor's
// regression scenario (21 announces without it, 1 with it); the governor's other scenarios and its
// guards are the family, in the comprehensive run (docs/comprehensive-tests.md).
@Suite(.worldExclusive) @MainActor struct AnnounceRateScenarioTests {

    /// A phone whose socket drops every 30 s for ten minutes. Each time, its host announces on the new
    /// connection: quiet, so the hub re-points its path there (the path is refreshed by the announce
    /// sent after the reconnect) and a message from bob arrives over the live socket. The rest of the
    /// network heard alice's launch announce and nothing else.
    @Test func twentyReconnectsInTenMinutesFloodOneAnnounce() async {
        let world = MessagingWorld()
        let net = await rateNetwork(world)
        #expect(world.floodedAnnounces(of: net.alice) == 1, "the launch announce reached the observer")
        #expect(net.observer.hasPath(to: net.alice))

        for i in 1...20 {
            let cycleStart = world.elapsed
            await net.alice.dropAndRedial()
            let redialed = world.nowSecond
            let path = world.hubPath(for: net.alice)
            #expect(path?.interface == net.alice.slotAtRelay, "reconnect \(i)")
            #expect((path?.emitted ?? 0) >= redialed, "reconnect \(i): the hub learned the announce sent after it")
            let text = "ping \(i)"
            await net.bob.send(text, to: net.alice)
            let arrived = await world.advance(upTo: 10, until: { net.alice.inbox.contains { $0.content == text } })
            #expect(arrived, "reconnect \(i): bob's message reached alice")
            let spent = Int((world.elapsed - cycleStart).components.seconds)
            await world.advance(seconds: max(0, 30 - spent), step: 5)
        }
        #expect(world.floodedAnnounces(of: net.alice) == 1, "one flood in ten minutes, not one per reconnect")
        let sent = world.announcesSent(by: net.alice)
        #expect(sent.quiet == 20)
        await world.shutDown()
    }

    /// The hub restarts inside the interval and holds nothing. Alice's socket redials 5 s later and
    /// her host's announce on it is quiet: that alone re-teaches the hub. The observer, on the other
    /// relay, finds alice and its message arrives, well before the announce probe (at 80 s) could
    /// have repaired anything.
    @Test(.comprehensive, .tags(.comprehensive)) func aReconnectAfterAHubRestartReteachesTheHubWithAQuietAnnounce() async {
        let world = MessagingWorld()
        let net = await rateNetwork(world)
        let before = world.announcesSent(by: net.alice)
        _ = await world.restartRelay(net.relay)
        #expect(world.hubPath(for: net.alice) == nil, "the new hub process holds nothing")
        await world.advance(seconds: 10, step: 5)
        #expect(world.hubPath(for: net.alice) != nil, "the reconnect's announce taught it")
        let after = world.announcesSent(by: net.alice)
        #expect(after.full == before.full, "no full announce: the quiet one did it")
        #expect(after.quiet == before.quiet + 1)

        await net.observer.lookUp(net.alice)
        await world.advance(seconds: 5)
        #expect(net.observer.hasPath(to: net.alice))
        await net.observer.send("after the restart", to: net.alice)
        let arrived = await world.advance(upTo: 20, until: {
            net.alice.inbox.contains { $0.content == "after the restart" }
        })
        #expect(arrived)
        #expect(world.floodedAnnounces(of: net.alice) == 1)
        await world.shutDown()
    }

    /// A non-reference hub whose transport drops path-response announces: after its restart it never
    /// learns alice from her quiet announce, and does not echo her probe. The probe's repair (full)
    /// teaches it: 90 s after the redial, inside two minutes. Not rns-push (Task 0 proved rns-push
    /// binds a quiet announce; its failure mode without Task 2 is the 10 s re-pin).
    @Test(.comprehensive, .tags(.comprehensive)) func aHubThatDropsQuietAnnouncesStillLearnsTheClientWithinTwoMinutes() async {
        let world = MessagingWorld()
        let net = await rateNetwork(world)
        let before = world.announcesSent(by: net.alice)
        let fresh = await world.restartRelay(net.relay)
        world.dropPathResponseAnnounces(at: fresh)
        let restarted = world.elapsed
        await world.advance(seconds: 60, step: 5)
        #expect(world.hubPath(for: net.alice) == nil, "the quiet announce was dropped")
        let learned = await world.advance(upTo: 60, until: { world.hubPath(for: net.alice) != nil })
        let took = (world.elapsed - restarted).components.seconds
        #expect(learned && took <= 120, "learned \(took) s after the restart")
        let after = world.announcesSent(by: net.alice)
        #expect(after.quiet >= before.quiet + 1, "the reconnect's quiet announce went out")
        #expect(after.full >= before.full + 1, "and the probe's repair was full")

        await net.observer.send("through a picky hub", to: net.alice)
        let arrived = await world.advance(upTo: 20, until: {
            net.alice.inbox.contains { $0.content == "through a picky hub" }
        })
        #expect(arrived)
        await world.shutDown()
    }

    /// Bob heard alice's launch announce (full, with her ratchet) and nothing since. Alice relaunches
    /// inside the interval, restoring her ratchets and the governor's memory: her launch announce is
    /// quiet, and so are two reconnects. Quiet announces never rotate the ratchet (the restored ring is
    /// due a rotation at once), so the ratchet bob holds is still alice's newest, and bob's message
    /// arrives.
    @Test(.comprehensive, .tags(.comprehensive)) func aPeerThatOnlyHeardTheFullAnnounceCanStillSendAfterQuietOnes() async {
        let world = MessagingWorld()
        let net = await rateNetwork(world, ratchets: true)
        let heard = net.bob.ratchetKnown(for: net.alice)
        #expect(heard != nil && heard == net.alice.newestRatchet)

        let alice = await world.relaunch(net.alice, restoring: net.alice.saved())
        await world.advance(seconds: 30, step: 5)
        await alice.dropAndRedial()
        await world.advance(seconds: 25, step: 5)
        await alice.dropAndRedial()
        let sent = world.announcesSent(by: alice)
        #expect(sent.full == 0, "the relaunch and both reconnects announced quietly")
        #expect(sent.quiet == 3)
        #expect(alice.newestRatchet == heard, "no rotation behind bob's back")

        await net.bob.send("to the key I heard", to: alice)
        let arrived = await world.advance(upTo: 20, until: {
            alice.inbox.contains { $0.content == "to the key I heard" && $0.validated }
        })
        #expect(arrived)
        #expect(world.floodedAnnounces(of: alice) == 1)
        await world.shutDown()
    }

    /// The host's ten-hour announce is explicit, so it stays full with quiet allowed: over a week the
    /// observer hears every one of them, and a send at the end arrives.
    @Test(.comprehensive, .tags(.comprehensive)) func aWeekOfUptimeStillAnnouncesEveryTenHours() async {
        let world = MessagingWorld()
        let net = await rateNetwork(world, ratchets: false)
        let tenHours = 10 * 3600
        var ticks = 0
        while ticks * tenHours < 7 * 24 * 3600 {
            await world.advance(seconds: 240, step: 5)
            await world.advance(seconds: tenHours - 240, step: 3600)
            ticks += 1
            await net.alice.announce()
            await net.bob.announce()
            await world.advance(seconds: 5)
        }
        #expect(world.floodedAnnounces(of: net.alice) == 1 + ticks)
        let text = "a week on"
        await net.observer.send(text, to: net.alice)
        let arrived = await world.advance(upTo: 60, until: { net.alice.inbox.contains { $0.content == text } })
        #expect(arrived)
        await world.shutDown()
    }
}
