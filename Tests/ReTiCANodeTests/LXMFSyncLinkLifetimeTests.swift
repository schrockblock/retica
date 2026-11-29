import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCATransport
@testable import ReTiCAInterfaces

// The link to the outbound propagation node around a sync: closed when the sync completes and
// nothing else needs it (`.syncFinished`), re-armed by sync traffic (`.linkActivity` on each `/get`
// sent and answered), and a sync request while one is in progress is remembered and run once
// when it ends (`syncWanted`).

private let pn = Data(repeating: 0x5E, count: 16)
private let syncLink = Data(repeating: 0xA1, count: 16)
private let listID = Data(repeating: 0x01, count: 16)
private let getID = Data(repeating: 0x02, count: 16)
private let purgeID = Data(repeating: 0x03, count: 16)
private let small = Data("small-container".utf8)          // <= Link.mdu → link packet
private let large = Data(repeating: 0xAA, count: 432)     // >  Link.mdu → Resource

private func makeMessage() -> LXMessage {
    LXMessage.create(source: Identity(),
                     destinationHash: LXMessage.deliveryHash(identityHash: Identity().hash),
                     timestamp: 1700000000.5, title: Data("t".utf8), content: Data("hi".utf8))
}

// MARK: - Router

/// A router whose propagation node link `syncLink` is active, with the sync in `transfer`.
private func routerState(_ transfer: LXMFRouter.PropagationTransferState) -> LXMFRouter.State {
    var state = LXMFRouter.State()
    state.outboundPropagationNode = pn
    state.knownPaths.insert(pn)
    state.directLinks[pn] = .active(linkID: syncLink)
    state.propagationTransferState = transfer
    state.reportedTransfer = .init(state: transfer, lastResult: nil)
    return state
}

@MainActor
private func routerStore(_ state: LXMFRouter.State, clock: TestClock<Duration> = TestClock())
    -> TestStore<LXMFRouter.State, LXMFRouter.Action> {
    let store = TestStore(initialState: state) { LXMFRouter() } withDependencies: { $0.continuousClock = clock }
    store.exhaustivity = .off
    return store
}

/// A router that counts the list requests it sends (`.requestMessageList`): one per sync started.
private struct CountingRouter: Reducer {
    typealias State = LXMFRouter.State
    typealias Action = LXMFRouter.Action
    let lists: LockIsolated<Int>
    var body: some ReducerOf<Self> {
        Reduce { _, action in
            if case .delegate(.requestMessageList) = action { lists.withValue { $0 += 1 } }
            return .none
        }
        LXMFRouter()
    }
}

@MainActor
private func countingRouterStore(_ state: LXMFRouter.State, lists: LockIsolated<Int>,
                                 clock: TestClock<Duration> = TestClock()) -> TestStoreOf<CountingRouter> {
    let store = TestStore(initialState: state) { CountingRouter(lists: lists) } withDependencies: {
        $0.continuousClock = clock
    }
    store.exhaustivity = .off
    return store
}

/// Work bound for the node that keeps its link up after a sync.
enum NodeWork: CaseIterable, Sendable, CustomTestStringConvertible {
    case packetAwaitingProof, resourceTransferring, resourceQueued, copyInStampSearch
    var testDescription: String {
        switch self {
        case .packetAwaitingProof: "packetAwaitingProof"
        case .resourceTransferring: "resourceTransferring"
        case .resourceQueued: "resourceQueued"
        case .copyInStampSearch: "copyInStampSearch"
        }
    }
}

@Suite @MainActor struct LXMFRouterSyncLinkTests {
    /// Item 1, router leg: a completed sync with nothing else for the node closes its link, and the
    /// close the host reports keeps `complete` and its result, as reference shows them until lxmd
    /// reaps the link.
    @Test func aCompletedSyncWithNothingElseForTheNodeClosesItsLinkAndStaysComplete() async {
        var state = routerState(.complete)
        state.propagationTransferLastResult = 2
        let store = routerStore(state)
        await store.send(.syncFinished(linkID: syncLink, stampingForNode: false))
        await store.receive(.delegate(.closeLink(destinationHash: pn)))
        #expect(store.state.directLinks[pn] == nil)

        await store.send(.linkClosed(destinationHash: pn))
        #expect(store.state.propagationTransferState == .complete)
        #expect(store.state.propagationTransferLastResult == 2)
        #expect(store.state.directLinks[pn] == nil, "nothing reopens it")
    }

    /// The transitions out of `complete` after the sync's own close: a node switch leaves it; a
    /// later link to the node that closes (either end) goes to idle, as `clean_links` does; a new
    /// sync request starts over.
    @Test(arguments: ["switch", "laterLinkCloses", "newSync"])
    func whatEndsACompleteSyncAfterItsOwnClose(_ next: String) async {
        var state = routerState(.complete)
        state.propagationTransferLastResult = 1
        let store = routerStore(state)
        await store.send(.syncFinished(linkID: syncLink, stampingForNode: false))
        await store.send(.linkClosed(destinationHash: pn))
        #expect(store.state.propagationTransferState == .complete)
        switch next {
        case "switch":
            await store.send(.setOutboundPropagationNode(Data(repeating: 0x6F, count: 16)))
            #expect(store.state.propagationTransferState == .complete)
            #expect(store.state.propagationTransferLastResult == 1)
        case "laterLinkCloses":
            let later = Data(repeating: 0xC4, count: 16)
            await store.send(.linkEstablished(destinationHash: pn, linkID: later))
            await store.send(.linkClosed(destinationHash: pn))
            #expect(store.state.propagationTransferState == .idle)
            #expect(store.state.propagationTransferLastResult == nil)
        default:
            await store.send(.syncFromPropagationNode)
            #expect(store.state.propagationTransferState == .linkEstablishing)
            #expect(store.state.propagationTransferLastResult == 1, "kept until the new sync's outcome")
        }
    }

