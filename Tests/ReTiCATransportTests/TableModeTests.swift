import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCATransport
@testable import ReTiCA

// Stage 3 (working set), Task 4: switching between full-table and normal mode, the chunked
// full-table load from the store, chunked keyed loads, and the sliced maintenance sweep.

private let i1 = InterfaceID("i1")

/// An in-memory store whose `loadPage` waits until the test calls `release()` (keyed `load` does
/// not wait). `base` is the same rows without the gate.
private func tmGatedPageStore() -> (store: DestinationStore, release: @Sendable () async -> Void) {
    let base = DestinationStore.inMemory()
    let gate = WSGate()
    var store = base
    store.loadPage = { after, limit in
        await gate.wait()
        return await base.loadPage(after, limit)
    }
    return (store, { await gate.open() })
}

/// `count` stored records, each with its own identity and a random hash, heard at `wsT0`.
private func tmStoredRecords(_ count: Int) -> [DestinationStore.Record] {
    (0..<count).map { _ in
        let hash = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        return wsStored(identity: Identity(), hash: hash, emitted: 100, hops: 2)
    }
}

/// Matches a `.destinationsLoaded` with `requested` hashes requested and `records` records.
private func tmLoaded(requested: Int, records: Int? = nil) -> (Transport.Action) -> Bool {
    { action in
        guard case let .destinationsLoaded(req, recs) = action else { return false }
        return req.count == requested && (records == nil || recs.count == records)
    }
}

/// A Transport whose learned table holds `rows` already-expired paths: 16 per piece when `rows` is
/// 4 096 (piece = the hash's first byte), one identity shared by all.
@MainActor
private func tmExpiredTable(_ rows: Int) -> TestStoreOf<Transport> {
    let identity = Identity()
    var learned: [Data: LearnedDestination] = [:]
    for n in 0..<rows {
        // First byte = piece, the rest makes the hash unique within it.
        var hash = Data([UInt8(n % 256), UInt8(n / 256)])
        hash.append(Data(repeating: 0x5A, count: 14))
        learned[hash] = LearnedDestination(identity: identity, appData: nil, interfaceID: i1, hops: 1,
                                           nextHop: hash, announceEmitted: 1,
                                           learnedAt: wsT0 - Transport.pathExpiry - 60)
    }
    var state = Transport.State()
    state.learned = SplitDictionary(learned)
    let store = TestStore(initialState: state) { Transport() } withDependencies: {
        $0.transportDate = DateGenerator { wsT0 }
    }
    store.exhaustivity = .off
    return store
}

@Suite @MainActor struct TableModeTests {

    @Test func tableModeTheDefaultIsFull() {
        #expect(Transport.State().tableMode == .full)
    }

    @Test func tableModeSwitchingToFullLoadsEveryStoredRowInChunks() async {
        let destinations = DestinationStore.inMemory()
        await destinations.save(tmStoredRecords(150))
        let store = await wsTransport(destinations, now: LockIsolated(wsT0))

        await store.send(.setTableMode(.full))
        #expect(store.state.tableMode == .full)
        #expect(store.state.fullTableLoading)
        await store.receive(tmLoaded(requested: 0, records: 64))
        await store.receive(tmLoaded(requested: 0, records: 64))
        await store.receive(tmLoaded(requested: 0, records: 22))
        await store.receive(\.fullTableLoadFinished)
        await store.receive(\.delegate.fullTableLoaded)
        #expect(store.state.learned.count == 150)
        #expect(store.state.knownDestinations.count == 150)
        #expect(store.state.fullTableLoading == false)
    }

    @Test func tableModeAnAnnounceDuringTheFullLoadTakesTheStatePath() async {
        let (destinations, release) = tmGatedPageStore()
        await destinations.save(tmStoredRecords(10))
        let identity = Identity()
        let stranger = wsAnnounce(identity: identity, emitted: 100)
        // The store holds an older row for the stranger: the page load must not roll it back.
        await destinations.save([wsStored(identity: identity, hash: stranger.hash, emitted: 50, hops: 3)])
        let store = await wsTransport(destinations, now: LockIsolated(wsT0))

        await store.send(.setTableMode(.full))
        #expect(store.state.tableMode == .full)              // at once, before any page
        await store.send(.received(i1, stranger.raw))
        // Before the gated pages are released: the announce took the state path.
        await store.receive(.delegate(.pathLearned(destinationHash: stranger.hash, hops: 2)))
        #expect(store.state.learned[stranger.hash]?.announceEmitted == 100)
        await release()
        await store.receive(\.delegate.fullTableLoaded)
        #expect(store.state.learned[stranger.hash]?.announceEmitted == 100)
        #expect(store.state.learned.count == 11)
    }

