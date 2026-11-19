import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCATransport

// A hub that is deaf when our delivery announce goes out (reference rnsd drops every packet until its
// transport identity has loaded) never learns us. Verify, then repair: 75 s after the announce, ask the
// hub for a path to ourselves on that interface; a hub that heard the announce answers with its cached
// copy (RNS 1.6 Transport.py:3809-3871). No answer within 15 s (reference's own path request timeout,
// PATH_REQUEST_TIMEOUT, Transport.py:177): announce again on that interface and ask once more 75 s
// later. After two unanswered probes the probe keeps asking at a backoff (5, 10, 20, then every 30
// minutes); past the connection's two repairs, an unanswered probe is repaired only where the hub has
// answered a probe before in this process, at most once per 5 minutes.

private let hub = InterfaceID("tcp:hub")
private let lan = InterfaceID("auto:en0/fe80::2")

/// LXMFNode, with every frame Transport hands an interface recorded in order.
private struct Recording: Reducer {
    let sent: LockIsolated<[Sent]>
    struct Sent: Sendable {
        let interface: InterfaceID
        let raw: Data
        var packet: Packet { Packet(raw: raw)! }
    }

    var body: some Reducer<LXMFNode.State, LXMFNode.Action> {
        Reduce { _, action in
            if case let .endpoint(.transport(.delegate(.transmit(id, raw)))) = action, Packet(raw: raw) != nil {
                sent.withValue { $0.append(Sent(interface: id, raw: raw)) }
            }
            return .none
        }
        LXMFNode()
    }
}

@MainActor
private final class Node {
    let identity = Identity()
    let clock = TestClock<Duration>()
    let sent: LockIsolated<[Recording.Sent]>
    let store: TestStore<LXMFNode.State, LXMFNode.Action>

    init() {
        let draws = LockIsolated<UInt64>(0)
        let clock = clock
        let epoch = clock.now
        let sent = LockIsolated<[Recording.Sent]>([])
        self.sent = sent
        // Wall time follows the test clock: the governor never sends an unprompted announce in the
        // same wall-clock second as the previous one, so a frozen date would defer every repair.
        let now = DateGenerator {
            let d = epoch.duration(to: clock.now).components
            return Date(timeIntervalSince1970: 1_700_000_000 + Double(d.seconds) + Double(d.attoseconds) / 1e18)
        }
        store = TestStore(initialState: LXMFNode.State(identity: identity, endpoint: TransportEndpoint.State())) {
            Recording(sent: sent)
        } withDependencies: {
            $0.continuousClock = clock
            $0.date = now
            $0.transportDate = now
            $0.uuid = .incrementing
            // A different byte string on every draw, so every path request carries its own tag.
            $0.randomBytes = RandomBytesGenerator { count in
                let n = draws.withValue { value -> UInt64 in
                    value += 1
                    return value
                }
                var bytes = withUnsafeBytes(of: n.bigEndian) { Data($0) }
                while bytes.count < count { bytes.append(contentsOf: bytes) }
                return bytes.prefix(count)
            }
        }
        store.exhaustivity = .off
    }

    var delivery: Data { LXMessage.deliveryHash(identityHash: identity.hash) }

    func connect(_ id: InterfaceID, _ profile: InterfaceProfile = .tcpClient) async {
        await store.send(.endpoint(.transport(.interfaceConnected(id, profile))))
        await store.skipReceivedActions(strict: false)
    }

    func register() async {
        await store.send(.registerDelivery)
        await store.skipReceivedActions(strict: false)
    }

    func advance(_ seconds: Int) async {
        await clock.advance(by: .seconds(seconds))
        await store.skipReceivedActions(strict: false)
    }

    /// Our delivery announces sent on `id` (not path responses).
    func announces(on id: InterfaceID) -> [Packet] {
        sent.value.filter {
            $0.interface == id && $0.packet.packetType == .announce && $0.packet.destinationHash == delivery
                && $0.packet.context != .pathResponse
        }.map(\.packet)
    }

    /// Our path requests for our own delivery destination sent on `id`.
    func probes(on id: InterfaceID) -> [Packet] {
        sent.value.filter {
            $0.interface == id && $0.packet.destinationHash == Transport.pathRequestDestinationHash
                && Data($0.packet.payload.prefix(16)) == delivery
        }.map(\.packet)
    }