    /// A close the router did not make for `.syncFinished` (the peer's, or one after the sync kept
    /// the link for other work) still ends `complete` at idle.
    @Test func aCloseNotMadeBySyncFinishedEndsCompleteAtIdle() async {
        var state = routerState(.complete)
        state.propagationTransferLastResult = 0
        let store = routerStore(state)
        await store.send(.linkClosed(destinationHash: pn))
        #expect(store.state.propagationTransferState == .idle)
        #expect(store.state.propagationTransferLastResult == nil)
    }

    /// The sync's own close is never reported (the host had no session for it). A later link to the
    /// node that closes is not mistaken for that close: it ends `complete` at idle.
    @Test func anUnreportedOwnCloseIsNotMistakenForALaterLinksClose() async {
        var state = routerState(.complete)
        state.propagationTransferLastResult = 1
        let store = routerStore(state)
        await store.send(.syncFinished(linkID: syncLink, stampingForNode: false))
        let later = Data(repeating: 0xC4, count: 16)
        await store.send(.linkEstablished(destinationHash: pn, linkID: later))
        await store.send(.linkClosed(destinationHash: pn))
        #expect(store.state.propagationTransferState == .idle)
    }

    /// Item 1: any copy bound for the node keeps the link after the sync. Exhaustive: a `closeLink`
    /// (or any other effect) fails the test.
    @Test(arguments: NodeWork.allCases)
    func aCompletedSyncKeepsTheLinkUnderWorkForTheNode(_ work: NodeWork) async {
        let hash = makeMessage().hash
        let key = LXMFRouter.DeliveryKey.propagated(hash)
        var state = routerState(.complete)
        switch work {
        case .packetAwaitingProof:
            state.pendingDeliveries[key] = .init(resend: .propagated(destinationHash: pn, data: small), attempts: 1)
        case .resourceTransferring:
            state.pendingDeliveries[key] = .init(resend: .propagated(destinationHash: pn, data: large), attempts: 1,
                                                 phase: .transferring)
            state.linkResourceInFlight[syncLink] = key
        case .resourceQueued:
            state.pendingDeliveries[key] = .init(resend: .propagated(destinationHash: pn, data: large), attempts: 1,
                                                 phase: .queued)
            state.resourceQueue[pn] = [key]
        case .copyInStampSearch:
            state.pendingPropagatedCopies.insert(hash)
        }
        let store = routerStore(state)
        store.exhaustivity = .on
        await store.send(.syncFinished(linkID: syncLink, stampingForNode: false))
        #expect(store.state.directLinks[pn] == .active(linkID: syncLink))
    }

    /// `.syncFinished` acts only for the current node's active link after a completed sync.
    @Test func syncFinishedIgnoresAnotherLinkAndASyncThatDidNotComplete() async {
        let other = Data(repeating: 0xB2, count: 16)
        let wrongLink = routerStore(routerState(.complete))
        wrongLink.exhaustivity = .on
        await wrongLink.send(.syncFinished(linkID: other, stampingForNode: false))
        #expect(wrongLink.state.directLinks[pn] == .active(linkID: syncLink))

        for transfer in [LXMFRouter.PropagationTransferState.requestSent, .idle, .noAccess, .transferFailed] {
            let store = routerStore(routerState(transfer))
            store.exhaustivity = .on
            await store.send(.syncFinished(linkID: syncLink, stampingForNode: false))
            #expect(store.state.directLinks[pn] == .active(linkID: syncLink), "\(transfer)")
        }
    }

    /// Composition with `.propagatedPacketTimedOut`: a sync completing while a packet copy awaits its
    /// proof keeps the link; the lost proof's timeout then closes it once, and a later
    /// `.syncFinished` for that link closes nothing more and leaves the copy as it was.
    @Test func aLostProofAfterASyncClosesTheLinkOnceAndKeepsTheCopy() async {
        let hash = makeMessage().hash
        let key = LXMFRouter.DeliveryKey.propagated(hash)
        var state = routerState(.complete)
        state.pendingDeliveries[key] = .init(resend: .propagated(destinationHash: pn, data: small), attempts: 1)
        let store = routerStore(state)
        await store.send(.syncFinished(linkID: syncLink, stampingForNode: false))
        #expect(store.state.directLinks[pn] == .active(linkID: syncLink))

        await store.send(.propagatedPacketTimedOut(messageHash: hash))
        await store.receive(.delegate(.closeLink(destinationHash: pn)))
        store.exhaustivity = .on
        await store.send(.syncFinished(linkID: syncLink, stampingForNode: false))
        #expect(store.state.pendingDeliveries[key]?.attempts == 1)
        #expect(store.state.pendingDeliveries[key]?.phase == .retrying)
        store.exhaustivity = .off
        await store.send(.linkClosed(destinationHash: pn))
        #expect(store.state.propagationLinkRetryWaits.contains(pn), "the copy's node is reopened after its wait")
        #expect(store.state.propagationTransferState == .idle)
    }

