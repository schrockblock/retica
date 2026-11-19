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
    let epoch: TestClock<Duration>.Instant
    let sent: LockIsolated<[Recording.Sent]>
    let store: TestStore<LXMFNode.State, LXMFNode.Action>

    init() {
        let draws = LockIsolated<UInt64>(0)
        let clock = clock
        let epoch = clock.now
        self.epoch = epoch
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

    /// Wall time now, as the node's dependencies give it.
    var now: Date { Date(timeIntervalSince1970: 1_700_000_000 + Double(epoch.duration(to: clock.now).components.seconds)) }

    /// Our QUIET delivery announces (context PATH_RESPONSE) sent on `id`.
    func quietAnnounces(on id: InterfaceID) -> Int {
        sent.value.filter {
            $0.interface == id && $0.packet.packetType == .announce && $0.packet.destinationHash == delivery
                && $0.packet.context == .pathResponse
        }.count
    }

    /// Let `seconds` pass with the hub on `hub` answering every probe at once.
    func advanceAnswering(_ seconds: Int) async {
        var left = seconds
        while left > 0 {
            var step = left
            if let probe = store.state.announceProbes[hub], probe.phase == .waiting, let due = probe.dueAt {
                let now = Date(timeIntervalSince1970: 1_700_000_000 + Double(epoch.duration(to: clock.now).components.seconds))
                step = min(left, max(1, Int(due.timeIntervalSince(now).rounded(.up))))
            }
            await advance(step)
            left -= step
            if store.state.announceProbes[hub]?.phase == .awaitingEcho { await hubEchoes(on: hub) }
        }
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

    /// An answer puts the probe in its steady state: no repair, and the next probe 30 minutes later;
    /// each answer pushes the next one 30 minutes on.
    @Test func anEchoWithinTheWindowSendsNothingMoreForThirtyMinutes() async {
        let node = Node()
        await node.connect(hub)
        await node.register()
        await node.advance(75)
        #expect(node.probes(on: hub).count == 1)
        await node.advance(2)
        await node.hubEchoes(on: hub)                            // 77 s
        await node.advance(1799)
        #expect(node.announces(on: hub).count == 1, "the hub has us: no repair")
        #expect(node.probes(on: hub).count == 1, "and no probe for 30 minutes")
        await node.advance(1)                                    // 1877 s
        #expect(node.probes(on: hub).count == 2, "the steady probe")
        await node.advance(2)
        await node.hubEchoes(on: hub)                            // 1879 s
        await node.advance(1799)
        #expect(node.probes(on: hub).count == 2)
        await node.advance(1)                                    // 3679 s
        #expect(node.probes(on: hub).count == 3)
        #expect(node.announces(on: hub).count == 1, "nothing but probes while the hub answers")
        await node.store.send(.endpoint(.stop))
    }

    /// A silence in the steady state (the hub culled or lost our path) is repaired at once, full,
    /// and then probed at the backoff: 5 minutes after it, then 10.
    @Test func aSilenceInTheSteadyStateIsRepairedAndProbedAtTheBackoff() async {
        let node = Node()
        await node.connect(hub)
        await node.register()
        await node.advance(77)
        await node.hubEchoes(on: hub)                            // 77 s
        await node.advance(1800)                                 // 1877 s: steady probe
        #expect(node.probes(on: hub).count == 2)
        await node.advance(15)                                   // 1892 s: no answer
        #expect(node.announces(on: hub).count == 2, "one full repair")
        #expect(node.announces(on: hub).last?.context == PacketContext.none)
        #expect(node.store.state.announceProbes[hub]?.repairs == 1)
        await node.advance(299)
        #expect(node.probes(on: hub).count == 2)
        await node.advance(1)                                    // 2192 s
        #expect(node.probes(on: hub).count == 3, "5 minutes after the silence")
        await node.hubEchoes(on: hub)                            // answered: steady again
        await node.advance(1799)
        #expect(node.probes(on: hub).count == 3)
        await node.advance(1)
        #expect(node.probes(on: hub).count == 4, "30 minutes after the answer")
        #expect(node.announces(on: hub).count == 2)
        await node.store.send(.endpoint(.stop))
    }

    /// The announce accounting with a hub that has never answered: one announce at connect, two
    /// early repairs, two later ones (ruling R52: later repairs on any hub until two in a row go
    /// unanswered), then no more announces, whatever the time, with no host action. The probe goes
    /// on asking: 5, 10 and 20 minutes after each unanswered one, then every 30 minutes (each wait
    /// counted from the end of the 15 s window).
    @Test func withoutAnEchoEverTheNodeReannouncesFourTimesThenOnlyAsksAtTheBackoff() async {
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
        await node.advance(15)                                   // 495 s
        #expect(node.announces(on: hub).count == 4, "a later repair")
        // 10 minutes after its window (495 s): 1095 s.
        await node.advance(599)
        #expect(node.probes(on: hub).count == 3)
        await node.advance(1)
        #expect(node.probes(on: hub).count == 4, "then 10 minutes")
        await node.advance(15)                                   // 1110 s
        #expect(node.announces(on: hub).count == 5, "the second later repair")
        // 20 minutes after 1110 s: 2310 s.
        await node.advance(1199)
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
        #expect(node.announces(on: hub).count == 5, "never a fifth repair: two later ones went unanswered")
        #expect(node.store.state.announceProbes[hub]?.repairs == 4)
        #expect(node.store.state.unansweredLaterRepairs[hub] == 2)
    }

    /// The echo to the second probe ends the repairs as well: one repair, then the steady state.
    @Test func anEchoAfterTheFirstRepairEndsTheRepairs() async {
        let node = Node()
        await node.connect(hub)
        await node.register()
        await node.advance(90)
        #expect(node.announces(on: hub).count == 2)
        await node.advance(75)
        #expect(node.probes(on: hub).count == 2)
        await node.hubEchoes(on: hub)                            // 165 s
        await node.advance(1799)
        #expect(node.announces(on: hub).count == 2)
        #expect(node.probes(on: hub).count == 2)
        await node.advance(1)
        #expect(node.probes(on: hub).count == 3, "the steady probe, 30 minutes after the answer")
        await node.store.send(.endpoint(.stop))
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
        #expect(node.announces(on: hub).count == 5, "one repair before; on the new connection one early (the budget allows two per 30 minutes), then two later ones (R52)")
        // The old connection's one, then the new one's at 175, 265, 580, 1195 and 2410 s.
        #expect(node.probes(on: hub).count == 6)
        #expect(node.store.state.announceProbes[hub]?.repairs == 3)
    }

    /// A `.connect` on a slot that is already online redials without an `interfaceDisconnected`
    /// (`TransportEndpoint` reports a disconnect only for `.disconnect` and a dropped socket), so a
    /// second `interfaceConnected` arrives for the same id. It is a new connection to the hub: it is
    /// probed, even though the old connection's probe had finished. On the new one a probe left
    /// unanswered after the two early repairs is repaired too (the later rule, any hub, ruling R52).
    @Test func aSecondConnectWithoutADisconnectStillProbesTheNewConnection() async {
        let node = Node()
        await node.connect(hub)
        await node.register()
        await node.advance(75)
        #expect(node.probes(on: hub).count == 1)
        await node.advance(2)
        await node.hubEchoes(on: hub)                            // 77 s: the old connection is steady
        #expect(node.store.state.announceProbes[hub]?.echoed == true)
        await node.connect(hub)                                  // 77 s: no disconnect before it
        await node.advance(74)
        #expect(node.probes(on: hub).count == 1)
        await node.advance(1)                                    // 152 s
        #expect(node.probes(on: hub).count == 2, "the new connection is checked")
        #expect(node.store.state.unansweredLaterRepairs[hub] == nil, "the answer left nothing unanswered")
        // Repairs at 167 and 257 s; the next probe 5 minutes after 257 s (557 s), unanswered at
        // 572 s, is repaired too: the later rule.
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
        #expect(node.announces(on: hub).count == 5, "one repair before; on the new connection one early (the budget allows two per 30 minutes), then two later ones (R52)")
        // The old connection's one, then the new one's at 175, 265, 580, 1195 and 2410 s.
        #expect(node.probes(on: hub).count == 6)
        #expect(node.store.state.announceProbes[hub]?.repairs == 3)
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
        #expect(node.announces(on: hub).count == 5, "two early and two later repairs (R52)")
        #expect(node.probes(on: hub).count == 5, "75, 165, 480, 1095 and 2310 s: one connection's schedule")
    }

    /// An echo before the probe is due counts as an answer: no probe and no repair for 30 minutes.
    @Test func anEchoBeforeTheProbeIsDueEndsIt() async {
        let node = Node()
        await node.connect(hub)
        await node.register()
        await node.advance(30)
        await node.hubEchoes(on: hub)                            // 30 s
        #expect(node.store.state.announceProbes[hub]?.echoed == true)
        await node.advance(1799)
        #expect(node.probes(on: hub).isEmpty)
        #expect(node.announces(on: hub).count == 1)
        await node.advance(1)
        #expect(node.probes(on: hub).count == 1, "the steady probe")
        await node.store.send(.endpoint(.stop))
    }

    /// A hub that answered once and then never again: the connection's two repairs, then two more
    /// (it has answered before), and then no more repairs, only the 30-minute probe. An answer
    /// re-arms them.
    @Test func aHubThatStopsAnsweringGetsTwoLaterRepairsThenOnlyProbes() async {
        let node = Node()
        await node.connect(hub)
        await node.register()
        await node.advance(77)
        await node.hubEchoes(on: hub)                            // 77 s
        // Silences: 1892 (repair 1), 2207 (repair 2), 2822 (repair 3), 4037 (repair 4),
        // 5852 and every 1815 s after: no repair.
        await node.advance(5852 - 77)
        #expect(node.store.state.announceProbes[hub]?.repairs == 4)
        #expect(node.announces(on: hub).count == 5)
        await node.advance(24 * 3600)
        #expect(node.announces(on: hub).count == 5, "two unanswered later repairs: stop repairing")
        #expect(node.store.state.announceProbes[hub]?.repairs == 4)
        #expect(node.probes(on: hub).count > 50, "it keeps asking every 30 minutes")
        // An answer re-arms: the next silence is repaired again.
        let due = node.store.state.announceProbes[hub]!.dueAt!
        await node.advance(Int(due.timeIntervalSince(node.now).rounded(.up)))   // the next probe
        await node.hubEchoes(on: hub)
        await node.advance(1815)                                 // the steady probe, unanswered
        #expect(node.store.state.announceProbes[hub]?.repairs == 5)
        #expect(node.announces(on: hub).count == 6)
        await node.store.send(.endpoint(.stop))
    }

    /// Where quiet announces are not allowed, a reference hub culls our path 1 h 45 min after the
    /// last full announce it adopted; one probe is timed 60 s after that, besides the 30-minute ones.
    @Test func withoutQuietConsentAProbeIsTimedJustAfterTheHubsCull() async {
        let node = Node()
        await node.connect(hub)
        await node.register()                                    // full at 0 s
        await node.advanceAnswering(6359)                        // probes 75, 1875, 3675, 5475
        #expect(node.probes(on: hub).count == 4)
        await node.advanceAnswering(1)                           // 6360 s = 6300 + 60
        #expect(node.probes(on: hub).count == 5)
        await node.store.send(.endpoint(.stop))
    }

    /// With quiet consent the quiet refresh prevents the cull: no extra probe.
    @Test func withQuietConsentThereIsNoCullTimedProbe() async {
        let node = Node()
        await node.store.send(.setQuietAnnouncesAllowed(hub, true))
        await node.connect(hub)
        await node.register()
        await node.advanceAnswering(7274)                        // probes 75, 1875, 3675, 5475
        #expect(node.probes(on: hub).count == 4)
        await node.advanceAnswering(1)                           // 7275 s
        #expect(node.probes(on: hub).count == 5)
        await node.store.send(.endpoint(.stop))
    }

    // --- The quiet refresh (`quietRefreshInterval`) ---

    /// Where the host allows quiet announces, every 90 minutes of connection one quiet announce goes
    /// out on the probed interface, whatever the governor would choose (it would be full: the last
    /// full announce is over 30 minutes old). Never a full one.
    @Test func whereQuietAnnouncesAreAllowedAQuietAnnounceGoesOutEveryNinetyMinutes() async {
        let node = Node()
        await node.store.send(.setQuietAnnouncesAllowed(hub, true))
        await node.connect(hub)                                  // 0 s
        await node.register()
        await node.advanceAnswering(5399)                        // the hub answers every probe
        #expect(node.quietAnnounces(on: hub) == 0)
        await node.advanceAnswering(1)                           // 5400 s
        #expect(node.quietAnnounces(on: hub) == 1)
        await node.advanceAnswering(5400)                        // 10800 s
        #expect(node.quietAnnounces(on: hub) == 2)
        #expect(node.announces(on: hub).count == 1, "the registration's only")
        #expect(node.probes(on: hub).count == 6, "75 s, then every 30 minutes: 1875 ... 9075 s")
        await node.store.send(.endpoint(.stop))
    }

    /// Without the host's consent: no refresh. And never on an interface that is not probed.
    @Test func withoutConsentOrOnAnUnprobedInterfaceThereIsNoQuietRefresh() async {
        let node = Node()
        await node.store.send(.setQuietAnnouncesAllowed(lan, true))
        await node.connect(hub)
        await node.connect(lan, .auto)
        await node.register()
        await node.advance(77)
        await node.hubEchoes(on: hub)
        await node.advance(3 * 5400)
        #expect(node.quietAnnounces(on: hub) == 0)
        #expect(node.quietAnnounces(on: lan) == 0)
        await node.store.send(.endpoint(.stop))
    }

    /// The refresh timer stops with the interface, and a reconnect starts it from the reconnect.
    @Test func aDisconnectStopsTheQuietRefresh() async {
        let node = Node()
        await node.store.send(.setQuietAnnouncesAllowed(hub, true))
        await node.connect(hub)
        await node.register()
        await node.advance(77)
        await node.hubEchoes(on: hub)
        await node.advance(3000)                                 // 3077 s
        await node.store.send(.endpoint(.transport(.interfaceDisconnected(hub))))
        await node.advance(5400)
        #expect(node.quietAnnounces(on: hub) == 0)
        await node.connect(hub)                                  // 8477 s
        await node.advance(5399)
        #expect(node.quietAnnounces(on: hub) == 0)
        await node.advance(1)
        #expect(node.quietAnnounces(on: hub) == 1)
        await node.store.send(.endpoint(.stop))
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
        #expect(node.announces(on: hub).count == 6, "then two later repairs (R52), at 555 and 1170 s")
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
        #expect(node.announces(on: hub).count == 4, "two early repairs and one later (R52), at 495 s; none after the disconnect")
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
        #expect(node.announces(on: hub).count == 5, "two early and two later repairs (R52)")
        for id in [lan, InterfaceID("ble:peer"), InterfaceID("tcp-server:accepted")] {
            #expect(node.probes(on: id).isEmpty)
            #expect(node.announces(on: id).count == 1, "only the registration announce")
        }
    }

    /// Review M3: after the clock steps back an hour, a repair dated in the future still counts, as
    /// if made at the first read after the step (each read is written back), for at most one
    /// 30-minute window; it no longer blocks the budget for the hour and a half.
    @Test func aRepairDatedInTheFutureCountsForOneWindowAtMost() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let future = now.addingTimeInterval(3600)
        let kept = LXMFNode.recentRepairs([future], now: now)
        #expect(kept == [now], "still counts, as made now")
        #expect(LXMFNode.recentRepairs(kept, now: now.addingTimeInterval(1800)).isEmpty,
                "gone 30 minutes later")
    }
}
