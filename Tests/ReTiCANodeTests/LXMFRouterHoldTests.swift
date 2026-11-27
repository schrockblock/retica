import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCATransport

private let pn = Data(repeating: 0xB7, count: 16)
private let link = Data(repeating: 0xD1, count: 16)

private func makeMessage() -> LXMessage {
    LXMessage.create(source: Identity(),
                     destinationHash: LXMessage.deliveryHash(identityHash: Identity().hash),
                     timestamp: 1700000000.5, title: Data("t".utf8), content: Data("held".utf8))
}

/// A known path to `recipient`, so an opportunistic copy resends on every retry (10 s apart).
private func pathTo(_ recipient: Data) -> LXMFRouter.State {
    var state = LXMFRouter.State()
    state.knownPaths.insert(recipient)
    return state
}

@MainActor
private func makeStore(_ state: LXMFRouter.State, clock: TestClock<Duration>) -> TestStore<LXMFRouter.State, LXMFRouter.Action> {
    TestStore(initialState: state) { LXMFRouter() } withDependencies: { $0.continuousClock = clock }
}

/// An opportunistic send on its first attempt, then the hold. The store is exhaustive.
@MainActor
private func heldOpportunisticSend(_ msg: LXMessage, clock: TestClock<Duration>) async -> TestStore<LXMFRouter.State, LXMFRouter.Action> {
    let h = msg.hash
    let store = makeStore(pathTo(msg.destinationHash), clock: clock)
    await store.send(.send(message: msg, desiredMethod: .opportunistic)) {
        $0.pendingDeliveries[.delivery(h)] = LXMFRouter.PendingDelivery(
            resend: .opportunistic(destinationHash: msg.destinationHash, payload: msg.opportunisticPayload), attempts: 1,
            sentOnPath: true)
    }
    await store.receive(.delegate(.sendOpportunistic(destinationHash: msg.destinationHash,
                                                     payload: msg.opportunisticPayload, messageHash: h)))
    await store.send(.setHold(true)) { $0.held = true }
    return store
}

/// Spec Amendment A3: while held, a retry that comes due counts nothing and sends nothing — two
/// minutes is well past the five-attempt budget. It is recorded as due (the release acts on it once)
/// and no timer is armed again, so nothing more happens however long the hold lasts.
@Test @MainActor func holdStopsAttemptsCounting() async {
    let msg = makeMessage()
    let h = msg.hash
    let clock = TestClock()
    let store = await heldOpportunisticSend(msg, clock: clock)
    await clock.advance(by: .seconds(LXMFDelivery.retryWaitSeconds))
    // Exhaustive: a `sendOpportunistic` or `deliveryFailed` would be unexpected.
    await store.receive(.retryDue(messageHash: h, leg: .delivery)) {
        $0.retriesDueWhileHeld = [.delivery(h)]
    }
    // Exhaustive: no further `.retryDue` — no timer runs for a due copy while held.
    await clock.advance(by: .seconds(11 * LXMFDelivery.retryWaitSeconds))
    #expect(store.state.pendingDeliveries[.delivery(h)]?.attempts == 1)
}