    /// Item 3: while a sync is in progress, a new request sends nothing and restarts nothing; it is
    /// remembered (`syncWanted`). Exhaustive: the only change is the flag.
    @Test(arguments: [LXMFRouter.PropagationTransferState.pathRequested, .linkEstablishing, .linkEstablished,
                      .requestSent, .receiving, .responseReceived])
    func aSyncRequestWhileOneIsInProgressIsRememberedNotStarted(_ transfer: LXMFRouter.PropagationTransferState) async {
        #expect(transfer.isInProgress)
        let store = routerStore(routerState(transfer))
        store.exhaustivity = .on
        await store.send(.syncFromPropagationNode) { $0.syncWanted = true }
        await store.send(.syncFromPropagationNode)   // one slot: a second request changes nothing more
        #expect(store.state.propagationTransferState == transfer)
    }

    /// The wanted sync runs when the running one completes, once, on the same link and instead of
    /// the close; when that one completes with nothing more wanted, the link closes.
    @Test func aWantedSyncRunsOnTheSameLinkWhenTheRunningOneCompletes() async {
        var state = routerState(.complete)
        state.propagationTransferLastResult = 1
        state.syncWanted = true
        let store = routerStore(state)
        await store.send(.syncFinished(linkID: syncLink, stampingForNode: false))
        await store.receive(.delegate(.requestMessageList(linkID: syncLink)))
        await store.skipReceivedActions()
        #expect(store.state.directLinks[pn] == .active(linkID: syncLink), "not closed and reopened")
        #expect(store.state.propagationTransferState == .requestSent)
        #expect(store.state.syncWanted == false)

        await store.send(.offeredMessageList(transientIds: []))
        await store.send(.syncFinished(linkID: syncLink, stampingForNode: false))
        await store.receive(.delegate(.closeLink(destinationHash: pn)))
    }

    /// The running sync ends `transferFailed` (its link went): the wanted sync runs once, on a new
    /// link a retry wait later. Held meanwhile, it waits for the release.
    @Test(arguments: [false, true])
    func aWantedSyncRunsOnceOnANewLinkAfterTransferFailed(held: Bool) async {
        let clock = TestClock()
        var state = routerState(.requestSent)
        state.syncWanted = true
        state.held = held
        let store = routerStore(state, clock: clock)
        await store.send(.linkClosed(destinationHash: pn))
        #expect(store.state.propagationTransferState == .transferFailed)
        #expect(store.state.syncWanted == false)
        #expect(store.state.pendingDownloadFromPN)
        if held {
            #expect(store.state.directLinks[pn] == nil, "nothing opened while held")
            await store.send(.setHold(false))
            await store.receive(.delegate(.requestLink(destinationHash: pn)))
        } else {
            #expect(store.state.propagationLinkRetryWaits.contains(pn))
            await clock.advance(by: .seconds(LXMFDelivery.retryWaitSeconds))
            await store.receive(.delegate(.requestLink(destinationHash: pn)))
        }
        await store.skipReceivedActions(strict: false)
        await store.send(.linkEstablished(destinationHash: pn, linkID: Data(repeating: 0xC4, count: 16)))
        await store.receive(.delegate(.requestMessageList(linkID: Data(repeating: 0xC4, count: 16))))
        #expect(store.state.propagationTransferState == .requestSent)
    }

    /// Outcomes a retry cannot change drop the wanted sync, and a later request starts normally.
    @Test(arguments: [LXMFRouter.PropagationTransferState.noAccess, .noIdentityReceived])
    func aWantedSyncIsDroppedAfterARefusal(_ refusal: LXMFRouter.PropagationTransferState) async {
        var state = routerState(refusal)
        state.syncWanted = true
        let store = routerStore(state)
        await store.send(.linkClosed(destinationHash: pn))
        #expect(store.state.propagationTransferState == refusal)
        #expect(store.state.syncWanted == false)
        #expect(store.state.pendingDownloadFromPN == false)
        #expect(store.state.directLinks[pn] == nil, "nothing reopened")
        await store.send(.syncFromPropagationNode)
        #expect(store.state.propagationTransferState == .linkEstablishing)
    }

    /// The give-up (`noPath`) drops the wanted sync; a later request starts normally. A request
    /// while the sync waits for its link still fills the slot (a link-up would clear it, its list
    /// request answering both); the give-up must not leave it behind.
    @Test func theGiveUpDropsAWantedSync() async {
        let clock = TestClock()
        var state = LXMFRouter.State()
        state.outboundPropagationNode = pn
        let store = routerStore(state, clock: clock)
        await store.send(.syncFromPropagationNode)
        await store.send(.syncFromPropagationNode)
        #expect(store.state.syncWanted)
        for _ in 0...LXMFDelivery.maxAttempts {
            await clock.advance(by: .seconds(LXMFDelivery.pathRequestWaitSeconds))
            await store.skipReceivedActions()
        }
        #expect(store.state.propagationTransferState == .noPath)
        #expect(store.state.syncWanted == false)
        await store.send(.syncFromPropagationNode)
        #expect(store.state.propagationTransferState == .pathRequested)
        #expect(store.state.syncWanted == false)
    }

