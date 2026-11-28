import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCAInterfaces
@testable import ReTiCATransport

/// A PATH-shaped link failure argues against the route the link was ASKED on (`LXMFNode.State
/// .linkRequestRoutes`), not against a route Transport learned since (Task 11c, fix round 1, I-3).
/// One row on each side of the boundary, "Transport now holds another way out (interface or next
/// hop) than the link was asked on":
///  (a) another route held       → `.linkClosed`: the router keeps its path and asks for the link
///                                   again at once; the tried route is the failed one.
///  (b) the same route held      → `.pathLostAndClosed`: the router forgets it and parks.
///  (c) no route held            → `.pathLostAndClosed`, nothing to avoid (`failedRoutes` nil).
///  (d) no route when asked, one held now → `.linkClosed`.
///  (e) (a) with `.pathStale` and a search with no clock behind it → the refund comes first.
///  (f) the same interface and next hop re-announced (newer `learnedAt`/`announceEmitted`) → the
///      same route: (b).
/// Reference: a closed link never drops the initiator's path; its next attempt opens a link on
/// whatever `has_path` holds (LXMF 1.3.0 LXMRouter.py:3186-3226).
/// Counts the router's path requests in a reducer (with exhaustivity off a `receive` predicate skips
/// actions): a retried link asks for no path, where a park, even one the `.requestPath` shortcut
/// rescues by handing the held route back, asks for one first.
private struct PathAskCountingNode: Reducer {
    typealias State = LXMFNode.State
    typealias Action = LXMFNode.Action
    let pathAsks: LockIsolated<Int>

    var body: some Reducer<State, Action> {
        Reduce { _, action in
            if case .router(.delegate(.requestPath)) = action { pathAsks.withValue { $0 += 1 } }
            return .none
        }
        LXMFNode()
    }
}

@Suite @MainActor struct LXMFNodeLinkRouteTests {
    let pathAsks = LockIsolated(0)
    let dest = LXMessage.deliveryHash(identityHash: Identity().hash)
    let peer = Identity()
    let first = InterfaceID("first")
    let second = InterfaceID("second")

    func route(_ id: InterfaceID, nextHop: Data? = nil, emitted: UInt64 = 1, at seconds: Double = 0) -> LearnedDestination {
        LearnedDestination(identity: peer, appData: nil, interfaceID: id, hops: 1, nextHop: nextHop ?? dest,
                           announceEmitted: emitted, learnedAt: Date(timeIntervalSince1970: 1700000000 + seconds))
    }

    /// A node with a direct copy queued for `dest`, its link `.establishing` (one attempt counted),
    /// asked on `tried`, while Transport holds `held` (both interfaces connected).
    func node(tried: LearnedDestination?, held: LearnedDestination?) -> TestStoreOf<LXMFNode> {
        let identity = Identity()
        var initial = LXMFNode.State(identity: identity,
                                     endpoint: TCPEndpoint.State(host: "a", port: 4242, reconnectOnDrop: false))
        initial.endpoint.transport.interfaces[first] = .tcp
        initial.endpoint.transport.interfaces[second] = .tcp
        initial.endpoint.transport.learned[dest] = held
        initial.linkRequestRoutes[dest] = tried
        initial.linkRequestedAt[dest] = Date(timeIntervalSince1970: 1700000000.5)
        initial.router.knownPaths.insert(dest)
        initial.router.directLinks[dest] = .establishing
        initial.router.establishAttempts[dest] = 1
        initial.router.outboundQueue[dest] = [LXMessage.create(source: identity, destinationHash: dest,
                                                               timestamp: 1700000000.5, title: Data("t".utf8),
                                                               content: Data("c".utf8))]
        let store = TestStore(initialState: initial) { PathAskCountingNode(pathAsks: pathAsks) } withDependencies: {
            $0.continuousClock = TestClock()
            $0.date = .constant(Date(timeIntervalSince1970: 1700000000.5))
            $0.uuid = .incrementing
            $0.tcpConnection = TCPConnection(open: { _, _ in AsyncStream { _ in } }, send: { _ in }, close: { })
        }
        store.exhaustivity = .off
        return store
    }

    func isRequestLink(_ action: LXMFNode.Action, _ dest: Data) -> Bool {
        if case let .router(.delegate(.requestLink(d))) = action { return d == dest }
        return false
    }

