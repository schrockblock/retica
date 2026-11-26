import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCATransport

// Fixtures for the working-set (stage 3) tests of LXMFNode. The node test target cannot see the
// transport test target's fixtures, so these are its own, modelled on `makeNode` in
// DestinationPeerSaveTests (not moved).

let wsT0 = Date(timeIntervalSince1970: 1_700_000_000)
let wsIface = InterfaceID("ws-node-iface")

/// Records the destination sets of every `.delegate(.destinationsLoaded)` the node sends, in a
/// reducer, so a test can tell none named a hash (with exhaustivity off, `receive` skips actions).
struct WSDelegateRecorder: Reducer {
    typealias State = LXMFNode.State
    typealias Action = LXMFNode.Action
    let loads: LockIsolated<[Set<Data>]>

    var body: some Reducer<State, Action> {
        Reduce { _, action in
            if case let .delegate(.destinationsLoaded(hashes)) = action { loads.withValue { $0.append(hashes) } }
            return .none
        }
        LXMFNode()
    }
}

/// An LXMFNode on interface `wsIface` in `mode`, with `destinations` as its store, both clocks at
/// `wsT0` and exhaustivity off. `recordingLoadsIn` collects every `.destinationsLoaded` delegate.
@MainActor
func wsNode(_ destinations: DestinationStore, mode: Transport.TableMode = .workingSet,
            recordingLoadsIn loads: LockIsolated<[Set<Data>]> = LockIsolated([])) async -> TestStoreOf<LXMFNode> {
    let store = TestStore(initialState: LXMFNode.State(identity: Identity(), endpoint: TransportEndpoint.State())) {
        WSDelegateRecorder(loads: loads)
    } withDependencies: {
        $0.continuousClock = TestClock()
        $0.date = .constant(wsT0)
        $0.transportDate = DateGenerator { wsT0 }
        $0.uuid = .incrementing
        $0.destinationStore = destinations
    }
    store.exhaustivity = .off
    await store.send(.endpoint(.transport(.interfaceConnected(wsIface, .tcp))))
    await store.send(.endpoint(.transport(.setTableMode(mode))))
    return store
}

/// `peer`'s `lxmf.delivery` destination hash.
func wsHash(_ peer: Identity) -> Data { LXMessage.deliveryHash(identityHash: peer.hash) }

/// A stored record for `peer`'s delivery destination, every part heard at `at`: a known row (with
/// `ratchet`, received at `at`), a learned row on `wsIface` when `path`, and a peer row carrying
/// `name` and `stampCost`.
func wsDeliveryRecord(of peer: Identity, name: String? = "Alice", stampCost: Double? = 8,
                      ratchet: Data? = nil, path: Bool = true, at: Date = wsT0) -> DestinationStore.Record {
    let hash = wsHash(peer)
    let appData = LXMFAnnounceData.pack(displayName: name, stampCost: stampCost, ratchet: ratchet != nil)
    let compression = LXMFAnnounceData.parse(appData)?.supportsCompression ?? false
    return DestinationStore.Record(
        hash: hash,
        known: KnownDestination(identity: peer, appData: appData, lastHeard: at,
                                ratchet: ratchet, ratchetReceived: ratchet == nil ? nil : at),
        learned: path ? LearnedDestination(identity: peer, appData: appData, interfaceID: wsIface, hops: 1,
                                           nextHop: hash, announceEmitted: UInt64(at.timeIntervalSince1970),
                                           learnedAt: at) : nil,
        peer: DestinationStore.Peer(displayName: name, stampCost: stampCost,
                                    supportsCompression: compression, learnedAt: at))
}

/// `peer`'s raw LXMF delivery announce, display name "Alice", emitted at `emitted` (seconds).
func wsDeliveryAnnounce(of peer: Identity, stampCost: Double?, emitted: UInt64) -> Data {
    let dest = Destination(kind: .single, direction: .in, appName: LXMessage.appName,
                           aspects: LXMessage.deliveryAspects, identity: peer)!
    let randomHash = Announce.randomHash(now: emitted, randomPrefix: Data(repeating: 0x03, count: 5))
    let payload = Announce.buildPayload(identity: peer, destinationHash: dest.hash, nameHash: dest.nameHash,
                                        randomHash: randomHash,
                                        appData: LXMFAnnounceData.pack(displayName: "Alice", stampCost: stampCost))
    return try! Packet.announce(from: dest, payload: payload).packed()
}

/// Opens once; every `wait()` before that suspends until `open()`.
actor WSGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        isOpen = true
        let waiting = waiters
        waiters = []
        for waiter in waiting { waiter.resume() }
    }
}

/// An in-memory store whose `load` reads the rows when called and answers only once the test calls
/// `release()`.
func wsGatedStore() -> (store: DestinationStore, release: @Sendable () async -> Void) {
    let base = DestinationStore.inMemory()
    let gate = WSGate()
    var store = base
    store.load = { hashes in
        let records = await base.load(hashes)
        await gate.wait()
        return records
    }
    return (store, { await gate.open() })
}
