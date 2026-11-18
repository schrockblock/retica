import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCATransport

// A propagated copy's link to the propagation node is retried as reference LXMF retries it: a closed
// link is reopened only `DELIVERY_RETRY_WAIT` later (LXMRouter.py:3269-3272, 2016-2026), and the copy
// is charged an attempt only for work that leaves the phone, never while its link is down and being
// reopened (LXMRouter.py:3273-3284). So a node away for a minute is reached again, and a node that
// never returns still ends the message once, when the node's establishment budget runs out.

private let pn = Data(repeating: 0xBB, count: 16)
private let pnLink = Data(repeating: 0xC0, count: 16)
private let freshLink = Data(repeating: 0xC1, count: 16)
private let recipient = Data(repeating: 0xD5, count: 16)
private let large = Data(repeating: 0xAA, count: 432)        // > Link.mdu → Resource
/// The establishment timeout the scenario harness sees; any value works, the router has no timer of
/// its own for a link being established.
private let linkTimeout = 15

private func message(_ fill: String = "m") -> LXMessage {
    LXMessage.create(source: Identity(), destinationHash: recipient, timestamp: 1700000000.5,
                     title: Data(), content: Data(fill.utf8))
}

/// The router, with every delegate it emits recorded in order.
@Reducer
struct RecordedRouter {
    @ObservableState
    struct State: Equatable {
        var router: LXMFRouter.State
        var log: [LXMFRouter.Action.Delegate] = []
    }
    enum Action: Equatable { case router(LXMFRouter.Action) }
    var body: some ReducerOf<Self> {
        Scope(state: \.router, action: \.router) { LXMFRouter() }
        Reduce { state, action in
            if case let .router(.delegate(delegate)) = action { state.log.append(delegate) }
            return .none
        }
    }
}

private typealias Recorded = TestStore<RecordedRouter.State, RecordedRouter.Action>

@MainActor
private func recordedStore(_ state: LXMFRouter.State, _ clock: TestClock<Duration>) -> Recorded {
    let store = TestStore(initialState: RecordedRouter.State(router: state)) { RecordedRouter() }
        withDependencies: { $0.continuousClock = clock }
    store.exhaustivity = .off
    return store
}

/// The state once every action the effects sent so far has been reduced. In `.off` mode the store's
/// `state` catches up with received actions only when they are skipped or received.
@MainActor
private func settled(_ store: Recorded) async -> RecordedRouter.State {
    await store.skipReceivedActions(strict: false)
    return store.state
}

private func nodeKnown(linkActive: Bool = false) -> LXMFRouter.State {
    var state = LXMFRouter.State()
    state.outboundPropagationNode = pn
    state.knownPaths.insert(pn)
    if linkActive { state.directLinks[pn] = .active(linkID: pnLink) }
    return state
}

extension RecordedRouter.State {
    var linkRequests: Int { count(.requestLink(destinationHash: pn)) }
    var pathRequests: Int { count(.requestPath(destinationHash: pn)) }
    func count(_ delegate: LXMFRouter.Action.Delegate) -> Int { log.filter { $0 == delegate }.count }
}

/// The node's link times out as a path-shaped failure (`LXMFNode` routes `.establishmentTimedOut`
/// through `.pathLostAndClosed`), and the hub, which still holds the node's path, answers in the same
/// moment, as it does when asked for the path at once.
@MainActor
private func linkTimesOutAndHubAnswers(_ store: Recorded, _ clock: TestClock<Duration>) async {
    await clock.advance(by: .seconds(linkTimeout))
    await store.send(.router(.pathLostAndClosed(destinationHash: pn)))
    await store.send(.router(.learnedPath(destinationHash: pn)))
}

/// One failed reopening of the node's link, as it runs with the retry wait: the link times out
/// (path-shaped), the retry wait passes, the router asks for the node's path and the hub answers.
@MainActor
private func failedReopening(_ store: Recorded, _ clock: TestClock<Duration>) async {
    await clock.advance(by: .seconds(linkTimeout))
    await store.send(.router(.pathLostAndClosed(destinationHash: pn)))
    await clock.advance(by: .seconds(LXMFDelivery.retryWaitSeconds))
    await store.send(.router(.learnedPath(destinationHash: pn)))
}

