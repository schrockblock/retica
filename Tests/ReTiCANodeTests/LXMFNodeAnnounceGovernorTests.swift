import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCATransport

// The announce governor (`LXMFNode.fullAnnounceMinInterval`): an unprompted delivery announce on an
// interface where the host allows quiet announces is FULL the first time, after 30 minutes, or when
// its content changed, and QUIET (a path-response announce only the hub there uses) otherwise. A
// probe repair is always full. `.announceDelivery` is always full. No governed announce goes out in
// the same wall-clock second as the previous one: a hub would drop it.

private let hub = InterfaceID("tcp:hub")
private let hub2 = InterfaceID("tcp:hub2")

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
    let base: Date

    /// Wall time follows the test clock from `base`, so the emission second of an announce is real.
    init(base: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
        self.base = base
        let draws = LockIsolated<UInt64>(0)
        let clock = clock
        let epoch = clock.now
        let sent = LockIsolated<[Recording.Sent]>([])
        self.sent = sent
        let now = DateGenerator {
            let d = epoch.duration(to: clock.now).components
            return base.addingTimeInterval(Double(d.seconds) + Double(d.attoseconds) / 1e18)
        }
        store = TestStore(initialState: LXMFNode.State(identity: identity, endpoint: TransportEndpoint.State())) {
            Recording(sent: sent)
        } withDependencies: {
            $0.continuousClock = clock
            $0.date = now
            $0.transportDate = now
            $0.uuid = .incrementing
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

    func allowQuiet(_ id: InterfaceID) async { await store.send(.setQuietAnnouncesAllowed(id, true)) }

    /// The host enables ratchets at launch, handing back `ring`.
    func enableRatchets(ring: [Data]) async {
        await store.send(.endpoint(.enableRatchets(destinationHash: delivery, ring: ring)))
        await store.skipReceivedActions(strict: false)
    }

    func connect(_ id: InterfaceID) async {
        await store.send(.endpoint(.transport(.interfaceConnected(id, .tcpClient))))
        await store.skipReceivedActions(strict: false)
    }

    /// The host's reconnect: the socket drops and comes back, and the host announces on it
    /// (ReTiCAMsgr AppFeature `.interfaceConnected`).
    func reconnect(_ id: InterfaceID) async {
        await store.send(.endpoint(.transport(.interfaceDisconnected(id))))
        await connect(id)
        await store.send(.announceDeliveryOnInterface(id))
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

    func advance(milliseconds: Int) async {
        await clock.advance(by: .milliseconds(milliseconds))
        await store.skipReceivedActions(strict: false)
    }

    private func ours(on id: InterfaceID) -> [Recording.Sent] {
        sent.value.filter {
            $0.interface == id && $0.packet.packetType == .announce && $0.packet.destinationHash == delivery
        }
    }

    /// Our delivery announces sent on `id` with context NONE: what hubs flood.
    func full(on id: InterfaceID) -> [Packet] { ours(on: id).map(\.packet).filter { $0.context != .pathResponse } }
    /// Our delivery announces sent on `id` with context PATH_RESPONSE.
    func quiet(on id: InterfaceID) -> [Packet] { ours(on: id).map(\.packet).filter { $0.context == .pathResponse } }
    /// Every delivery announce of ours on `id`, raw, in order.
    func raws(on id: InterfaceID) -> [Data] { ours(on: id).map(\.raw) }

    /// The hub answers our probe: its cached copy of our last announce, as a path response.
    func hubEchoes(on id: InterfaceID) async {
        let last = ours(on: id).last!.packet
        let raw = try! Packet(headerType: .header2, packetType: .announce, transportType: .transport,
                              destinationType: last.destinationType, context: .pathResponse,
                              contextFlag: last.contextFlag, hops: 1, destinationHash: last.destinationHash,
                              transportId: Data(repeating: 0x77, count: 16), payload: last.payload).packed()
        await store.send(.endpoint(.transport(.received(id, raw))))
        await store.skipReceivedActions(strict: false)
    }

    /// The ratchet public key an announce of ours carries.
    func ratchet(_ packet: Packet) -> Data? {
        Announce.parse(payload: packet.payload, destinationHash: delivery, contextFlagSet: packet.contextFlag)?.ratchet
    }

    /// The governor's digest of our announce content now, as if registered (for a restore).
    func digest() -> Data {
        var state = store.state
        state.deliveryDestinationHash = delivery
        return LXMFNode.announceContentDigest(state)!
    }
}

@Suite @MainActor struct LXMFNodeAnnounceGovernorTests {

    @Test func theFirstAnnounceOnAnInterfaceIsFull() async {
        let node = Node()
        await node.allowQuiet(hub)
        await node.connect(hub)
        await node.register()
        #expect(node.full(on: hub).count == 1)
        #expect(node.quiet(on: hub).isEmpty)
        await node.store.send(.endpoint(.stop))
    }

    @Test func aReconnectTenSecondsLaterSendsQuiet() async {
        let node = Node()
        await node.allowQuiet(hub)
        await node.connect(hub)
        await node.register()
        await node.advance(10)
        await node.reconnect(hub)
        #expect(node.full(on: hub).count == 1, "no second flood")
        #expect(node.quiet(on: hub).count == 1, "the hub still learns the new socket")
        await node.store.send(.endpoint(.stop))
    }

    /// Rule 0: without the host's consent on that interface every announce is full.
    @Test func withoutTheHostsConsentAReconnectSendsFull() async {
        let node = Node()
        await node.connect(hub)
        await node.register()
        await node.advance(10)
        await node.reconnect(hub)
        #expect(node.full(on: hub).count == 2)
        #expect(node.quiet(on: hub).isEmpty)
        await node.store.send(.endpoint(.stop))
    }

    @Test func aReconnectAfterThirtyOneMinutesSendsFull() async {
        let node = Node()
        await node.allowQuiet(hub)
        await node.connect(hub)
        await node.register()
        await node.advance(76)
        await node.hubEchoes(on: hub)                       // the probe is answered: no repair
        await node.advance(31 * 60 - 76)
        #expect(node.full(on: hub).count == 1)
        await node.reconnect(hub)
        #expect(node.full(on: hub).count == 2)
        #expect(node.quiet(on: hub).isEmpty)
        await node.store.send(.endpoint(.stop))
    }

    @Test func aNameChangeMakesTheNextAnnounceFullAndAnExplicitAnnounceIsFullAtOnce() async {
        let node = Node()
        await node.allowQuiet(hub)
        await node.connect(hub)
        await node.register()
        await node.advance(76)
        await node.hubEchoes(on: hub)
        await node.store.send(.setDisplayName("Atli", stampCost: nil))
        await node.advance(10)
        await node.reconnect(hub)
        #expect(node.full(on: hub).count == 2, "the new name is flooded")
        #expect(node.quiet(on: hub).isEmpty)
        await node.advance(10)
        await node.store.send(.setDisplayName("Atli R", stampCost: nil))
        await node.store.send(.announceDelivery)
        #expect(node.full(on: hub).count == 3, "an explicit announce is full, at once")
        await node.advance(10)
        await node.reconnect(hub)
        #expect(node.full(on: hub).count == 3, "the explicit announce carried the new name")
        #expect(node.quiet(on: hub).count == 1)
        await node.store.send(.endpoint(.stop))
    }

    /// Rule 3: no echo, so the repair 90 s after registration is full even though quiet is allowed,
    /// and the 30 minutes run from it: a reconnect 30 min 30 s after registration is quiet.
    @Test func aProbeRepairIsFullAndRestartsTheInterval() async {
        let node = Node()
        await node.allowQuiet(hub)
        await node.connect(hub)
        await node.register()
        await node.advance(90)
        #expect(node.full(on: hub).count == 2, "the repair is full")
        await node.advance(75)
        await node.hubEchoes(on: hub)                       // the repair was heard
        await node.advance(30 * 60 + 30 - 165)
        await node.reconnect(hub)
        #expect(node.full(on: hub).count == 2)
        #expect(node.quiet(on: hub).count == 1, "29 minutes after the repair: quiet")
        await node.store.send(.endpoint(.stop))
    }

    @Test func aSecondInterfaceInsideTheIntervalGetsAFullAnnounceThereAndNothingOnTheFirst() async {
        let node = Node()
        await node.allowQuiet(hub)
        await node.allowQuiet(hub2)
        await node.connect(hub)
        await node.register()
        await node.advance(76)
        await node.hubEchoes(on: hub)
        await node.advance(60)
        await node.connect(hub2)
        await node.store.send(.announceDeliveryOnInterface(hub2))
        await node.store.skipReceivedActions(strict: false)
        #expect(node.full(on: hub2).count == 1)
        #expect(node.quiet(on: hub2).isEmpty)
        #expect(node.full(on: hub).count == 1)
        #expect(node.quiet(on: hub).isEmpty)
        await node.store.send(.endpoint(.stop))
    }

    /// A relaunch inside the interval that restores the governor and the ratchet ring: registration is
    /// quiet, and quiet announces never rotate the ring (the restored ring is due a rotation at once:
    /// `.enableRatchets` clears `lastRotation`), so consecutive quiet announces carry the restored
    /// ratchet, the one peers heard in the last full announce.
    @Test func aQuietAnnounceNeverRotatesTheRatchet() async {
        let node = Node()
        let restored = Data(repeating: 0x42, count: 32)
        await node.enableRatchets(ring: [restored])
        await node.store.send(.rehydrateLastFullAnnounces(at: [hub: node.base.addingTimeInterval(-60)],
                                                          content: [hub: node.digest()]))
        await node.allowQuiet(hub)
        await node.connect(hub)
        await node.register()
        await node.advance(10)
        await node.reconnect(hub)
        let quiet = node.quiet(on: hub)
        #expect(node.full(on: hub).isEmpty)
        #expect(quiet.count == 2)
        let key = Identity.ratchetPublicKey(privateKey: restored)
        #expect(quiet.map(node.ratchet) == [key, key])
        #expect(node.store.state.endpoint.transport.ownRatchets[node.delivery]?.ring == [restored])
        await node.store.send(.endpoint(.stop))
    }

    /// After a restore, ratchets on and an EMPTY ring: a quiet announce would carry no ratchet, so the
    /// first announce is full (and rotates).
    @Test func afterARestoreWithAnEmptyRatchetRingTheFirstAnnounceIsFull() async {
        let node = Node()
        await node.enableRatchets(ring: [])
        await node.store.send(.rehydrateLastFullAnnounces(at: [hub: node.base.addingTimeInterval(-60)],
                                                          content: [hub: node.digest()]))
        await node.allowQuiet(hub)
        await node.connect(hub)
        await node.register()
        #expect(node.full(on: hub).count == 1)
        #expect(node.quiet(on: hub).isEmpty)
        #expect(node.full(on: hub).first.map(node.ratchet) != nil)
        await node.store.send(.endpoint(.stop))
    }

    /// The restore: a recent entry makes registration quiet; one 30 minutes old, one in the future,
    /// and one without a content are dropped, so those interfaces get a full announce.
    @Test func aRestoredRecentFullAnnounceMakesRegistrationQuietAndStaleEntriesAreDropped() async {
        let node = Node()
        let hub3 = InterfaceID("tcp:hub3"), hub4 = InterfaceID("tcp:hub4")
        let digest = node.digest()
        await node.store.send(.rehydrateLastFullAnnounces(
            at: [hub: node.base.addingTimeInterval(-600), hub2: node.base.addingTimeInterval(-1800),
                 hub3: node.base.addingTimeInterval(60), hub4: node.base.addingTimeInterval(-600)],
            content: [hub: digest, hub2: digest, hub3: digest]))
        #expect(Set(node.store.state.lastFullAnnounce.keys) == [hub])
        for id in [hub, hub2, hub3, hub4] {
            await node.allowQuiet(id)
            await node.connect(id)
        }
        await node.register()
        #expect(node.quiet(on: hub).count == 1)
        #expect(node.full(on: hub).isEmpty)
        for id in [hub2, hub3, hub4] {
            #expect(node.full(on: id).count == 1, "\(id.rawValue)")
            #expect(node.quiet(on: id).isEmpty, "\(id.rawValue)")
        }
        await node.store.send(.endpoint(.stop))
    }

    /// Same second: the registration announce goes out at 0.2 s past a second; the socket drops and
    /// comes back 0.5 s later, still in that second. The hub has a new connection, and an announce in
    /// the same second would be dropped there (equal emission time, equal hops). It waits for the next
    /// second, and the hub's path ends on the new connection.
    @Test func aReconnectInTheSameSecondStillEndsWithTheHubsPathOnTheNewConnection() async {
        let node = Node(base: Date(timeIntervalSince1970: 1_700_000_000.2))
        await node.allowQuiet(hub)
        await node.connect(hub)
        await node.register()
        await node.advance(milliseconds: 500)
        await node.reconnect(hub)
        #expect(node.raws(on: hub).count == 1, "nothing in the same second")
        await node.advance(milliseconds: 400)
        let raws = node.raws(on: hub)
        #expect(raws.count == 2, "deferred to the next second, not dropped")

        // A hub: the first connection carried the registration, the new one carries the reconnect's.
        let first = InterfaceID("hub-conn-1"), second = InterfaceID("hub-conn-2")
        let hubStore = TestStore(initialState: Transport.State()) { Transport() } withDependencies: {
            $0.transportDate = .constant(Date(timeIntervalSince1970: 1_700_000_002))
        }
        hubStore.exhaustivity = .off
        await hubStore.send(.interfaceConnected(first, .tcp))
        await hubStore.send(.interfaceConnected(second, .tcp))
        await hubStore.send(.received(first, raws[0]))
        await hubStore.send(.received(second, raws[1]))
        await hubStore.skipReceivedActions(strict: false)
        #expect(hubStore.state.learned[node.delivery]?.interfaceID == second)
        await node.store.send(.endpoint(.stop))
    }

    /// Same second, explicit: a reconnect's quiet announce goes out at 10.2 s; the user saves a new
    /// name and the host announces it at 10.5 s. Sent in that second, the hub would drop the new
    /// announce (emission time not newer) while the governor recorded it as flooded there. It waits
    /// for the next second, still full, carrying the new name, and the hub ends up with it.
    @Test func aNameChangeInTheSameSecondAsAGovernedAnnounceEndsWithTheHubHoldingTheNewName() async {
        let node = Node(base: Date(timeIntervalSince1970: 1_700_000_000.2))
        await node.store.send(.setDisplayName("Old", stampCost: nil))
        await node.allowQuiet(hub)
        await node.connect(hub)
        await node.register()
        await node.advance(10)
        await node.reconnect(hub)
        #expect(node.quiet(on: hub).count == 1, "the reconnect's announce is quiet")
        await node.advance(milliseconds: 300)
        await node.store.send(.setDisplayName("New", stampCost: nil))
        await node.store.send(.announceDelivery)
        await node.store.skipReceivedActions(strict: false)
        #expect(node.raws(on: hub).count == 2, "nothing more in the same second")
        await node.advance(milliseconds: 600)
        let raws = node.raws(on: hub)
        #expect(raws.count == 3, "deferred to the next second, not dropped")
        #expect(node.full(on: hub).count == 2, "and still full")

        // The hub: the first connection carried the registration, the second the rest.
        let first = InterfaceID("hub-conn-1"), second = InterfaceID("hub-conn-2")
        let hubStore = TestStore(initialState: Transport.State()) { Transport() } withDependencies: {
            $0.transportDate = .constant(Date(timeIntervalSince1970: 1_700_000_020))
        }
        hubStore.exhaustivity = .off
        await hubStore.send(.interfaceConnected(first, .tcp))
        await hubStore.send(.interfaceConnected(second, .tcp))
        await hubStore.send(.received(first, raws[0]))
        await hubStore.send(.received(second, raws[1]))
        await hubStore.send(.received(second, raws[2]))
        await hubStore.skipReceivedActions(strict: false)
        let learned = hubStore.state.learned[node.delivery]
        #expect(learned?.appData.flatMap(LXMFAnnounceData.parse)?.displayName == "New")
        await node.store.send(.endpoint(.stop))
    }

    /// Same second, explicit, nothing new: the registration's full announce went out at 0.2 s and
    /// the host announces again at 0.5 s with the same content. That is a duplicate of what the hub
    /// already flooded (a peer hearing it first still takes it), so it goes out at once.
    @Test func anExplicitAnnounceDuplicatingAFullOneInTheSameSecondGoesOutAtOnce() async {
        let node = Node(base: Date(timeIntervalSince1970: 1_700_000_000.2))
        await node.allowQuiet(hub)
        await node.connect(hub)
        await node.register()
        await node.advance(milliseconds: 300)
        await node.store.send(.announceDelivery)
        await node.store.skipReceivedActions(strict: false)
        #expect(node.full(on: hub).count == 2, "at once, not deferred")
        await node.store.send(.endpoint(.stop))
    }

    /// `.announceDeliveryFullOnInterface` (the host's radio-down re-announce) is full where the
    /// governor would send quiet: with consent, 10 s after the last full announce, content unchanged.
    /// In the same second as a governed announce it waits for the next second, still full.
    @Test func aFullOnInterfaceAnnounceIsFullInsideTheIntervalAndWaitsOutTheSameSecond() async {
        let node = Node(base: Date(timeIntervalSince1970: 1_700_000_000.2))
        await node.allowQuiet(hub)
        await node.connect(hub)
        await node.register()
        await node.advance(10)
        await node.store.send(.announceDeliveryFullOnInterface(hub))
        await node.store.skipReceivedActions(strict: false)
        #expect(node.full(on: hub).count == 2, "full at once, inside the interval")
        #expect(node.quiet(on: hub).isEmpty)
        await node.advance(10)
        await node.reconnect(hub)
        #expect(node.quiet(on: hub).count == 1, "a governed announce after it is quiet")
        await node.advance(milliseconds: 300)
        await node.store.send(.announceDeliveryFullOnInterface(hub))
        await node.store.skipReceivedActions(strict: false)
        #expect(node.raws(on: hub).count == 3, "nothing more in the same second")
        await node.advance(milliseconds: 600)
        #expect(node.raws(on: hub).count == 4, "deferred to the next second")
        #expect(node.full(on: hub).count == 3, "and full")
        await node.store.send(.endpoint(.stop))
    }
}
