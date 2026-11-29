import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCATransport
@testable import ReTiCAInterfaces

// A direct message that fits one link packet goes out with a receipt, and the receipt confirms it.
// Reference `LXMessage.send` (LXMF 1.3, LXMessage.py:486-497): a DIRECT message in PACKET
// representation is sent as one link packet whose receipt's delivery callback is `__mark_delivered`;
// the recipient proves every delivery-link packet (`LXMRouter.delivery_packet`, LXMRouter.py:2263).

private let bob = Data(repeating: 0xB0, count: 16)
private let bobLink = Data(repeating: 0xB1, count: 16)
private let pn = Data(repeating: 0x5E, count: 16)
private let pnLink = Data(repeating: 0xA1, count: 16)
private let smallContainer = Data(repeating: 0xAA, count: 100)     // a propagated copy that fits a link packet

/// What these tests look for among the actions `LXMFNode` sees.
private enum Seen: Equatable, Sendable {
    case receipted(link: Data, data: Data, token: Data)
    case unreceipted(link: Data, data: Data)
    case confirmed(Data)
    case accepted(Data)
    case failed(Data)
    case retryDue(Data, LXMFRouter.Leg)
    case fallbackDue(Data)
    case linkClosedByUs(Data)
}

private struct Recorded: Reducer {
    typealias State = LXMFNode.State
    typealias Action = LXMFNode.Action
    let log: LockIsolated<[Seen]>
    var body: some ReducerOf<Self> {
        Reduce { _, action in
            let seen: Seen?
            switch action {
            case let .endpoint(.sendWithReceiptOverLink(link, data, token)): seen = .receipted(link: link, data: data, token: token)
            case let .endpoint(.sendOverLink(link, data)): seen = .unreceipted(link: link, data: data)
            case let .delegate(.deliveryConfirmed(hash)): seen = .confirmed(hash)
            case let .delegate(.propagationAccepted(hash)): seen = .accepted(hash)
            case let .delegate(.deliveryFailed(hash)): seen = .failed(hash)
            case let .router(.retryDue(hash, leg)): seen = .retryDue(hash, leg)
            case let .router(.delegate(.propagationFallbackDue(hash))): seen = .fallbackDue(hash)
            case let .endpoint(.closeLink(link)): seen = .linkClosedByUs(link)
            default: seen = nil
            }
            if let seen { log.withValue { $0.append(seen) } }
            return .none
        }
        LXMFNode()
    }
}

/// A node with an active direct link `bobLink` to `bob`, and an active link to its propagation node.
@MainActor
private func directStore(log: LockIsolated<[Seen]>, clock: TestClock<Duration> = TestClock(),
                         configure: (inout LXMFNode.State) -> Void = { _ in }) -> TestStoreOf<Recorded> {
    var state = LXMFNode.State(identity: Identity(),
                               endpoint: tcpDriverEndpoint(host: "h", port: 4242, reconnectOnDrop: false))
    state.router.knownPaths.insert(bob)
    state.router.directLinks[bob] = .active(linkID: bobLink)
    state.directLinks[bob] = bobLink
    state.linkDestinations[bobLink] = bob
    state.router.outboundPropagationNode = pn
    state.router.knownPaths.insert(pn)
    state.router.directLinks[pn] = .active(linkID: pnLink)
    state.directLinks[pn] = pnLink
    state.linkDestinations[pnLink] = pn
    configure(&state)
    let store = TestStore(initialState: state) { Recorded(log: log) } withDependencies: {
        $0.continuousClock = clock
        $0.date = .constant(Date(timeIntervalSince1970: 1700000000))
        $0.uuid = .incrementing
        $0.tcpConnection = TCPConnection(open: { _, _ in AsyncStream { _ in } }, send: { _ in }, close: { })
    }
    store.exhaustivity = .off
    return store
}

private func message(_ fill: String) -> LXMessage {
    LXMessage.create(source: Identity(), destinationHash: bob, timestamp: 1700000000.5,
                     title: Data("t".utf8), content: Data(fill.utf8))
}

