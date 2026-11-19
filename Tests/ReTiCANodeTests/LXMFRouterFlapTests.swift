import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCATransport

// An interface that keeps dropping. ReTiCAMsgr holds outbound whenever no interface is connected and
// releases when one connects, so on a flapping uplink `setHold` runs many times a minute. Two
// invariants (see `LXMFRouter.Action.setHold`):
//  A. No starvation: every waiting copy reaches its fallback and failure after the same number of
//     counted attempts as the clock alone. Nothing fails or hands off while held, so in wall time
//     that can be as late as the clock's own time plus the held time; the flaps below are short,
//     so each test bounds it by the clock plus one flap or park period.
//  B. No spend: hold/release cycles with no clock time spend no attempt and fail nothing.

private let link = Data(repeating: 0xD1, count: 16)
private let link2 = Data(repeating: 0xD2, count: 16)

private func message(_ content: String = "flap") -> LXMessage {
    LXMessage.create(source: Identity(),
                     destinationHash: LXMessage.deliveryHash(identityHash: Identity().hash),
                     timestamp: 1700000000.5, title: Data("t".utf8), content: Data(content.utf8))
}

@MainActor
private func makeStore(_ state: LXMFRouter.State, _ clock: TestClock<Duration>) -> TestStore<LXMFRouter.State, LXMFRouter.Action> {
    let store = TestStore(initialState: state) { LXMFRouter() } withDependencies: { $0.continuousClock = clock }
    store.exhaustivity = .off
    return store
}

/// The delegate outputs a store has received so far.
private final class Log: @unchecked Sendable {
    var sends = 0
    var linkRequests = 0
    var pathRequests = 0
    var failed = false
}

@MainActor
private func drain(_ store: TestStore<LXMFRouter.State, LXMFRouter.Action>) async {
    await store.skipReceivedActions(strict: false)
}

@MainActor
private func advance(_ store: TestStore<LXMFRouter.State, LXMFRouter.Action>, _ clock: TestClock<Duration>,
                     _ duration: Duration) async {
    await clock.advance(by: duration)
    await drain(store)
}

@Suite @MainActor struct LXMFRouterFlapTests {

    // MARK: B. Cycles with no clock time spend nothing

    /// A direct link packet whose link survives the flap.
    @Test func zeroTimeCyclesSpendNothingOnALinkCopyWhoseLinkSurvives() async {
        let msg = message()
        var state = LXMFRouter.State()
        state.knownPaths.insert(msg.destinationHash)
        state.directLinks[msg.destinationHash] = .active(linkID: link)
        let clock = TestClock()
        let store = makeStore(state, clock)
        await store.send(.send(message: msg, desiredMethod: .direct))
        await drain(store)
        for _ in 0..<10 {
            await store.send(.setHold(true))
            await store.send(.setHold(false))
            await drain(store)
        }
        #expect(store.state.pendingDeliveries[.delivery(msg.hash)]?.attempts == 1)
    }

    /// A direct link packet whose link dies at every hold and is back after every release.
    @Test func zeroTimeCyclesSpendNothingOnALinkCopyWhoseLinkDiesAtEachHold() async {
        let msg = message()
        let dest = msg.destinationHash
        var state = LXMFRouter.State()
        state.knownPaths.insert(dest)
        state.directLinks[dest] = .active(linkID: link)
        let clock = TestClock()
        let store = makeStore(state, clock)
        await store.send(.send(message: msg, desiredMethod: .direct))
        await drain(store)
        for _ in 0..<10 {
            await store.send(.setHold(true))
            await store.send(.linkClosed(destinationHash: dest))
            await store.send(.setHold(false))
            await store.send(.linkEstablished(destinationHash: dest, linkID: link))
            await drain(store)
        }
        #expect(store.state.pendingDeliveries[.delivery(msg.hash)]?.attempts == 1)
    }

