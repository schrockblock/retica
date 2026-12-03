import Testing
import Foundation
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCAInterfaces
@testable import ReTiCATransport

// `MessagingWorld`'s media and their faults, checked on their own, once per interface kind, so a
// scenario that uses them cannot pass because a medium carried nothing or a fault did nothing.
// Each test is run on every medium (`Medium.everyKind`).
//
// Comprehensive, as a harness self-test that builds a world (docs/comprehensive-tests.md, the user's
// decision of 2026-12-03): run it with the comprehensive run after any change to `MessagingWorld`.

@MainActor
@Suite(.comprehensive, .tags(.comprehensive), .worldExclusive) struct MessagingWorldMediaTests {
    /// Virtual seconds a message may take to be confirmed on any medium: one MeshCore exchange is
    /// two 2.5 s fragments each way, and a lost copy is retried after `max(10, 4·500·8/bitrate)` s.
    private static let deliveryWait = 120

    @Test(arguments: Medium.everyKind)
    func twoNodesExchangeAMessage(on medium: Medium) async {
        let world = MessagingWorld()
        let (alice, bob, _) = await world.pair(onlyOn: medium)
        #expect(world.routeMedium(from: alice, to: bob) == medium, "alice's route to bob is on \(medium)")
        let mark = bob.arrivalMark
        let heardBefore = world.heard(by: bob, on: medium)

        let sent = await alice.send("hi", to: bob)
        await world.advance(upTo: Self.deliveryWait, until: { !alice.outcomes(of: sent).isEmpty })

        #expect(alice.outcomes(of: sent) == [.confirmed(sent)])
        #expect(bob.inbox.map(\.content) == ["hi"])
        #expect(bob.arrivalMedia(since: mark) == [medium], "the message reached bob on \(medium)")
        #expect(world.heard(by: bob, on: medium) > heardBefore)
        await world.shutDown()
    }

    @Test(arguments: Medium.everyKind)
    func aNodeTakenOffReportsItDown(on medium: Medium) async {
        let world = MessagingWorld()
        // Reconnecting, so a dialer whose listener goes away keeps redialing, and comes back with it.
        let (alice, bob, _) = await world.pair(onlyOn: medium, reconnectingUplinks: true)
        let up = world.interfaces(of: alice, on: medium)
        #expect(!up.isEmpty, "before the fault alice has an interface on \(medium)")

        await world.take(alice, offOf: medium)
        await world.advance(seconds: 2)
        #expect(world.interfaces(of: alice, on: medium).isEmpty, "alice's \(medium) interfaces went down")
        #expect(up.allSatisfy { alice.timesDisconnected($0) >= 1 }, "alice was told each one went down")
        await world.advance(seconds: 20, step: 5)
        #expect(world.interfaces(of: alice, on: medium).isEmpty, "and they stay down")

        await world.putBack(alice, onto: medium)
        await world.advance(seconds: 15)
        #expect(!world.interfaces(of: alice, on: medium).isEmpty, "putBack brought \(medium) up again")
        // And it carries again: alice can reach bob.
        let sent = await alice.send("back", to: bob)
        await world.advance(upTo: Self.deliveryWait, until: { !alice.outcomes(of: sent).isEmpty })
        #expect(bob.inbox.map(\.content).contains("back"), "bob got alice's message after putBack")
        await world.shutDown()
    }

    /// Silenced, bob hears nothing, and his interfaces stay up until the medium's own timeout
    /// notices (`MessagingWorld.silentLifetime`): then they go down and he is told. On a radio
    /// nothing ever notices.
    @Test(arguments: Medium.everyKind)
    func aSilencedNodeIsNotHeardAndGoesDownOnlyAtTheMediumsTimeout(on medium: Medium) async {
        let world = MessagingWorld()
        let (alice, bob, _) = await world.pair(onlyOn: medium)
        let aliceUp = world.interfaces(of: alice, on: medium)
        let bobUp = world.interfaces(of: bob, on: medium)
        #expect(!aliceUp.isEmpty && !bobUp.isEmpty, "both are up on \(medium) before the fault")

        world.silence(bob, on: medium)
        let start = world.elapsed
        let heardByBob = world.heard(by: bob, on: medium)
        let sent = await alice.send("are you there", to: bob)
        let lifetime = MessagingWorld.silentLifetime(medium)
        await world.advance(seconds: lifetime?.stillUpAt ?? 60)

        #expect(world.framesWritten(by: alice, on: medium, since: start) > 0, "alice did put the message on \(medium)")
        #expect(world.heard(by: bob, on: medium) == heardByBob, "nothing reached bob on \(medium)")
        #expect(bob.inbox.isEmpty)
        #expect(!alice.outcomes(of: sent).contains(.confirmed(sent)))
        #expect(world.interfaces(of: bob, on: medium) == bobUp, "bob's interfaces are still up before the timeout")
        #expect(world.interfaces(of: alice, on: medium) == aliceUp, "and alice's")

        if let lifetime {
            await world.advance(seconds: lifetime.goneBy - lifetime.stillUpAt)
            #expect(world.interfaces(of: bob, on: medium).isEmpty, "bob's \(medium) interfaces are down after it")
            #expect(bobUp.allSatisfy { bob.timesDisconnected($0) >= 1 }, "bob was told")
            #expect(world.heard(by: bob, on: medium) == heardByBob, "and still heard nothing")
        }
        await world.shutDown()
    }

    /// `keepingConnections`: a silent peer whose connections never time out (sockets without
    /// keepalive, the field state before a250d52) stays up well past the medium's timeout.
    @Test(arguments: [Medium.hub, .uplink, .tcpServer, .ble])
    func aSilencedNodeKeepingItsConnectionsStaysUpPastTheTimeout(on medium: Medium) async {
        let world = MessagingWorld()
        let (alice, bob, _) = await world.pair(onlyOn: medium)
        let bobUp = world.interfaces(of: bob, on: medium)
        #expect(!bobUp.isEmpty)

        world.silence(bob, on: medium, keepingConnections: true)
        let heardByBob = world.heard(by: bob, on: medium)
        await alice.send("are you there", to: bob)
        await world.advance(seconds: (MessagingWorld.silentLifetime(medium)?.goneBy ?? 0) + 10)

        #expect(world.interfaces(of: bob, on: medium) == bobUp, "bob's interfaces are still up")
        #expect(world.heard(by: bob, on: medium) == heardByBob, "and he heard nothing")
        await world.shutDown()
    }

    /// A TCP redial into a silent network neither connects nor is refused: it waits out the 15 s
    /// connect timeout. Once the network carries again, the next dial connects.
    @Test(arguments: [Medium.hub, .uplink, .tcpServer])
    func aRedialIntoASilentNetworkWaitsTheConnectTimeout(on medium: Medium) async throws {
        let world = MessagingWorld()
        let (_, bob, _) = await world.pair(onlyOn: medium, reconnectingUplinks: true)
        let slot = try #require(world.tcpSlot(of: bob, on: medium))
        let connected = bob.timesConnected(slot)

        world.silence(bob, on: medium)
        // The socket dies at 29 s, the redial 5 s later waits until 49 s, the next one from 54 s.
        await world.advance(seconds: 60)
        let timeouts = world.dialTimeouts(of: bob)
        #expect(!timeouts.isEmpty, "a redial timed out")
        #expect(timeouts.allSatisfy { $0.failedAt - $0.dialedAt == .seconds(15) }, "after 15 s: \(timeouts)")
        #expect(bob.timesConnected(slot) == connected, "no redial connected while silenced")
        #expect(bob.store.state.endpoint.transport.interfaces[slot] == nil)

        world.restore(bob, on: medium)
        await world.advance(seconds: 25)
        #expect(bob.timesConnected(slot) > connected, "after the restore a dial connects")
        #expect(bob.store.state.endpoint.transport.interfaces[slot] != nil)
        await world.shutDown()
    }

    @Test(arguments: Medium.everyKind)
    func aRestoredNodeIsHeardAgain(on medium: Medium) async {
        let world = MessagingWorld()
        let (alice, bob, _) = await world.pair(onlyOn: medium)

        world.silence(bob, on: medium)
        await alice.send("while away", to: bob)
        await world.advance(seconds: 5)
        #expect(bob.inbox.isEmpty, "while silenced bob got nothing")

        world.restore(bob, on: medium)
        let heardAtRestore = world.heard(by: bob, on: medium)
        let second = await alice.send("welcome back", to: bob)
        await world.advance(upTo: Self.deliveryWait, until: { alice.outcomes(of: second) == [.confirmed(second)] })

        #expect(alice.outcomes(of: second) == [.confirmed(second)])
        #expect(bob.inbox.map(\.content).contains("welcome back"))
        #expect(world.heard(by: bob, on: medium) > heardAtRestore, "bob hears \(medium) again")
        await world.shutDown()
    }

    /// Flapping silences and restores in turn: every off window is silent, and what alice sends in
    /// the on windows arrives.
    @Test(arguments: Medium.everyKind)
    func flappingSilencesEveryOffWindow(on medium: Medium) async {
        let world = MessagingWorld()
        let (alice, bob, _) = await world.pair(onlyOn: medium)
        let evidence = await world.flap(alice, on: medium, period: 10, for: 40, step: 1) { passed in
            // Alice sends something in every window, so each has traffic to lose or carry.
            await alice.send("flap \(passed)", to: bob)
        }
        await world.advance(upTo: Self.deliveryWait, until: { !bob.inbox.isEmpty })
        #expect(evidence.offWindows == 2)
        #expect(evidence.silentOffWindows == 2, "nothing of alice's was heard while she was off \(medium)")
        #expect(!bob.inbox.isEmpty, "what alice sent while on \(medium) arrived")
        await world.shutDown()
    }

    /// The Wi-Fi to cellular change: alice leaves the LAN, her uplink carries nothing until its
    /// keepalive gives up (24 s, as she wrote an announce since), then she is told it dropped,
    /// redials, and the hub hears her again.
    @Test func changingNetworkRedialsTheUplinkAfterTheKeepalive() async {
        let world = MessagingWorld()
        let alice = world.messenger("alice", on: [.uplink, .lan], reconnectingUplinks: true)
        let bob = world.messenger("bob", on: [.uplink, .lan], reconnectingUplinks: true)
        let relay = world.relay()
        await relay.comeOnline()
        await world.bringOnline(alice, bob)
        await world.quiet()
        let slot = alice.relaySlotID
        let lanFromAlice = world.heard(by: bob, from: alice, on: .lan)
        let hubBefore = world.hubPath(for: alice)?.emitted

        world.changeNetwork(alice)
        let changedAt = world.elapsed
        await world.advance(seconds: 2)
        // An announce while the old socket is dead: written, never carried.
        await alice.rename(to: "Alice on cellular")
        await world.advance(seconds: 21)
        #expect(alice.timesDisconnected(slot) == 0, "at 23 s alice still believes her uplink is up")
        #expect(alice.store.state.endpoint.transport.interfaces[slot] != nil)
        #expect(world.hubPath(for: alice)?.emitted == hubBefore, "the hub heard nothing of alice's rename")
        #expect(world.heard(by: bob, from: alice, on: .lan) == lanFromAlice, "alice is off the LAN")

        await world.advance(seconds: 2)
        #expect(alice.timesDisconnected(slot) == 1, "the user timeout gave up at 24 s")
        await world.advance(seconds: 10)
        #expect(alice.timesConnected(slot) == 2, "alice redialed and is connected again")
        #expect(alice.store.state.endpoint.transport.interfaces[slot] != nil)
        #expect(world.elapsed - changedAt >= .seconds(29))
        let hubAfter = world.hubPath(for: alice)?.emitted
        #expect(hubAfter != nil && hubAfter != hubBefore, "after the redial the hub hears alice's announce")
        #expect(world.heard(by: bob, from: alice, on: .lan) == lanFromAlice, "and she is still off the LAN")
        await world.shutDown()
    }

    /// The change cuts every Wi-Fi connection, not only the uplink: alice's hub socket dies by its
    /// keepalive and redials over cellular; her TCP link with bob on the LAN (she dials his
    /// listener, or he dials hers) dies at both ends and is not dialed back: every redial waits out
    /// the connect timeout.
    @Test(arguments: [false, true])
    func changingNetworkCutsEveryWiFiConnection(aliceListens: Bool) async throws {
        let world = MessagingWorld()
        let alice = world.messenger("alice", on: [.hub, .tcpServer, .lan], dialing: aliceListens ? nil : "bob",
                                    reconnectingUplinks: true)
        let bob = world.messenger("bob", on: [.tcpServer, .lan], dialing: aliceListens ? "alice" : nil,
                                  reconnectingUplinks: true)
        let listener = aliceListens ? alice : bob, dialer = aliceListens ? bob : alice
        await world.bringOnline(listener, dialer)
        let hubSlot = try #require(world.tcpSlot(of: alice, on: .hub))
        let dialSlot = try #require(world.tcpSlot(of: dialer, on: .tcpServer))
        #expect(!world.interfaces(of: listener, on: .tcpServer).isEmpty, "the listener accepted the dial")
        #expect(dialer.store.state.endpoint.transport.interfaces[dialSlot] != nil)
        let hubConnects = alice.timesConnected(hubSlot)
        let dialConnects = dialer.timesConnected(dialSlot)

        world.changeNetwork(alice)
        await world.advance(seconds: 60)

        #expect(alice.timesDisconnected(hubSlot) == 1, "alice's hub socket died")
        #expect(alice.timesConnected(hubSlot) == hubConnects + 1, "and redialed over cellular")
        #expect(world.interfaces(of: listener, on: .tcpServer).isEmpty, "the listener's end died")
        #expect(dialer.timesDisconnected(dialSlot) >= 1, "the dialer's end died")
        #expect(dialer.timesConnected(dialSlot) == dialConnects, "and no redial got through")
        #expect(!world.dialTimeouts(of: dialer).isEmpty, "a redial waited out the connect timeout")
        await world.shutDown()
    }

    /// The radios keep their real pacing on the virtual clock: three messages queued back to back go
    /// on the air no faster than the medium allows (Meshtastic: one fragment per preset delay;
    /// MeshCore: 2.5 s per fragment; RNode: each packet's airtime at 3 125 bit/s).
    @Test(arguments: [Medium.meshtastic(preset: .shortFast), .meshCore, .rnode])
    func radiosKeepTheirPacing(on medium: Medium) async {
        let world = MessagingWorld()
        let (alice, bob, _) = await world.pair(onlyOn: medium)
        await world.advance(seconds: 30)
        let start = world.elapsed
        for n in 0..<3 { await alice.send("burst \(n) " + String(repeating: "x", count: 60), to: bob) }
        await world.advance(seconds: 40)

        let frames = world.radioFrameTimes(of: alice, on: medium).filter { $0.at >= start }
        #expect(frames.count >= 3, "alice put the burst on the air")
        for (earlier, later) in zip(frames, frames.dropFirst()) {
            let least: Duration = switch medium {
            case let .meshtastic(preset): MeshtasticModemPreset.fragmentDelay(preset.rawValue)
            case .meshCore: MeshCoreLinkPacing.fragmentDelay(WorldRadio.meshCoreParams)
            default: WorldRadio.rnodeAirtime(later.bytes)
            }
            #expect(later.at - earlier.at >= least, "frames \(earlier.at) and \(later.at) closer than \(least)")
        }
        #expect(bob.inbox.count == 3)
        await world.shutDown()
    }
}
