import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCATransport
@testable import ReTiCA

// Stage 3 (working set), Task 3: normal mode in Transport. An announce for a destination outside the
// working set goes to the store and changes no state; a destination joins the set by
// `.addToWorkingSet`, `.requestPath` or `.send` and its rows are loaded from the store.

private let i1 = InterfaceID("i1")

/// A Transport on interface "i1" in `mode`, with `destinations` as its store and `now` as its clock.
@MainActor
func wsTransport(_ destinations: DestinationStore, now: LockIsolated<Date>,
                 mode: Transport.TableMode = .workingSet) async -> TestStoreOf<Transport> {
    let store = TestStore(initialState: Transport.State()) { Transport() } withDependencies: {
        $0.destinationStore = destinations
        $0.transportDate = DateGenerator { now.value }
    }
    store.exhaustivity = .off
    await store.send(.interfaceConnected(InterfaceID("i1")))
    await store.send(.setTableMode(mode))
    return store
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

/// An in-memory store whose `load` waits until the test calls `release()`. The rows are read when
/// `load` is called and answered on release: a store answers a load in the order it was asked, and
/// the load is asked in the reduce that adds the hash, before any later announce's save.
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

/// An in-memory store whose `load` waits FIRST and reads the rows only after `release()`, so a save
/// made while the load waits is in what it answers. `base` reads the rows without the gate.
func wsReadAfterReleaseStore() -> (store: DestinationStore, base: DestinationStore,
                                   release: @Sendable () async -> Void) {
    let base = DestinationStore.inMemory()
    let gate = WSGate()
    var store = base
    store.load = { hashes in
        await gate.wait()
        return await base.load(hashes)
    }
    return (store, base, { await gate.open() })
}

/// `raw` re-sent as a hub's path response (HEADER_2, context PATH_RESPONSE).
private func wsPathResponse(_ raw: Data) -> Data {
    let orig = Packet(raw: raw)!
    return try! Packet(headerType: .header2, packetType: .announce, transportType: .transport,
                       destinationType: orig.destinationType, context: .pathResponse,
                       contextFlag: orig.contextFlag, hops: 1, destinationHash: orig.destinationHash,
                       transportId: Data(repeating: 0x77, count: 16), payload: orig.payload).packed()
}

@Suite @MainActor struct WorkingSetTransportTests {

    @Test func workingSetAnAnnounceOutsideTheSetChangesNoStateAndReachesTheStore() async {
        let destinations = DestinationStore.inMemory()
        let now = LockIsolated(wsT0)
        let store = await wsTransport(destinations, now: now)
        let a = wsAnnounce(identity: Identity(), emitted: 100)

        store.exhaustivity = .on
        let before = store.state
        await store.send(.received(i1, a.raw))            // no state change expected, no action received
        await store.finish()
        #expect(store.state == before)                    // verdict cache and arrival counts included
        #expect(await destinations.load([a.hash]).first?.learned?.announceEmitted == 100)
    }

    @Test func workingSetAnAnnounceInsideTheSetBehavesAsToday() async {
        let destinations = DestinationStore.inMemory()
        let now = LockIsolated(wsT0)
        let store = await wsTransport(destinations, now: now)
        let a = wsAnnounce(identity: Identity(), emitted: 100)

        await store.send(.addToWorkingSet([a.hash]))
        await store.receive(\.destinationsLoaded)
        await store.send(.received(i1, a.raw))
        await store.receive(.delegate(.pathLearned(destinationHash: a.hash, hops: 2)))
        await store.receive(.delegate(.announceReceived(destinationHash: a.hash, hops: 2,
                                                        isPathResponse: false, appData: Data("meta".utf8))))
        await store.finish()
        #expect(store.state.learned[a.hash] != nil)
        let saved = await destinations.load([a.hash]).first
        #expect(saved?.learned == store.state.learned[a.hash])
        #expect(saved?.known == store.state.knownDestinations[a.hash])
    }

    @Test func workingSetOurOwnAnnounceEchoIsStillReported() async {
        let destinations = DestinationStore.inMemory()
        let now = LockIsolated(wsT0)
        let store = await wsTransport(destinations, now: now)
        let me = Identity()
        let dest = Destination(kind: .single, direction: .in, appName: "app", aspects: ["svc"], identity: me)!
        await store.send(.registerLocalDestination(dest))
        let ours = wsAnnounce(identity: me, emitted: 100)
        #expect(ours.hash == dest.hash)

        await store.send(.received(i1, wsPathResponse(ours.raw)))
        await store.receive(.delegate(.ownAnnounceEchoed(destinationHash: dest.hash, interfaceID: i1)))
    }

    @Test func workingSetAddingAHashLoadsItsRows() async {
        let destinations = DestinationStore.inMemory()
        let now = LockIsolated(wsT0)
        let identity = Identity()
        let R1 = wsRatchet()
        let a = wsAnnounce(identity: identity, emitted: 100)
        await destinations.save([wsStored(identity: identity, hash: a.hash, emitted: 100, hops: 2,
                                          ratchet: R1, ratchetReceived: wsT0)])
        let store = await wsTransport(destinations, now: now)

        await store.send(.addToWorkingSet([a.hash]))
        #expect(store.state.loadingDestinations == [a.hash])
        #expect(store.state.rowsLoaded(for: a.hash) == false)
        await store.receive(\.destinationsLoaded)
        #expect(store.state.learned[a.hash]?.announceEmitted == 100)
        #expect(store.state.knownDestinations[a.hash]?.ratchet == R1)
        #expect(store.state.rowsLoaded(for: a.hash))
    }

    @Test func workingSetAddingAHashTheStoreDoesNotKnowStillFinishesLoading() async {
        let destinations = DestinationStore.inMemory()
        let now = LockIsolated(wsT0)
        let store = await wsTransport(destinations, now: now)
        let hash = Data(repeating: 0x42, count: 16)

        await store.send(.addToWorkingSet([hash]))
        await store.receive(\.destinationsLoaded)
        #expect(store.state.rowsLoaded(for: hash))
        #expect(store.state.learned[hash] == nil)
        #expect(store.state.loadingDestinations.isEmpty)
    }

    @Test func workingSetAddingAHashInFullModeLoadsNothing() async {
        let destinations = DestinationStore.inMemory()
        let now = LockIsolated(wsT0)
        let identity = Identity()
        let a = wsAnnounce(identity: identity, emitted: 100)
        await destinations.save([wsStored(identity: identity, hash: a.hash, emitted: 50, hops: 2)])
        let store = await wsTransport(destinations, now: now, mode: .full)

        await store.send(.addToWorkingSet([a.hash]))
        #expect(store.state.workingSet.contains(a.hash))
        #expect(store.state.loadingDestinations.isEmpty)
        await store.finish()
        #expect(store.state.learned[a.hash] == nil)        // nothing was loaded
        // Full mode behaves as today: the announce is learned and its cache entry kept.
        await store.send(.received(i1, a.raw))
        #expect(store.state.learned[a.hash]?.announceEmitted == 100)
        #expect(store.state.announceCache[a.hash] != nil)
    }

    @Test func workingSetAnAnnounceDuringALoadKeepsTheNewerPathAndTheStoredRatchet() async {
        // stored: emitted 100, ratchet R1. Gated load. Add; receive an announce emitted 200 with no
        // ratchet; release.
        let (destinations, release) = wsGatedStore()
        let now = LockIsolated(wsT0)
        let identity = Identity()
        let R1 = wsRatchet()
        let stored = wsAnnounce(identity: identity, emitted: 100)
        await destinations.save([wsStored(identity: identity, hash: stored.hash, emitted: 100, hops: 2,
                                          ratchet: R1, ratchetReceived: wsT0)])
        let store = await wsTransport(destinations, now: now)

        await store.send(.addToWorkingSet([stored.hash]))
        now.setValue(wsT0 + 60)
        let newer = wsAnnounce(identity: identity, emitted: 200)
        await store.send(.received(i1, newer.raw))
        #expect(store.state.learned[stored.hash]?.announceEmitted == 200)
        await release()
        await store.receive(\.destinationsLoaded)
        #expect(store.state.learned[stored.hash]?.announceEmitted == 200)
        #expect(store.state.knownDestinations[stored.hash]?.ratchet == R1)
    }

    @Test func workingSetARequestedPathJoinsTheSetSoItsAnswerIsAccepted() async {
        let destinations = DestinationStore.inMemory()
        let now = LockIsolated(wsT0)
        let store = await wsTransport(destinations, now: now)
        let a = wsAnnounce(identity: Identity(), emitted: 100)

        await store.send(.requestPath(destinationHash: a.hash))
        #expect(store.state.workingSet.contains(a.hash))
        await store.receive(\.destinationsLoaded)
        await store.send(.received(i1, wsPathResponse(a.raw)))
        await store.receive(.delegate(.pathLearned(destinationHash: a.hash, hops: 1)))
    }

    @Test func workingSetRemovingAHashDropsItsRowsAndLaterAnnouncesStayOut() async {
        let destinations = DestinationStore.inMemory()
        let now = LockIsolated(wsT0)
        let identity = Identity()
        let store = await wsTransport(destinations, now: now)
        let a = wsAnnounce(identity: identity, emitted: 100)

        await store.send(.addToWorkingSet([a.hash]))
        await store.receive(\.destinationsLoaded)
        await store.send(.received(i1, a.raw))
        #expect(store.state.learned[a.hash] != nil)

        await store.send(.removeFromWorkingSet(a.hash))
        #expect(!store.state.workingSet.contains(a.hash))
        #expect(store.state.learned[a.hash] == nil)
        #expect(store.state.knownDestinations[a.hash] == nil)
        #expect(store.state.announceBlobs[a.hash] == nil)

        now.setValue(wsT0 + 60)
        let later = wsAnnounce(identity: identity, emitted: 300)
        await store.send(.received(i1, later.raw))
        await store.finish()
        #expect(store.state.learned[a.hash] == nil)
        #expect(store.state.knownDestinations[a.hash] == nil)
        #expect(await destinations.load([a.hash]).first?.learned?.announceEmitted == 300)
    }

    @Test func workingSetTheAnnounceCacheIsNotKeptInNormalMode() async {
        let a = wsAnnounce(identity: Identity(), emitted: 100)

        let normal = await wsTransport(DestinationStore.inMemory(), now: LockIsolated(wsT0))
        await normal.send(.addToWorkingSet([a.hash]))
        await normal.receive(\.destinationsLoaded)
        await normal.send(.received(i1, a.raw))
        #expect(normal.state.learned[a.hash] != nil)
        #expect(normal.state.announceCache.isEmpty)

        let full = await wsTransport(DestinationStore.inMemory(), now: LockIsolated(wsT0), mode: .full)
        await full.send(.received(i1, a.raw))
        #expect(full.state.learned[a.hash] != nil)
        #expect(!full.state.announceCache.isEmpty)
    }

    @Test func workingSetAnAnnounceDuringALoadKeepsTheStoredRatchetInTheStore() async {
        // stored: emitted 100, ratchet R1. The load waits first and reads after release, so the
        // announce's save (no ratchet, heard later) lands in the store before the read.
        let (destinations, base, release) = wsReadAfterReleaseStore()
        let now = LockIsolated(wsT0)
        let identity = Identity()
        let R1 = wsRatchet()
        let a = wsAnnounce(identity: identity, emitted: 100)
        await destinations.save([wsStored(identity: identity, hash: a.hash, emitted: 100, hops: 2,
                                          ratchet: R1, ratchetReceived: wsT0)])
        let store = await wsTransport(destinations, now: now)

        await store.send(.addToWorkingSet([a.hash]))
        now.setValue(wsT0 + 60)
        let newer = wsAnnounce(identity: identity, emitted: 200)
        await store.send(.received(i1, newer.raw))
        // Wait until the announce's save is in the store.
        for _ in 0..<1_000 {
            if await base.load([a.hash]).first?.known?.lastHeard == wsT0 + 60 { break }
            await Task.yield()
        }
        #expect(await base.load([a.hash]).first?.known?.lastHeard == wsT0 + 60)
        await release()
        await store.receive(\.destinationsLoaded)
        #expect(store.state.learned[a.hash]?.announceEmitted == 200)
        #expect(store.state.knownDestinations[a.hash]?.ratchet == R1)
        #expect(await destinations.load([a.hash]).first?.known?.ratchet == R1)
    }

    @Test func workingSetASendAddsTheDestinationToTheSet() async {
        let destinations = DestinationStore.inMemory()
        let now = LockIsolated(wsT0)
        let store = await wsTransport(destinations, now: now)
        let hash = Data(repeating: 0x43, count: 16)

        await store.send(.send(destinationHash: hash, plaintext: Data("hi".utf8)))
        #expect(store.state.workingSet.contains(hash))
        #expect(store.state.loadingDestinations == [hash])
        await store.receive(\.destinationsLoaded)
        #expect(store.state.rowsLoaded(for: hash))
    }

    @Test func workingSetAbsorbKeepsTheHeldRatchetWhenTheNewerKnownRowHasNone() {
        let identity = Identity()
        let R1 = wsRatchet()
        let hash = Data(repeating: 0x44, count: 16)
        var held = DestinationStore.Record(
            hash: hash, known: KnownDestination(identity: identity, appData: nil, lastHeard: wsT0,
                                                ratchet: R1, ratchetReceived: wsT0))
        held.absorb(DestinationStore.Record(
            hash: hash, known: KnownDestination(identity: identity, appData: Data("new".utf8),
                                                lastHeard: wsT0 + 60)))
        #expect(held.known?.ratchet == R1)
        #expect(held.known?.ratchetReceived == wsT0)
        #expect(held.known?.lastHeard == wsT0 + 60)
        #expect(held.known?.appData == Data("new".utf8))
    }

    @Test func workingSetALoadedRecordForARemovedHashIsIgnored() async {
        let now = LockIsolated(wsT0)
        let store = await wsTransport(DestinationStore.inMemory(), now: now)
        let identity = Identity()
        let a = wsAnnounce(identity: identity, emitted: 100)
        let r = wsStored(identity: identity, hash: a.hash, emitted: 100, hops: 2)

        await store.send(.destinationsLoaded(requested: [], records: [r]))
        #expect(store.state.learned[r.hash] == nil)
        #expect(store.state.knownDestinations[r.hash] == nil)
    }
}