    /// The hub answers: its cached copy of our last announce, as a path response on `id`.
    func hubEchoes(on id: InterfaceID) async {
        let ours = announces(on: id).last!
        let raw = try! Packet(headerType: .header2, packetType: .announce, transportType: .transport,
                              destinationType: ours.destinationType, context: .pathResponse,
                              contextFlag: ours.contextFlag, hops: 1, destinationHash: ours.destinationHash,
                              transportId: Data(repeating: 0x77, count: 16), payload: ours.payload).packed()
        await store.send(.endpoint(.transport(.received(id, raw))))
        await store.skipReceivedActions(strict: false)
    }
}

@Suite @MainActor struct LXMFNodeAnnounceProbeTests {

    @Test func seventyFiveSecondsAfterTheDeliveryAnnounceTheNodeAsksTheHubForItself() async {
        let node = Node()
        await node.connect(hub)
        await node.register()
        #expect(node.announces(on: hub).count == 1)
        await node.advance(74)
        #expect(node.probes(on: hub).isEmpty)
        await node.advance(1)
        #expect(node.probes(on: hub).count == 1)
        await node.store.send(.endpoint(.stop))
    }

    @Test func anEchoWithinTheWindowSendsNothingMore() async {
        let node = Node()
        await node.connect(hub)
        await node.register()
        await node.advance(75)
        #expect(node.probes(on: hub).count == 1)
        await node.advance(2)
        await node.hubEchoes(on: hub)
        await node.advance(3600)
        #expect(node.announces(on: hub).count == 1, "the hub has us: no repair")
        #expect(node.probes(on: hub).count == 1, "and no further probe")
    }

    /// The announce accounting with a hub that has never answered: one announce at connect, then
    /// two repairs, then no more announces, whatever the time, with no host action. The probe goes
    /// on asking: 5, 10 and 20 minutes after each unanswered one, then every 30 minutes (each wait
    /// counted from the end of the 15 s window).
    @Test func withoutAnEchoEverTheNodeReannouncesTwiceThenOnlyAsksAtTheBackoff() async {
        let node = Node()
        await node.connect(hub)
        await node.register()
        await node.advance(75)
        #expect(node.probes(on: hub).count == 1)
        await node.advance(14)
        #expect(node.announces(on: hub).count == 1, "still inside the window")
        await node.advance(1)
        #expect(node.announces(on: hub).count == 2, "first repair")
        await node.advance(74)
        #expect(node.probes(on: hub).count == 1)
        await node.advance(1)
        #expect(node.probes(on: hub).count == 2, "the repair is checked too")
        await node.advance(15)
        #expect(node.announces(on: hub).count == 3, "second repair")
        // 180 s. Then 5 minutes: 480 s.
        await node.advance(299)
        #expect(node.probes(on: hub).count == 2)
        await node.advance(1)
        #expect(node.probes(on: hub).count == 3, "5 minutes after the second unanswered probe")
        // 10 minutes after its window (495 s): 1095 s.
        await node.advance(614)
        #expect(node.probes(on: hub).count == 3)
        await node.advance(1)
        #expect(node.probes(on: hub).count == 4, "then 10 minutes")
        // 20 minutes after 1110 s: 2310 s.
        await node.advance(1214)
        #expect(node.probes(on: hub).count == 4)
        await node.advance(1)
        #expect(node.probes(on: hub).count == 5, "then 20 minutes")
        // 30 minutes after 2325 s: 4125 s, and every 30 minutes (and its window) from then on.
        await node.advance(1814)
        #expect(node.probes(on: hub).count == 5)
        await node.advance(1)
        #expect(node.probes(on: hub).count == 6, "then 30 minutes")
        await node.advance(1815)
        #expect(node.probes(on: hub).count == 7, "and again 30 minutes later")
        await node.advance(36_000)
        #expect(node.announces(on: hub).count == 3, "never a third repair: this hub never answered")
        #expect(node.store.state.announceProbes[hub]?.repairs == 2)
        #expect(node.store.state.echoingHubs.isEmpty)
    }

    /// The echo to the second probe ends it as well: one repair, then nothing.
    @Test func anEchoAfterTheFirstRepairEndsTheRepairs() async {
        let node = Node()
        await node.connect(hub)
        await node.register()
        await node.advance(90)
        #expect(node.announces(on: hub).count == 2)
        await node.advance(75)
        #expect(node.probes(on: hub).count == 2)
        await node.hubEchoes(on: hub)
        await node.advance(3600)
        #expect(node.announces(on: hub).count == 2)
        #expect(node.probes(on: hub).count == 2)
    }

