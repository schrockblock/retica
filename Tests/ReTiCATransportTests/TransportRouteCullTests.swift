import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCATransport
@testable import ReTiCA

// IS-1 part (a): a route whose interface went is removed, as reference culls a path whose
// interface is no longer in `Transport.interfaces` within `tables_cull_interval` (5 s, RNS 1.6.0
// Transport.py:345, 1141-1144), its random blobs with it (they live in the path entry,
// Transport.py:2508, 2726). Every removal is reported (`.pathsRemoved`), so a router that keeps its
// own list of destinations with a path hears of it (IS-1 part (b)).

private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
private let lan = InterfaceID("auto:en0/fe80::1")
private let otherLAN = InterfaceID("auto:en0/fe80::2")
private let hub = InterfaceID("tcp:hub:4242")

/// A raw HEADER_1 announce, heard directly (copied from TransportTests' file-private builder).
private func announce(_ identity: Identity, emitted: UInt64 = 100, aspect: String = "svc",
                      randomPrefix: Data = Data(repeating: 0xA5, count: 5)) -> (raw: Data, dest: Data) {
    let nameHash = Destination.nameHash(appName: "app", aspects: [aspect])
    let dest = Destination.hash(identityHash: identity.hash, appName: "app", aspects: [aspect])
    let randomHash = Announce.randomHash(now: emitted, randomPrefix: randomPrefix)
    let payload = Announce.buildPayload(identity: identity, destinationHash: dest, nameHash: nameHash,
                                        randomHash: randomHash, appData: Data("meta".utf8))
    let packet = Packet(headerType: .header1, packetType: .announce, transportType: .broadcast,
                        destinationType: .single, context: .none, contextFlag: false, hops: 0,
                        destinationHash: dest, transportId: nil, payload: payload)
    return (try! packet.packed(), dest)
}

/// The hub's copy of `original`, the same signed announce (the same random blob): its answer to a
/// path request from its cache (RNS 1.6.0 Transport.py:921-954), or its plain rebroadcast.
private func hubCopy(of original: Data, asPathResponse: Bool) -> Data {
    let orig = Packet(raw: original)!
    let p = Packet(headerType: .header2, packetType: .announce, transportType: .transport,
                   destinationType: orig.destinationType,
                   context: asPathResponse ? .pathResponse : .none,
                   contextFlag: orig.contextFlag, hops: 1, destinationHash: orig.destinationHash,
                   transportId: Data(repeating: 0x77, count: 16), payload: orig.payload)
    return try! p.packed()
}

/// Holds every save until `open()` (the removal ran), and records whether one had to wait.
private actor SaveGate {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private(set) var saveWaited = false
    func wait() async {
        guard !isOpen else { return }
        saveWaited = true
        await withCheckedContinuation { waiting.append($0) }
    }
    func open() {
        isOpen = true
        let resumed = waiting
        waiting = []
        for continuation in resumed { continuation.resume() }
    }
}

/// Transport, with every `.pathsRemoved` it reports written to `removed`, one element per report.
@MainActor
private func makeTransport(_ removed: LockIsolated<[Set<Data>]>, now: LockIsolated<Date>,
                           store: DestinationStore = .inMemory()) -> TestStoreOf<Transport> {
    let testStore = TestStore(initialState: Transport.State()) {
        CombineReducers {
            Transport()
            Reduce<Transport.State, Transport.Action> { _, action in
                if case let .delegate(.pathsRemoved(dests)) = action { removed.withValue { $0.append(dests) } }
                return .none
            }
        }
    } withDependencies: {
        $0.destinationStore = store
        $0.transportDate = DateGenerator { now.value }
    }
    testStore.exhaustivity = .off
    return testStore
}

@MainActor @Suite struct TransportRouteCullTests {

