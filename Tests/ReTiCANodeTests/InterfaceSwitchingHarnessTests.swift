import Testing
import Foundation
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCATransport

// The per-medium faults of `MessagingWorld` (`leaveLAN`, `rejoinLAN`, `dropUplink`), checked on
// their own so a scenario that uses them cannot pass because the fault did nothing.

@MainActor
@Suite struct InterfaceSwitchingHarnessTests {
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

    @Test func aNodeThatLeftTheLANIsNotHeardThereButStillHeardThroughTheHub() async {
        let (world, alice, bob, _) = await twoOnBothMedia()
        #expect(world.lanDatagramsReceived(by: alice, from: bob) > 0, "before the fault, alice hears bob on the LAN")
        #expect(world.routeMedium(from: alice, to: bob) == .lan)

        world.leaveLAN(bob)
        let heardOnLAN = world.lanDatagramsReceived(by: alice, from: bob)
        let heardBefore = alice.lastHeard(bob)
        await bob.rename(to: "Bob again")
        await world.advance(seconds: 10, step: 5)

        #expect(world.lanDatagramsReceived(by: alice, from: bob) == heardOnLAN,
                "no LAN datagram of bob's reached alice after he left")
        #expect(alice.lastHeard(bob) != heardBefore, "alice still heard bob's announce, through the relay")
        #expect(alice.nameKnown(for: bob) == "Bob again")
        await world.shutDown()
    }

    @Test func rejoiningTheLANRestoresTheRoute() async {
        let (world, alice, bob, _) = await twoOnBothMedia()
        #expect(world.routeMedium(from: alice, to: bob) == .lan)

        world.leaveLAN(bob)
        // Alice's AutoInterface drops bob's peer after the peering timeout, 22-26 s; bob then
        // announces, and the copy that comes through the hub re-homes alice's stranded route.
        await world.advance(seconds: 30, step: 5)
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
}