/// Ten minutes in one-second steps, letting each timer that fires re-arm before the next step (one
/// large `advance` can pass a timer re-armed by the action its predecessor sent).
@MainActor
private func quietTenMinutes(_ store: Recorded, _ clock: TestClock<Duration>) async {
    for _ in 0..<600 {
        await clock.advance(by: .seconds(1))
        await store.skipReceivedActions(strict: false)
    }
}

@Test @MainActor func aNodeLinkThatTimedOutIsReopenedOnlyAfterTheRetryWait() async {
    let m = message()
    let clock = TestClock()
    let store = recordedStore(nodeKnown(), clock)
    await store.send(.router(.sendViaPropagation(message: m, propagationPacked: large)))
    var s = await settled(store)
    #expect(s.linkRequests == 1)

    await linkTimesOutAndHubAnswers(store, clock)
    s = await settled(store)
    #expect(s.linkRequests == 1, "not reopened in the moment the last one failed")
    await clock.advance(by: .seconds(LXMFDelivery.retryWaitSeconds - 1))
    s = await settled(store)
    #expect(s.linkRequests == 1, "nor before the retry wait is up")
    await clock.advance(by: .seconds(1))
    s = await settled(store)
    #expect(s.linkRequests == 2, "reopened once the retry wait is up")
    #expect(s.router.establishAttempts[pn] == 2)
}

@Test @MainActor func aClosedNodeLinkWithAKnownPathIsAlsoReopenedAfterTheRetryWait() async {
    let m = message()
    let clock = TestClock()
    let store = recordedStore(nodeKnown(), clock)
    await store.send(.router(.sendViaPropagation(message: m, propagationPacked: large)))
    await store.send(.router(.linkClosed(destinationHash: pn)))
    var s = await settled(store)
    #expect(s.linkRequests == 1)
    await clock.advance(by: .seconds(LXMFDelivery.retryWaitSeconds - 1))
    s = await settled(store)
    #expect(s.linkRequests == 1)
    await clock.advance(by: .seconds(1))
    s = await settled(store)
    #expect(s.linkRequests == 2)
}

/// Scope: only the propagation node's link waits. A recipient's link is reopened at once, as before.
@Test @MainActor func aRecipientLinkIsStillReopenedAtOnce() async {
    let m = LXMessage.create(source: Identity(), destinationHash: recipient, timestamp: 1700000000.5,
                             title: Data(), content: Data(String(repeating: "r", count: 2000).utf8))
    var state = nodeKnown()
    state.knownPaths.insert(recipient)
    let clock = TestClock()
    let store = recordedStore(state, clock)
    await store.send(.router(.send(message: m, desiredMethod: .direct)))
    await store.send(.router(.linkClosed(destinationHash: recipient)))
    let s = await settled(store)
    #expect(s.count(.requestLink(destinationHash: recipient)) == 2)
}

/// Mid-upload: the transfer to the node fails and its link goes. While the link is being reopened
/// the copy is charged nothing, however many of its retry waits pass; once a link is up it is sent
/// again, as its second attempt, and is accepted.
@Test @MainActor func aPropagatedCopyIsNotChargedWhileItsNodeLinkIsReopened() async {
    let m = message()
    let key = LXMFRouter.DeliveryKey.propagated(m.hash)
    let clock = TestClock()
    let store = recordedStore(nodeKnown(linkActive: true), clock)
    await store.send(.router(.sendViaPropagation(message: m, propagationPacked: large)))
    var s = await settled(store)
    #expect(s.router.pendingDeliveries[key]?.phase == .transferring)
    await store.send(.router(.resourceFailedOnLink(linkID: pnLink, rejected: false)))
    await store.send(.router(.linkClosed(destinationHash: pn)))
    s = await settled(store)
    #expect(s.router.pendingDeliveries[key]?.attempts == 1)

    // Three reopenings that fail, 75 s in all: more than the copy's own five retry waits.
    for _ in 0..<3 {
        await clock.advance(by: .seconds(LXMFDelivery.retryWaitSeconds))
        await linkTimesOutAndHubAnswers(store, clock)
    }
    s = await settled(store)
    #expect(s.linkRequests == 3)
    #expect(s.router.pendingDeliveries[key]?.attempts == 1, "nothing left the phone, so nothing was charged")
    #expect(s.count(.deliveryFailed(messageHash: m.hash)) == 0)

    await clock.advance(by: .seconds(LXMFDelivery.retryWaitSeconds))
    s = await settled(store)
    #expect(s.linkRequests == 4)
    await store.send(.router(.linkEstablished(destinationHash: pn, linkID: freshLink)))
    await clock.advance(by: .seconds(LXMFDelivery.retryWaitSeconds))
    s = await settled(store)
    #expect(s.count(.sendPropagated(linkID: freshLink, propagationPacked: large)) == 1)
    #expect(s.router.pendingDeliveries[key]?.attempts == 2)
    await store.send(.router(.resourceDeliveredOnLink(linkID: freshLink)))
    s = await settled(store)
    #expect(s.count(.propagationAccepted(messageHash: m.hash)) == 1)
    #expect(s.count(.deliveryFailed(messageHash: m.hash)) == 0)
}