    /// Requests made while the sync waits for its link are all answered by that sync: its list
    /// request goes out after them. Link-up sends one list request and leaves the slot empty, so
    /// the sync's completion closes the link instead of running a second sync.
    @Test(arguments: [2, 3])
    func requestsBeforeLinkUpMakeOneSync(_ requests: Int) async {
        let lists = LockIsolated(0)
        var state = LXMFRouter.State()
        state.outboundPropagationNode = pn
        state.knownPaths.insert(pn)
        let store = countingRouterStore(state, lists: lists)
        for _ in 0..<requests { await store.send(.syncFromPropagationNode) }
        await store.send(.linkEstablished(destinationHash: pn, linkID: syncLink))
        await store.skipReceivedActions(strict: false)
        #expect(lists.value == 1)
        #expect(store.state.syncWanted == false, "the sync just started answers every earlier request")

        await store.send(.offeredMessageList(transientIds: []))
        await store.send(.syncFinished(linkID: syncLink, stampingForNode: false))
        await store.skipReceivedActions(strict: false)
        #expect(lists.value == 1, "no second sync")
        #expect(store.state.directLinks[pn] == nil, "the link closed after the one sync")
    }

    /// A request made after the list request went out is not answered by that sync: it makes
    /// exactly one more, on the same link.
    @Test func aRequestBeforeLinkUpAndOneAfterTheListRequestMakeTwoSyncs() async {
        let lists = LockIsolated(0)
        var state = LXMFRouter.State()
        state.outboundPropagationNode = pn
        state.knownPaths.insert(pn)
        let store = countingRouterStore(state, lists: lists)
        await store.send(.syncFromPropagationNode)
        await store.send(.linkEstablished(destinationHash: pn, linkID: syncLink))
        await store.skipReceivedActions(strict: false)
        await store.send(.syncFromPropagationNode)
        #expect(store.state.syncWanted)

        await store.send(.offeredMessageList(transientIds: []))
        await store.send(.syncFinished(linkID: syncLink, stampingForNode: false))
        await store.skipReceivedActions(strict: false)
        #expect(lists.value == 2)
        await store.send(.offeredMessageList(transientIds: []))
        await store.send(.syncFinished(linkID: syncLink, stampingForNode: false))
        await store.skipReceivedActions(strict: false)
        #expect(lists.value == 2, "exactly two syncs")
        #expect(store.state.directLinks[pn] == nil)
    }

    /// A request during the retry wait after `transferFailed` is answered by the re-run sync on the
    /// reopened link; it does not make a third.
    @Test func aRequestDuringTheTransferFailedRetryWaitIsAnsweredByTheRerun() async {
        let lists = LockIsolated(0)
        let clock = TestClock()
        var state = routerState(.requestSent)
        state.syncWanted = true
        let store = countingRouterStore(state, lists: lists, clock: clock)
        await store.send(.linkClosed(destinationHash: pn))
        await store.send(.syncFromPropagationNode)
        await clock.advance(by: .seconds(LXMFDelivery.retryWaitSeconds))
        await store.skipReceivedActions(strict: false)
        let reopened = Data(repeating: 0xC4, count: 16)
        await store.send(.linkEstablished(destinationHash: pn, linkID: reopened))
        await store.send(.offeredMessageList(transientIds: []))
        await store.send(.syncFinished(linkID: reopened, stampingForNode: false))
        await store.skipReceivedActions(strict: false)
        #expect(lists.value == 1)
        #expect(store.state.directLinks[pn] == nil)
    }

    /// A node switch drops a wanted sync.
    @Test func aNodeSwitchDropsAWantedSync() async {
        var state = routerState(.requestSent)
        state.syncWanted = true
        let store = routerStore(state)
        await store.send(.setOutboundPropagationNode(Data(repeating: 0x6F, count: 16)))
        #expect(store.state.syncWanted == false)
    }

    /// Our own close of the node link for a lost proof cuts off a sync running on it: that sync is
    /// wanted again and runs once on the link reopened for the copy.
    @Test func aSyncCutOffByOurReceiptTimeoutCloseRunsAgainOnTheReopenedLink() async {
        let clock = TestClock()
        let hash = makeMessage().hash
        var state = routerState(.requestSent)
        state.pendingDeliveries[.propagated(hash)] = .init(resend: .propagated(destinationHash: pn, data: small),
                                                           attempts: 1)
        let store = routerStore(state, clock: clock)
        await store.send(.propagatedPacketTimedOut(messageHash: hash))
        await store.receive(.delegate(.closeLink(destinationHash: pn)))
        #expect(store.state.syncWanted)
        await store.send(.linkClosed(destinationHash: pn))
        #expect(store.state.propagationTransferState == .transferFailed)
        #expect(store.state.pendingDownloadFromPN)
        await clock.advance(by: .seconds(LXMFDelivery.retryWaitSeconds))
        await store.skipReceivedActions()
        let reopened = Data(repeating: 0xC5, count: 16)
        await store.send(.linkEstablished(destinationHash: pn, linkID: reopened))
        await store.receive(.delegate(.requestMessageList(linkID: reopened)))
        #expect(store.state.propagationTransferState == .requestSent)
        #expect(store.state.syncWanted == false)
    }

    /// Item 3: every outcome lets a new sync start.
    @Test(arguments: [LXMFRouter.PropagationTransferState.idle, .complete, .noPath, .linkFailed, .transferFailed,
                      .noIdentityReceived, .noAccess, .failed])
    func aSyncRequestAfterAnyOutcomeStartsASync(_ transfer: LXMFRouter.PropagationTransferState) async {
        #expect(!transfer.isInProgress)
        let store = routerStore(routerState(transfer))
        await store.send(.syncFromPropagationNode)
        await store.receive(.delegate(.requestMessageList(linkID: syncLink)))
        #expect(store.state.propagationTransferState == .requestSent)
    }