/// The release retries at once, from the stored attempt count: the copy keeps its remaining four.
@Test @MainActor func holdReleaseResumesRetries() async {
    let msg = makeMessage()
    let h = msg.hash
    let clock = TestClock()
    let store = await heldOpportunisticSend(msg, clock: clock)
    store.exhaustivity = .off
    await clock.advance(by: .seconds(60))
    await store.skipReceivedActions(strict: false)
    store.exhaustivity = .on
    await store.send(.setHold(false)) {
        $0.held = false
        $0.retriesDueWhileHeld = []   // it came due while held: fired at once
    }
    // No clock advance: the release itself fires the retry.
    await store.receive(.retryDue(messageHash: h, leg: .delivery)) {
        $0.pendingDeliveries[.delivery(h)]?.attempts = 2
    }
    await store.receive(.delegate(.sendOpportunistic(destinationHash: msg.destinationHash,
                                                     payload: msg.opportunisticPayload, messageHash: h)))
    // The rest follows reference's path rules (rewritten in Task 2; nothing answers here): the
    // third attempt drops and rediscovers the path two were sent on (LXMRouter.py:3120-3135), the
    // fourth to sixth ask for it (:3113-3118), each a path wait (7 s) after the last, and the path
    // wait after the sixth exhausts the copy (reference's six attempts, :3108).
    store.exhaustivity = .off
    for wait in [LXMFDelivery.retryWaitSeconds, LXMFDelivery.pathRequestWaitSeconds,
                 LXMFDelivery.pathRequestWaitSeconds, LXMFDelivery.pathRequestWaitSeconds] {
        await clock.advance(by: .seconds(wait))
        await store.skipReceivedActions(strict: false)
    }
    #expect(store.state.pendingDeliveries[.delivery(h)]?.attempts == LXMFDelivery.opportunisticAttemptLimit)
    store.exhaustivity = .on
    await clock.advance(by: .seconds(LXMFDelivery.pathRequestWaitSeconds))
    await store.receive(.pathWaitElapsed(messageHash: h, leg: .delivery)) {
        $0.pendingDeliveries[.delivery(h)] = nil
    }
    await store.receive(.delegate(.deliveryFailed(messageHash: h)))
}

/// A propagated copy handed over while held queues for the node's link without asking for it. The
/// establishment timeouts that reach the router as closes count nothing, so it never gives up.
@Test @MainActor func holdDefersPropagatedCopyEstablishment() async {
    let msg = makeMessage()
    let h = msg.hash
    let packed = Data("container".utf8)
    var state = pathTo(pn)
    state.outboundPropagationNode = pn
    state.held = true
    let clock = TestClock()
    let store = makeStore(state, clock: clock)
    // Exhaustive: a `requestLink`, a counted attempt or a `deliveryFailed` would be unexpected.
    await store.send(.sendViaPropagation(message: msg, propagationPacked: packed)) {
        $0.propagationQueue[pn] = [LXMFRouter.PropagationItem(messageHash: h, propagationPacked: packed)]
    }
    for _ in 0...LXMFDelivery.maxAttempts {
        await store.send(.linkClosed(destinationHash: pn))
        await clock.advance(by: .seconds(LinkTiming.defaultEstablishmentTimeout))
    }
    #expect(store.state.establishAttempts[pn] == nil)
}

/// A lone interface that flaps: the host holds when it goes and releases when it comes back, with no
/// time passing. A retry that has not come due is not spent by a release: ten cycles leave the
/// attempt count where it was, the message still sending, and the next attempt at its original time.
@Test @MainActor func holdReleaseCyclesWithNoTimePassingSpendNoAttempt() async {
    let msg = makeMessage()
    let h = msg.hash
    let clock = TestClock()
    let store = makeStore(pathTo(msg.destinationHash), clock: clock)
    store.exhaustivity = .off
    await store.send(.send(message: msg, desiredMethod: .opportunistic))   // attempt 1 at 0 s
    await store.skipReceivedActions(strict: false)
    for _ in 0..<10 {
        await store.send(.setHold(true))
        await store.send(.setHold(false))
        await store.skipReceivedActions(strict: false)
    }
    #expect(store.state.pendingDeliveries[.delivery(h)]?.attempts == 1, "no attempt spent by the cycles")
    await clock.advance(by: .seconds(LXMFDelivery.retryWaitSeconds - 1))
    await store.skipReceivedActions(strict: false)
    #expect(store.state.pendingDeliveries[.delivery(h)]?.attempts == 1)
    await clock.advance(by: .seconds(1))                    // the original due time
    await store.skipReceivedActions(strict: false)
    #expect(store.state.pendingDeliveries[.delivery(h)]?.attempts == 2)
}