/// The bound, for a copy queued behind the link: a node that never answers is tried exactly
/// `maxAttempts` times, a retry wait apart, and the message fails once; nothing follows.
@Test @MainActor func aNodeThatNeverReturnsFailsAQueuedCopyOnceAtTheBudget() async {
    let m = message()
    let clock = TestClock()
    let store = recordedStore(nodeKnown(), clock)
    await store.send(.router(.sendViaPropagation(message: m, propagationPacked: large)))
    var waited = 0
    var s = await settled(store)
    while s.count(.deliveryFailed(messageHash: m.hash)) == 0, waited < 600 {
        await failedReopening(store, clock)
        waited += linkTimeout + LXMFDelivery.retryWaitSeconds
        s = await settled(store)
    }
    #expect(s.linkRequests == LXMFDelivery.maxAttempts)
    #expect(s.count(.deliveryFailed(messageHash: m.hash)) == 1)
    #expect(waited == LXMFDelivery.maxAttempts * (linkTimeout + LXMFDelivery.retryWaitSeconds),
            "failed when the path for the attempt after the last answered")

    await quietTenMinutes(store, clock)
    s = await settled(store)
    #expect(s.linkRequests == LXMFDelivery.maxAttempts, "nothing more was tried")
    #expect(s.pathRequests == LXMFDelivery.maxAttempts)
    #expect(s.count(.deliveryFailed(messageHash: m.hash)) == 1, "and nothing more reported")
    #expect(s.router.propagationQueue.isEmpty)
    #expect(s.router.establishAttempts[pn] == nil)
}

/// The bound, for a copy whose transfer failed: it is failed with the node's budget, once, when the
/// budget runs out, and its retry timer stops.
@Test @MainActor func aNodeThatNeverReturnsFailsARetryingCopyOnceAtTheBudget() async {
    let m = message()
    let key = LXMFRouter.DeliveryKey.propagated(m.hash)
    let clock = TestClock()
    let store = recordedStore(nodeKnown(linkActive: true), clock)
    await store.send(.router(.sendViaPropagation(message: m, propagationPacked: large)))
    await store.send(.router(.resourceFailedOnLink(linkID: pnLink, rejected: false)))
    await store.send(.router(.linkClosed(destinationHash: pn)))
    await clock.advance(by: .seconds(LXMFDelivery.retryWaitSeconds))
    var s = await settled(store)
    #expect(s.linkRequests == 1)
    for _ in 0..<LXMFDelivery.maxAttempts {
        s = await settled(store)
        #expect(s.count(.deliveryFailed(messageHash: m.hash)) == 0)
        await failedReopening(store, clock)
    }
    s = await settled(store)
    #expect(s.linkRequests == LXMFDelivery.maxAttempts)
    #expect(s.count(.deliveryFailed(messageHash: m.hash)) == 1, "failed as the budget ran out")
    #expect(s.router.pendingDeliveries[key] == nil)

    await quietTenMinutes(store, clock)
    s = await settled(store)
    #expect(s.count(.deliveryFailed(messageHash: m.hash)) == 1, "nothing more reported")
    #expect(s.linkRequests == LXMFDelivery.maxAttempts, "nothing more was tried")
}