    /// No in-progress state sticks across a node switch: the abandoned sync goes back to idle, so the
    /// next request starts a sync with the new node.
    @Test(arguments: [true, false])
    func switchingNodesEndsASyncInProgress(linkUp: Bool) async {
        var state = routerState(.requestSent)
        if !linkUp {
            state.directLinks[pn] = .establishing
            state.propagationTransferState = .linkEstablishing
            state.pendingDownloadFromPN = true
        }
        let store = routerStore(state)
        let newPN = Data(repeating: 0x6F, count: 16)
        await store.send(.setOutboundPropagationNode(newPN))
        #expect(store.state.propagationTransferState == .idle)
        #expect(store.state.pendingDownloadFromPN == false)

        await store.send(.syncFromPropagationNode)
        #expect(store.state.propagationTransferState == .pathRequested, "a sync with the new node started")
        #expect(store.state.directLinks[newPN] == .awaitingPath)
    }
}

// MARK: - Service node (the propagation node's end of the link)

@Suite @MainActor struct LXMFServiceNodeSyncLinkTests {
    /// Item 2, the node's end: a ReTiCA-hosted node's client router holds a client's inbound link
    /// and idles it out 600 s after its last activity. A client's request on it is activity: the
    /// link came up at 0, a request at 590 moves the node's close from 600 to 1190.
    @Test func aClientsRequestReArmsTheNodesIdleTimerForItsLink() async {
        let identity = Identity()
        let clock = TestClock()
        var initial = LXMFServiceNode.State(identity: identity,
                                            endpoint: tcpDriverEndpoint(host: "h", port: 4242, reconnectOnDrop: false),
                                            targetStampCost: 0)
        initial.nodeModeEnabled = true
        let store = TestStore(initialState: initial) { LXMFServiceNode() } withDependencies: {
            $0.continuousClock = clock
            $0.date = .constant(Date(timeIntervalSince1970: 1700000000.5))
            $0.uuid = .incrementing
            $0.tcpConnection = TCPConnection(open: { _, _ in AsyncStream { _ in } }, send: { _ in }, close: { })
        }
        store.exhaustivity = .off
        let propagation = Destination(kind: .single, direction: .in, appName: LXMessage.appName,
                                      aspects: ["propagation"], identity: identity)!.hash
        let link = Data(repeating: 0xC1, count: 16)
        await store.send(.registerPropagation)
        await store.send(.client(.endpoint(.delegate(.linkEstablished(linkID: link, destinationHash: propagation)))))
        await store.skipReceivedActions(strict: false)
        #expect(store.state.client.router.directLinks[propagation] == .active(linkID: link))

        await clock.advance(by: .seconds(590))
        await store.send(.client(.endpoint(.delegate(.requestReceived(
            linkID: link, requestID: Data([9]), pathHash: Crypto.truncatedHash(Data("/get".utf8)),
            data: MsgPack.encode(.array([.null, .null])))))))
        await store.skipReceivedActions(strict: false)

        await clock.advance(by: .seconds(20))
        await store.skipReceivedActions(strict: false)
        #expect(store.state.client.router.directLinks[propagation] == .active(linkID: link),
                "not closed at 600: the request re-armed the timer")
        await clock.advance(by: .seconds(LXMFDelivery.linkMaxInactivitySeconds - 20))
        await store.skipReceivedActions(strict: false)
        #expect(store.state.client.router.directLinks[propagation] == nil, "closed 600 s after the request")
    }
}

// MARK: - Node

/// What these tests look for among the actions `LXMFNode` sees.
private enum Seen: Equatable, Sendable {
    case closeLink(Data)
    case request(Data)
    case activity(Data)
    case finished(Data)
    case finishedStamping(Data)
    case syncRequest
}

private struct Recorded: Reducer {
    typealias State = LXMFNode.State
    typealias Action = LXMFNode.Action
    let log: LockIsolated<[Seen]>
    var body: some ReducerOf<Self> {
        Reduce { _, action in
            let seen: Seen?
            switch action {
            case let .endpoint(.closeLink(linkID)): seen = .closeLink(linkID)
            case let .endpoint(.sendRequestOverLink(_, "/get", data, _)): seen = .request(data)
            case let .router(.linkActivity(linkID)): seen = .activity(linkID)
            case let .router(.syncFinished(linkID, stamping)): seen = stamping ? .finishedStamping(linkID) : .finished(linkID)
            case .router(.syncFromPropagationNode): seen = .syncRequest
            default: seen = nil
            }
            if let seen { log.withValue { $0.append(seen) } }
            return .none
        }
        LXMFNode()
    }
}

/// A node with a known path to its propagation node and no link yet, with a sync on `syncLink` in
/// `phase` and the router in `transfer`.
@MainActor
private func nodeStore(log: LockIsolated<[Seen]>, clock: TestClock<Duration>, phase: LXMFNode.SyncPhase? = nil,
                       transfer: LXMFRouter.PropagationTransferState = .idle,
                       stampingForNode: Bool = false) -> TestStoreOf<Recorded> {
    var state = LXMFNode.State(identity: Identity(),
                               endpoint: tcpDriverEndpoint(host: "h", port: 4242, reconnectOnDrop: false))
    if stampingForNode {
        // An explicit `.sendViaPropagation` waiting for its propagation stamp.
        state.stampQueue = [LXMFNode.StampJob(serial: 1, message: makeMessage(),
                                              work: .propagated(explicit: true, deliveryCost: nil,
                                                                recipient: Identity(), timestamp: 1700000000))]
    }
    state.router.outboundPropagationNode = pn
    state.router.knownPaths.insert(pn)
    state.syncPhase[syncLink] = phase
    state.router.propagationTransferState = transfer
    state.router.reportedTransfer = .init(state: transfer, lastResult: nil)
    let store = TestStore(initialState: state) { Recorded(log: log) } withDependencies: {
        $0.continuousClock = clock
        $0.date = .constant(Date(timeIntervalSince1970: 1700000000))
        $0.uuid = .incrementing
        $0.tcpConnection = TCPConnection(open: { _, _ in AsyncStream { _ in } }, send: { _ in }, close: { })
    }
    store.exhaustivity = .off
    return store
}