    /// A reconnect on the same interface id is a new connection: a fresh budget of two repairs, its
    /// wait counted from the reconnect, and the old connection's pending probe (due at 165 s) does
    /// nothing.
    @Test func aReconnectGetsAFreshBudgetAndTheOldTimerIsDead() async {
        let node = Node()
        await node.connect(hub)
        await node.register()
        await node.advance(90)                                   // probe 1 unanswered, repair 1
        #expect(node.announces(on: hub).count == 2)
        await node.advance(10)
        await node.store.send(.endpoint(.transport(.interfaceDisconnected(hub))))
        await node.connect(hub)                                  // at 100 s
        await node.advance(74)                                   // 174 s: past the old 165 s probe
        #expect(node.probes(on: hub).count == 1, "the old connection's probe never went")
        await node.advance(1)                                    // 175 s: the new connection's probe
        #expect(node.probes(on: hub).count == 2)
        await node.advance(3600)
        #expect(node.announces(on: hub).count == 4, "one repair before, two on the new connection")
        // The old connection's one, then the new one's at 175, 265, 580, 1195 and 2410 s.
        #expect(node.probes(on: hub).count == 6)
        #expect(node.store.state.announceProbes[hub]?.repairs == 2)
    }

    /// A `.connect` on a slot that is already online redials without an `interfaceDisconnected`
    /// (`TransportEndpoint` reports a disconnect only for `.disconnect` and a dropped socket), so a
    /// second `interfaceConnected` arrives for the same id. It is a new connection to the hub: it is
    /// probed, even though the old connection's probe had finished. The hub answered the old
    /// connection's probe, so on the new one a probe it leaves unanswered after the two early repairs
    /// is repaired too (`State.echoingHubs`, kept across reconnects).
    @Test func aSecondConnectWithoutADisconnectStillProbesTheNewConnection() async {
        let node = Node()
        await node.connect(hub)
        await node.register()
        await node.advance(75)
        #expect(node.probes(on: hub).count == 1)
        await node.advance(2)
        await node.hubEchoes(on: hub)                            // 77 s: the old connection is done
        #expect(node.store.state.announceProbes[hub]?.phase == .done)
        await node.connect(hub)                                  // 77 s: no disconnect before it
        await node.advance(74)
        #expect(node.probes(on: hub).count == 1)
        await node.advance(1)                                    // 152 s
        #expect(node.probes(on: hub).count == 2, "the new connection is checked")
        #expect(node.store.state.echoingHubs == [hub])
        // Repairs at 167 and 257 s; the next probe 5 minutes after 257 s (557 s), unanswered at
        // 572 s, is repaired too: this hub has answered before.
        await node.advance(420)                                  // 572 s
        #expect(node.probes(on: hub).count == 4)
        #expect(node.announces(on: hub).count == 4, "registration + three repairs on the new connection")
        #expect(node.store.state.announceProbes[hub]?.repairs == 3)
        #expect(node.store.state.announceProbes[hub]?.phase == .waiting)
    }

    /// The same redial after the old connection had spent a repair (or lost a probe and a repair to
    /// the offline writer while dialing): the new connection gets the whole budget, and the old
    /// connection's pending probe (due at 165 s) does nothing.
    @Test func aSecondConnectAfterARepairGetsAFreshBudgetAndTheOldTimerIsDead() async {
        let node = Node()
        await node.connect(hub)
        await node.register()
        await node.advance(90)                                   // probe 1 unanswered, repair 1
        #expect(node.announces(on: hub).count == 2)
        await node.advance(10)
        await node.connect(hub)                                  // at 100 s, no disconnect before it
        await node.advance(74)                                   // 174 s: past the old 165 s probe
        #expect(node.probes(on: hub).count == 1, "the old connection's probe never went")
        await node.advance(1)                                    // 175 s: the new connection's probe
        #expect(node.probes(on: hub).count == 2)
        await node.advance(3600)
        #expect(node.announces(on: hub).count == 4, "one repair before, two on the new connection")
        // The old connection's one, then the new one's at 175, 265, 580, 1195 and 2410 s.
        #expect(node.probes(on: hub).count == 6)
        #expect(node.store.state.announceProbes[hub]?.repairs == 2)
        #expect(node.store.state.announceProbes[hub]?.silentProbes == 5)
        #expect(node.store.state.announceProbes[hub]?.phase == .waiting)
    }