/// A cancel while the node's link waits to be reopened: cancelled once, and the wait reopens nothing.
@Test @MainActor func cancellingWhileTheNodeLinkWaitsReportsCancelledOnceAndReopensNothing() async {
    let m = message()
    let clock = TestClock()
    let store = recordedStore(nodeKnown(), clock)
    await store.send(.router(.sendViaPropagation(message: m, propagationPacked: large)))
    await linkTimesOutAndHubAnswers(store, clock)
    await store.send(.router(.cancelOutbound(messageHash: m.hash)))
    var s = await settled(store)
    #expect(s.count(.deliveryCancelled(messageHash: m.hash)) == 1)
    #expect(s.router.establishAttempts[pn] == nil, "the cancel ends the wait and its budget at once")

    await quietTenMinutes(store, clock)
    s = await settled(store)
    #expect(s.linkRequests == 1, "the wait reopened nothing")
    #expect(s.count(.deliveryCancelled(messageHash: m.hash)) == 1)
    #expect(s.count(.deliveryFailed(messageHash: m.hash)) == 0)
    #expect(s.router.establishAttempts[pn] == nil, "the next message gets a full budget")
}

// --- Every link-up sends the waiting copy and counts it (reference opens the node link with
// `established_callback=self.process_outbound`, LXMRouter.py:3291) ---

private let otherNode = Data(repeating: 0xBC, count: 16)

/// A retrying propagated copy for `pn`: sent as a Resource on an active link, the transfer failed,
/// the link closed. `switchAway` makes another node the outbound one while the transfer runs.
@MainActor
private func retryingCopy(_ m: LXMessage, _ clock: TestClock<Duration>, switchAway: Bool = false) async -> Recorded {
    let store = recordedStore(nodeKnown(linkActive: true), clock)
    await store.send(.router(.sendViaPropagation(message: m, propagationPacked: large)))
    if switchAway { await store.send(.router(.setOutboundPropagationNode(otherNode))) }
    await store.send(.router(.resourceFailedOnLink(linkID: pnLink, rejected: false)))
    await store.send(.router(.linkClosed(destinationHash: pn)))
    return store
}

/// The link to the node comes up and drops again, over and over, with no time between: each link-up
/// sends the copy, as its next counted attempt, so the copy fails once at `maxAttempts` uploads and
/// nothing is tried after. Bounded at 50 rounds, so a regression fails rather than hangs.
@MainActor
private func keepsComingUpAndDropping(switchAway: Bool) async {
    let m = message()
    let key = LXMFRouter.DeliveryKey.propagated(m.hash)
    let clock = TestClock()
    let store = await retryingCopy(m, clock, switchAway: switchAway)
    for round in 0..<50 {
        for _ in 0..<LXMFDelivery.retryWaitSeconds {
            await clock.advance(by: .seconds(1))
            await store.skipReceivedActions(strict: false)
        }
        await store.send(.router(.linkEstablished(destinationHash: pn, linkID: Data(repeating: UInt8(round), count: 16))))
        await store.send(.router(.linkClosed(destinationHash: pn)))
    }
    let s = await settled(store)
    #expect(s.count(.deliveryFailed(messageHash: m.hash)) == 1, "the copy failed, once")
    #expect(s.count(.propagationAccepted(messageHash: m.hash)) == 0)
    #expect(s.router.pendingDeliveries[key] == nil)
    // The first upload plus one per link-up: `maxAttempts` uploads, so `maxAttempts - 1` link-ups,
    // each preceded by one link request.
    #expect(s.count(.sendPropagated(linkID: pnLink, propagationPacked: large)) == 1)
    #expect(s.log.filter { if case .sendPropagated = $0 { return true } else { return false } }.count
            == LXMFDelivery.maxAttempts)
    #expect(s.linkRequests == LXMFDelivery.maxAttempts - 1)
}

@Test @MainActor func aNodeLinkThatKeepsComingUpAndDroppingStillFailsTheCopyAtItsBudget() async {
    await keepsComingUpAndDropping(switchAway: false)
}

/// The same for a copy addressed to a node the host has since switched away from, whose link is
/// re-established at once rather than after a wait.
@Test @MainActor func aSwitchedAwayNodeLinkThatKeepsComingUpAndDroppingStillFailsTheCopyAtItsBudget() async {
    await keepsComingUpAndDropping(switchAway: true)
}

