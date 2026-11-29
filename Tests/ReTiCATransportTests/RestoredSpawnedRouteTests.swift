import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCATransport
@testable import ReTiCA

// IS-30: a route restored from storage on a SPAWNED interface (an AutoInterface peer, an accepted
// TCP-server connection, a BLE peer) of an earlier process. Such an interface never exists
// at a launch, and `tcpserver:N` is numbered from 1 in each process, so the id is issued again to
// whoever connects first. Reference drops a path entry whose interface is absent at load (RNS 1.6.0
// Transport.py:534-581; :555, :565, :581). `Transport.restoredRouteUsable` is the rule.
//
// Every path that puts stored rows into `learned` is driven: the host's `.rehydrateLearnedDestinations`,
// the keyed load (`.addToWorkingSet` -> `.destinationsLoaded`) and the full-table load
// (`.setTableMode(.full)` -> `.destinationsLoaded` pages). The ingest of an announce outside the
// working set reads a stored row to judge the announce, so it is driven too.
//
// Matrix (interface of the stored route x what is registered at the restore):
//  - spawned id, nothing registered under it (auto:, tcpserver:, ble:)   -> dropped, known row kept
//  - configured id, not yet registered (tcp, rnode:, meshtastic:)         -> kept
//  - spawned id, registered now, route older than this connection         -> dropped (id reissued)
//  - spawned id, registered now, route learned since it connected         -> kept (a mid-process reload)
//    boundary: learned AT the connect (frozen clocks) -> kept; learned 0.4 ms after it and read back
//    truncated to the millisecond (ReTiCAMsgr's store), so 0.4 ms "before" -> kept;
//    1 s before -> dropped (test 3's side)
//  - configured id, registered now                                         -> kept (covered by the
//    existing working-set tests, which all restore on the registered "i1")

private let hub = InterfaceID("i1")
private let autoPeer = InterfaceID("auto:en0/fe80::2")
private let listenerConn = InterfaceID("tcpserver:1")
private let blePeer = InterfaceID("ble:00112233445566778899aabbccddeeff")
private let tcpClient = InterfaceID("tcp")
private let rnode = InterfaceID("rnode:7B0C6B9E-4C8B-4E36-9C55-3F1D7A1B2C3D")
private let meshtastic = InterfaceID("meshtastic:0E6A3F0A-2B2C-4F1B-8B0C-6F2D5E4A3B21")

/// Each path that restores stored routes into `learned`.
enum RestorePath: String, CaseIterable, CustomTestStringConvertible {
    case rehydrate, keyedLoad, fullTableLoad
    var testDescription: String { rawValue }
}

/// A stored record for a fresh identity's `app.svc` destination, its route on `interfaceID`,
/// learned (and heard) at `learnedAt`.
private func record(on interfaceID: InterfaceID, emitted: UInt64 = 200,
                    learnedAt: Date = wsT0) -> (record: DestinationStore.Record, identity: Identity) {
    let identity = Identity()
    let hash = wsAnnounce(identity: identity, emitted: emitted).hash
    let record = DestinationStore.Record(
        hash: hash,
        known: KnownDestination(identity: identity, appData: Data("meta".utf8), lastHeard: learnedAt),
        learned: LearnedDestination(identity: identity, appData: Data("meta".utf8),
                                    interfaceID: interfaceID, hops: 0, nextHop: hash,
                                    announceEmitted: emitted, learnedAt: learnedAt))
    return (record, identity)
}

/// `raw` re-sent as a hub's path response (HEADER_2, context PATH_RESPONSE, 1 hop).
private func pathResponse(_ raw: Data) -> Data {
    let orig = Packet(raw: raw)!
    return try! Packet(headerType: .header2, packetType: .announce, transportType: .transport,
                       destinationType: orig.destinationType, context: .pathResponse,
                       contextFlag: orig.contextFlag, hops: 1, destinationHash: orig.destinationHash,
                       transportId: Data(repeating: 0x77, count: 16), payload: orig.payload).packed()
}

/// A Transport on "i1" whose store holds `records`, with `connect` registered (spawned) at `now`,
/// after which the records are restored through `path`. Returns the store for later reads.
@MainActor
private func restored(_ records: [DestinationStore.Record], through path: RestorePath,
                      connecting connect: [InterfaceID] = [], now: Date = wsT0 + 100)