/// Send `m` directly over `bobLink` and return the receipt token the link send carried, if any.
@MainActor
private func sendDirect(_ store: TestStoreOf<Recorded>, _ log: LockIsolated<[Seen]>, _ m: LXMessage) async -> Data? {
    #expect(m.directRepresentation == .packet)
    await store.send(.router(.send(message: m, desiredMethod: .direct)))
    await store.skipReceivedActions(strict: false)
    return token(log, m)
}

private func token(_ log: LockIsolated<[Seen]>, _ m: LXMessage) -> Data? {
    for seen in log.value.reversed() {
        if case let .receipted(link, data, token) = seen, link == bobLink, data == m.packed { return token }
    }
    return nil
}

private func count(_ log: LockIsolated<[Seen]>, _ seen: Seen) -> Int { log.value.filter { $0 == seen }.count }

/// Packets of `m` sent on `bobLink`, receipted or not.
private func directSends(_ log: LockIsolated<[Seen]>, _ m: LXMessage) -> Int {
    log.value.filter {
        switch $0 {
        case let .receipted(link, data, _), let .unreceipted(link, data): return link == bobLink && data == m.packed
        default: return false
        }
    }.count
}

@MainActor
private func deliver(_ store: TestStoreOf<Recorded>, token: Data) async {
    await store.send(.endpoint(.delegate(.packetDelivered(token: token))))
    await store.skipReceivedActions(strict: false)
}

@MainActor
private func timeOut(_ store: TestStoreOf<Recorded>, token: Data) async {
    await store.send(.endpoint(.delegate(.packetDeliveryFailed(token: token))))
    await store.skipReceivedActions(strict: false)
}

@MainActor
private func advance(_ store: TestStoreOf<Recorded>, _ clock: TestClock<Duration>, retries: Int) async {
    for _ in 0..<retries {
        await clock.advance(by: .seconds(LXMFDelivery.retryWaitSeconds))
        await store.skipReceivedActions(strict: false)
    }
}

@Suite @MainActor struct LXMFNodeDirectReceiptTests {

    /// (a) The link send of a direct message in packet representation asks the link for a receipt,
    /// and nothing goes out unreceipted.
    @Test func aDirectLinkPacketAsksForAReceipt() async {
        let log = LockIsolated<[Seen]>([])
        let store = directStore(log: log)
        let m = message("one link packet")
        let token = await sendDirect(store, log, m)
        #expect(token != nil, "the direct link packet asked for a receipt")
        #expect(count(log, .unreceipted(link: bobLink, data: m.packed)) == 0)
    }

    /// (b) The receipt confirms the message once, and no retry, resend or failure follows.
    @Test func theReceiptConfirmsOnceAndStopsTheRetries() async throws {
        let log = LockIsolated<[Seen]>([])
        let clock = TestClock()
        let store = directStore(log: log, clock: clock)
        let m = message("confirm me")
        let token = try #require(await sendDirect(store, log, m))

        await deliver(store, token: token)
        #expect(count(log, .confirmed(m.hash)) == 1)
        #expect(store.state.router.pendingDeliveries[.delivery(m.hash)] == nil)

        // A second proof (of a resend in flight) confirms nothing more.
        await deliver(store, token: token)
        await advance(store, clock, retries: LXMFDelivery.maxAttempts + 1)
        #expect(count(log, .confirmed(m.hash)) == 1)
        #expect(count(log, .retryDue(m.hash, .delivery)) == 0)
        #expect(count(log, .failed(m.hash)) == 0)
        #expect(directSends(log, m) == 1)
    }