/// Released before the retry came due: the timer goes on from where it stood, the attempt at the
/// original due time, not at the release and not a full wait after it.
@Test @MainActor func aReleaseBeforeTheDueTimeRetriesAtTheOriginalDueTime() async {
    let msg = makeMessage()
    let h = msg.hash
    let clock = TestClock()
    let store = makeStore(pathTo(msg.destinationHash), clock: clock)
    store.exhaustivity = .off
    await store.send(.send(message: msg, desiredMethod: .opportunistic))   // due at 10 s
    await store.skipReceivedActions(strict: false)
    await clock.advance(by: .seconds(4))
    await store.send(.setHold(true))
    await clock.advance(by: .seconds(2))
    await store.send(.setHold(false))                        // 6 s
    await store.skipReceivedActions(strict: false)
    #expect(store.state.pendingDeliveries[.delivery(h)]?.attempts == 1, "not at the release")
    await clock.advance(by: .seconds(3))                     // 9 s
    await store.skipReceivedActions(strict: false)
    #expect(store.state.pendingDeliveries[.delivery(h)]?.attempts == 1)
    await clock.advance(by: .seconds(1))                     // 10 s
    await store.skipReceivedActions(strict: false)
    #expect(store.state.pendingDeliveries[.delivery(h)]?.attempts == 2, "at the original due time")
}

/// Released after the retry came due while held: one attempt at once, and only one.
@Test @MainActor func aReleaseAfterTheDueTimeRetriesOnceAtOnce() async {
    let msg = makeMessage()
    let h = msg.hash
    let clock = TestClock()
    let store = makeStore(pathTo(msg.destinationHash), clock: clock)
    store.exhaustivity = .off
    await store.send(.send(message: msg, desiredMethod: .opportunistic))
    await store.skipReceivedActions(strict: false)
    await store.send(.setHold(true))
    await clock.advance(by: .seconds(LXMFDelivery.retryWaitSeconds + 3))   // came due while held
    await store.skipReceivedActions(strict: false)
    await store.send(.setHold(false))
    await store.skipReceivedActions(strict: false)
    #expect(store.state.pendingDeliveries[.delivery(h)]?.attempts == 2, "at once")
    await store.send(.setHold(true))
    await store.send(.setHold(false))
    await store.skipReceivedActions(strict: false)
    #expect(store.state.pendingDeliveries[.delivery(h)]?.attempts == 2, "a second release spends nothing")
}

/// A copy armed while held has never been sent: the release sends it at once (its first attempt).
@Test @MainActor func aCopyArmedWhileHeldGoesOutAtTheRelease() async {
    let msg = makeMessage()
    let h = msg.hash
    var state = pathTo(msg.destinationHash)
    state.held = true
    let clock = TestClock()
    let store = makeStore(state, clock: clock)
    store.exhaustivity = .off
    await store.send(.send(message: msg, desiredMethod: .opportunistic))
    await store.skipReceivedActions(strict: false)
    #expect(store.state.pendingDeliveries[.delivery(h)]?.attempts == 0)
    await store.send(.setHold(false))
    await store.skipReceivedActions(strict: false)
    #expect(store.state.pendingDeliveries[.delivery(h)]?.attempts == 1)
}

/// A release with nothing pending has nothing to resume.
@Test @MainActor func holdReleaseWithNothingPendingDoesNothing() async {
    let store = makeStore(LXMFRouter.State(), clock: TestClock())
    await store.send(.setHold(true)) { $0.held = true }
    // Exhaustive: any effect would be unexpected.
    await store.send(.setHold(false)) { $0.held = false }
}

/// A release without a hold (the app releases on every reconnect) neither retries early nor counts.
@Test @MainActor func holdReleaseWhenNotHeldDoesNothing() async {
    let msg = makeMessage()
    let clock = TestClock()
    let store = makeStore(pathTo(msg.destinationHash), clock: clock)
    store.exhaustivity = .off
    await store.send(.send(message: msg, desiredMethod: .opportunistic))
    await store.skipReceivedActions(strict: false)
    await store.send(.setHold(false))
    await clock.advance(by: .seconds(LXMFDelivery.retryWaitSeconds - 1))   // short of the next retry
    await store.skipReceivedActions(strict: false)
    #expect(store.state.pendingDeliveries[.delivery(msg.hash)]?.attempts == 1)
}