    @Test func tableModeSwitchingBackDropsEverythingOutsideTheSet() async {
        let destinations = DestinationStore.inMemory()
        let records = tmStoredRecords(150)
        await destinations.save(records)
        let a = records[3].hash
        let b = records[97].hash
        let store = await wsTransport(destinations, now: LockIsolated(wsT0))
        await store.send(.addToWorkingSet([a, b]))
        await store.receive(\.destinationsLoaded)

        await store.send(.setTableMode(.full))
        await store.receive(\.delegate.fullTableLoaded)
        // A stranger heard in full mode: path, blobs and announce cache entry.
        let stranger = wsAnnounce(identity: Identity(), emitted: 100)
        await store.send(.received(i1, stranger.raw))
        #expect(store.state.learned.count == 151)
        #expect(!store.state.announceCache.isEmpty)

        await store.send(.setTableMode(.workingSet))
        #expect(store.state.tableMode == .workingSet)
        #expect(Set(store.state.learned.keys) == [a, b])
        #expect(Set(store.state.knownDestinations.keys) == [a, b])
        #expect(Set(store.state.announceBlobs.keys).isSubset(of: [a, b]))
        #expect(store.state.announceCache.isEmpty)
    }

    @Test func tableModeSwitchingBackDuringTheLoadStopsIt() async {
        let (destinations, release) = tmGatedPageStore()
        await destinations.save(tmStoredRecords(150))
        let store = await wsTransport(destinations, now: LockIsolated(wsT0))

        await store.send(.setTableMode(.full))
        #expect(store.state.fullTableLoading)
        await store.send(.setTableMode(.workingSet))
        #expect(store.state.fullTableLoading == false)
        await store.skipReceivedActions(strict: false)

        store.exhaustivity = .on
        await release()
        await store.finish()
        #expect(store.state.learned.count == 0)
        // Exhaustive: this send fails if any page or `.fullTableLoaded` arrived after the switch.
        await store.send(.setTableMode(.workingSet))
    }

    @Test func tableModeSettingTheSameModeTwiceDoesNothing() async {
        let destinations = DestinationStore.inMemory()
        await destinations.save(tmStoredRecords(5))
        let store = await wsTransport(destinations, now: LockIsolated(wsT0))
        let a = wsAnnounce(identity: Identity(), emitted: 100)
        await store.send(.addToWorkingSet([a.hash]))
        await store.receive(\.destinationsLoaded)
        await store.send(.received(i1, a.raw))
        await store.skipReceivedActions(strict: false)

        store.exhaustivity = .on
        await store.send(.setTableMode(.workingSet))         // no state change, no effect
        await store.finish()

        store.exhaustivity = .off
        await store.send(.setTableMode(.full))
        await store.receive(\.delegate.fullTableLoaded)
        await store.skipReceivedActions(strict: false)

        store.exhaustivity = .on
        let before = store.state
        await store.send(.setTableMode(.full))               // no state change, no effect
        await store.finish()
        #expect(store.state == before)
    }

    @Test func tableModeAHashAddedDuringTheFullLoadIsLoadedByKey() async {
        let (destinations, release) = tmGatedPageStore()
        await destinations.save(tmStoredRecords(10))
        let identity = Identity()
        let x = wsAnnounce(identity: identity, emitted: 100).hash
        await destinations.save([wsStored(identity: identity, hash: x, emitted: 100, hops: 2)])
        let store = await wsTransport(destinations, now: LockIsolated(wsT0))

        await store.send(.setTableMode(.full))
        await store.send(.addToWorkingSet([x]))
        #expect(store.state.rowsLoaded(for: x) == false)
        await store.receive(tmLoaded(requested: 1))
        #expect(store.state.fullTableLoading)                // the pages have not finished
        #expect(store.state.learned[x] != nil)
        #expect(store.state.rowsLoaded(for: x))
        await release()
        await store.receive(\.delegate.fullTableLoaded)
    }

    @Test func tableModeALargeKeyedLoadArrivesInChunks() async {
        let store = await wsTransport(DestinationStore.inMemory(), now: LockIsolated(wsT0))
        let hashes = Set(tmStoredRecords(150).map(\.hash))

        await store.send(.addToWorkingSet(hashes))
        await store.receive(tmLoaded(requested: 64))
        await store.receive(tmLoaded(requested: 64))
        await store.receive(tmLoaded(requested: 22))
        #expect(store.state.loadingDestinations.isEmpty)
    }

    @Test func tableModeALargeTableIsSweptInSlices() async {
        let store = tmExpiredTable(4_096)
        #expect(store.state.learned.count == 4_096)
        // Only a host that manages table modes gets the sliced sweep; the mode it names is moot.
        await store.send(.setTableMode(.full))
        await store.send(.maintenanceTick)
        #expect(store.state.learned.count == 4_096 - 16 * 16)
        for _ in 0..<15 { await store.send(.maintenanceTick) }
        #expect(store.state.learned.isEmpty)
    }

    @Test func tableModeASmallTableIsSweptWhole() async {
        let store = tmExpiredTable(100)
        await store.send(.maintenanceTick)
        #expect(store.state.learned.isEmpty)
    }
}
