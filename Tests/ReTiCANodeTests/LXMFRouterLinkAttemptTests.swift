import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCATransport

// Review round 3, rulings R55 and R56: an attempt is counted only when something for the message
// goes on the wire.
//
//  R55. A link copy counts an attempt when the message itself is sent, or when a link request (or a
//       park's path request) is made for it while it is due: one count per request actually made,
//       never per timer. A retry timer that runs out while the copy's link is down or still being
//       set up counts nothing and leaves the copy due, so it goes at once when the link comes up.
//       The hand-off to the propagation node is armed by counted attempts only.
//  R56. A Resource transfer that started and was killed by a hold counts its attempt; a copy can
//       start a transfer again only when its retry wait has run out, so that is at most one attempt
//       per retry wait of clock. A transfer started while held (nothing could carry it) stays free.
//
// These drive the router reducer alone, through `RecordedRouter` (LXMFRouterPropagationRetryWaitTests),
// which logs every delegate output, so a test can count what went on the wire.

private let linkA = Data(repeating: 0xE1, count: 16)

private func message(_ content: String = "attempt") -> LXMessage {
    LXMessage.create(source: Identity(),
                     destinationHash: LXMessage.deliveryHash(identityHash: Identity().hash),
                     timestamp: 1700000000.5, title: Data("t".utf8), content: Data(content.utf8))
}

private typealias Recorded = TestStore<RecordedRouter.State, RecordedRouter.Action>

@MainActor
private func makeStore(_ state: LXMFRouter.State, _ clock: TestClock<Duration>) -> Recorded {
    let store = TestStore(initialState: RecordedRouter.State(router: state)) { RecordedRouter() }
        withDependencies: { $0.continuousClock = clock }
    store.exhaustivity = .off
    return store
}

@MainActor
private func send(_ store: Recorded, _ action: LXMFRouter.Action) async {
    await store.send(.router(action))
    await store.skipReceivedActions(strict: false)
}

@MainActor
private func step(_ store: Recorded, _ clock: TestClock<Duration>, _ duration: Duration) async {
    await clock.advance(by: duration)
    await store.skipReceivedActions(strict: false)
}

private extension RecordedRouter.State {
    /// How many times `msg` itself went on the wire: link packets and Resource transfers started.
    func transmissions(of msg: LXMessage) -> Int {
        log.filter {
            if case let .sendDirect(_, data, _) = $0 { return data == msg.packed }
            return false
        }.count
    }
    func linkRequestsTo(_ dest: Data) -> Int { count(.requestLink(destinationHash: dest)) }
    func handedOff(_ msg: LXMessage) -> Bool { log.contains(.propagationFallbackDue(messageHash: msg.hash)) }
    /// The delivery copy has ended. No receipt ever comes in these tests, so it failed; the message
    /// itself may live on in its propagated copy, so `deliveryFailed` is not reported.
    func failed(_ msg: LXMessage) -> Bool { router.pendingDeliveries[.delivery(msg.hash)] == nil }
}

/// How the interface's drop reaches the router. The documented contract holds first; ReTiCAMsgr
/// sees the socket close first and holds after it.
enum DropOrder: Sendable, CaseIterable { case holdFirst, closeFirst }

@Suite @MainActor struct LXMFRouterLinkAttemptTests {

    // MARK: R55 (F1)