    /// A destination parked for a path: the cycles neither count an attempt nor restart the park,
    /// whose deadline still comes 7 s after the park began.
    @Test func zeroTimeCyclesNeitherSpendNorRestartAPathRequestPark() async {
        let msg = message()
        let dest = msg.destinationHash
        let clock = TestClock()
        let store = makeStore(LXMFRouter.State(), clock)
        await store.send(.send(message: msg, desiredMethod: .direct))   // parks at 0 s
        await drain(store)
        #expect(store.state.directLinks[dest] == .awaitingPath)
        await advance(store, clock, .seconds(3))
        for _ in 0..<10 {
            await store.send(.setHold(true))
            await store.send(.setHold(false))
            await drain(store)
        }
        #expect(store.state.establishAttempts[dest] == nil)
        await advance(store, clock, .seconds(LXMFDelivery.pathRequestWaitSeconds - 3))   // 7 s
        #expect(store.state.establishAttempts[dest] == 1, "the park's deadline at its original time")
    }

    /// A Resource transfer killed by the hold keeps its attempt (it started while connected, R56) and
    /// is not restarted by every release: it retries when its retry wait runs out, as the clock alone
    /// would, so the zero-time cycles spend nothing more.
    @Test func zeroTimeCyclesDoNotRestartAKilledTransfer() async {
        let msg = message(String(repeating: "r", count: 2000))
        let dest = msg.destinationHash
        var state = LXMFRouter.State()
        state.knownPaths.insert(dest)
        state.directLinks[dest] = .active(linkID: link)
        let clock = TestClock()
        let store = makeStore(state, clock)
        var transfers = 0
        await store.send(.send(message: msg, desiredMethod: .direct))
        await store.receive(.delegate(.sendDirect(linkID: link, data: msg.packed, asResource: true)))
        transfers += 1
        await store.send(.setHold(true))
        await store.send(.linkClosed(destinationHash: dest))         // the transfer dies: it counted
        await store.send(.setHold(false))
        await store.send(.linkEstablished(destinationHash: dest, linkID: link2))
        await drain(store)
        #expect(store.state.pendingDeliveries[.delivery(msg.hash)]?.attempts == 1)
        store.exhaustivity = .on
        for _ in 0..<5 {
            // Exhaustive: a restarted transfer (`sendDirect`) would be unexpected.
            await store.send(.setHold(true)) { $0.held = true }
            await store.send(.setHold(false)) { $0.held = false }
        }
        store.exhaustivity = .off
        await advance(store, clock, .seconds(LXMFDelivery.retryWaitSeconds))
        #expect(store.state.pendingDeliveries[.delivery(msg.hash)]?.attempts == 2, "retried at its wait")
        _ = transfers
    }

    // MARK: A. Flapping with time passing reaches the next attempt, fallback or failure

    /// Review N1 S1: a direct message armed while held, its link "active". The interface flaps every
    /// 5 s (down 1.5 s, up 3.5 s); the link dies at each hold and is back 1 s after each release.
    /// The message goes out in the first connected window.
    @Test func aLinkCopyArmedWhileHeldGoesOutInTheFirstWindowOfAFlappingInterface() async {
        let msg = message()
        let dest = msg.destinationHash
        var state = LXMFRouter.State()
        state.knownPaths.insert(dest)
        state.directLinks[dest] = .active(linkID: link)
        state.held = true
        let clock = TestClock()
        let store = makeStore(state, clock)
        await store.send(.send(message: msg, desiredMethod: .direct))
        await store.send(.linkClosed(destinationHash: dest))
        await drain(store)
        var sentAt: Int?
        for cycle in 0..<24 {
            await advance(store, clock, .milliseconds(1500))         // down
            await store.send(.setHold(false))
            await drain(store)
            await advance(store, clock, .seconds(1))
            await store.send(.linkEstablished(destinationHash: dest, linkID: link))
            await drain(store)
            if sentAt == nil, (store.state.pendingDeliveries[.delivery(msg.hash)]?.attempts ?? 0) >= 1 {
                sentAt = cycle * 5 + 3
            }
            await advance(store, clock, .milliseconds(2500))
            await store.send(.setHold(true))
            await store.send(.linkClosed(destinationHash: dest))
            await drain(store)
        }
        #expect(sentAt == 3, "first sent at \(String(describing: sentAt)) s")
    }