@MainActor
private func settle(_ store: TestStoreOf<Recorded>) async { await store.skipReceivedActions(strict: false) }

/// The link to the node comes up, which arms its idle timer.
@MainActor
private func linkUp(_ store: TestStoreOf<Recorded>) async {
    await store.send(.endpoint(.delegate(.linkEstablished(linkID: syncLink, destinationHash: pn))))
    await settle(store)
}

@MainActor
private func respond(_ store: TestStoreOf<Recorded>, _ requestID: Data, _ data: Data) async {
    await store.send(.endpoint(.delegate(.responseReceived(linkID: syncLink, requestID: requestID, data: data))))
    await settle(store)
}

@MainActor
private func requestSent(_ store: TestStoreOf<Recorded>, _ requestID: Data) async {
    await store.send(.endpoint(.delegate(.requestSent(linkID: syncLink, requestID: requestID, path: "/get"))))
    await settle(store)
}

private func closed(_ log: LockIsolated<[Seen]>) -> Bool { log.value.contains(.closeLink(syncLink)) }

@Suite @MainActor struct LXMFNodeSyncLinkTests {
    /// Item 2: a sync request sent on the node link re-arms its idle timer. The link came up at 0;
    /// the request at 590 moves the idle close from 600 to 1190.
    @Test func aSyncRequestReArmsTheNodeLinksIdleTimer() async {
        let log = LockIsolated<[Seen]>([])
        let clock = TestClock()
        let store = nodeStore(log: log, clock: clock, phase: .awaitingList, transfer: .requestSent)
        await linkUp(store)
        await clock.advance(by: .seconds(590))
        await settle(store)
        await requestSent(store, listID)
        #expect(log.value.contains(.activity(syncLink)))

        await clock.advance(by: .seconds(20))
        await settle(store)
        #expect(!closed(log), "not closed at 600: the request re-armed the timer")
        #expect(store.state.router.directLinks[pn] == .active(linkID: syncLink))
        await clock.advance(by: .seconds(LXMFDelivery.linkMaxInactivitySeconds - 20))
        await settle(store)
        #expect(closed(log), "closed 600 s after the request")
    }

    /// Item 2: the node's answer re-arms the idle timer too. A list offering one message, answered
    /// at 590, keeps the link up past 600.
    @Test func aSyncAnswerReArmsTheNodeLinksIdleTimer() async {
        let log = LockIsolated<[Seen]>([])
        let clock = TestClock()
        let store = nodeStore(log: log, clock: clock, phase: .awaitingList, transfer: .requestSent)
        await linkUp(store)
        await clock.advance(by: .seconds(590))
        await settle(store)
        await respond(store, listID, MsgPack.encode(.array([.bin(Data(repeating: 0x77, count: 32))])))
        #expect(log.value.contains(.activity(syncLink)))
        #expect(store.state.syncPhase[syncLink] == .awaitingMessages)

        await clock.advance(by: .seconds(20))
        await settle(store)
        #expect(!closed(log), "not closed at 600: the answer re-armed the timer")
    }

    /// Item 1, node leg: an empty offer finishes the sync, and the router closes the link.
    @Test func anEmptyOfferFinishesTheSyncAndClosesTheLink() async {
        let log = LockIsolated<[Seen]>([])
        let store = nodeStore(log: log, clock: TestClock(), phase: .awaitingList, transfer: .requestSent)
        await linkUp(store)
        await respond(store, listID, MsgPack.encode(.array([])))
        #expect(log.value.contains(.finished(syncLink)))
        #expect(closed(log))
        #expect(store.state.syncPhase[syncLink] == nil)
    }

    /// Item 1, node leg: an empty download (every offered id already held) finishes the sync too.
    @Test func anEmptyDownloadFinishesTheSyncAndClosesTheLink() async {
        let log = LockIsolated<[Seen]>([])
        let store = nodeStore(log: log, clock: TestClock(), phase: .awaitingMessages, transfer: .requestSent)
        await linkUp(store)
        await respond(store, getID, MsgPack.encode(.array([])))
        // This endpoint holds no session for the link, so no close is reported back: still complete.
        #expect(store.state.router.propagationTransferState == .complete)
        #expect(store.state.router.propagationTransferLastResult == 0)
        #expect(log.value.contains(.finished(syncLink)))
        #expect(closed(log))
    }

