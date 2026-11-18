import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCAInterfaces
@testable import ReTiCATransport

private let pn = Data(repeating: 0xBB, count: 16)
private let pnLink = Data(repeating: 0xC0, count: 16)
private let small = Data("small-container".utf8)          // <= Link.mdu → proof-requesting link packet
private let large = Data(repeating: 0xAA, count: 432)     // >  Link.mdu → Resource

private func makeMessage(content: String = "two copies") -> LXMessage {
    LXMessage.create(source: Identity(),
                     destinationHash: LXMessage.deliveryHash(identityHash: Identity().hash),
                     timestamp: 1700000000.5, title: Data("t".utf8), content: Data(content.utf8))
}

/// A live link to the outbound propagation node, and a known path to `recipient`.
private func routerState(recipient: Data) -> LXMFRouter.State {
    var state = LXMFRouter.State()
    state.outboundPropagationNode = pn
    state.directLinks[pn] = .active(linkID: pnLink)
    state.knownPaths.insert(recipient)
    return state
}

@MainActor
private func makeStore(_ state: LXMFRouter.State,
                       clock: TestClock<Duration> = TestClock()) -> TestStore<LXMFRouter.State, LXMFRouter.Action> {
    let store = TestStore(initialState: state) { LXMFRouter() } withDependencies: { $0.continuousClock = clock }
    store.exhaustivity = .off
    return store
}

@Test @MainActor func routerLegBothCopiesAreArmedSideBySide() async {
    let msg = makeMessage()
    let store = makeStore(routerState(recipient: msg.destinationHash))
    await store.send(.send(message: msg, desiredMethod: .opportunistic))
    await store.send(.sendViaPropagation(message: msg, propagationPacked: small))
    #expect(store.state.pendingDeliveries.count == 2)
    #expect(store.state.pendingDeliveries[.delivery(msg.hash)]?.resend
            == .opportunistic(destinationHash: msg.destinationHash, payload: msg.opportunisticPayload))
    #expect(store.state.pendingDeliveries[.propagated(msg.hash)]?.resend
            == .propagated(destinationHash: pn, data: small))
}

/// Regression for the collision: the propagated copy was armed LAST, and a receipt for the
/// delivery copy used to be reported as `propagationAccepted`. Exhaustive from the receipt on, so
/// a stray `propagationAccepted` fails the test.
@Test @MainActor func routerLegDeliveryReceiptAfterThePropagatedCopyIsArmedReportsDeliveryConfirmed() async {
    let msg = makeMessage()
    let store = makeStore(routerState(recipient: msg.destinationHash))
    await store.send(.send(message: msg, desiredMethod: .opportunistic))
    await store.send(.sendViaPropagation(message: msg, propagationPacked: small))
    await store.skipReceivedActions()
    store.exhaustivity = .on
    await store.send(.delivered(messageHash: msg.hash, leg: .delivery)) {
        $0.pendingDeliveries[.delivery(msg.hash)] = nil
    }
    await store.receive(.delegate(.deliveryConfirmed(messageHash: msg.hash)))
    #expect(store.state.pendingDeliveries[.delivery(msg.hash)] == nil)
    #expect(store.state.pendingDeliveries[.propagated(msg.hash)] != nil)   // the other copy is untouched
    // An exhaustive send fails if any received action (e.g. a stray `propagationAccepted`) is still
    // unhandled. A repeat receipt for the settled copy is itself a no-op.
    await store.send(.delivered(messageHash: msg.hash, leg: .delivery))
    // The absence window is over. The propagated copy's retry timer and the PN idle timer are still
    // running by design, so return to non-exhaustive teardown instead of asserting them.
    store.exhaustivity = .off
}

@Test @MainActor func routerLegPropagatedReceiptResolvesOnlyThePropagatedCopy() async {
    let msg = makeMessage()
    let store = makeStore(routerState(recipient: msg.destinationHash))
    await store.send(.send(message: msg, desiredMethod: .opportunistic))
    await store.send(.sendViaPropagation(message: msg, propagationPacked: small))
    await store.send(.delivered(messageHash: msg.hash, leg: .propagated))
    await store.receive(.delegate(.propagationAccepted(messageHash: msg.hash)))
    #expect(store.state.pendingDeliveries[.propagated(msg.hash)] == nil)
    #expect(store.state.pendingDeliveries[.delivery(msg.hash)] != nil)
}