    func isRequestPath(_ action: LXMFNode.Action, _ dest: Data) -> Bool {
        if case let .router(.delegate(.requestPath(d))) = action { return d == dest }
        return false
    }

    /// The link is asked for again at once on the route held now, the path kept.
    func expectRetriedOnHeldRoute(_ store: TestStoreOf<LXMFNode>, tried: LearnedDestination?) async {
        await store.receive { isRequestLink($0, dest) }
        #expect(pathAsks.value == 0, "the link is retried at once, with no park and no path request first")
        #expect(store.state.router.knownPaths.contains(dest), "the router keeps the route Transport holds")
        #expect(store.state.router.directLinks[dest] == .establishing)
        #expect(store.state.failedRoutes[dest] == tried, "the failed route is the one the link was asked on")
        #expect(store.state.linkRequestRoutes[dest] == store.state.endpoint.transport.learned[dest],
                "the new request records the route it is asked on")
    }

    /// The router forgets the route and parks for a fresh one, asking for no link.
    func expectParked(_ store: TestStoreOf<LXMFNode>) async {
        await store.receive { isRequestPath($0, dest) }
        #expect(!store.state.router.knownPaths.contains(dest))
        #expect(store.state.router.directLinks[dest] == .awaitingPath)
    }

    @Test func aFailureOnARouteTransportHasSinceReplacedRetriesTheLinkOnTheNewRoute() async {
        let tried = route(first)
        let store = node(tried: tried, held: route(second, emitted: 2, at: 10))
        await store.send(.endpoint(.delegate(.linkFailed(destinationHash: dest, reason: .establishmentTimedOut))))
        await expectRetriedOnHeldRoute(store, tried: tried)
        #expect(store.state.router.establishAttempts[dest] == 2, "the retry counts an attempt, bounded by maxAttempts")
    }

    @Test func aFailureOnARouteWhoseNextHopChangedRetriesTheLink() async {
        let tried = route(first, nextHop: Data(repeating: 0xAA, count: 16))
        let store = node(tried: tried, held: route(first, nextHop: Data(repeating: 0xBB, count: 16), emitted: 2, at: 10))
        await store.send(.endpoint(.delegate(.linkFailed(destinationHash: dest, reason: .establishmentTimedOut))))
        await expectRetriedOnHeldRoute(store, tried: tried)
    }

    @Test func aFailureOnTheRouteStillHeldParks() async {
        let tried = route(first)
        let store = node(tried: tried, held: tried)
        await store.send(.endpoint(.delegate(.linkFailed(destinationHash: dest, reason: .establishmentTimedOut))))
        await expectParked(store)
        #expect(store.state.failedRoutes[dest] == tried)
    }

    @Test func aFailureWithNoRouteHeldParksWithNothingToAvoid() async {
        let store = node(tried: route(first), held: nil)
        await store.send(.endpoint(.delegate(.linkFailed(destinationHash: dest, reason: .noPath))))
        await expectParked(store)
        #expect(store.state.failedRoutes[dest] == nil)
    }

    @Test func aLinkAskedWithNoRouteThatHasOneNowRetriesTheLink() async {
        let store = node(tried: nil, held: route(second))
        await store.send(.endpoint(.delegate(.linkFailed(destinationHash: dest, reason: .noPath))))
        await expectRetriedOnHeldRoute(store, tried: nil)
    }

    @Test func aStaleRouteReplacedSinceIsRefundedBeforeTheRetry() async {
        let tried = route(first)
        let store = node(tried: tried, held: route(second, emitted: 2, at: 10))
        await store.send(.endpoint(.delegate(.linkFailed(destinationHash: dest, reason: .pathStale))))
        // No clock passed since the request: the attempt is refunded, and the refund is reduced
        // before the close, so the retry counts the refunded attempt again (1 → 0 → 1).
        await store.receive {
            if case let .router(.refundEstablishment(d)) = $0 { return d == dest }
            return false
        }
        await expectRetriedOnHeldRoute(store, tried: tried)
        #expect(store.state.router.establishAttempts[dest] == 1, "refunded, then counted once for the retry")
    }

    @Test func aReannounceOverTheSameRouteIsTheSameRouteAndParks() async {
        let tried = route(first, emitted: 1, at: 0)
        let store = node(tried: tried, held: route(first, emitted: 2, at: 30))
        await store.send(.endpoint(.delegate(.linkFailed(destinationHash: dest, reason: .establishmentTimedOut))))
        await expectParked(store)
    }
}