    /// Item 1, node leg: after a download the link waits for the node's answer to the purge, then
    /// closes. A purge that fails tears the link down, as reference `message_get_failed` does.
    @Test(arguments: [true, false])
    func aDownloadClosesTheLinkOnlyOnceThePurgeIsAnswered(purgeAnswered: Bool) async throws {
        let log = LockIsolated<[Seen]>([])
        let store = nodeStore(log: log, clock: TestClock(), phase: .awaitingMessages, transfer: .requestSent)
        await linkUp(store)
        let blob = try #require(SyncStateFixtures.hex(SyncStateFixtures.json["blob"]))
        let tid = LXMFPropagation.transientId(lxmfData: blob)
        await requestSent(store, getID)
        await respond(store, getID, MsgPack.encode(.array([.bin(blob)])))
        #expect(log.value.contains(.request(MsgPack.encode(.array([.null, .array([.bin(tid)])])))), "the purge is out")
        #expect(store.state.syncPhase[syncLink] == .awaitingPurge)
        #expect(store.state.router.propagationTransferState == .complete)
        #expect(!closed(log), "the link stays until the purge is answered")
        #expect(!log.value.contains(.finished(syncLink)))

        await requestSent(store, purgeID)
        // An answer to some other request on the link is not the purge's.
        await respond(store, getID, MsgPack.encode(.array([])))
        #expect(!closed(log))
        if purgeAnswered {
            await respond(store, purgeID, MsgPack.encode(.array([])))
            #expect(log.value.contains(.finished(syncLink)))
        } else {
            await store.send(.endpoint(.delegate(.requestFailed(linkID: syncLink, requestID: purgeID))))
            await settle(store)
        }
        #expect(closed(log))
        #expect(store.state.syncPhase[syncLink] == nil)
        #expect(store.state.router.downloadedTransientIds.contains(tid))
    }

    /// Item 3, node leg: a second sync request during the download leaves the download's phase and
    /// request id alone and asks the node for nothing.
    @Test func aSecondSyncDuringTheDownloadLeavesItAlone() async {
        let log = LockIsolated<[Seen]>([])
        let store = nodeStore(log: log, clock: TestClock())
        await linkUp(store)
        await store.send(.syncFromPropagationNode)
        await settle(store)
        #expect(store.state.syncPhase[syncLink] == .awaitingList)
        await requestSent(store, listID)
        await respond(store, listID, MsgPack.encode(.array([.bin(Data(repeating: 0x77, count: 32))])))
        await requestSent(store, getID)
        #expect(store.state.syncPhase[syncLink] == .awaitingMessages)
        let requests = log.value.filter { if case .request = $0 { return true }; return false }.count

        await store.send(.syncFromPropagationNode)
        await settle(store)
        #expect(store.state.syncPhase[syncLink] == .awaitingMessages)
        #expect(store.state.syncRequestIDs[syncLink] == getID)
        #expect(log.value.filter { if case .request = $0 { return true }; return false }.count == requests)
        #expect(store.state.router.propagationTransferState == .requestSent)
    }

    /// The router reads a sync as `complete` once the download is in, while the purge is still out.
    /// A sync request then waits for the purge's answer and is made after it, on the same link: the
    /// purge's answer can never be read as a new list's, and the link is not closed under it.
    @Test func aSyncRequestDuringThePurgeIsMadeOnceThePurgeIsAnswered() async throws {
        let log = LockIsolated<[Seen]>([])
        let store = nodeStore(log: log, clock: TestClock(), phase: .awaitingMessages, transfer: .requestSent)
        await linkUp(store)
        let blob = try #require(SyncStateFixtures.hex(SyncStateFixtures.json["blob"]))
        await requestSent(store, getID)
        await respond(store, getID, MsgPack.encode(.array([.bin(blob)])))
        await requestSent(store, purgeID)
        #expect(store.state.syncPhase[syncLink] == .awaitingPurge)
        #expect(store.state.router.propagationTransferState == .complete)

        let requests = log.value.filter { if case .request = $0 { return true }; return false }.count
        await store.send(.syncFromPropagationNode)
        await settle(store)
        #expect(!log.value.contains(.syncRequest), "nothing is asked while the purge is out")
        #expect(log.value.filter { if case .request = $0 { return true }; return false }.count == requests)
        #expect(store.state.router.syncWanted)
        #expect(store.state.syncPhase[syncLink] == .awaitingPurge)

        await respond(store, purgeID, MsgPack.encode(.array([])))
        #expect(log.value.contains(.finished(syncLink)))
        #expect(!closed(log))
        #expect(store.state.router.syncWanted == false)
        #expect(store.state.syncPhase[syncLink] == .awaitingList, "a new list request on the same link")
        #expect(log.value.last == .request(MsgPack.encode(.array([.null, .null]))))
    }

    /// A sync request made during the purge runs on a new link a retry wait after the link closes,
    /// when the purge fails.
    @Test func aSyncRequestDuringAFailedPurgeRunsAfterTheClose() async throws {
        let log = LockIsolated<[Seen]>([])
        let clock = TestClock()
        let store = nodeStore(log: log, clock: clock, phase: .awaitingMessages, transfer: .requestSent)
        await linkUp(store)
        let blob = try #require(SyncStateFixtures.hex(SyncStateFixtures.json["blob"]))
        await respond(store, getID, MsgPack.encode(.array([.bin(blob)])))
        await requestSent(store, purgeID)
        await store.send(.syncFromPropagationNode)
        await settle(store)
        #expect(store.state.router.syncWanted)

        await store.send(.endpoint(.delegate(.requestFailed(linkID: syncLink, requestID: purgeID))))
        await settle(store)
        #expect(closed(log))
        await store.send(.endpoint(.delegate(.linkClosed(linkID: syncLink, reason: .destinationClosed))))
        await settle(store)
        #expect(store.state.router.syncWanted == false, "consumed")
        #expect(store.state.router.pendingDownloadFromPN, "the sync waits for a new link")
        #expect(store.state.router.propagationLinkRetryWaits.contains(pn), "a retry wait later")
        await clock.advance(by: .seconds(LXMFDelivery.retryWaitSeconds))
        await settle(store)
        #expect(store.state.router.propagationTransferState.isInProgress, "a new sync, on a new link")
    }

