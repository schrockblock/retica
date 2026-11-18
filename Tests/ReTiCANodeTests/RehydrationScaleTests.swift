import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCAInterfaces
@testable import ReTiCATransport

/// The launch restores and the maintenance sweep stay linear in the table size (2026-11-18).
///
/// A device on a public network restores tens of thousands of learned destinations, known
/// destinations and learned peers at every launch. Each restore loop used to write every row into
/// the state's table directly (`state.learned[hash] = row`), and under `@ObservableState` every
/// such write copies the whole table: the macro's accessors keep the old value alive while the
/// property is mutated, so copy-on-write never finds the storage unique. A 33 000-row table took
/// over a minute to restore, on the main thread, with the UI frozen and taps landing on rows that
/// had moved. The loops now mutate a local copy and write it back once.
///
/// These tests bound the wall-clock time of each restore at a size the quadratic version cannot
/// meet by a wide margin (it needs tens of seconds where the linear one needs well under one), so
/// a machine under load does not make them flaky and a regression cannot slip past them.

private let scale = 20_000
private let injectedNow = Date(timeIntervalSince1970: 1_700_000_000)
private let interface = InterfaceID("tcp:hub.example:4242")
/// The linear restores take about 2 s for `scale` rows in a debug build on an Apple-silicon Mac
/// (the quadratic ones 25 s and more); the learned-peer restore is cheaper on both sides (0.1 s
/// against 7 s), so it gets a bound of its own.
private let bound: Duration = .seconds(8)
private let peerBound: Duration = .seconds(2)

/// Distinct identities, so every restored row is a distinct `lxmf.delivery` destination whose
/// identity the node also restores into the router (the per-row insert this guards against).
private let identities: [Identity] = (0..<scale).map { _ in Identity() }

private func deliveryHash(_ identity: Identity) -> Data {
    LXMessage.deliveryHash(identityHash: identity.hash)
}

private func learnedTable(learnedAt: Date) -> [Data: LearnedDestination] {
    var table: [Data: LearnedDestination] = [:]
    for (i, identity) in identities.enumerated() {
        table[deliveryHash(identity)] = LearnedDestination(
            identity: identity, appData: Data(repeating: 0x81, count: 40), interfaceID: interface,
            hops: 2, nextHop: Data(repeating: 1, count: 16), announceEmitted: UInt64(i), learnedAt: learnedAt)
    }
    return table
}

private func knownTable(lastHeard: Date) -> [Data: KnownDestination] {
    var table: [Data: KnownDestination] = [:]
    for identity in identities {
        table[deliveryHash(identity)] = KnownDestination(
            identity: identity, appData: Data(repeating: 0x81, count: 40), lastHeard: lastHeard,
            linkCost: 12, stampValue: nil, ratchet: Data(repeating: 7, count: 32), ratchetReceived: lastHeard)
    }
    return table
}

private func peerTable(learnedAt: Date) -> [Data: LXMFNode.LearnedPeer] {
    var table: [Data: LXMFNode.LearnedPeer] = [:]
    for (i, identity) in identities.enumerated() {
        table[deliveryHash(identity)] = LXMFNode.LearnedPeer(displayName: "Peer \(i)", stampCost: 8,
                                                            supportsCompression: true, learnedAt: learnedAt)
    }
    return table
}

@MainActor
private func makeStore(now: Date = injectedNow) -> TestStore<LXMFNode.State, LXMFNode.Action> {
    let ep = TCPEndpoint.State(host: "h", port: 4242, reconnectOnDrop: false)
    let node = LXMFNode.State(identity: Identity(), endpoint: ep)
    let store = TestStore(initialState: node) { LXMFNode() } withDependencies: {
        $0.date = .constant(now)
        $0.transportDate = .constant(now)
        $0.continuousClock = TestClock()
        $0.uuid = .incrementing
        $0.tcpConnection = TCPConnection(open: { _, _ in AsyncStream { _ in } }, send: { _ in }, close: { })
    }
    store.exhaustivity = .off
    return store
}

@MainActor
private func timed(_ body: @MainActor () async -> Void) async -> Duration {
    let clock = ContinuousClock()
    let start = clock.now
    await body()
    return start.duration(to: clock.now)
}

@MainActor @Test func restoringLearnedDestinationsIsLinearInTheTableSize() async {
    let store = makeStore()
    let table = learnedTable(learnedAt: injectedNow)
    let took = await timed {
        await store.send(.endpoint(.transport(.rehydrateLearnedDestinations(table))))
    }
    #expect(store.state.endpoint.transport.learned.count == scale)
    #expect(store.state.router.knownPaths.count == scale)
    #expect(store.state.router.knownIdentities.count == scale)
    #expect(took < bound, "restoring \(scale) learned destinations took \(took)")
}

@MainActor @Test func restoringKnownDestinationsIsLinearInTheTableSize() async {
    let store = makeStore()
    let table = knownTable(lastHeard: injectedNow)
    let took = await timed {
        await store.send(.endpoint(.transport(.rehydrateKnownDestinations(table))))
    }
    #expect(store.state.endpoint.transport.knownDestinations.count == scale)
    #expect(store.state.router.knownIdentities.count == scale)
    #expect(took < bound, "restoring \(scale) known destinations took \(took)")
}

@MainActor @Test func restoringLearnedPeersIsLinearInTheTableSize() async {
    let store = makeStore()
    let table = peerTable(learnedAt: injectedNow)
    let took = await timed {
        await store.send(.rehydrateLearnedPeers(table))
    }
    #expect(store.state.learnedPeers.count == scale)
    #expect(took < peerBound, "restoring \(scale) learned peers took \(took)")
}

/// The sweep that expires every restored row at once: as many removals as the restore had inserts.
@MainActor @Test func maintenanceSweepOfExpiredTablesIsLinearInTheTableSize() async {
    let store = makeStore()
    let learnedAt = injectedNow.addingTimeInterval(-Transport.pathExpiry - 60)
    let heard = injectedNow.addingTimeInterval(-Transport.knownDestinationExpiry - 60)
    // Restored under a clock at which they are fresh, so the restore keeps them; then swept
    // under the later clock, at which every one of them has expired.
    store.dependencies.transportDate = .constant(heard)
    store.dependencies.date = .constant(heard)
    await store.send(.endpoint(.transport(.rehydrateKnownDestinations(knownTable(lastHeard: heard)))))
    store.dependencies.transportDate = .constant(learnedAt)
    store.dependencies.date = .constant(learnedAt)
    await store.send(.endpoint(.transport(.rehydrateLearnedDestinations(learnedTable(learnedAt: learnedAt)))))
    #expect(store.state.endpoint.transport.learned.count == scale)
    #expect(store.state.endpoint.transport.knownDestinations.count == scale)
    store.dependencies.transportDate = .constant(injectedNow)
    store.dependencies.date = .constant(injectedNow)
    let took = await timed {
        await store.send(.endpoint(.transport(.maintenanceTick)))
    }
    #expect(store.state.endpoint.transport.learned.isEmpty)
    #expect(store.state.endpoint.transport.knownDestinations.isEmpty)
    #expect(took < bound, "sweeping \(scale) expired rows took \(took)")
}