/// A link that comes up sends the retrying copy at once, as its next attempt, and its retry timer is
/// replaced, not doubled: one upload, and none more while that transfer runs.
@Test @MainActor func aNodeLinkThatComesUpSendsTheRetryingCopyOnce() async {
    let m = message()
    let key = LXMFRouter.DeliveryKey.propagated(m.hash)
    let clock = TestClock()
    let store = await retryingCopy(m, clock)
    await clock.advance(by: .seconds(LXMFDelivery.retryWaitSeconds))
    await store.send(.router(.linkEstablished(destinationHash: pn, linkID: freshLink)))
    var s = await settled(store)
    #expect(s.count(.sendPropagated(linkID: freshLink, propagationPacked: large)) == 1, "sent the moment the link is up")
    #expect(s.router.pendingDeliveries[key]?.attempts == 2)
    #expect(s.router.pendingDeliveries[key]?.phase == .transferring)
    await quietTenMinutes(store, clock)
    s = await settled(store)
    #expect(s.count(.sendPropagated(linkID: freshLink, propagationPacked: large)) == 1, "and not again")
    #expect(s.router.pendingDeliveries[key]?.attempts == 2)
}

/// A link that comes up for a copy already transferring on it, or still in its stamp search, sends
/// nothing more.
@Test @MainActor func aNodeLinkThatComesUpDoesNotResendACopyInFlightOrStillStamping() async {
    let inFlight = message("a"), stamping = message("b")
    let clock = TestClock()
    let store = recordedStore(nodeKnown(linkActive: true), clock)
    await store.send(.router(.sendViaPropagation(message: inFlight, propagationPacked: large)))
    await store.send(.router(.propagatedCopyPending(messageHash: stamping.hash)))
    // Reported again for the link carrying the transfer (a new link ID would orphan the transfer,
    // and resending it there is right).
    await store.send(.router(.linkEstablished(destinationHash: pn, linkID: pnLink)))
    let s = await settled(store)
    #expect(s.log.filter { if case .sendPropagated = $0 { return true } else { return false } }.count == 1)
    #expect(s.router.pendingDeliveries[.propagated(inFlight.hash)]?.attempts == 1)
    #expect(s.router.pendingDeliveries[.propagated(stamping.hash)] == nil)
}

// --- Packet-sized containers (≤ Link.mdu go as one link packet, with a retry timer) ---

private let small = Data(repeating: 0xAB, count: 100)

extension RecordedRouter.State {
    func packetSends(_ hash: Data, on link: Data) -> Int {
        count(.sendPropagatedPacket(linkID: link, propagationPacked: small, messageHash: hash))
    }
    var allPacketSends: Int {
        log.filter { if case .sendPropagatedPacket = $0 { return true } else { return false } }.count
    }
}

/// A packet-sized copy queued behind the node's link goes out once when the link comes up, as its
/// first attempt, with one retry timer: the next send is a retry wait later, not at once.
@Test @MainActor func aQueuedPacketCopyIsSentOnceWhenTheNodeLinkComesUp() async {
    let m = message()
    let key = LXMFRouter.DeliveryKey.propagated(m.hash)
    let clock = TestClock()
    let store = recordedStore(nodeKnown(), clock)
    await store.send(.router(.sendViaPropagation(message: m, propagationPacked: small)))
    await store.send(.router(.linkEstablished(destinationHash: pn, linkID: freshLink)))
    var s = await settled(store)
    #expect(s.packetSends(m.hash, on: freshLink) == 1, "sent once at link-up")
    #expect(s.router.pendingDeliveries[key]?.attempts == 1)
    for _ in 0..<(LXMFDelivery.retryWaitSeconds - 1) {
        await clock.advance(by: .seconds(1))
        await store.skipReceivedActions(strict: false)
    }
    s = await settled(store)
    #expect(s.packetSends(m.hash, on: freshLink) == 1, "nothing more before the retry wait")
    await clock.advance(by: .seconds(1))
    s = await settled(store)
    #expect(s.packetSends(m.hash, on: freshLink) == 2, "one retry timer: one resend at the wait")
    #expect(s.router.pendingDeliveries[key]?.attempts == 2)
}