    /// (c) A receipt under another token confirms nothing: another message's, the propagated copy's
    /// token for this message, or an unknown one. The right token still confirms afterwards.
    @Test func aReceiptForADifferentTokenConfirmsNothing() async throws {
        let log = LockIsolated<[Seen]>([])
        let store = directStore(log: log)
        let m = message("mine"), other = message("other")
        let token = try #require(await sendDirect(store, log, m))
        let otherToken = try #require(await sendDirect(store, log, other))
        #expect(token != otherToken)

        await deliver(store, token: otherToken)
        await deliver(store, token: m.hash)                         // the shape of a propagated receipt
        await deliver(store, token: Data(repeating: 0x99, count: 33))
        await deliver(store, token: Data(repeating: 0x99, count: 32))
        #expect(count(log, .confirmed(m.hash)) == 0)
        #expect(count(log, .accepted(m.hash)) == 0)
        #expect(store.state.router.pendingDeliveries[.delivery(m.hash)] != nil)

        await deliver(store, token: token)
        #expect(count(log, .confirmed(m.hash)) == 1)
    }

    /// The receipt's own timeout counts no attempt: the router's retry timer owns the retries
    /// (one attempt per retry wait), and a timeout after the confirmation cannot fail the message.
    @Test func theReceiptTimeoutCountsNoAttemptAndCannotFailAConfirmedMessage() async throws {
        let log = LockIsolated<[Seen]>([])
        let clock = TestClock()
        let store = directStore(log: log, clock: clock)
        let m = message("time me out")
        let token = try #require(await sendDirect(store, log, m))

        await timeOut(store, token: token)
        #expect(count(log, .retryDue(m.hash, .delivery)) == 0)
        #expect(count(log, .retryDue(m.hash, .propagated)) == 0)
        #expect(store.state.router.pendingDeliveries[.delivery(m.hash)]?.attempts == 1)
        #expect(directSends(log, m) == 1)

        await advance(store, clock, retries: 1)
        #expect(count(log, .retryDue(m.hash, .delivery)) == 1)
        #expect(store.state.router.pendingDeliveries[.delivery(m.hash)]?.attempts == 2)
        #expect(directSends(log, m) == 2)

        // The resend's proof confirms; a timeout of the first packet's receipt after that changes nothing.
        await deliver(store, token: token)
        #expect(count(log, .confirmed(m.hash)) == 1)
        await timeOut(store, token: token)
        await advance(store, clock, retries: LXMFDelivery.maxAttempts + 1)
        #expect(count(log, .failed(m.hash)) == 0)
        #expect(count(log, .confirmed(m.hash)) == 1)
    }

    /// A lost proof tears the delivery link down, as reference's `__link_packet_timed_out` does
    /// (LXMessage.py:638-643). It is the sender's only sign that the peer dropped the link; on a paced
    /// radio the link's stale time is 720 s. A timeout after the confirmation closes nothing.
    @Test func aLostProofTearsTheDeliveryLinkDown() async throws {
        let log = LockIsolated<[Seen]>([])
        let store = directStore(log: log)
        let m = message("lost proof")
        let token = try #require(await sendDirect(store, log, m))
        await timeOut(store, token: token)
        #expect(count(log, .linkClosedByUs(bobLink)) == 1)
        #expect(count(log, .linkClosedByUs(pnLink)) == 0)
        #expect(store.state.directPacketReceipts[LXMFNode.directReceiptToken(m.hash)] == nil)

        let confirmed = message("confirmed first")
        let confirmedToken = try #require(await sendDirect(store, log, confirmed))
        await deliver(store, token: confirmedToken)
        await timeOut(store, token: confirmedToken)
        #expect(count(log, .linkClosedByUs(bobLink)) == 1, "a timeout after the proof closes nothing")
    }