    /// Routes learned on a LAN peer, then the peer is evicted: at the departure itself (no time
    /// passes; reference allows up to 5 s) no route and no cached announce, no path row in the
    /// store, and one report for both. The blobs are kept (see `aCulledRoutesBlobsGoWithItsKnownRow`).
    @Test func aRouteOnADepartedLANPeerIsGoneAtTheDeparture() async {
        let removed = LockIsolated<[Set<Data>]>([])
        let now = LockIsolated(t0)
        let destinationStore = DestinationStore.inMemory()
        let store = makeTransport(removed, now: now, store: destinationStore)
        let (raw, dest) = announce(Identity())
        let (secondRaw, second) = announce(Identity())
        await store.send(.interfaceConnected(lan, .auto))
        await store.send(.interfaceConnected(hub, .tcpClient))
        await store.send(.received(lan, raw))
        await store.receive(.delegate(.pathLearned(destinationHash: dest, hops: 0)))
        await store.send(.received(lan, secondRaw))
        await store.finish()
        // Premise: the route is the LAN's and its row is stored.
        #expect(store.state.learned[dest]?.interfaceID == lan)
        #expect(await destinationStore.load([dest]).first?.learned != nil)

        await store.send(.interfaceDisconnected(lan))
        #expect(store.state.learned[dest] == nil, "gone in the reduce of the departure")
        await store.finish()

        // Both routes on the peer go, reported together.
        #expect(removed.value == [[dest, second]])
        #expect(store.state.learned[second] == nil)
        #expect(store.state.learned[dest] == nil)
        #expect(store.state.reachableLearned(dest) == nil)
        #expect(store.state.announceCache[dest] == nil)
        #expect(await destinationStore.load([dest]).first?.learned == nil)
        // The known row stays: reference's known destinations are not the path table.
        #expect(store.state.knownDestinations[dest] != nil)
    }

    /// After the cull, the hub's copy of the announce the LAN route came from (same random blob)
    /// is taken as the route: reference has no path entry then, so no blobs to call it a replay
    /// (Transport.py:2500-2505). It is reported as a confirmation, the one action, not as the
    /// destination announcing (`.pathLearned` + `.announceReceived`): it is a copy of an announce
    /// already taken.
    @Test(arguments: [true, false])
    func aReplayedAnnounceForACulledRouteIsAccepted(asPathResponse: Bool) async {
        let removed = LockIsolated<[Set<Data>]>([])
        let now = LockIsolated(t0)
        let store = makeTransport(removed, now: now)
        let (raw, dest) = announce(Identity())
        await store.send(.interfaceConnected(lan, .auto))
        await store.send(.interfaceConnected(hub, .tcpClient))
        await store.send(.received(lan, raw))
        await store.receive(.delegate(.pathLearned(destinationHash: dest, hops: 0)))
        await store.send(.interfaceDisconnected(lan))
        await store.skipReceivedActions(strict: false)
        #expect(store.state.learned[dest] == nil)

        await store.send(.received(hub, hubCopy(of: raw, asPathResponse: asPathResponse)))
        store.exhaustivity = .on
        await store.receive(.delegate(.pathConfirmed(destinationHash: dest, hops: 1)))

        #expect(store.state.learned[dest]?.interfaceID == hub)
        #expect(store.state.reachableLearned(dest) != nil)
    }

    enum Removal: String, CaseIterable, CustomTestStringConvertible {
        case cull, expiry, drop
        var testDescription: String { rawValue }
    }

    /// Each way a route leaves the table reports it once, and takes the store's path row.
    @Test(arguments: Removal.allCases)
    func everyRouteRemovalIsReportedToTheDelegate(_ removal: Removal) async {
        let removed = LockIsolated<[Set<Data>]>([])
        let now = LockIsolated(t0)
        let destinationStore = DestinationStore.inMemory()
        let store = makeTransport(removed, now: now, store: destinationStore)
        let (raw, dest) = announce(Identity())
        await store.send(.interfaceConnected(lan, .auto))
        await store.send(.received(lan, raw))
        await store.receive(.delegate(.pathLearned(destinationHash: dest, hops: 0)))
        await store.finish()
        #expect(removed.value.isEmpty)

        switch removal {
        case .cull:
            await store.send(.interfaceDisconnected(lan))
        case .expiry:
            now.setValue(t0 + Transport.pathExpiry(forMode: .full) + 1)
            await store.send(.maintenanceTick)
        case .drop:
            await store.send(.dropPath(destinationHash: dest))
        }
        await store.receive(.delegate(.pathsRemoved(destinationHashes: [dest])))
        await store.finish()

        #expect(removed.value == [[dest]])
        #expect(store.state.learned[dest] == nil)
        // An expired route's blobs go with it, as before; a culled or dropped route's are kept so
        // a copy of its announce is told apart from a new one (`removeRoutes`).
        #expect((store.state.announceBlobs[dest] == nil) == (removal == .expiry))
        #expect(await destinationStore.load([dest]).first?.learned == nil)
    }