    /// A sync request made after a failed purge has torn its link down, but before the close is
    /// reported, sends nothing on the closing link: it is remembered and runs on a new link a retry
    /// wait after the close, as one made during the purge does.
    @Test func aSyncRequestBetweenAFailedPurgeAndItsCloseRunsAfterTheClose() async throws {
        let log = LockIsolated<[Seen]>([])
        let clock = TestClock()
        let store = nodeStore(log: log, clock: clock, phase: .awaitingMessages, transfer: .requestSent)
        await linkUp(store)
        let blob = try #require(SyncStateFixtures.hex(SyncStateFixtures.json["blob"]))
        await respond(store, getID, MsgPack.encode(.array([.bin(blob)])))
        await requestSent(store, purgeID)
        await store.send(.endpoint(.delegate(.requestFailed(linkID: syncLink, requestID: purgeID))))
        await settle(store)
        #expect(closed(log))
        let requests = log.value.filter { if case .request = $0 { return true }; return false }.count

        await store.send(.syncFromPropagationNode)
        await settle(store)
        #expect(log.value.filter { if case .request = $0 { return true }; return false }.count == requests,
                "nothing is asked on the closing link")
        #expect(store.state.router.syncWanted)

        await store.send(.endpoint(.delegate(.linkClosed(linkID: syncLink, reason: .destinationClosed))))
        await settle(store)
        #expect(store.state.router.syncWanted == false, "consumed")
        #expect(store.state.router.pendingDownloadFromPN, "the sync waits for a new link")
        #expect(store.state.router.propagationLinkRetryWaits.contains(pn), "a retry wait later")
        await clock.advance(by: .seconds(LXMFDelivery.retryWaitSeconds))
        await settle(store)
        #expect(store.state.router.propagationTransferState.isInProgress, "a new sync, on a new link")
    }

    /// After a node switch, the old node's late answer to the list request does not drive the new
    /// node's sync: an empty offer does not complete it, and a non-empty one asks the new node for
    /// nothing.
    @Test(arguments: [false, true])
    func anOldNodesLateOfferDoesNotDriveTheNewNodesSync(offersOne: Bool) async {
        let log = LockIsolated<[Seen]>([])
        let store = nodeStore(log: log, clock: TestClock(), phase: .awaitingList, transfer: .requestSent)
        await linkUp(store)
        let newPN = Data(repeating: 0x6F, count: 16)
        let newLink = Data(repeating: 0xC3, count: 16)
        await store.send(.setPropagationNode(destinationHash: newPN))
        await store.send(.endpoint(.delegate(.linkEstablished(linkID: newLink, destinationHash: newPN))))
        await settle(store)
        #expect(store.state.router.propagationTransferState == .idle)
        let requests = log.value.filter { if case .request = $0 { return true }; return false }.count

        let offer: [MsgPackValue] = offersOne ? [.bin(Data(repeating: 0x77, count: 32))] : []
        await respond(store, listID, MsgPack.encode(.array(offer)))
        #expect(store.state.router.propagationTransferState == .idle, "not completed by the old node's answer")
        #expect(store.state.router.propagationTransferLastResult == nil)
        #expect(log.value.filter { if case .request = $0 { return true }; return false }.count == requests,
                "nothing asked of either node")
        #expect(store.state.syncPhase[syncLink] == nil)
    }

    /// After a node switch, the old node's late download is delivered (the messages are ours) and its
    /// ids recorded, but it neither completes the new node's sync nor sends a purge.
    @Test func anOldNodesLateDownloadIsDeliveredButCompletesNothing() async throws {
        let log = LockIsolated<[Seen]>([])
        let store = nodeStore(log: log, clock: TestClock(), phase: .awaitingMessages, transfer: .requestSent)
        await linkUp(store)
        await store.send(.setPropagationNode(destinationHash: Data(repeating: 0x6F, count: 16)))
        await settle(store)
        let blob = try #require(SyncStateFixtures.hex(SyncStateFixtures.json["blob"]))
        let tid = LXMFPropagation.transientId(lxmfData: blob)
        await respond(store, getID, MsgPack.encode(.array([.bin(blob)])))
        #expect(store.state.router.propagationTransferState == .idle)
        #expect(store.state.router.downloadedTransientIds.contains(tid))
        #expect(!log.value.contains { if case .request = $0 { return true }; return false }, "no purge")
        #expect(store.state.syncPhase[syncLink] == nil)
    }

    /// An explicit `.sendViaPropagation` still in its stamp search is work for the node (the
    /// router does not see it yet): a completed sync leaves the link up for it.
    @Test func aPropagatedCopyInItsStampSearchKeepsTheLinkAfterASync() async {
        let log = LockIsolated<[Seen]>([])
        let store = nodeStore(log: log, clock: TestClock(), phase: .awaitingList, transfer: .requestSent,
                              stampingForNode: true)
        await linkUp(store)
        await respond(store, listID, MsgPack.encode(.array([])))
        #expect(store.state.router.propagationTransferState == .complete)
        #expect(log.value.contains(.finishedStamping(syncLink)))
        #expect(!closed(log))
        #expect(store.state.router.directLinks[pn] == .active(linkID: syncLink))
    }
}