/// A path-request park in progress when the hold starts does not spend the budget: its deadline,
/// run out while held, is recorded (the release runs it once) and no timer is armed again.
@Test @MainActor func holdStopsThePathRequestPark() async {
    let msg = makeMessage()
    let dest = msg.destinationHash
    let clock = TestClock()
    let store = makeStore(LXMFRouter.State(), clock: clock)    // no path: the copy parks
    store.exhaustivity = .off
    await store.send(.send(message: msg, desiredMethod: .direct))
    await store.receive(.delegate(.requestPath(destinationHash: dest)))
    store.exhaustivity = .on
    await store.send(.setHold(true)) { $0.held = true }
    await clock.advance(by: .seconds(LXMFDelivery.pathRequestWaitSeconds))
    // Exhaustive: a `requestPath`, a counted attempt or a `deliveryFailed` would be unexpected.
    await store.receive(.pathRequestDeadline(destinationHash: dest)) {
        $0.parksDueWhileHeld = [dest]
    }
    await clock.advance(by: .seconds(LXMFDelivery.maxAttempts * LXMFDelivery.pathRequestWaitSeconds))
    #expect(store.state.establishAttempts[dest] == nil)
}

/// The app's `holdOutbound` reaches the router.
@Test @MainActor func holdOutboundForwardsToTheRouter() async {
    let ep = TransportEndpoint.State.tcp(TCPEndpoint.State(host: "h", port: 4242, reconnectOnDrop: false))
    let store = TestStore(initialState: LXMFNode.State(identity: Identity(), endpoint: ep)) { LXMFNode() } withDependencies: {
        $0.date = .constant(Date(timeIntervalSince1970: 1700000000))
        $0.continuousClock = TestClock()
    }
    await store.send(.holdOutbound(true))
    await store.receive(.router(.setHold(true))) { $0.router.held = true }
    await store.send(.holdOutbound(false))
    await store.receive(.router(.setHold(false))) { $0.router.held = false }
}

/// A transfer the suspension killed — its link lost, or the transfer failed — that had started
/// while connected keeps its attempt (R56: it put its advertisement on the wire). Nothing fails
/// while held, even on the copy's last transfer, nor at the release; the copy fails when the retry
/// wait after that loss runs out, as the clock alone fails it.
@Test(arguments: [true, false]) @MainActor func holdKeepsTheAttemptOfATransferItKilledButFailsNothingWhileHeld(linkLost: Bool) async {
    let msg = makeMessage()
    let h = msg.hash
    let dest = msg.destinationHash
    var state = LXMFRouter.State()
    state.held = true
    state.directLinks[dest] = .active(linkID: link)
    state.linkResourceInFlight[link] = .delivery(h)
    state.pendingDeliveries[.delivery(h)] = LXMFRouter.PendingDelivery(
        resend: .direct(destinationHash: dest, data: msg.packed, asResource: true),
        attempts: LXMFDelivery.maxAttempts, phase: .transferring)
    let clock = TestClock()
    let store = makeStore(state, clock: clock)
    store.exhaustivity = .off
    if linkLost {
        await store.send(.linkClosed(destinationHash: dest))
    } else {
        await store.send(.resourceFailedOnLink(linkID: link, rejected: false))
    }
    await store.skipReceivedActions(strict: false)
    #expect(store.state.pendingDeliveries[.delivery(h)]?.phase == .retrying)
    #expect(store.state.pendingDeliveries[.delivery(h)]?.attempts == LXMFDelivery.maxAttempts)
    await store.send(.setHold(false))
    await store.skipReceivedActions(strict: false)
    #expect(store.state.pendingDeliveries[.delivery(h)] != nil, "the release fails nothing that is not due")
    await clock.advance(by: .seconds(LXMFDelivery.retryWaitSeconds))
    await store.skipReceivedActions(strict: false)
    #expect(store.state.pendingDeliveries[.delivery(h)] == nil, "failed when its retry wait ran out")
}