    /// The LAN peer flaps: it is evicted and comes back under the same id. The route does not come
    /// back with the id (reference spawns a new peer interface, AutoInterface.py:598-603, and the old
    /// path went with the old one); the next answer, a copy of the announce already taken, teaches it
    /// again.
    @Test func aRouteCulledOnAFlapIsRelearnedFromTheNextAnswer() async {
        let removed = LockIsolated<[Set<Data>]>([])
        let now = LockIsolated(t0)
        let store = makeTransport(removed, now: now)
        let (raw, dest) = announce(Identity())
        await store.send(.interfaceConnected(lan, .auto))
        await store.send(.received(lan, raw))
        await store.receive(.delegate(.pathLearned(destinationHash: dest, hops: 0)))

        await store.send(.interfaceDisconnected(lan))
        await store.send(.interfaceConnected(lan, .auto))
        #expect(store.state.learned[dest] == nil)
        #expect(store.state.reachableLearned(dest) == nil)

        await store.send(.received(lan, hubCopy(of: raw, asPathResponse: true)))
        await store.receive(.delegate(.pathConfirmed(destinationHash: dest, hops: 1)))
        #expect(store.state.learned[dest]?.interfaceID == lan)
        #expect(store.state.reachableLearned(dest) != nil)
        #expect(removed.value == [[dest]])
    }

    /// The bound on what a cull keeps: the blob ring of a culled route goes when its known row does,
    /// so a destination that never comes back leaves nothing behind.
    @Test func aCulledRoutesBlobsGoWithItsKnownRow() async {
        let removed = LockIsolated<[Set<Data>]>([])
        let now = LockIsolated(t0)
        let store = makeTransport(removed, now: now)
        let (raw, dest) = announce(Identity())
        await store.send(.interfaceConnected(lan, .auto))
        await store.send(.received(lan, raw))
        await store.send(.interfaceDisconnected(lan))
        await store.finish()
        #expect(store.state.learned[dest] == nil)                // culled
        #expect(store.state.announceBlobs[dest] != nil)          // its blobs kept at the cull

        now.setValue(t0 + Transport.knownDestinationExpiry + 1)
        await store.send(.maintenanceTick)
        #expect(store.state.knownDestinations[dest] == nil)
        #expect(store.state.announceBlobs[dest] == nil)
    }

    /// A route learned and culled at once: Transport's save of the route and its removal run in
    /// separate effects, and here the save is held until the removal has run, the order the
    /// scheduler may pick. The store still ends without the row, and a later, different route
    /// (the hub's copy) is stored.
    @Test func aRouteLearnedAndCulledAtOnceLeavesNoRowEvenWhenItsSaveLandsLast() async {
        let removed = LockIsolated<[Set<Data>]>([])
        let now = LockIsolated(t0)
        let inner = DestinationStore.inMemory()
        let removalRan = SaveGate()
        let gated = DestinationStore(
            save: { records in
                await removalRan.wait()
                await inner.save(records)
            },
            load: inner.load, expire: inner.expire, flush: inner.flush,
            ingest: inner.ingest, loadPage: inner.loadPage,
            removePaths: { records in
                await inner.removePaths(records)
                await removalRan.open()
            })
        let store = makeTransport(removed, now: now, store: gated)
        let (raw, dest) = announce(Identity())
        await store.send(.interfaceConnected(lan, .auto))
        await store.send(.interfaceConnected(hub, .tcpClient))
        await store.send(.received(lan, raw))
        await store.send(.interfaceDisconnected(lan))
        await store.finish()

        #expect(removed.value == [[dest]])
        #expect(await removalRan.saveWaited, "the save really landed after the removal")
        #expect(await inner.load([dest]).first?.learned == nil, "the late save did not write the route back")

        await store.send(.received(hub, hubCopy(of: raw, asPathResponse: true)))
        await store.finish()
        #expect(await inner.load([dest]).first?.learned?.interfaceID == hub, "a later route is stored")
    }

