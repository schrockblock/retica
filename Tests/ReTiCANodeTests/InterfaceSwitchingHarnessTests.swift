import Testing
import Foundation
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCATransport

// The per-medium faults of `MessagingWorld` (`leaveLAN`, `rejoinLAN`, `dropUplink`), checked on
// their own so a scenario that uses them cannot pass because the fault did nothing.
//
// Comprehensive, as a harness self-test that builds a world (docs/comprehensive-tests.md, the user's
// decision of 2026-12-03): run it with the comprehensive run after any change to `MessagingWorld`.

@MainActor
@Suite(.comprehensive, .tags(.comprehensive), .worldExclusive) struct InterfaceSwitchingHarnessTests {
    /// Alice and bob on the LAN and on a hub uplink, the relay online, everyone introduced.
    private func twoOnBothMedia(reconnectingUplinks: Bool = false)
        async -> (world: MessagingWorld, alice: Messenger, bob: Messenger, relay: RelayHub) {
        let world = MessagingWorld()
        let alice = world.messenger("alice", on: [.uplink, .lan], reconnectingUplinks: reconnectingUplinks)
        let bob = world.messenger("bob", on: [.uplink, .lan], reconnectingUplinks: reconnectingUplinks)
        let relay = world.relay()
        await relay.comeOnline()
        await world.bringOnline(alice, bob)
        await world.quiet()
        return (world, alice, bob, relay)
    }

    /// The `auto:` interfaces (one per LAN peer) the node's Transport holds.
    private func autoInterfaces(of node: Messenger) -> Int {
        node.store.state.endpoint.transport.interfaces.keys.filter { $0.rawValue.hasPrefix("auto:") }.count
    }

    @Test func aNodeThatLeftTheLANIsNotHeardThereButStillHeardThroughTheHub() async {
        let (world, alice, bob, _) = await twoOnBothMedia()
        #expect(world.lanDatagramsReceived(by: alice, from: bob) > 0, "before the fault, alice hears bob on the LAN")
        #expect(world.routeMedium(from: alice, to: bob) == .lan)

        world.leaveLAN(bob)
        let heardOnLAN = world.lanDatagramsReceived(by: alice, from: bob)
        let heardByBob = world.lanDatagramsReceived(by: bob, from: alice)
        let heardBefore = alice.lastHeard(bob)
        await bob.rename(to: "Bob again")
        await world.advance(seconds: 10, step: 5)

        #expect(world.lanDatagramsReceived(by: alice, from: bob) == heardOnLAN,
                "no LAN datagram of bob's reached alice after he left")
        #expect(world.lanDatagramsReceived(by: bob, from: alice) == heardByBob,
                "no LAN datagram of alice's reached bob after he left")
        #expect(alice.lastHeard(bob) != heardBefore, "alice still heard bob's announce, through the relay")
        #expect(alice.nameKnown(for: bob) == "Bob again")
        await world.shutDown()
    }

    @Test func rejoiningTheLANRestoresTheRoute() async {
        let (world, alice, bob, _) = await twoOnBothMedia()
        #expect(world.routeMedium(from: alice, to: bob) == .lan)

        world.leaveLAN(bob)
        // The interface is not told: alice's AutoInterface evicts bob's peer once his discovery
        // packets have been silent more than `peeringTimeout` (22 s, AutoInterfaceWire.swift:26),
        // found by a job every `peerJobInterval` (4 s, :27), so 22-26 s after the last one heard. The
        // last one was heard at most `announceInterval` (1.6 s) before the fault. So the id is still
        // registered at 20 s, and gone by 30 s.
        await world.advance(seconds: 20, step: 5)
        #expect(autoInterfaces(of: alice) == 1, "bob's auto: interface is still up at 20 s")
        await world.advance(seconds: 10, step: 5)
        #expect(autoInterfaces(of: alice) == 0, "bob's auto: interface was evicted by 30 s")
        // Bob announces. The announce through the hub carries a newer emission than the route's, so
        // it replaces the route whether or not the old one was stranded (Transport `shouldReplace`).
        await bob.rename(to: "Bob on the hub")
        await world.advance(seconds: 10, step: 5)
        #expect(world.routeMedium(from: alice, to: bob) == .uplink, "with bob off the LAN the route is the hub's")

        world.rejoinLAN(bob)
        await world.advance(seconds: 10, step: 5)
        #expect(world.routeMedium(from: alice, to: bob) == .lan, "bob's announce on the LAN moved the route back")
        await world.shutDown()
    }

    @Test func droppingTheUplinkLeavesTheLANRoute() async {
        let (world, alice, bob, _) = await twoOnBothMedia()
        let start = world.elapsed

        world.dropUplink(of: alice, redialable: false)
        await world.advance(seconds: 2)
        #expect(alice.store.state.endpoint.transport.interfaces[alice.relaySlotID] == nil,
                "alice's hub interface is down")

        let sent = await alice.send("hi", to: bob)
        await world.advance(upTo: 30, until: { !alice.outcomes(of: sent).isEmpty })
        #expect(alice.outcomes(of: sent) == [.confirmed(sent)])
        #expect(bob.inbox.map(\.content) == ["hi"])
        #expect(world.packetsWrittenToHub(by: alice, to: bob.address, since: start) == 0)
        await world.shutDown()
    }

    /// `lanDatagramsReceived` counts only what a live AutoInterface session took (final review F8):
    /// after alice stops her LAN, bob still sends on it, and nothing more is counted as reaching her.
    /// The first half shows bob's datagrams are counted while she is live, so the second cannot pass
    /// because the counter counts nothing.
    @Test func aStoppedLANReceiverIsNotCountedAsHearingAnything() async {
        let (world, alice, bob, _) = await twoOnBothMedia()
        let beforeLive = world.lanDatagramsReceived(by: alice, from: bob)
        await world.advance(seconds: 30, step: 5)
        let live = world.lanDatagramsReceived(by: alice, from: bob)
        #expect(live > beforeLive, "while alice's LAN is live, bob's datagrams reach her")

        await world.stopLAN(alice)
        let atStop = world.lanDatagramsReceived(by: alice, from: bob)
        await world.advance(seconds: 30, step: 5)
        #expect(world.lanDatagramsReceived(by: alice, from: bob) == atStop,
                "nothing reaches alice's stopped AutoInterface")
        await world.shutDown()
    }

    /// The counterpart that shows `packetsWrittenToHub` counts: with bob reachable only through the
    /// hub, alice's message to him is written to it.
    @Test func aMessageToANodeOffTheLANIsWrittenToTheHub() async {
        let (world, alice, bob, _) = await twoOnBothMedia()
        world.leaveLAN(bob)
        await world.advance(seconds: 30, step: 5)
        await bob.rename(to: "Bob on the hub")
        await world.advance(seconds: 10, step: 5)
        #expect(world.routeMedium(from: alice, to: bob) == .uplink)
        let start = world.elapsed

        let sent = await alice.send("hi", to: bob)
        await world.advance(upTo: 30, until: { !alice.outcomes(of: sent).isEmpty })
        #expect(alice.outcomes(of: sent) == [.confirmed(sent)])
        #expect(world.packetsWrittenToHub(by: alice, to: bob.address, since: start) > 0)
        await world.shutDown()
    }
}