    /// IS-32, in clock order. The router resends on its own retry timer (10 s), sooner than the first
    /// send's receipt times out (11.25 s on a fast link), so the first send's lost proof is reported
    /// while the resend is in flight on the same link. That timeout tears the link down: reference
    /// would already have, at max(rtt·6, 5 ms) (Packet.py:430, LXMessage.py:638-643), and it never
    /// has a resend outstanding to wait for. Before IS-32 only the LATEST send's timeout did, and on a
    /// fast link that one never comes first, so every send went into a half-open link and the message
    /// failed. The resend's own timeout, after it, closes nothing more.
    @Test func anEarlierSendsLostProofTearsDownTheLinkCarryingTheResend() async throws {
        let log = LockIsolated<[Seen]>([])
        let clock = TestClock()
        let store = directStore(log: log, clock: clock)
        let m = message("resent before the first receipt ran out")
        let first = try #require(await sendDirect(store, log, m))
        await advance(store, clock, retries: 1)                             // the resend, at 10 s
        #expect(directSends(log, m) == 2)
        let second = try #require(token(log, m))
        #expect(second != first, "each send has its own receipt token")

        await timeOut(store, token: first)                                  // the first's receipt, at 11.25 s
        #expect(count(log, .linkClosedByUs(bobLink)) == 1, "the first send's lost proof tears the link down")
        #expect(store.state.directPacketReceipts[LXMFNode.directReceiptToken(m.hash)] == nil)

        await timeOut(store, token: second)                                 // the resend's, at 21.25 s
        #expect(count(log, .linkClosedByUs(bobLink)) == 1, "nothing more is closed")
        #expect(count(log, .failed(m.hash)) == 0, "the lost proofs fail nothing: the router's attempts do")
    }

    /// The proof of an earlier send still confirms the message after a resend.
    @Test func anEarlierSendsProofConfirmsAfterAResend() async throws {
        let log = LockIsolated<[Seen]>([])
        let clock = TestClock()
        let store = directStore(log: log, clock: clock)
        let m = message("the first proof was late")
        let first = try #require(await sendDirect(store, log, m))
        await advance(store, clock, retries: 1)
        #expect(directSends(log, m) == 2)
        await deliver(store, token: first)
        #expect(count(log, .confirmed(m.hash)) == 1)
        #expect(store.state.directPacketReceipts.isEmpty)
    }

    /// (d) The link closes before the receipt: the message is left to the router's retry path
    /// (no confirmation, no outcome), and nothing from the closed link's receipt is taken for it.
    /// Its retry finds the link being re-established: nothing can be sent, so it counts nothing and
    /// waits, due, for that link (R55).
    @Test func aLinkClosingBeforeTheReceiptLeavesTheMessageToTheRetryPath() async throws {
        let log = LockIsolated<[Seen]>([])
        let clock = TestClock()
        let store = directStore(log: log, clock: clock)
        let m = message("closed under me")
        let token = try #require(await sendDirect(store, log, m))

        await store.send(.endpoint(.delegate(.linkClosed(linkID: bobLink, reason: .destinationClosed))))
        await store.skipReceivedActions(strict: false)
        await timeOut(store, token: token)
        await deliver(store, token: token)
        #expect(count(log, .confirmed(m.hash)) == 0)
        #expect(count(log, .retryDue(m.hash, .propagated)) == 0)
        #expect(count(log, .retryDue(m.hash, .delivery)) == 0)
        #expect(store.state.router.pendingDeliveries[.delivery(m.hash)]?.attempts == 1)

        await advance(store, clock, retries: 1)
        #expect(count(log, .retryDue(m.hash, .delivery)) == 1)
        #expect(store.state.router.pendingDeliveries[.delivery(m.hash)]?.attempts == 1)
        #expect(store.state.router.dueAwaitingLink.contains(.delivery(m.hash)))
        #expect(count(log, .confirmed(m.hash)) == 0)
        #expect(count(log, .failed(m.hash)) == 0)
    }