    /// The in-memory store's memory of a removed row (kept so a save that lands late is dropped) is
    /// bounded: `expire` forgets it once the row is past the learned cutoff. Up to and at the cutoff
    /// it is kept, so an identical late save (a frozen clock's: same row, same `learnedAt`) is still
    /// caught; past it, a save is written as any other, and the next sweep expires it.
    @Test func aRemovedRowsMemoryIsForgottenOncePastTheLearnedCutoff() async {
        let store = DestinationStore.inMemory()
        let dest = Data(repeating: 0x42, count: 16)
        let row = LearnedDestination(identity: Identity(), appData: nil, interfaceID: lan, hops: 1,
                                     nextHop: nil, announceEmitted: 100, learnedAt: t0)
        let record = DestinationStore.Record(hash: dest, learned: row)

        await store.removePaths([record])   // removed before its save landed
        await store.expire(.init(learnedBefore: t0, knownBefore: t0, peersBefore: t0))
        await store.save([record])
        #expect(await store.load([dest]).first?.learned == nil, "at the cutoff the late save is still dropped")

        await store.removePaths([record])
        await store.expire(.init(learnedBefore: t0 + 1, knownBefore: t0, peersBefore: t0))
        await store.save([record])
        #expect(await store.load([dest]).first?.learned == row, "past the cutoff the memory is gone")
    }

    /// An interface removed for good (a TCP-client slot dropped, a radio slot removed) takes its
    /// routes, whatever its kind: reference `_detach_interface` removes it from Transport
    /// (Reticulum.py:886-902) and the cull takes its paths. Before that, its drop kept them.
    @Test func anInterfaceRemovedForGoodTakesItsRoutes() async {
        let removed = LockIsolated<[Set<Data>]>([])
        let now = LockIsolated(t0)
        let destinationStore = DestinationStore.inMemory()
        let store = makeTransport(removed, now: now, store: destinationStore)
        let (onHub, hubDest) = announce(Identity())
        let (onLAN, lanDest) = announce(Identity())
        await store.send(.interfaceConnected(hub, .tcpClient))
        await store.send(.interfaceConnected(lan, .auto))
        await store.send(.received(hub, onHub))
        await store.send(.received(lan, onLAN))
        await store.send(.interfaceDisconnected(hub))
        await store.finish()
        #expect(store.state.learned[hubDest] != nil, "a client's drop keeps its route")

        await store.send(.interfaceRemoved(hub))
        await store.finish()
        #expect(removed.value == [[hubDest]])
        #expect(store.state.learned[hubDest] == nil)
        #expect(await destinationStore.load([hubDest]).first?.learned == nil)
        #expect(store.state.learned[lanDest]?.interfaceID == lan, "only the removed interface's routes go")
    }

    /// The guard: a departure takes only the routes on the interface that went. A route on another
    /// LAN peer stays with its blobs (so its replay is still a replay), and so does a route on a
    /// client interface that dropped, which reference keeps while it reconnects
    /// (TCPInterface.py:431-433): a hub socket blip must not cost every route learned through it.
    @Test func aRouteOnALiveInterfaceIsNotCulled() async {
        let removed = LockIsolated<[Set<Data>]>([])
        let now = LockIsolated(t0)
        let store = makeTransport(removed, now: now)
        let (onLAN, lanDest) = announce(Identity())
        let (onOtherLAN, otherDest) = announce(Identity())
        let (onHub, hubDest) = announce(Identity())
        await store.send(.interfaceConnected(lan, .auto))
        await store.send(.interfaceConnected(otherLAN, .auto))
        await store.send(.interfaceConnected(hub, .tcpClient))
        await store.send(.received(lan, onLAN))
        await store.send(.received(otherLAN, onOtherLAN))
        await store.send(.received(hub, onHub))
        await store.finish()

        await store.send(.interfaceDisconnected(otherLAN))
        await store.send(.interfaceDisconnected(hub))
        now.setValue(t0 + 5)
        await store.send(.maintenanceTick)
        await store.finish()

        #expect(removed.value == [[otherDest]])
        #expect(store.state.learned[otherDest] == nil)
        #expect(store.state.learned[lanDest]?.interfaceID == lan)
        #expect(store.state.announceBlobs[lanDest] != nil)
        #expect(store.state.learned[hubDest]?.interfaceID == hub)
        #expect(store.state.announceBlobs[hubDest] != nil)
        // The client comes back under its id and the route it held is usable again.
        await store.send(.interfaceConnected(hub, .tcpClient))
        #expect(store.state.reachableLearned(hubDest) != nil)
    }
}