    /// Review N1 S2: a direct copy sent once; then a hub that accepts and closes: the link is up
    /// 0.4 s of every 10 s. The clock alone fails it at 50 s (attempts at 0, 10, 20, 30, 40); here
    /// it fails within one retry period more, and not before.
    @Test func aLinkCopyOnAnAcceptThenCloseHubFailsWithinOneRetryPeriodOfTheClock() async {
        let msg = message()
        let dest = msg.destinationHash
        let key = LXMFRouter.DeliveryKey.delivery(msg.hash)
        var state = LXMFRouter.State()
        state.knownPaths.insert(dest)
        state.directLinks[dest] = .active(linkID: link)
        let clock = TestClock()
        let store = makeStore(state, clock)
        await store.send(.send(message: msg, desiredMethod: .direct))
        await drain(store)
        var failedAt: Int?
        for cycle in 0..<12 {
            await advance(store, clock, .milliseconds(400))          // up
            await store.send(.setHold(true))
            await store.send(.linkClosed(destinationHash: dest))
            await drain(store)
            await advance(store, clock, .milliseconds(9600))         // down
            await store.send(.setHold(false))
            await drain(store)
            await store.send(.linkEstablished(destinationHash: dest, linkID: link))
            await drain(store)
            if failedAt == nil, store.state.pendingDeliveries[key] == nil { failedAt = (cycle + 1) * 10 }
        }
        let at = try? #require(failedAt)
        #expect(at.map { $0 >= 50 && $0 <= 60 } == true, "failed at \(String(describing: failedAt)) s")
    }

    /// Review N2 S3: a destination parked for a path, the interface flapping every 3 s (down 1 s,
    /// up 2 s), the hub with no path to answer. The clock alone counts an attempt every 7 s and
    /// gives up at the sixth deadline (42 s); here it gives up within one more park period.
    @Test func aParkedDestinationOnAFlappingInterfaceGivesUpWithinOneParkPeriodOfTheClock() async {
        let msg = message()
        let dest = msg.destinationHash
        let clock = TestClock()
        let store = makeStore(LXMFRouter.State(), clock)
        await store.send(.send(message: msg, desiredMethod: .direct))
        await drain(store)
        var gaveUpAt: Int?
        for cycle in 0..<30 {
            await store.send(.setHold(true))
            await advance(store, clock, .seconds(1))
            await store.send(.setHold(false))
            await drain(store)
            await advance(store, clock, .seconds(2))
            if gaveUpAt == nil, store.state.outboundQueue[dest] == nil { gaveUpAt = (cycle + 1) * 3 }
        }
        let at = try? #require(gaveUpAt)
        #expect(at.map { $0 >= 42 && $0 <= 49 } == true, "gave up at \(String(describing: gaveUpAt)) s")
    }

    /// The same parked destination with fallback on: its copy is handed to the propagation node at
    /// the third deadline (21 s by the clock alone), within one park period more.
    @Test func aParkedDestinationOnAFlappingInterfaceHandsOffWithinOneParkPeriodOfTheClock() async {
        let msg = message()
        var state = LXMFRouter.State()
        state.fallbackEligible.insert(msg.hash)
        let clock = TestClock()
        let store = makeStore(state, clock)
        await store.send(.send(message: msg, desiredMethod: .direct))
        await drain(store)
        var handedAt: Int?
        for cycle in 0..<15 {
            await store.send(.setHold(true))
            await advance(store, clock, .seconds(1))
            await store.send(.setHold(false))
            await drain(store)
            await advance(store, clock, .seconds(2))
            if handedAt == nil, store.state.pendingPropagatedCopies.contains(msg.hash) { handedAt = (cycle + 1) * 3 }
        }
        let at = try? #require(handedAt)
        #expect(at.map { $0 >= 21 && $0 <= 28 } == true, "handed off at \(String(describing: handedAt)) s")
    }
}