/// A packet-sized copy retrying from an earlier link and one queued behind the new link: at link-up
/// each is sent exactly once, the first as its next attempt, the second as its first.
@Test @MainActor func aRetryingAndAQueuedPacketCopyAreEachSentOnceAtLinkUp() async {
    let a = message("a"), b = message("b")
    let clock = TestClock()
    let store = recordedStore(nodeKnown(linkActive: true), clock)
    await store.send(.router(.sendViaPropagation(message: a, propagationPacked: small)))
    await store.send(.router(.linkClosed(destinationHash: pn)))
    await store.send(.router(.sendViaPropagation(message: b, propagationPacked: small)))
    var s = await settled(store)
    #expect(s.router.pendingDeliveries[.propagated(a.hash)]?.attempts == 1)
    #expect(s.router.propagationQueue[pn]?.count == 1)
    await store.send(.router(.linkEstablished(destinationHash: pn, linkID: freshLink)))
    s = await settled(store)
    #expect(s.packetSends(a.hash, on: freshLink) == 1)
    #expect(s.packetSends(b.hash, on: freshLink) == 1)
    #expect(s.router.pendingDeliveries[.propagated(a.hash)]?.attempts == 2)
    #expect(s.router.pendingDeliveries[.propagated(b.hash)]?.attempts == 1)
}

/// The loop test for a packet-sized copy. A link drop fails nothing (no transfer to orphan), so the
/// copy is sent at link-ups 1-4 (attempts 2-5) and failed, without a send, at the fifth link-up.
@Test @MainActor func aNodeLinkThatKeepsComingUpAndDroppingStillFailsAPacketCopyAtItsBudget() async {
    let m = message()
    let clock = TestClock()
    let store = recordedStore(nodeKnown(linkActive: true), clock)
    await store.send(.router(.sendViaPropagation(message: m, propagationPacked: small)))
    await store.send(.router(.linkClosed(destinationHash: pn)))
    for round in 0..<50 {
        for _ in 0..<LXMFDelivery.retryWaitSeconds {
            await clock.advance(by: .seconds(1))
            await store.skipReceivedActions(strict: false)
        }
        await store.send(.router(.linkEstablished(destinationHash: pn, linkID: Data(repeating: UInt8(round), count: 16))))
        await store.send(.router(.linkClosed(destinationHash: pn)))
    }
    let s = await settled(store)
    #expect(s.count(.deliveryFailed(messageHash: m.hash)) == 1)
    #expect(s.count(.propagationAccepted(messageHash: m.hash)) == 0)
    #expect(s.router.pendingDeliveries[.propagated(m.hash)] == nil)
    #expect(s.allPacketSends == LXMFDelivery.maxAttempts, "the first send plus one per link-up 1-4")
    #expect(s.linkRequests == LXMFDelivery.maxAttempts, "five link-ups, the fifth failing the copy")
}

/// A hold that starts during the retry wait: the wait ends without establishing anything, and the
/// release re-establishes.
@Test @MainActor func aHoldThatStartsDuringTheRetryWaitDefersTheReopenToTheRelease() async {
    let m = message()
    let clock = TestClock()
    let store = recordedStore(nodeKnown(), clock)
    await store.send(.router(.sendViaPropagation(message: m, propagationPacked: large)))
    await store.send(.router(.linkClosed(destinationHash: pn)))
    await store.send(.router(.setHold(true)))
    await quietTenMinutes(store, clock)
    var s = await settled(store)
    #expect(s.linkRequests == 1, "nothing established while held")
    #expect(s.count(.deliveryFailed(messageHash: m.hash)) == 0)
    await store.send(.router(.setHold(false)))
    s = await settled(store)
    #expect(s.linkRequests == 2, "the release re-establishes")
}

/// Switching to another node ends the old node's wait when nothing for the old node is left.
@Test @MainActor func switchingNodesEndsTheOldNodesWaitWhenNothingIsLeftForIt() async {
    var state = nodeKnown()
    state.propagationLinkRetryWaits = [pn]
    state.establishAttempts[pn] = 2
    let clock = TestClock()
    let store = recordedStore(state, clock)
    await store.send(.router(.setOutboundPropagationNode(otherNode)))
    var s = await settled(store)
    #expect(s.router.propagationLinkRetryWaits.isEmpty)
    #expect(s.router.establishAttempts[pn] == nil)
    await quietTenMinutes(store, clock)
    s = await settled(store)
    #expect(s.log.isEmpty)
}