    /// Review F1, "2-hour hold": a link copy sent once, then a 2-hour hold. After the release its link
    /// takes `linkDelay` s to come up. Nothing but the link request goes out for the message until
    /// then, so at most that request is counted; the copy is not handed off; and it is sent the
    /// moment its link is up. Before the fix the timer counted attempts 2..5 with nothing sent and
    /// handed the message off at release + 19.5 s.
    @Test(arguments: [15, 45], DropOrder.allCases)
    func aLinkCopyDueAfterALongHoldCountsOnlyWhatGoesOnTheWire(linkDelay: Int, order: DropOrder) async {
        let msg = message()
        let dest = msg.destinationHash
        let key = LXMFRouter.DeliveryKey.delivery(msg.hash)
        var state = LXMFRouter.State()
        state.knownPaths.insert(dest)
        state.directLinks[dest] = .active(linkID: linkA)
        state.fallbackEligible.insert(msg.hash)
        let clock = TestClock()
        let store = makeStore(state, clock)
        await send(store, .send(message: msg, desiredMethod: .direct))      // attempt 1, sent
        await step(store, clock, .seconds(5))
        switch order {
        case .holdFirst:
            await send(store, .setHold(true))
            await send(store, .linkClosed(destinationHash: dest))           // re-establishment deferred
        case .closeFirst:
            await send(store, .linkClosed(destinationHash: dest))           // a link request at 5 s
            await send(store, .setHold(true))
        }
        await step(store, clock, .seconds(7200))
        await send(store, .setHold(false))
        await step(store, clock, .seconds(linkDelay))
        let waiting = store.state
        // Hold-first: the release's link request is the copy's second attempt. Close-first: the request
        // went out at 5 s, before the copy was due, so it counted nothing, and none is made at the release.
        let requestsCounted = order == .holdFirst ? 1 : 0
        #expect(waiting.router.pendingDeliveries[key]?.attempts == 1 + requestsCounted,
                "only the link request may count while the link is set up")
        #expect(waiting.transmissions(of: msg) == 1)
        #expect(!waiting.handedOff(msg), "no hand-off on attempts that sent nothing")
        await send(store, .linkEstablished(destinationHash: dest, linkID: linkA))
        let sent = store.state
        #expect(sent.transmissions(of: msg) == 2, "sent the moment its link is up")
        #expect(sent.router.pendingDeliveries[key]?.attempts == 2)
        #expect(!sent.handedOff(msg))
    }

    /// Review F1, fast flap: up 3.5 s of every 5 s; the link dies at each hold and is back 1 s after
    /// each release; no receipt ever comes. Every attempt counted is a request made for the copy
    /// followed by the copy itself on the new link, so all five attempts reach the wire (before the
    /// fix, two of five did). Hand-off and failure come on the clock's schedule.
    @Test(arguments: DropOrder.allCases)
    func aLinkCopyOnAFastFlapTransmitsEveryAttemptItCounts(order: DropOrder) async {
        let msg = message()
        let dest = msg.destinationHash
        var state = LXMFRouter.State()
        state.knownPaths.insert(dest)
        state.directLinks[dest] = .active(linkID: linkA)
        state.fallbackEligible.insert(msg.hash)
        let clock = TestClock()
        let store = makeStore(state, clock)
        await send(store, .send(message: msg, desiredMethod: .direct))
        var handedAt: Double?
        var failedAt: Double?
        await step(store, clock, .milliseconds(3500))                      // the first window
        var now = 3.5
        while now < 120, failedAt == nil {
            switch order {
            case .holdFirst:
                await send(store, .setHold(true))
                await send(store, .linkClosed(destinationHash: dest))
            case .closeFirst:
                await send(store, .linkClosed(destinationHash: dest))
                await send(store, .setHold(true))
            }
            await step(store, clock, .milliseconds(1500)); now += 1.5      // down
            await send(store, .setHold(false))
            await step(store, clock, .seconds(1)); now += 1                // up; the link takes 1 s
            if store.state.router.directLinks[dest] == .establishing {
                await send(store, .linkEstablished(destinationHash: dest, linkID: linkA))
            }
            if handedAt == nil, store.state.handedOff(msg) { handedAt = now }
            if failedAt == nil, store.state.failed(msg) { failedAt = now }
            await step(store, clock, .milliseconds(2500)); now += 2.5      // the rest of the window
            if handedAt == nil, store.state.handedOff(msg) { handedAt = now }
            if failedAt == nil, store.state.failed(msg) { failedAt = now }
        }
        let final = store.state
        #expect(final.transmissions(of: msg) == LXMFDelivery.maxAttempts,
                "every counted attempt went on the wire: \(final.transmissions(of: msg)) sent")
        // The clock alone (always up): hand-off at 20 s, failure at 50 s. Here each attempt is the
        // release's link request (at 10, 20, 30, 40 s) plus the send 1 s later. This model never
        // sends `.linkRequestSent`, so it runs the FALLBACK path (deliberately): the hand-off is armed
        // at the request's outcome, the link-up (in production LXMFNode reports the transmission and
        // it is armed at the request, 1 s earlier; the review measured the same counts that way).
        // The copy fails when its fifth attempt's wait runs out: 21 s and 51 s, both orders.
        #expect(handedAt == 21, "handed off at \(String(describing: handedAt)) s")
        #expect(failedAt == 51, "failed at \(String(describing: failedAt)) s")
    }

    /// R55's terminal state: on a stable connection, a destination that never answers link requests.
    /// The copy went out once on a link that then closed. Each link request times out after
    /// `LinkTiming.defaultEstablishmentTimeout` (15 s), which `LXMFNode` reports as a path-shaped
    /// failure (`.pathLostAndClosed`); the hub answers each path request 1 s later. A request counts
    /// only when the copy is due, the hand-off comes when the request that made attempt 3 goes on the
    /// wire (ruling R58), and the copy fails when its attempts are spent.
    ///
    /// Times (s): link closed 1; requests 1 (copy not yet due), 17 (attempt 2), 33 (3), 49 (4),
    /// 65 (5); attempt 3's request is sent at 33: hand-off (48 s when it waited for that request's
    /// timeout, fix round 3); attempt 5's retry wait runs out at 75
    /// with the attempts spent: failed (the destination's own budget would end it at 81). Against
    /// the clock alone with a link that answers (hand-off 20 s, failure 50 s), each attempt here
    /// takes one establishment timeout plus the path answer (16 s) instead of one retry wait.
    @Test func aDestinationThatNeverAnswersLinkRequestsHandsOffAndFailsOnTheClock() async {
        let msg = message()
        let dest = msg.destinationHash
        var state = LXMFRouter.State()
        state.knownPaths.insert(dest)
        state.directLinks[dest] = .active(linkID: linkA)
        state.fallbackEligible.insert(msg.hash)
        let clock = TestClock()
        let store = makeStore(state, clock)
        await send(store, .send(message: msg, desiredMethod: .direct))
        await step(store, clock, .seconds(1))
        await send(store, .linkClosed(destinationHash: dest))
        var timeouts: [Int] = []
        var answers: [Int] = []
        var seen = 0
        var handedAt: Int?
        var failedAt: Int?
        for now in 1...200 {
            if now > 1 { await step(store, clock, .seconds(1)) }
            if timeouts.contains(now) { await send(store, .pathLostAndClosed(destinationHash: dest)) }
            if answers.contains(now) { await send(store, .learnedPath(destinationHash: dest)) }
            let log = store.state.log
            var requested = false
            for entry in log[seen...] {
                if entry == .requestLink(destinationHash: dest) { timeouts.append(now + 15); requested = true }
                if entry == .requestPath(destinationHash: dest) { answers.append(now + 1) }
            }
            seen = log.count
            // No link cost: each LINKREQUEST goes on the wire at once (`LXMFNode` reports it).
            if requested { await send(store, .linkRequestSent(destinationHash: dest)) }
            if handedAt == nil, store.state.handedOff(msg) { handedAt = now }
            if failedAt == nil, store.state.failed(msg) { failedAt = now; break }
        }
        #expect(handedAt == 33, "handed off at \(String(describing: handedAt)) s")
        #expect(failedAt == 75, "failed at \(String(describing: failedAt)) s")
        #expect(store.state.transmissions(of: msg) == 1, "the message itself went out once")
        #expect(store.state.linkRequestsTo(dest) == 5)
    }

    /// Review round 3, M1: nothing hands off while held. The third link request for a queued message
    /// is out when the hold starts; its transmission report, or its outcome (the link closing), then
    /// arrives while held. The hand-off it reaches waits for the release (`handOffsDeferred`).
    @Test(arguments: [true, false])
    func aHandOffReachedWhileHeldWaitsForTheRelease(byTransmission: Bool) async {
        let msg = message()
        let dest = msg.destinationHash
        var state = LXMFRouter.State()
        state.knownPaths.insert(dest)
        state.fallbackEligible.insert(msg.hash)
        let clock = TestClock()
        let store = makeStore(state, clock)
        await send(store, .send(message: msg, desiredMethod: .direct))   // request 1 (queued)
        await send(store, .linkClosed(destinationHash: dest))            // request 2
        await send(store, .linkClosed(destinationHash: dest))            // request 3
        #expect(store.state.router.establishAttempts[dest] == LXMFDelivery.propagationFallbackAfterAttempts)
        await send(store, .setHold(true))
        await send(store, byTransmission ? .linkRequestSent(destinationHash: dest)
                                         : .linkClosed(destinationHash: dest))
        #expect(!store.state.handedOff(msg), "no hand-off while held")
        #expect(store.state.router.handOffsDeferred == [msg.hash])
        await send(store, .setHold(false))
        #expect(store.state.handedOff(msg), "handed off at the release")
        #expect(store.state.router.handOffsDeferred.isEmpty)
    }

    /// R55's other bound: a copy whose link requests all fail before it is due counts nothing for
    /// them, so its own attempts never run out; the destination's establishment budget ends it
    /// instead. Five requests fail at once (each a refused handshake); the sixth establishment gives
    /// up and fails the copy waiting on it, rather than leaving it due for ever.
    @Test func aGivenUpDestinationFailsTheLinkCopyWaitingOnIt() async {
        let msg = message()
        let dest = msg.destinationHash
        var state = LXMFRouter.State()
        state.knownPaths.insert(dest)
        state.directLinks[dest] = .active(linkID: linkA)
        let clock = TestClock()
        let store = makeStore(state, clock)
        await send(store, .send(message: msg, desiredMethod: .direct))
        for _ in 0..<LXMFDelivery.maxAttempts {
            await send(store, .linkClosed(destinationHash: dest))
        }
        #expect(store.state.router.pendingDeliveries[.delivery(msg.hash)]?.attempts == 1, "not due: nothing counted")
        await send(store, .linkClosed(destinationHash: dest))          // the sixth: give up
        #expect(store.state.failed(msg))
        #expect(store.state.log.contains(.deliveryFailed(messageHash: msg.hash)))
        await step(store, clock, .seconds(60))
        #expect(store.state.router.dueAwaitingLink.isEmpty)
    }

    /// R55 with the N3 refund: a link request that never left this node (`.pathStale`, refunded by
    /// `LXMFNode`) gives back the copy's attempt too, and arms no hand-off.
    @Test func aRefundedLinkRequestGivesBackTheCopysAttemptAndArmsNoHandOff() async {
        let msg = message()
        let dest = msg.destinationHash
        let key = LXMFRouter.DeliveryKey.delivery(msg.hash)
        var state = LXMFRouter.State()
        state.knownPaths.insert(dest)
        state.directLinks[dest] = .active(linkID: linkA)
        state.fallbackEligible.insert(msg.hash)
        let clock = TestClock()
        let store = makeStore(state, clock)
        await send(store, .send(message: msg, desiredMethod: .direct))
        await step(store, clock, .seconds(1))
        await send(store, .linkClosed(destinationHash: dest))         // request at 1 s, not due: free
        await step(store, clock, .seconds(10))                          // due at 10 s, link not up
        await send(store, .pathLostAndClosed(destinationHash: dest))   // request failed (counted outcome)
        await send(store, .learnedPath(destinationHash: dest))         // request 2: attempt 2
        #expect(store.state.router.pendingDeliveries[key]?.attempts == 2)
        await step(store, clock, .seconds(10))                          // due again
        await send(store, .pathLostAndClosed(destinationHash: dest))
        await send(store, .learnedPath(destinationHash: dest))         // request 3: attempt 3
        #expect(store.state.router.pendingDeliveries[key]?.attempts == 3)
        await send(store, .refundEstablishment(destinationHash: dest)) // that request never left
        await send(store, .pathLostAndClosed(destinationHash: dest))
        #expect(store.state.router.pendingDeliveries[key]?.attempts == 2, "the refunded request counts nothing")
        #expect(!store.state.handedOff(msg), "a refunded attempt arms no hand-off")
    }

    // MARK: R56 (F2)

    /// Review F2: a Resource copy on a fast flap (up 3.5 s of every 5 s) whose transfer needs longer
    /// than any window, so every transfer is killed. Each killed transfer counts its attempt, and a
    /// new one starts only when the copy's retry wait has run out, so the copy hands off and fails
    /// on the clock's schedule instead of restarting forever (before: 121 transfers in 20 minutes,
    /// never handed off, never failed).
    @Test(arguments: DropOrder.allCases)
    func aResourceCopyOnAFastFlapHandsOffAndFailsOnTheClock(order: DropOrder) async {
        let msg = message(String(repeating: "r", count: 2000))
        let dest = msg.destinationHash
        var state = LXMFRouter.State()
        state.knownPaths.insert(dest)
        state.directLinks[dest] = .active(linkID: linkA)
        state.fallbackEligible.insert(msg.hash)
        let clock = TestClock()
        let store = makeStore(state, clock)
        await send(store, .send(message: msg, desiredMethod: .direct))   // transfer 1
        var handedAt: Double?
        var failedAt: Double?
        var now = 0.0
        while now < 1200, failedAt == nil {
            await step(store, clock, .milliseconds(3500)); now += 3.5
            switch order {
            case .holdFirst:
                await send(store, .setHold(true))
                await send(store, .linkClosed(destinationHash: dest))
            case .closeFirst:
                await send(store, .linkClosed(destinationHash: dest))
                await send(store, .setHold(true))
            }
            await step(store, clock, .milliseconds(1500)); now += 1.5
            await send(store, .setHold(false))
            if store.state.router.directLinks[dest] == .establishing {
                await send(store, .linkEstablished(destinationHash: dest, linkID: linkA))
            }
            if handedAt == nil, store.state.handedOff(msg) { handedAt = now }
            if failedAt == nil, store.state.failed(msg) { failedAt = now }
        }
        let transfers = store.state.transmissions(of: msg)
        #expect(transfers == LXMFDelivery.maxAttempts, "\(transfers) transfers started")
        // The clock alone, every transfer lost at once: transfers at 0, 10, 20, 30, 40 s, hand-off at
        // the third (20 s), and the fifth lost transfer is the last (`attempts` counts transfers
        // started, Ruling P6). Each start waits a full retry wait after the previous loss, so the
        // flap stretches each stage by at most one flap period (5 s). Here: transfers at 0, 13.5,
        // 23.5, 33.5, 43.5 s (each a retry wait after the previous loss); hand-off at the third,
        // observed at the next release (25 s); failure at the fifth loss (43.5 s, observed 45 s), or,
        // hold-first, when the wait after it runs out (nothing fails while held; observed 55 s).
        #expect(handedAt == 25, "handed off at \(String(describing: handedAt)) s")
        #expect(failedAt == (order == .holdFirst ? 55 : 45), "failed at \(String(describing: failedAt)) s")
    }

    /// R56: a transfer that started while held never had anything to carry it, so the hold that kills
    /// it gives its attempt back.
    @Test func aTransferStartedWhileHeldAndKilledIsFree() async {
        let msg = message(String(repeating: "r", count: 2000))
        let dest = msg.destinationHash
        let key = LXMFRouter.DeliveryKey.delivery(msg.hash)
        var state = LXMFRouter.State()
        state.knownPaths.insert(dest)
        state.directLinks[dest] = .establishing
        state.held = true
        let clock = TestClock()
        let store = makeStore(state, clock)
        await send(store, .send(message: msg, desiredMethod: .direct))            // queued behind the link
        await send(store, .linkEstablished(destinationHash: dest, linkID: linkA))  // starts while held
        #expect(store.state.transmissions(of: msg) == 1)
        #expect(store.state.router.pendingDeliveries[key]?.attempts == 1)
        await send(store, .linkClosed(destinationHash: dest))                      // killed while held
        #expect(store.state.router.pendingDeliveries[key]?.attempts == 0, "started while held: free")
    }

    /// R56: a transfer that started while connected and was killed by a hold keeps its attempt; the
    /// copy does not fail while held, even on its last attempt.
    @Test func aTransferStartedWhileConnectedAndKilledByAHoldCountsButFailsNothingWhileHeld() async {
        let msg = message(String(repeating: "r", count: 2000))
        let dest = msg.destinationHash
        let key = LXMFRouter.DeliveryKey.delivery(msg.hash)
        var state = LXMFRouter.State()
        state.knownPaths.insert(dest)
        state.directLinks[dest] = .active(linkID: linkA)
        let clock = TestClock()
        let store = makeStore(state, clock)
        await send(store, .send(message: msg, desiredMethod: .direct))
        await send(store, .setHold(true))
        await send(store, .linkClosed(destinationHash: dest))
        #expect(store.state.router.pendingDeliveries[key]?.attempts == 1, "the killed transfer counts")
        // On its last attempt: still nothing fails while held.
        var last = LXMFRouter.State()
        last.knownPaths.insert(dest)
        last.pendingDeliveries[key] = LXMFRouter.PendingDelivery(
            resend: .direct(destinationHash: dest, data: msg.packed, asResource: true),
            attempts: LXMFDelivery.maxAttempts, phase: .transferring)
        last.directLinks[dest] = .active(linkID: linkA)
        last.linkResourceInFlight[linkA] = key
        last.held = true
        let held = makeStore(last, clock)
        await send(held, .linkClosed(destinationHash: dest))
        #expect(held.state.router.pendingDeliveries[key] != nil, "nothing fails while held")
        #expect(!held.state.failed(msg))
    }
}