    /// (e) The propagated copy's link receipt still maps to the propagated copy, with a direct copy of
    /// the same message in flight at the same time: each receipt settles only its own copy.
    @Test func eachLinkReceiptSettlesOnlyItsOwnCopy() async throws {
        let log = LockIsolated<[Seen]>([])
        let store = directStore(log: log)
        let m = message("both copies")
        let token = try #require(await sendDirect(store, log, m))
        await store.send(.router(.sendViaPropagation(message: m, propagationPacked: smallContainer)))
        await store.skipReceivedActions(strict: false)
        #expect(log.value.contains(.receipted(link: pnLink, data: smallContainer, token: m.hash)))

        await deliver(store, token: m.hash)
        #expect(count(log, .accepted(m.hash)) == 1)
        #expect(count(log, .confirmed(m.hash)) == 0)
        #expect(store.state.router.pendingDeliveries[.delivery(m.hash)] != nil)

        await deliver(store, token: token)
        #expect(count(log, .confirmed(m.hash)) == 1)
        #expect(count(log, .accepted(m.hash)) == 1)
    }

    /// A direct link packet confirmed after its propagated copy went out is handled as a late
    /// Resource confirmation is (`routerLegResourceConclusionResolvesTheCopyThatSentIt`): the
    /// delivery is confirmed, the propagated copy already transmitted is left to finish, and its
    /// own receipt is a second success, not a failure.
    @Test func aLateDirectReceiptLeavesAPropagatedCopyAlreadySentToFinish() async throws {
        let log = LockIsolated<[Seen]>([])
        let store = directStore(log: log)
        let m = message("late")
        let token = try #require(await sendDirect(store, log, m))
        await store.send(.router(.sendViaPropagation(message: m, propagationPacked: smallContainer)))
        await store.skipReceivedActions(strict: false)

        await deliver(store, token: token)
        #expect(count(log, .confirmed(m.hash)) == 1)
        #expect(store.state.router.pendingDeliveries[.propagated(m.hash)] != nil)

        await deliver(store, token: m.hash)
        #expect(count(log, .accepted(m.hash)) == 1)
        #expect(count(log, .failed(m.hash)) == 0)
    }

    /// A direct link packet of a fallback-eligible message, confirmed before its fallback is due:
    /// the fallback never starts.
    @Test func aConfirmedDirectLinkPacketStartsNoFallback() async throws {
        let log = LockIsolated<[Seen]>([])
        let clock = TestClock()
        let store = directStore(log: log, clock: clock)
        let m = message("no fallback")
        await store.send(.router(.markFallbackEligible(messageHash: m.hash)))
        let token = try #require(await sendDirect(store, log, m))

        await deliver(store, token: token)
        #expect(count(log, .confirmed(m.hash)) == 1)
        await advance(store, clock, retries: LXMFDelivery.maxAttempts + 1)
        #expect(count(log, .fallbackDue(m.hash)) == 0)
        #expect(!store.state.router.fallbackEligible.contains(m.hash))
        #expect(store.state.router.pendingDeliveries[.propagated(m.hash)] == nil)
    }