    /// The bound on that: an `interfaceConnected` only restarts the 75 s wait. A burst of them sends
    /// no announce and no path request by itself, and one connection's budget follows the last.
    @Test func repeatedConnectsWithoutTimePassingSendNothingByThemselves() async {
        let node = Node()
        await node.connect(hub)
        await node.register()
        for _ in 0..<10 { await node.connect(hub) }
        #expect(node.announces(on: hub).count == 1, "only the registration announce")
        #expect(node.probes(on: hub).isEmpty)
        await node.advance(74)
        #expect(node.probes(on: hub).isEmpty)
        await node.advance(1)
        #expect(node.probes(on: hub).count == 1, "one probe, not one per connect")
        await node.advance(3600)
        #expect(node.announces(on: hub).count == 3)
        #expect(node.probes(on: hub).count == 5, "75, 165, 480, 1095 and 2310 s: one connection's schedule")
    }

    /// An echo before the probe is due ends it as an answer would: no probe, no repair.
    @Test func anEchoBeforeTheProbeIsDueEndsIt() async {
        let node = Node()
        await node.connect(hub)
        await node.register()
        await node.advance(30)
        await node.hubEchoes(on: hub)
        #expect(node.store.state.announceProbes[hub]?.phase == .done)
        await node.advance(3600)
        #expect(node.probes(on: hub).isEmpty)
        #expect(node.announces(on: hub).count == 1)
    }

    /// Everything stops with the interface, before the probe or inside its window.
    @Test(arguments: [70, 80])
    func aDisconnectCancelsTheProbe(after seconds: Int) async {
        let node = Node()
        await node.connect(hub)
        await node.register()
        await node.advance(seconds)
        await node.store.send(.endpoint(.transport(.interfaceDisconnected(hub))))
        let probes = node.probes(on: hub).count
        await node.advance(3600)
        #expect(node.probes(on: hub).count == probes)
        #expect(node.announces(on: hub).count == 1)
        #expect(node.store.state.announceProbes.isEmpty)
    }

    /// The endpoint stopping, or the delivery destination being withdrawn, ends every probe.
    @Test(arguments: ["stop", "deregister"])
    func stoppingOrDeregisteringCancelsTheProbe(how: String) async {
        let node = Node()
        await node.connect(hub)
        await node.register()
        await node.advance(10)
        if how == "stop" {
            await node.store.send(.endpoint(.stop))
        } else {
            await node.store.send(.endpoint(.deregisterLocalDestination(destinationHash: node.delivery)))
        }
        await node.advance(3600)
        #expect(node.probes(on: hub).isEmpty)
        #expect(node.announces(on: hub).count == 1)
        #expect(node.store.state.announceProbes.isEmpty)
    }

    /// An interface that came up before delivery was registered: the registration's announce is the
    /// one to check, so the probe goes 75 s after it.
    @Test func anInterfaceThatConnectedBeforeRegistrationIsProbedFromRegistration() async {
        let node = Node()
        await node.connect(hub)
        await node.advance(100)
        #expect(node.probes(on: hub).isEmpty, "nothing to check before we announce")
        await node.register()
        await node.advance(74)
        #expect(node.probes(on: hub).isEmpty)
        await node.advance(1)
        #expect(node.probes(on: hub).count == 1)
        await node.store.send(.endpoint(.stop))
    }

    /// An interface that comes up after registration (a reconnect) is checked 75 s after it comes up,
    /// whether or not the host announces on it: the library no longer relies on its host for this.
    @Test func anInterfaceThatComesUpLaterIsProbedFromItsConnect() async {
        let node = Node()
        await node.register()
        await node.advance(30)
        await node.connect(hub)
        await node.advance(74)
        #expect(node.probes(on: hub).isEmpty)
        await node.advance(1)
        #expect(node.probes(on: hub).count == 1)
        await node.advance(15)
        #expect(node.announces(on: hub).count == 1, "the repair is the first announce on it")
        await node.store.send(.endpoint(.stop))
    }