/// One retry timer per copy: before, arming the second copy cancelled the first copy's timer.
@Test @MainActor func routerLegEachCopyRunsItsOwnRetryTimer() async {
    let msg = makeMessage()
    let clock = TestClock()
    let store = makeStore(routerState(recipient: msg.destinationHash), clock: clock)
    await store.send(.send(message: msg, desiredMethod: .opportunistic))
    await store.send(.sendViaPropagation(message: msg, propagationPacked: small))
    await clock.advance(by: .seconds(LXMFDelivery.retryWaitSeconds))
    let legs = LockIsolated<Set<LXMFRouter.Leg>>([])
    for _ in 0..<2 {
        await store.receive { action in
            guard case let .retryDue(hash, leg) = action, hash == msg.hash else { return false }
            legs.withValue { _ = $0.insert(leg) }
            return true
        }
    }
    #expect(legs.value == [.delivery, .propagated])
    #expect(store.state.pendingDeliveries[.delivery(msg.hash)]?.attempts == 2)
    #expect(store.state.pendingDeliveries[.propagated(msg.hash)]?.attempts == 2)
}

/// A Resource conclusion resolves the copy that sent that Resource, not whichever was armed last.
@Test @MainActor func routerLegResourceConclusionResolvesTheCopyThatSentIt() async {
    let big = makeMessage(content: String(repeating: "y", count: 2000))
    #expect(big.directRepresentation == .resource)
    let recipientLink = Data(repeating: 0xEF, count: 16)
    var state = routerState(recipient: big.destinationHash)
    state.directLinks[big.destinationHash] = .active(linkID: recipientLink)
    let store = makeStore(state)
    await store.send(.send(message: big, desiredMethod: .direct))                  // Resource on the recipient link
    await store.send(.sendViaPropagation(message: big, propagationPacked: large))   // Resource on the PN link, armed LAST
    #expect(store.state.linkResourceInFlight[recipientLink] == LXMFRouter.DeliveryKey.delivery(big.hash))
    #expect(store.state.linkResourceInFlight[pnLink] == LXMFRouter.DeliveryKey.propagated(big.hash))

    await store.send(.resourceDeliveredOnLink(linkID: recipientLink))
    await store.receive(.delegate(.deliveryConfirmed(messageHash: big.hash)))
    #expect(store.state.pendingDeliveries[.propagated(big.hash)] != nil)

    await store.send(.resourceDeliveredOnLink(linkID: pnLink))
    await store.receive(.delegate(.propagationAccepted(messageHash: big.hash)))
}

/// A link receipt whose token is a bare message hash comes from `sendPropagatedPacket`, so LXMFNode
/// routes it to the propagated copy. (A direct link packet's receipt carries its own token:
/// `LXMFNodeDirectReceiptTests`.)
@Test @MainActor func routerLegNodeRoutesLinkReceiptsToThePropagatedCopy() async {
    let store = TestStore(initialState: LXMFNode.State(
        identity: Identity(), endpoint: TCPEndpoint.State(host: "h", port: 4242, reconnectOnDrop: false))
    ) { LXMFNode() } withDependencies: {
        $0.continuousClock = TestClock()
        $0.date = .constant(Date(timeIntervalSince1970: 1700000000.5))
        $0.uuid = .incrementing
        $0.tcpConnection = TCPConnection(open: { _, _ in AsyncStream { _ in } }, send: { _ in }, close: { })
    }
    store.exhaustivity = .off
    let hash = Data(repeating: 0x42, count: 32)
    await store.send(.endpoint(.delegate(.packetDelivered(token: hash))))
    await store.receive(.router(.delivered(messageHash: hash, leg: .propagated)))
    await store.send(.endpoint(.delegate(.packetDeliveryFailed(token: hash))))
    await store.receive(.router(.propagatedPacketTimedOut(messageHash: hash)))
}

/// A receipt timeout closes the node link only when it is ACTIVE and the copy is a packet still
/// waiting for its proof. While the link is being established or parked awaiting a path there is
/// nothing to close; a copy whose Resource is transferring is decided by its transfer. Each case:
/// nothing emitted, nothing charged, the link state unchanged.
enum IgnoredTimeoutCase: CaseIterable, Sendable { case linkEstablishing, linkAwaitingPath, copyTransferring }

