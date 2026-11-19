import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCATransport

// Review N3: a link whose key search the interface's disconnect ends sends no LINKREQUEST, yet the
// router counted an establishment attempt when it asked for it. A flapping interface (each
// disconnect ending the search, each reconnect bringing the path back) thus failed a message with
// a link stamp cost in five flaps and no clock time. An attempt now counts only when the request
// left the node or a retry wait of clock went into the searches.

@MainActor
private func makeNode(_ clock: TestClock<Duration>) -> TestStore<LXMFNode.State, LXMFNode.Action> {
    let epoch = clock.now
    let now = DateGenerator {
        let d = epoch.duration(to: clock.now).components
        return Date(timeIntervalSince1970: 1_700_000_000 + Double(d.seconds) + Double(d.attoseconds) / 1e18)
    }
    let store = TestStore(initialState: LXMFNode.State(identity: Identity(), endpoint: TransportEndpoint.State())) {
        LXMFNode()
    } withDependencies: {
        $0.continuousClock = clock
        $0.date = now
        $0.transportDate = now
        $0.uuid = .incrementing
    }
    store.exhaustivity = .off
    return store
}

@Suite @MainActor struct LXMFNodeUnsentLinkTests {

    /// Ten times, with no clock time: the path comes back, the router asks for the link, and the link
    /// fails `.pathStale` before any request is sent (here: Transport holds no route at the open, the
    /// same outcome as a key search ended by a disconnect). Nothing is counted and nothing fails.
    @Test func linksThatNeverSentTheirRequestSpendNothingWithNoClockTime() async {
        let clock = TestClock()
        let store = makeNode(clock)
        let recipient = Identity()
        let msg = LXMessage.create(source: Identity(),
                                   destinationHash: LXMessage.deliveryHash(identityHash: recipient.hash),
                                   timestamp: 1700000000.5, title: Data("t".utf8), content: Data("stamped".utf8))
        let dest = msg.destinationHash
        // Transport holds a route on an interface that is gone: every open fails `.pathStale`.
        let route = LearnedDestination(identity: recipient, appData: nil, interfaceID: InterfaceID("tcp:gone"),
                                       hops: 1, nextHop: dest, announceEmitted: 1_700_000_000,
                                       learnedAt: Date(timeIntervalSince1970: 1_699_999_000))
        await store.send(.endpoint(.transport(.rehydrateLearnedDestinations([dest: route]))))
        await store.send(.router(.learnedPath(destinationHash: dest)))
        await store.send(.router(.send(message: msg, desiredMethod: .direct)))
        await store.skipReceivedActions(strict: false)
        for _ in 0..<10 {
            await store.send(.router(.learnedPath(destinationHash: dest)))
            await store.skipReceivedActions(strict: false)
        }
        #expect(store.state.router.establishAttempts[dest] == nil, "attempts \(String(describing: store.state.router.establishAttempts[dest]))")
        #expect(store.state.router.outboundQueue[dest]?.count == 1, "still waiting, not failed")
    }

    /// With clock behind the searches it still counts: searches that ran 4 s each before the
    /// disconnect ended them keep one attempt per 10 s of search (the retry wait), so of three such
    /// failures the third (12 s in all) counts, and 2 s carry over. A single 25 s search counts.
    @Test func unsentSearchesStillCountOneAttemptPerRetryWaitOfClock() {
        var carried: TimeInterval = 0
        var counted: [Bool] = []
        for _ in 0..<3 {
            let charge = LXMFNode.chargeUnsentLinkSearch(carried: carried, age: 4)
            counted.append(charge.counts)
            carried = charge.carried
        }
        #expect(counted == [false, false, true])
        #expect(carried == 2)
        #expect(LXMFNode.chargeUnsentLinkSearch(carried: 0, age: 0) == (false, 0))
        #expect(LXMFNode.chargeUnsentLinkSearch(carried: 0, age: 25).counts)
    }

    /// Review M3: the carry belongs to its establishment saga. A destination whose saga is still
    /// under way (parked for its path) keeps it; one whose saga ended (no link under way, no attempt
    /// counted: given up, or its work gone) loses it at the next action, so it is not charged
    /// against the first unsent search of a later saga.
    @Test func theUnsentSearchCarryEndsWithItsSaga() async {
        let clock = TestClock()
        let store = makeNode(clock)
        let ended = Data(repeating: 0xA1, count: 16)
        let parked = Data(repeating: 0xA2, count: 16)
        var state = store.state
        state.unsentLinkSearchTime = [ended: 8, parked: 8]
        state.router.directLinks[parked] = .awaitingPath
        let node = TestStore(initialState: state) { LXMFNode() } withDependencies: {
            $0.continuousClock = clock
            $0.date = .constant(Date(timeIntervalSince1970: 1_700_000_000))
            $0.transportDate = .constant(Date(timeIntervalSince1970: 1_700_000_000))
            $0.uuid = .incrementing
        }
        node.exhaustivity = .off
        await node.send(.router(.setHold(false)))     // any action
        #expect(node.state.unsentLinkSearchTime == [parked: 8])
    }
}