async -> (transport: TestStoreOf<Transport>, destinations: DestinationStore) {
    let destinations = DestinationStore.inMemory()
    await destinations.save(records)
    let clock = LockIsolated(now)
    let transport = await wsTransport(destinations, now: clock)
    for id in connect { await transport.send(.interfaceConnected(id, .auto)) }
    switch path {
    case .rehydrate:
        var rows: [Data: LearnedDestination] = [:]
        var known: [Data: KnownDestination] = [:]
        for r in records {
            rows[r.hash] = r.learned
            known[r.hash] = r.known
        }
        await transport.send(.rehydrateKnownDestinations(known))
        await transport.send(.rehydrateLearnedDestinations(rows))
    case .keyedLoad:
        await transport.send(.addToWorkingSet(Set(records.map(\.hash))))
        await transport.receive(\.destinationsLoaded)
    case .fullTableLoad:
        await transport.send(.setTableMode(.full))
        await transport.receive(\.fullTableLoadFinished)
    }
    await transport.finish()
    return (transport, destinations)
}

@Suite @MainActor struct RestoredSpawnedRouteTests {

    @Test(arguments: RestorePath.allCases)
    func aRouteOnASpawnedInterfaceOfAnEarlierProcessIsDroppedAndThePeerIsStillKnown(_ path: RestorePath) async {
        let rows = [record(on: autoPeer), record(on: listenerConn), record(on: blePeer)]
        let (transport, _) = await restored(rows.map(\.record), through: path)
        for (r, identity) in rows {
            let on = r.learned!.interfaceID.rawValue
            #expect(transport.state.learned[r.hash] == nil, "route on \(on) restored")
            #expect(transport.state.knownDestinations[r.hash]?.identity.publicKey == identity.publicKey,
                    "known row for the peer on \(on) lost")
            #expect(transport.state.recall(destinationHash: r.hash)?.publicKey == identity.publicKey,
                    "identity of the peer on \(on) not recalled")
        }
    }

    @Test(arguments: RestorePath.allCases)
    func aRouteOnAConfiguredInterfaceIsRestoredBeforeThatInterfaceConnects(_ path: RestorePath) async {
        let rows = [record(on: tcpClient), record(on: rnode), record(on: meshtastic)]
        let (transport, _) = await restored(rows.map(\.record), through: path)
        for (r, _) in rows {
            #expect(transport.state.learned[r.hash] == r.learned,
                    "route on \(r.learned!.interfaceID.rawValue) not restored")
        }
    }

    @Test(arguments: RestorePath.allCases)
    func aRouteOnAConnectionIdIssuedAgainInThisProcessIsDropped(_ path: RestorePath) async {
        // Carol took `tcpserver:1` (and a LAN peer came back under its old id) before the load
        // landed; the stored routes are Bob's, learned in the earlier process.
        let rows = [record(on: listenerConn), record(on: autoPeer)]
        let (transport, _) = await restored(rows.map(\.record), through: path,
                                            connecting: [listenerConn, autoPeer])
        for (r, identity) in rows {
            #expect(transport.state.learned[r.hash] == nil,
                    "route on the reissued \(r.learned!.interfaceID.rawValue) restored")
            #expect(transport.state.knownDestinations[r.hash]?.identity.publicKey == identity.publicKey)
        }
    }

    @Test(arguments: RestorePath.allCases)
    func aRouteLearnedOnALiveSpawnedInterfaceSinceItConnectedIsRestored(_ path: RestorePath) async {
        // The same process: the interfaces connected at T0 + 100, the routes were learned on them at
        // T0 + 150 (and saved), and they are read back at T0 + 200 (a destination rejoining the
        // working set). Reference never forgot them, so neither may this.
        let rows = [record(on: listenerConn, learnedAt: wsT0 + 150), record(on: autoPeer, learnedAt: wsT0 + 150),
                    record(on: blePeer, learnedAt: wsT0 + 150)]
        let destinations = DestinationStore.inMemory()
        await destinations.save(rows.map(\.record))
        let clock = LockIsolated(wsT0 + 100)
        let transport = await wsTransport(destinations, now: clock)
        for id in [listenerConn, autoPeer, blePeer] { await transport.send(.interfaceConnected(id, .auto)) }
        clock.setValue(wsT0 + 200)
        switch path {
        case .rehydrate:
            var learned: [Data: LearnedDestination] = [:]
            for (r, _) in rows { learned[r.hash] = r.learned }
            await transport.send(.rehydrateLearnedDestinations(learned))
        case .keyedLoad:
            await transport.send(.addToWorkingSet(Set(rows.map(\.record.hash))))
            await transport.receive(\.destinationsLoaded)
        case .fullTableLoad:
            await transport.send(.setTableMode(.full))
            await transport.receive(\.fullTableLoadFinished)
        }
        await transport.finish()
        for (r, _) in rows {
            #expect(transport.state.learned[r.hash] == r.learned,
                    "live route on \(r.learned!.interfaceID.rawValue) not restored")
        }
    }

    /// Both sides of the time clause's threshold, at the store's precision. The interfaces connect at
    /// C = T0 + 100.0004; the stored routes, read back at T0 + 200:
    ///  - learned at C exactly (frozen clocks): kept (`>=`, not `>`);
    ///  - learned 0.3 ms after C and read back from a millisecond store as T0 + 100.000, 0.4 ms
    ///    "before" C: kept (review of 842a968, finding 1: the app's GRDB columns hold milliseconds);
    ///  - learned exactly the default store precision (1 ms) before C, the threshold itself: kept;
    ///  - learned 1 s before C (an earlier incarnation): dropped.
    @Test(arguments: RestorePath.allCases)
    func aRouteLearnedAtTheConnectOrReadBackTruncatedToTheMillisecondIsRestored(_ path: RestorePath) async {
        let connectedAt = wsT0 + 100.0004
        let atConnect = [record(on: listenerConn, learnedAt: connectedAt), record(on: autoPeer, learnedAt: connectedAt),
                         record(on: blePeer, learnedAt: connectedAt)]
        let truncated = [record(on: listenerConn, learnedAt: wsT0 + 100), record(on: autoPeer, learnedAt: wsT0 + 100),
                         record(on: blePeer, learnedAt: wsT0 + 100)]
        // Exactly one store-precision step before the connect: the threshold itself, kept (`>=`).
        let edge = connectedAt.addingTimeInterval(-DestinationStore.defaultDatePrecision)
        let atEdge = [record(on: listenerConn, learnedAt: edge), record(on: autoPeer, learnedAt: edge),
                      record(on: blePeer, learnedAt: edge)]
        let older = [record(on: listenerConn, learnedAt: connectedAt - 1), record(on: autoPeer, learnedAt: connectedAt - 1),
                     record(on: blePeer, learnedAt: connectedAt - 1)]
        let all = atConnect + truncated + atEdge + older
        let destinations = DestinationStore.inMemory()
        await destinations.save(all.map(\.record))
        let clock = LockIsolated(connectedAt)
        let transport = await wsTransport(destinations, now: clock)
        for id in [listenerConn, autoPeer, blePeer] { await transport.send(.interfaceConnected(id, .auto)) }
        #expect(transport.state.interfaceConnectedAt[listenerConn] == connectedAt, "premise: the connect time")
        clock.setValue(wsT0 + 200)
        switch path {
        case .rehydrate:
            var learned: [Data: LearnedDestination] = [:]
            for (r, _) in all { learned[r.hash] = r.learned }
            await transport.send(.rehydrateLearnedDestinations(learned))
        case .keyedLoad:
            await transport.send(.addToWorkingSet(Set(all.map(\.record.hash))))
            await transport.receive(\.destinationsLoaded)
        case .fullTableLoad:
            await transport.send(.setTableMode(.full))
            await transport.receive(\.fullTableLoadFinished)
        }
        await transport.finish()
        for (r, _) in atConnect {
            #expect(transport.state.learned[r.hash] == r.learned,
                    "route learned at the connect on \(r.learned!.interfaceID.rawValue) not restored")
        }
        for (r, _) in truncated {
            #expect(transport.state.learned[r.hash] == r.learned,
                    "route read back truncated to the millisecond on \(r.learned!.interfaceID.rawValue) not restored")
        }
        for (r, _) in atEdge {
            #expect(transport.state.learned[r.hash] == r.learned,
                    "route one store-precision step before the connect on \(r.learned!.interfaceID.rawValue) not restored")
        }
        for (r, _) in older {
            #expect(transport.state.learned[r.hash] == nil,
                    "route 1 s older than the connect on \(r.learned!.interfaceID.rawValue) restored")
        }
    }

    /// The precision is the store's own declaration (`DestinationStore.datePrecision`, lib F-3), not a
    /// library constant. A host whose store keeps whole seconds: a peer connects at C = T0 + 100.7 and
    /// announces at T0 + 100.9, which reads back as T0 + 100, 0.7 s "before" C. An in-process reload
    /// keeps that live route (reference never reloads in-process, so it never loses it). A route of an
    /// earlier connection, 2 s before C, is still dropped. The ingest of an announce outside the
    /// working set judges the stored route at the same precision.
    @Test(arguments: RestorePath.allCases)
    func aStoreKeepingWholeSecondsKeepsALiveRouteOnAReload(_ path: RestorePath) async {
        let connectedAt = wsT0 + 100.7
        let live = [record(on: listenerConn, learnedAt: wsT0 + 100), record(on: autoPeer, learnedAt: wsT0 + 100),
                    record(on: blePeer, learnedAt: wsT0 + 100)]
        let older = [record(on: listenerConn, learnedAt: connectedAt - 2), record(on: autoPeer, learnedAt: connectedAt - 2),
                     record(on: blePeer, learnedAt: connectedAt - 2)]
        let all = live + older
        var destinations = DestinationStore.inMemory()
        destinations.datePrecision = 1
        await destinations.save(all.map(\.record))
        let clock = LockIsolated(connectedAt)
        let transport = await wsTransport(destinations, now: clock)
        for id in [listenerConn, autoPeer, blePeer] { await transport.send(.interfaceConnected(id, .auto)) }
        clock.setValue(wsT0 + 200)
        switch path {
        case .rehydrate:
            var learned: [Data: LearnedDestination] = [:]
            for (r, _) in all { learned[r.hash] = r.learned }
            await transport.send(.rehydrateLearnedDestinations(learned))
        case .keyedLoad:
            await transport.send(.addToWorkingSet(Set(all.map(\.record.hash))))
            await transport.receive(\.destinationsLoaded)
        case .fullTableLoad:
            await transport.send(.setTableMode(.full))
            await transport.receive(\.fullTableLoadFinished)
        }
        await transport.finish()
        for (r, _) in live {
            #expect(transport.state.learned[r.hash] == r.learned,
                    "live route read back to the whole second on \(r.learned!.interfaceID.rawValue) not restored")
        }
        for (r, _) in older {
            #expect(transport.state.learned[r.hash] == nil,
                    "route 2 s older than the connect on \(r.learned!.interfaceID.rawValue) restored")
        }
    }

    @Test func anIngestJudgesTheStoredRouteAtTheStoresPrecision() {
        let bob = Identity()
        let older = wsAnnounce(identity: bob, emitted: 100)
        let connectedAt = wsT0 + 100.7
        let stored = DestinationStore.Record(
            hash: older.hash,
            known: KnownDestination(identity: bob, appData: Data("meta".utf8), lastHeard: wsT0 + 100),
            learned: LearnedDestination(identity: bob, appData: Data("meta".utf8), interfaceID: listenerConn,
                                        hops: 0, nextHop: older.hash, announceEmitted: 200, learnedAt: wsT0 + 100))
        for (precision, usable) in [(1.0, true), (DestinationStore.defaultDatePrecision, false)] {
            let ingest = AnnounceIngest(raw: older.raw, interfaceID: hub, requiredStampValue: 0,
                                        enforceStamp: false, receivedAt: wsT0 + 150,
                                        interfaces: [hub: .tcp, listenerConn: .auto],
                                        interfaceConnectedAt: [hub: wsT0, listenerConn: connectedAt],
                                        storedDatePrecision: precision)
            let rows = AnnounceIngest.rows(for: ingest, stored: stored)
            // A usable stored route (emitted 200) outranks the older emission; an unusable one does not.
            #expect((rows?.learned == nil) == usable, "precision \(precision): \(String(describing: rows?.learned))")
        }
    }

    @Test(arguments: [RestorePath.keyedLoad, .fullTableLoad])
    func aDroppedRouteIsDeletedFromTheStoreAndItsKnownRowKept(_ path: RestorePath) async {
        let rows = [record(on: autoPeer), record(on: listenerConn), record(on: blePeer)]
        let kept = record(on: tcpClient)
        let (_, destinations) = await restored(rows.map(\.record) + [kept.record], through: path)
        for (r, _) in rows {
            let stored = await destinations.load([r.hash]).first
            #expect(stored?.learned == nil, "route on \(r.learned!.interfaceID.rawValue) still stored")
            #expect(stored?.known == r.known)
        }
        #expect(await destinations.load([kept.record.hash]).first?.learned == kept.record.learned)
    }

    /// The Not-sent mechanism (app matrix, orphanKilledCarolFirst toward the hub): Bob's restored
    /// route sat on `tcpserver:1`, now Carol's live connection, carrying Bob's newest announce, so the
    /// hub's answer to every path request (its cached, older emission) lost the recency rule.
    @Test func aHubsOlderCopyIsTakenWhenTheRestoredRouteWasOnAConnectionIdIssuedAgain() async {
        let bob = Identity()
        let newer = wsAnnounce(identity: bob, emitted: 200)
        let older = wsAnnounce(identity: bob, emitted: 100)
        let stored = DestinationStore.Record(
            hash: newer.hash,
            known: KnownDestination(identity: bob, appData: Data("meta".utf8), lastHeard: wsT0),
            learned: LearnedDestination(identity: bob, appData: Data("meta".utf8), interfaceID: listenerConn,
                                        hops: 0, nextHop: newer.hash, announceEmitted: 200, learnedAt: wsT0))
        let (transport, _) = await restored([stored], through: .keyedLoad, connecting: [listenerConn])
        await transport.send(.received(hub, pathResponse(older.raw)))
        await transport.finish()
        #expect(transport.state.learned[newer.hash]?.interfaceID == hub)
        #expect(transport.state.learned[newer.hash]?.announceEmitted == 100)
    }

    @Test func anIngestedAnnounceIsNotJudgedAgainstAStoredRouteOfAnEarlierProcess() {
        let bob = Identity()
        let older = wsAnnounce(identity: bob, emitted: 100)
        func stored(on id: InterfaceID) -> DestinationStore.Record {
            DestinationStore.Record(
                hash: older.hash,
                known: KnownDestination(identity: bob, appData: Data("meta".utf8), lastHeard: wsT0),
                learned: LearnedDestination(identity: bob, appData: Data("meta".utf8), interfaceID: id,
                                            hops: 0, nextHop: older.hash, announceEmitted: 200,
                                            learnedAt: wsT0))
        }
        let ingest = AnnounceIngest(raw: older.raw, interfaceID: hub, requiredStampValue: 0,
                                    enforceStamp: false, receivedAt: wsT0 + 100,
                                    interfaces: [hub: .tcp, listenerConn: .auto],
                                    interfaceConnectedAt: [hub: wsT0 + 50, listenerConn: wsT0 + 50])
        // A spawned route of an earlier process, unregistered or on an id issued again: not a route.
        for id in [autoPeer, listenerConn, blePeer] {
            let rows = AnnounceIngest.rows(for: ingest, stored: stored(on: id))
            #expect(rows?.learned?.interfaceID == hub, "stored route on \(id.rawValue) outranked the announce")
            #expect(rows?.learned?.announceEmitted == 100)
        }
        // A configured interface's route still wins the recency rule against an older emission.
        #expect(AnnounceIngest.rows(for: ingest, stored: stored(on: tcpClient))?.learned == nil)
    }

    @Test func anIngestThroughTheReducerCarriesTheLiveInterfaces() async {
        // End to end: the stored route is Bob's on `tcpserver:1` from an earlier process; Carol holds
        // the id now; an older emission arrives on the hub for Bob, who is outside the working set.
        let bob = Identity()
        let older = wsAnnounce(identity: bob, emitted: 100)
        let destinations = DestinationStore.inMemory()
        await destinations.save([DestinationStore.Record(
            hash: older.hash,
            known: KnownDestination(identity: bob, appData: Data("meta".utf8), lastHeard: wsT0),
            learned: LearnedDestination(identity: bob, appData: Data("meta".utf8), interfaceID: listenerConn,
                                        hops: 0, nextHop: older.hash, announceEmitted: 200, learnedAt: wsT0))])
        let transport = await wsTransport(destinations, now: LockIsolated(wsT0 + 100))
        await transport.send(.interfaceConnected(listenerConn, .auto))
        await transport.send(.received(hub, older.raw))
        await transport.finish()
        let after = await destinations.load([older.hash]).first?.learned
        #expect(after?.interfaceID == hub)
        #expect(after?.announceEmitted == 100)
    }
}