/// Each suspension closes the link. Held time counts toward the copy's wait (`setHold`'s rule), so
/// after a 60 s suspension it is due; its link is gone, so the release's link request is the one
/// thing on the wire for it and counts its attempt (R55), and the new link then carries it without
/// counting again. One attempt per suspension longer than the wait: three cost three.
@Test @MainActor func holdCyclesCountOneAttemptPerLinkRequestMadeForTheDueCopy() async {
    let msg = makeMessage()
    let h = msg.hash
    let dest = msg.destinationHash
    var state = pathTo(dest)
    state.directLinks[dest] = .active(linkID: link)
    let clock = TestClock()
    let store = makeStore(state, clock: clock)
    store.exhaustivity = .off
    await store.send(.send(message: msg, desiredMethod: .direct))
    await store.receive(.delegate(.sendDirect(linkID: link, data: msg.packed, asResource: false)))
    for cycle in 0..<3 {
        await store.send(.setHold(true))
        await store.send(.linkClosed(destinationHash: dest))      // the sockets close
        await clock.advance(by: .seconds(60))
        await store.send(.setHold(false))
        await store.receive(.delegate(.requestLink(destinationHash: dest)))
        await store.skipReceivedActions(strict: false)
        #expect(store.state.pendingDeliveries[.delivery(h)]?.attempts == 2 + cycle, "counted for its link request")
        await store.send(.linkEstablished(destinationHash: dest, linkID: link))
        await store.receive(.retryDue(messageHash: h, leg: .delivery))
        await store.receive(.delegate(.sendDirect(linkID: link, data: msg.packed, asResource: false)))
        #expect(store.state.pendingDeliveries[.delivery(h)]?.attempts == 2 + cycle, "the send on that link counts nothing more")
    }
    await store.skipReceivedActions(strict: false)
    #expect(store.state.pendingDeliveries[.delivery(h)]?.attempts == 4)
}

/// A link copy whose link survived the hold can transmit, so the release retries it at once.
@Test @MainActor func holdReleaseFiresACopyWithALiveLink() async {
    let msg = makeMessage()
    let h = msg.hash
    let dest = msg.destinationHash
    var state = pathTo(dest)
    state.directLinks[dest] = .active(linkID: link)
    let clock = TestClock()
    let store = makeStore(state, clock: clock)
    store.exhaustivity = .off
    await store.send(.send(message: msg, desiredMethod: .direct))
    await store.send(.setHold(true))
    await clock.advance(by: .seconds(LXMFDelivery.retryWaitSeconds))
    await store.skipReceivedActions(strict: false)
    await store.send(.setHold(false))
    // No clock advance: the release itself fires the retry.
    await store.receive(.retryDue(messageHash: h, leg: .delivery))
    await store.skipReceivedActions(strict: false)
    #expect(store.state.pendingDeliveries[.delivery(h)]?.attempts == 2)
}

/// A link the hold deferred is requested at the release, spending one establishment attempt.
@Test @MainActor func holdReleaseReestablishesADeferredLink() async {
    let msg = makeMessage()
    let h = msg.hash
    let packed = Data("container".utf8)
    var state = pathTo(pn)
    state.outboundPropagationNode = pn
    state.held = true
    let store = makeStore(state, clock: TestClock())
    await store.send(.sendViaPropagation(message: msg, propagationPacked: packed)) {
        $0.propagationQueue[pn] = [LXMFRouter.PropagationItem(messageHash: h, propagationPacked: packed)]
    }
    await store.send(.setHold(false)) {
        $0.held = false
        $0.establishAttempts[pn] = 1
        $0.directLinks[pn] = .establishing
    }
    await store.receive(.delegate(.requestLink(destinationHash: pn)))
}