    /// The outstanding-receipt table holds one entry per message the router still holds as a pending
    /// delivery copy: an entry for any other is pruned at the next insert, and a resend replaces its
    /// message's entry rather than adding one.
    @Test func theReceiptTableIsBoundedByTheRoutersPendingDeliveryCopies() async throws {
        let log = LockIsolated<[Seen]>([])
        let clock = TestClock()
        let stale = message("long gone")
        let staleToken = LXMFNode.directReceiptToken(stale.hash)
        let seededStore = directStore(log: log, clock: clock) {
            $0.directPacketReceipts[staleToken] = .init(messageHash: stale.hash, linkID: bobLink)
        }

        let m = message("fresh")
        _ = try #require(await sendDirect(seededStore, log, m))
        #expect(seededStore.state.directPacketReceipts[staleToken] == nil, "an entry with no pending copy was pruned")
        #expect(seededStore.state.directPacketReceipts.count == 1)

        await advance(seededStore, clock, retries: 1)                       // the resend: same key, one entry
        #expect(directSends(log, m) == 2)
        #expect(seededStore.state.directPacketReceipts.keys.sorted { $0.lexicographicallyPrecedes($1) }
                == [LXMFNode.directReceiptToken(m.hash)])
    }

    /// The table is emptied for a message on its confirmation, its failure and its cancel, and for a
    /// link when it closes (entries on other links stay).
    @Test func theReceiptTableIsEmptiedOnOutcomeCancelAndLinkClose() async throws {
        let log = LockIsolated<[Seen]>([])
        let clock = TestClock()
        let carol = Data(repeating: 0xC0, count: 16), carolLink = Data(repeating: 0xC1, count: 16)
        let store = directStore(log: log, clock: clock) {
            $0.router.knownPaths.insert(carol)
            $0.router.directLinks[carol] = .active(linkID: carolLink)
            $0.directLinks[carol] = carolLink
            $0.linkDestinations[carolLink] = carol
        }

        let confirmed = message("confirmed")
        let confirmedToken = try #require(await sendDirect(store, log, confirmed))
        await deliver(store, token: confirmedToken)
        #expect(store.state.directPacketReceipts.isEmpty)

        let cancelled = message("cancelled")
        let cancelledToken = try #require(await sendDirect(store, log, cancelled))
        await store.send(.cancelOutbound(messageHash: cancelled.hash))
        await store.skipReceivedActions(strict: false)
        #expect(store.state.directPacketReceipts.isEmpty)
        await deliver(store, token: cancelledToken)
        #expect(count(log, .confirmed(cancelled.hash)) == 0)

        // One message on `bobLink`, one on another link to another peer: closing `bobLink` drops only its own.
        let toCarol = LXMessage.create(source: Identity(), destinationHash: carol, timestamp: 1700000000.5,
                                       title: Data("t".utf8), content: Data("carol".utf8))
        await store.send(.router(.send(message: toCarol, desiredMethod: .direct)))
        await store.skipReceivedActions(strict: false)
        let onBob = message("on bob")
        _ = try #require(await sendDirect(store, log, onBob))
        #expect(store.state.directPacketReceipts.count == 2)
        await store.send(.endpoint(.delegate(.linkClosed(linkID: bobLink, reason: .destinationClosed))))
        await store.skipReceivedActions(strict: false)
        #expect(store.state.directPacketReceipts.values.map(\.messageHash) == [toCarol.hash])

        // Failure: carol's copy runs out of retries with no proof.
        await advance(store, clock, retries: LXMFDelivery.maxAttempts + 1)
        #expect(count(log, .failed(toCarol.hash)) == 1)
        #expect(store.state.directPacketReceipts.values.allSatisfy { $0.messageHash != toCarol.hash })
    }

    /// Two nodes over mocked TCP, a real link between them. The recipient's proof of the one link
    /// packet confirms the message; before it, a copy of that proof with its signature altered is
    /// handed to the sender and confirms nothing (the receipt is checked by `LinkSession`'s proof
    /// validation, Link.py:1279-1283, not taken on trust).
    @Test func onlyTheRecipientsValidProofConfirmsTheMessage() async throws {
        let clock = TestClock()
        let aIdentity = Identity(), bIdentity = Identity()
        let bDeliveryHash = LXMessage.deliveryHash(identityHash: bIdentity.hash)

        func make(_ host: String, _ identity: Identity, _ sent: LockIsolated<[Data]>)
            -> (TestStore<LXMFNode.State, LXMFNode.Action>, AsyncStream<TCPEvent>.Continuation) {
            let events = AsyncStream<TCPEvent>.makeStream()
            let store = TestStore(initialState: LXMFNode.State(
                identity: identity, endpoint: TCPEndpoint.State(host: host, port: 4242, reconnectOnDrop: false))
            ) { LXMFNode() } withDependencies: {
                $0.tcpConnection = TCPConnection(open: { _, _ in events.stream },
                                                 send: { d in sent.withValue { $0.append(d) } },
                                                 close: { })
                $0.continuousClock = clock
                $0.date = .constant(Date(timeIntervalSince1970: 1700000000.5))
                $0.uuid = .incrementing
            }
            store.exhaustivity = .off
            return (store, events.continuation)
        }
        func isInterfaceSend(_ a: LXMFNode.Action) -> Bool {
            if case .endpoint(.tcpClients(.element(id: _, action: .interface(.send)))) = a { return true }; return false
        }
        func frames(_ sent: LockIsolated<[Data]>, atLeast n: Int) async {
            for _ in 0..<1_000 where sent.value.count < n { await Task.yield() }
        }

        let sentA = LockIsolated<[Data]>([]), sentB = LockIsolated<[Data]>([])
        let (a, eventsA) = make("a", aIdentity, sentA)
        let (b, eventsB) = make("b", bIdentity, sentB)
        await a.send(.endpoint(.start)); eventsA.yield(.connected)
        await b.send(.endpoint(.start)); eventsB.yield(.connected)
        await a.send(.registerDelivery)
        await a.receive(isInterfaceSend)
        await b.send(.registerDelivery)
        await b.receive(isInterfaceSend)
        await frames(sentA, atLeast: 1); await frames(sentB, atLeast: 1)
        eventsA.yield(.data(sentB.value.last!))
        await a.receive { if case .endpoint(.delegate(.pathLearned)) = $0 { return true }; return false }
        eventsB.yield(.data(sentA.value.last!))
        await b.receive { if case .endpoint(.delegate(.pathLearned)) = $0 { return true }; return false }

        // A message that fits one link packet but not one opportunistic packet.
        let content = Data(String(repeating: "x", count: 310).utf8)
        let m = LXMessage.create(source: aIdentity, destinationHash: bDeliveryHash, timestamp: 1700000000.5,
                                 title: Data("t".utf8), content: content)
        #expect(m.packed.count > 400 && m.packed.count <= Link.mdu)
        #expect(m.directRepresentation == .packet)
        await a.send(.send(destinationHash: bDeliveryHash, title: Data("t".utf8), content: content, method: .direct))
        await a.receive(isInterfaceSend)                                    // LINKREQUEST
        await frames(sentA, atLeast: 2)
        eventsB.yield(.data(sentA.value.last!))
        await b.receive(isInterfaceSend)                                    // LRPROOF
        await frames(sentB, atLeast: 2)
        let lrrttIdx = sentA.value.count
        eventsA.yield(.data(sentB.value.last!))
        await a.receive { if case .endpoint(.delegate(.linkEstablished)) = $0 { return true }; return false }
        await a.skipReceivedActions(strict: false)
        await frames(sentA, atLeast: lrrttIdx + 2)                          // LRRTT, then the message
        eventsB.yield(.data(sentA.value[lrrttIdx]))
        await b.receive { if case .endpoint(.delegate(.linkEstablished)) = $0 { return true }; return false }

        let bFrames = sentB.value.count
        eventsB.yield(.data(sentA.value[lrrttIdx + 1]))
        await b.receive { action in
            if case let .delegate(.messageReceived(got, _, method)) = action { return got.hash == m.hash && method == .direct }
            return false
        }
        await b.skipReceivedActions(strict: false)
        await frames(sentB, atLeast: bFrames + 1)
        let proof = try #require(sentB.value.last)

        // The same proof with one signature byte changed. The packet's last byte is the signature's.
        var body = HDLC.unescape(Data(proof.dropFirst().dropLast()))
        body[body.index(before: body.endIndex)] ^= 0x01
        let forged = HDLC.frame(body)
        eventsA.yield(.data(forged))
        await a.receive { if case .endpoint(.transport(.received)) = $0 { return true }; return false }
        await a.skipReceivedActions(strict: false)
        #expect(a.state.router.pendingDeliveries[.delivery(m.hash)] != nil, "a forged proof confirmed the message")

        eventsA.yield(.data(proof))
        await a.receive(.delegate(.deliveryConfirmed(messageHash: m.hash)))
        #expect(a.state.router.pendingDeliveries[.delivery(m.hash)] == nil)

        await a.send(.endpoint(.stop)); await b.send(.endpoint(.stop))
    }
}