@Test(arguments: IgnoredTimeoutCase.allCases)
@MainActor func routerLegAPropagatedPacketsReceiptTimeoutIsIgnoredWithoutAnOpenLinkOrWhileTransferring(
    _ ignored: IgnoredTimeoutCase
) async {
    let (link, phase): (LXMFRouter.LinkStatus, LXMFRouter.Phase) = switch ignored {
    case .linkEstablishing: (.establishing, .retrying)
    case .linkAwaitingPath: (.awaitingPath, .retrying)
    case .copyTransferring: (.active(linkID: pnLink), .transferring)
    }
    let msg = makeMessage()
    let key = LXMFRouter.DeliveryKey.propagated(msg.hash)
    var state = LXMFRouter.State()
    state.outboundPropagationNode = pn
    state.knownPaths.insert(pn)
    state.directLinks[pn] = link
    let data = phase == .transferring ? large : small
    state.pendingDeliveries[key] = LXMFRouter.PendingDelivery(resend: .propagated(destinationHash: pn, data: data),
                                                             attempts: 1, phase: phase)
    if phase == .transferring { state.linkResourceInFlight[pnLink] = key }
    let store = makeStore(state)
    store.exhaustivity = .on
    // Exhaustive: a `closeLink` (or any other action) emitted here fails the test at teardown.
    await store.send(.propagatedPacketTimedOut(messageHash: msg.hash))
    #expect(store.state.directLinks[pn] == link)
    #expect(store.state.pendingDeliveries[key]?.attempts == 1)
    #expect(store.state.pendingDeliveries[key]?.phase == phase)
}

/// A propagated link packet's receipt timeout charges nothing and closes the node link; the copy
/// waits, uncharged, through the node's retry wait and the reopening, and the link-up sends it once
/// as its next counted attempt. Before, the timeout was a second `retryDue` on top of the retry
/// timer's: two attempts per lost proof.
@Test @MainActor func routerLegAPropagatedPacketsReceiptTimeoutClosesTheNodeLinkAndChargesNothing() async {
    let msg = makeMessage()
    let clock = TestClock()
    var state = LXMFRouter.State()
    state.outboundPropagationNode = pn
    state.directLinks[pn] = .active(linkID: pnLink)
    state.knownPaths.insert(pn)
    let store = makeStore(state, clock: clock)
    let key = LXMFRouter.DeliveryKey.propagated(msg.hash)
    await store.send(.sendViaPropagation(message: msg, propagationPacked: small))
    await store.receive(.delegate(.sendPropagatedPacket(linkID: pnLink, propagationPacked: small, messageHash: msg.hash)))
    #expect(store.state.pendingDeliveries[key]?.attempts == 1)

    await store.send(.propagatedPacketTimedOut(messageHash: msg.hash))
    await store.receive(.delegate(.closeLink(destinationHash: pn)))
    #expect(store.state.pendingDeliveries[key]?.attempts == 1, "the lost proof charged nothing")
    #expect(store.state.pendingDeliveries[key]?.phase == .retrying)
    #expect(store.state.directLinks[pn] == nil)

    // The host reports the close; the node is reopened a retry wait later, and the copy's own retry
    // timer, due meanwhile, charges nothing and sends nothing.
    await store.send(.linkClosed(destinationHash: pn))
    #expect(store.state.propagationLinkRetryWaits.contains(pn))
    await clock.advance(by: .seconds(LXMFDelivery.retryWaitSeconds))
    await store.receive(.retryDue(messageHash: msg.hash, leg: .propagated))   // the copy's own timer
    await store.skipReceivedActions()
    #expect(store.state.directLinks[pn] == .establishing, "the node is reopened after its retry wait")
    #expect(store.state.pendingDeliveries[key]?.attempts == 1, "and the copy was charged nothing for it")

    // The link-up sends the copy once, as its second attempt.
    let newLink = Data(repeating: 0xC1, count: 16)
    await store.send(.linkEstablished(destinationHash: pn, linkID: newLink))
    await store.receive(.retryDue(messageHash: msg.hash, leg: .propagated))
    await store.receive(.delegate(.sendPropagatedPacket(linkID: newLink, propagationPacked: small, messageHash: msg.hash)))
    #expect(store.state.pendingDeliveries[key]?.attempts == 2)

    // A timeout for a copy that is no longer pending, or with no active node link, closes nothing.
    await store.send(.delivered(messageHash: msg.hash, leg: .propagated))
    await store.receive(.delegate(.propagationAccepted(messageHash: msg.hash)))
    await store.send(.propagatedPacketTimedOut(messageHash: msg.hash))
    #expect(store.state.directLinks[pn] == .active(linkID: newLink), "a settled copy's late timeout closes nothing")
}