    /// A host announce restarts the wait (the probe checks the latest announce) but not the count:
    /// the repairs are still two per connection.
    @Test func aHostAnnounceRestartsTheWaitButNotTheRepairCount() async {
        let node = Node()
        await node.connect(hub)
        await node.register()
        await node.advance(90)                                // probe 1 unanswered, repair 1
        #expect(node.announces(on: hub).count == 2)
        await node.advance(60)
        await node.store.send(.announceDeliveryOnInterface(hub))   // host announces at 150
        await node.advance(14)
        #expect(node.probes(on: hub).count == 1, "the probe due at 165 waits for 225")
        await node.advance(61)
        #expect(node.probes(on: hub).count == 2)
        await node.advance(15)
        #expect(node.announces(on: hub).count == 4, "host announce + second (last) repair")
        await node.advance(3600)                              // 3840 s
        #expect(node.announces(on: hub).count == 4)
        #expect(node.probes(on: hub).count == 5, "then the backoff: 540, 1155 and 2370 s")
    }

    /// Past the early two, a repair needs a hub that answered before AND the last repair to be five
    /// minutes old: a host announce that brings the next probe forward (75 s after it) does not
    /// bring a repair forward with it.
    @Test func laterRepairsAreAtLeastFiveMinutesApartEvenWhenAHostAnnounceHurriesTheProbe() async {
        let node = Node()
        await node.connect(hub)
        await node.register()
        await node.advance(75)
        await node.advance(2)
        await node.hubEchoes(on: hub)                            // 77 s: this hub answers
        await node.advance(23)
        await node.connect(hub)                                  // 100 s: a new connection
        // Probes at 175 and 265 s unanswered: repairs at 190 and 280 s. Then 5 minutes: probe at
        // 580 s, unanswered at 595 s: repair 3.
        await node.advance(495)                                  // 595 s
        #expect(node.store.state.announceProbes[hub]?.repairs == 3)
        #expect(node.announces(on: hub).count == 4)
        await node.advance(5)
        await node.store.send(.announceDeliveryOnInterface(hub))  // 600 s: probe at 675 s
        await node.store.skipReceivedActions(strict: false)
        await node.advance(90)                                   // 690 s: unanswered, 95 s after repair 3
        #expect(node.probes(on: hub).count == 5)
        #expect(node.store.state.announceProbes[hub]?.repairs == 3, "too soon after the last repair")
        #expect(node.announces(on: hub).count == 5, "registration, three repairs, the host's")
        // The backoff goes on (20 minutes: 1890 s), and that one is repaired.
        await node.advance(1214)                                 // 1904 s
        #expect(node.store.state.announceProbes[hub]?.repairs == 3)
        await node.advance(1)
        #expect(node.probes(on: hub).count == 6)
        #expect(node.store.state.announceProbes[hub]?.repairs == 4)
        #expect(node.announces(on: hub).count == 6)
    }

    /// The backoff's timer stops with the interface too.
    @Test func aDisconnectStopsTheBackoff() async {
        let node = Node()
        await node.connect(hub)
        await node.register()
        await node.advance(600)                                  // past both repairs, in the backoff
        #expect(node.probes(on: hub).count == 3)
        await node.store.send(.endpoint(.transport(.interfaceDisconnected(hub))))
        await node.advance(36_000)
        #expect(node.probes(on: hub).count == 3)
        #expect(node.announces(on: hub).count == 3)
        #expect(node.store.state.announceProbes.isEmpty)
    }

    /// Only outbound TCP client interfaces (the hub uplink; `wantsTunnel`, as reference marks
    /// connecting TCP clients, TCPInterface.py:179, 299) are probed. A LAN, BLE or radio peer link has
    /// no transport node to ask, and a request over a slow radio costs airtime.
    @Test func onlyOutboundTCPClientInterfacesAreProbed() async {
        let node = Node()
        await node.connect(hub)
        await node.connect(lan, .auto)
        await node.connect(InterfaceID("ble:peer"), .ble)
        await node.connect(InterfaceID("tcp-server:accepted"), .tcp)
        await node.register()
        await node.advance(3600)
        #expect(node.probes(on: hub).count == 5)
        #expect(node.announces(on: hub).count == 3)
        for id in [lan, InterfaceID("ble:peer"), InterfaceID("tcp-server:accepted")] {
            #expect(node.probes(on: id).isEmpty)
            #expect(node.announces(on: id).count == 1, "only the registration announce")
        }
    }
}
