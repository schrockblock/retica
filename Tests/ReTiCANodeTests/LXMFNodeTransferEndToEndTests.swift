import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCAInterfaces
@testable import ReTiCATransport

// Transfer-aware delivery end to end: two LXMFNodes over mocked TCP (the harness of
// LXMFNodeSinglePacketProofEndToEndTests), with a pump that forwards every frame either node writes.

/// SHA-256-derived bytes: bzip2 cannot shrink them, so a 3 MB payload really is three segments.
private func transferIncompressible(count: Int) -> Data {
    var result = Data()
    result.reserveCapacity(count)
    var i = 0
    while result.count < count {
        let chunk = Crypto.fullHash(Data([0x3E, UInt8(i & 0xff), UInt8((i >> 8) & 0xff), UInt8((i >> 16) & 0xff)]))
        result.append(contentsOf: chunk.prefix(min(chunk.count, count - result.count)))
        i += 1
    }
    return result
}

@MainActor
private func nextFrame(_ sent: LockIsolated<[Data]>, after count: Int) async -> Data {
    for _ in 0..<1_000 where sent.value.count <= count { await Task.yield() }
    #expect(sent.value.count == count + 1, "expected exactly one new frame")
    return sent.value.last ?? Data()
}

/// A stamp generator that searches nothing: every stamp is 32 fixed bytes, and a propagation pack is
/// the real encrypted entry with that stamp in the real container. It records the propagation cost
/// each pack was asked for. For a test about when a propagated copy starts, not about stamps (the
/// real searches are tested in the stamp suites).
private func fixedStampGenerator(propagationCosts: LockIsolated<[Double]>) -> LXMFStampGenerator {
    let stamp = Data(repeating: 0x5D, count: LXStamper.stampSize)
    return LXMFStampGenerator(
        deliveryStamp: { _, _ in stamp },
        propagationPack: { message, recipient, ratchet, timestamp, cost in
            propagationCosts.withValue { $0.append(cost) }
            let entry = LXMFPropagation.stamplessEntry(message: message, recipientIdentity: recipient, ratchet: ratchet,
                                                       ephemeralPrivateKey: SecureRandom.bytes(32), iv: SecureRandom.bytes(16))
            return LXMFPropagation.container(timestamp: timestamp, entries: [entry + stamp])
        },
        peeringKey: { _, _ in stamp })
}

private func isTCPSend(_ action: LXMFNode.Action) -> Bool {
    if case .endpoint(.tcpClients(.element(id: _, action: .interface(.send)))) = action { return true }
    return false
}

@MainActor
private final class TransferPair {
    let clock = TestClock()
    let aIdentity = Identity()
    let bIdentity = Identity()
    let sentA = LockIsolated<[Data]>([])
    let sentB = LockIsolated<[Data]>([])
    var a: TestStore<LXMFNode.State, LXMFNode.Action>!
    var b: TestStore<LXMFNode.State, LXMFNode.Action>!
    var eventsA: AsyncStream<TCPEvent>.Continuation!
    var eventsB: AsyncStream<TCPEvent>.Continuation!
    /// How many frames of each node's output the pump has delivered to the other.
    var forwardedA = 0
    var forwardedB = 0
    /// The hash of every message B's node reported as received, in order: what B's user was shown.
    /// (The stores are not exhaustive, so a second report of one message would otherwise go unseen.)
    let shownToB = LockIsolated<[Data]>([])

    var bDeliveryHash: Data { LXMessage.deliveryHash(identityHash: bIdentity.hash) }

    /// `stampGeneratorA`: A's stamp searches, when a test wants other than the dependency's default.
    /// `preparerA`: how A prepares an outgoing Resource, when a test wants the gap between asking
    /// and advertising held open (the test default prepares in place).
    init(configureA: (inout LXMFNode.State) -> Void = { _ in },
         configureB: (inout LXMFNode.State) -> Void = { _ in },
         stampGeneratorA: LXMFStampGenerator? = nil,
         preparerA: ResourcePreparer? = nil) {
        let nodeA = TransferPair.makeNode("a", aIdentity, sentA, clock, configureA, stampGeneratorA, preparerA,
                                          LockIsolated([]))
        a = nodeA.0
        eventsA = nodeA.1
        let nodeB = TransferPair.makeNode("b", bIdentity, sentB, clock, configureB, nil, nil, shownToB)
        b = nodeB.0
        eventsB = nodeB.1
    }

    private static func makeNode(_ host: String, _ identity: Identity, _ sent: LockIsolated<[Data]>,
                                 _ clock: TestClock<Duration>, _ configure: (inout LXMFNode.State) -> Void,
                                 _ stampGenerator: LXMFStampGenerator?, _ preparer: ResourcePreparer?,
                                 _ shown: LockIsolated<[Data]>)
        -> (TestStore<LXMFNode.State, LXMFNode.Action>, AsyncStream<TCPEvent>.Continuation) {
        let events = AsyncStream<TCPEvent>.makeStream()
        var state = LXMFNode.State(identity: identity,
                                   endpoint: TCPEndpoint.State(host: host, port: 4242, reconnectOnDrop: false))
        configure(&state)
        let store = TestStore(initialState: state) {
            CombineReducers {
                LXMFNode()
                Reduce<LXMFNode.State, LXMFNode.Action> { _, action in
                    if case let .delegate(.messageReceived(message, _, _)) = action { shown.withValue { $0.append(message.hash) } }
                    return .none
                }
            }
        } withDependencies: {
            $0.tcpConnection = TCPConnection(open: { _, _ in events.stream },
                                             send: { d in sent.withValue { $0.append(d) } },
                                             close: { })
            $0.continuousClock = clock
            // Wall time follows the test clock, so a link's measured RTT is test-clock time.
            $0.date = DateGenerator {
                let (seconds, attoseconds) = TestClock<Duration>.Instant().duration(to: clock.now).components
                return Date(timeIntervalSince1970: 1700000000.5 + Double(seconds) + Double(attoseconds) / 1e18)
            }
            $0.uuid = .incrementing
            if let stampGenerator { $0.lxmfStampGenerator = stampGenerator }
            if let preparer { $0.resourcePreparer = preparer }
        }
        store.exhaustivity = .off
        return (store, events.continuation)
    }

    /// Start both nodes, register both delivery destinations, and hand each announce to the other.
    func connectAndIntroduce() async {
        await a.send(.endpoint(.start)); eventsA.yield(.connected)
        await b.send(.endpoint(.start)); eventsB.yield(.connected)
        await a.send(.registerDelivery)
        await a.receive(isTCPSend)
        let aAnnounce = await nextFrame(sentA, after: 0)
        await b.send(.registerDelivery)
        await b.receive(isTCPSend)
        let bAnnounce = await nextFrame(sentB, after: 0)
        eventsA.yield(.data(bAnnounce))
        await a.receive { if case .endpoint(.delegate(.pathLearned)) = $0 { return true }; return false }
        eventsB.yield(.data(aAnnounce))
        await b.receive { if case .endpoint(.delegate(.pathLearned)) = $0 { return true }; return false }
        forwardedA = sentA.value.count
        forwardedB = sentB.value.count
    }

    /// A message from A to B carrying `bytes` as a file-attachment field (LXMF field 5).
    func attachmentMessage(bytes: Data) -> LXMessage {
        LXMessage.create(source: aIdentity, destinationHash: bDeliveryHash, timestamp: 1700000000.5,
                         title: Data("file".utf8), content: Data("see attachment".utf8),
                         fields: [.init(5, .array([.array([.string("blob.bin"), .bin(bytes)])]))])
    }

    /// Deliver every frame either node has written to the other, oldest first, until `done()` holds.
    /// `bToADelay` is advanced on the shared clock before each B→A frame (B's requests and proofs),
    /// so every request round costs that much test-clock time. Returns false if nothing moved for
    /// 200 idle rounds (a stalled transfer), true once `done()` holds.
    func pump(bToADelay: Duration = .zero,
              keepA: () -> Bool = { false }, keepB: () -> Bool = { false },
              skipEvery: Int = 50,
              sample: () -> Void = {}, until done: () -> Bool) async -> Bool {
        var idle = 0
        var rounds = 0
        while !done() {
            var moved = false
            while forwardedA < sentA.value.count {
                let frame = sentA.value[forwardedA]
                forwardedA += 1
                eventsB.yield(.data(frame))
                moved = true
                await Task.megaYield()
            }
            while forwardedB < sentB.value.count {
                let frame = sentB.value[forwardedB]
                forwardedB += 1
                if bToADelay > .zero { await clock.advance(by: bToADelay) }
                eventsA.yield(.data(frame))
                moved = true
                await Task.megaYield()
            }
            sample()
            rounds += 1
            // `p.a.state`/`p.b.state` are TestStore snapshots: they only advance when explicitly
            // synced (`.receive()` or `skipReceivedActions()`), so `until`/`sample` see a snapshot up
            // to `skipEvery` rounds stale between syncs. That is fine for a transfer spanning
            // thousands of rounds (the 3 MB / slow-link tests): 50-round staleness is a rounding
            // error against the whole. It is NOT fine for a small, fast transfer (this file's cancel
            // test, ~200 KB) whose entire run can finish inside one 50-round window — the snapshot
            // would jump straight from "just started" to "already fully delivered", overshooting a
            // threshold like "progress >= 0.4" without ever observing it. Callers with a
            // fast-finishing pump pass a smaller `skipEvery` to keep the snapshot's staleness small
            // relative to the whole transfer.
            //
            // B is synced BEFORE `keepA` is evaluated: a caller's `keepA` may read `p.b.state` (to
            // gate on a B-side signal that fires causally before A's own completion), and evaluating
            // it against a stale, pre-sync B snapshot would defeat that entirely.
            if rounds % skipEvery == 0 {
                if !keepB() { await b.skipReceivedActions(strict: false) }
                if !keepA() { await a.skipReceivedActions(strict: false) }
            }
            if moved {
                idle = 0
            } else {
                idle += 1
                if idle > 200 { return false }
                await Task.megaYield()
            }
        }
        return true
    }

    /// Carry frames both ways until neither node writes anything more.
    func settle() async {
        _ = await pump(skipEvery: 5, until: { false })
        await a.skipReceivedActions(strict: false)
        await b.skipReceivedActions(strict: false)
    }

    func stop() async {
        await a.send(.endpoint(.stop))
        await b.send(.endpoint(.stop))
    }
}

/// B accepts deliveries up to 4000 KB: the default limit, 1000 KB (reference `DELIVERY_LIMIT`),
/// refuses a 3 MB message at its advertisement, and this test is about the transfer, not the limit.
///
/// Time limit 20 min (review N-3, fix round 2 of Task 11c): the test is CPU-bound (about 250 s of CPU
/// in Task 11c's measurements, the same on its base) and passes alone, but ran past its old 10 min
/// limit while other test processes shared the machine. Its wall time is not a production measure;
/// the limit only stops a hang.
@Test(.timeLimit(.minutes(20))) @MainActor func transferEndToEndThreeMegabytesConfirmWithMonotonicProgress() async {
    let p = TransferPair(configureB: { $0.deliveryTransferLimitKB = 4000 })
    await p.connectAndIntroduce()
    let msg = p.attachmentMessage(bytes: transferIncompressible(count: 3_000_000))
    #expect(msg.packed.count > 2 * LinkSession.maxEfficientSize)          // three segments
    let key = LXMFRouter.DeliveryKey.delivery(msg.hash)
    await p.a.send(.sendMessage(message: msg, fallbackToPropagation: false))
    var outbound: [Double] = []
    var inbound: [Double] = []
    var attempts = 0
    func sample() {
        if let f = p.a.state.transferProgress[key], f != outbound.last { outbound.append(f) }
        if let f = p.b.state.inboundProgress.values.first, f != inbound.last { inbound.append(f) }
        attempts = max(attempts, p.a.state.router.pendingDeliveries[key]?.attempts ?? 0)
    }
    // FIX ROUND 1 (documented in the task report): the brief's `keepA`/`until` both read
    // `pendingDeliveries[key] == nil` — the SAME condition — so at the one moment `keepA()` could
    // ever matter (deciding whether to skip A), `until()` was already true too and the pump had
    // already exited. `keepA` never actually gated anything.
    //
    // The fix runs the pump in two phases, gating A on a signal that fires causally BEFORE B sends
    // its proof back to A (not on A's own completion): B's inbound progress nearly done, or B's
    // router having recorded the message as `seen` (checked in addition, since B's proof can go out
    // before its router records `seen`). Phase 1 stops skipping A once that signal fires — well
    // before the confirmation cascade (`resourceConcluded → resourceDeliveredOnLink → delivered →
    // succeed → deliveryConfirmed`) begins on A. Phase 2 then pumps with `keepA: { true }`
    // (permanently un-gated) until B's proof has been fully forwarded into A's event stream, so that
    // whichever rounds the confirmation cascade actually runs in, A's queue is never drained by a
    // periodic skip and the terminal `.delegate(.deliveryConfirmed(...))` survives for the explicit
    // `.receive()` below to find.
    func bAlmostDone() -> Bool {
        (p.b.state.inboundProgress.values.first ?? 0) >= 0.95 || p.b.state.router.seen.contains(msg.hash)
    }
    let phase1 = await p.pump(
        keepA: { bAlmostDone() },
        keepB: { p.b.state.router.seen.contains(msg.hash) },
        sample: sample,
        until: { bAlmostDone() })
    #expect(phase1, "the transfer stalled before B was nearly done")
    let phase2 = await p.pump(
        keepA: { true },
        keepB: { p.b.state.router.seen.contains(msg.hash) },
        sample: sample,
        until: { p.b.state.router.seen.contains(msg.hash) && p.forwardedB == p.sentB.value.count })
    #expect(phase2, "B's proof never reached A")
    await p.b.receive { action in
        guard case let .delegate(.messageReceived(m, validated, method)) = action else { return false }
        return m.hash == msg.hash && m.fields == msg.fields && validated && method == .direct
    }
    // `finishProgress` (LXMFNode.swift, handling `.router(.delegate(.deliveryConfirmed(hash)))`)
    // clears `transferProgress[key]` in the SAME step that it decides whether to report 1.0, so
    // polling the dict (as `sample()` does) can never observe the true final value — by the time any
    // sync makes it visible, it is already gone. It always reports a `.deliveryProgress(fraction: 1)`
    // delegate when the sender's own bookkeeping had not already reached 1.0 (which — confirmed by
    // this test's own `outbound` tail topping out below 1.0 — is the case here), so that delegate,
    // not the dict, is the reliable way to observe "sender progress ends at 1.0".
    await p.a.receive { action in
        if case let .delegate(.deliveryProgress(hash, fraction)) = action { return hash == msg.hash && fraction == 1 }
        return false
    }
    outbound.append(1.0)
    await p.a.receive(.delegate(.deliveryConfirmed(messageHash: msg.hash)))
    #expect(p.a.state.router.succeededMessages.contains(msg.hash))
    #expect(attempts == 1, "the message was resent mid-transfer")
    #expect(outbound.count > 10)
    #expect(outbound == outbound.sorted())
    #expect((outbound.first ?? 0) >= LXMFNode.linkActiveProgress)
    #expect(outbound.last == 1.0, "sender progress should end at 1.0")
    #expect(inbound.count > 10)
    #expect(inbound == inbound.sorted())
    await p.stop()
}

/// The old router resent a Resource copy every 10 s and failed it at 50 s. Ruling P3: a 1_100_000-byte
/// payload (still two 1 MB segments) with a B→A delay on every frame B sends, so each request round
/// costs that much test-clock time, must outlast those 50 s and still be sent once and confirmed.
///
/// The delay must keep each round's data rate under RATE_FAST (6250 B/s, `ResourceWindow.rateFast`):
/// above it the receiver opens its window to the FAST ceiling of 75 parts after 4 rounds (reference
/// Resource.py:921-934), and the transfer needs a few times fewer rounds. At 250 ms a 10-part round
/// measured 10 · 464 B / 0.25 s ≈ 18.6 kB/s, the window opened, and the transfer ended at 20 s of test
/// clock, so from Task 11b's rate feed (990bdfc) the test no longer tested its claim. At 1 s a round is
/// 4640 B/s, the ceiling stays at the SLOW 10, and the transfer spans about 240 rounds ≈ 240 s, past
/// 50 s with room. (Fix round 1 of Task 11c; a probe with the fast ceiling held at 10 passed at
/// 250 ms, so the fast tier was the only cause.)
/// B accepts deliveries up to 4000 KB, as above: 1,100,000 B is over the 1000 KB default.
@Test(.timeLimit(.minutes(10))) @MainActor func transferEndToEndSlowLinkOutlastsTheOldRetrySaga() async {
    let p = TransferPair(configureB: { $0.deliveryTransferLimitKB = 4000 })
    await p.connectAndIntroduce()
    let msg = p.attachmentMessage(bytes: transferIncompressible(count: 1_100_000))
    let key = LXMFRouter.DeliveryKey.delivery(msg.hash)
    await p.a.send(.sendMessage(message: msg, fallbackToPropagation: false))
    var outbound: [Double] = []
    var attempts = 0
    func sample() {
        if let f = p.a.state.transferProgress[key], f != outbound.last { outbound.append(f) }
        attempts = max(attempts, p.a.state.router.pendingDeliveries[key]?.attempts ?? 0)
    }
    // FIX ROUND 1 (documented in the task report, same reasoning as the monotonic-progress test):
    // `keepA`/`until` both reading `pendingDeliveries[key] == nil` made `keepA` dead. Two-phase pump
    // gated on B instead, so A's queue is never drained once the confirmation cascade could begin.
    func bAlmostDone() -> Bool {
        (p.b.state.inboundProgress.values.first ?? 0) >= 0.95 || p.b.state.router.seen.contains(msg.hash)
    }
    // 1 s per B→A frame keeps every round under RATE_FAST (see the doc comment).
    let phase1 = await p.pump(
        bToADelay: .seconds(1),
        keepA: { bAlmostDone() },
        sample: sample,
        until: { bAlmostDone() })
    #expect(phase1, "the transfer stalled before B was nearly done")
    let phase2 = await p.pump(
        bToADelay: .seconds(1),
        keepA: { true },
        sample: sample,
        until: { p.b.state.router.seen.contains(msg.hash) && p.forwardedB == p.sentB.value.count })
    #expect(phase2, "B's proof never reached A")
    await p.a.receive(.delegate(.deliveryConfirmed(messageHash: msg.hash)))
    #expect(p.a.state.router.succeededMessages.contains(msg.hash))
    let elapsed = TestClock<Duration>.Instant().duration(to: p.clock.now)
    #expect(elapsed > .seconds(50), "the harness did not slow the transfer enough to matter")
    #expect(attempts == 1, "the message was resent mid-transfer")
    #expect(outbound == outbound.sorted())
    await p.stop()
}

@Test(.timeLimit(.minutes(5))) @MainActor func transferEndToEndCancelMidTransferFailsThePeersTransfer() async {
    let p = TransferPair()
    await p.connectAndIntroduce()
    let msg = p.attachmentMessage(bytes: transferIncompressible(count: 200_000))
    let key = LXMFRouter.DeliveryKey.delivery(msg.hash)
    await p.a.send(.sendMessage(message: msg, fallbackToPropagation: false))
    // DEVIATION (documented in the task report): the brief's `p.pump(until: ...)` calls below use
    // the harness's default `skipEvery: 50`. Empirically that is too coarse for this 200 KB
    // transfer: `p.a.state`/`p.b.state` only advance when a periodic `skipReceivedActions` syncs
    // them, and this transfer's entire run (start to full delivery) can complete inside one
    // 50-round window. Verified directly: at round 50 (the very first sync point) the snapshot
    // still showed no progress at all, and the very same sync immediately revealed the transfer
    // already fully delivered to B — the "progress >= 0.4" threshold was never observed because the
    // snapshot jumped straight from "not started" to "already done". `skipEvery: 5` keeps the
    // snapshot's staleness small relative to this transfer's much shorter overall length.
    let halfway = await p.pump(skipEvery: 5, until: { (p.a.state.transferProgress[key] ?? 0) >= 0.4 })
    #expect(halfway, "the transfer stalled before it was worth cancelling")
    #expect(p.b.state.endpoint.links.contains { !$0.transfers.isEmpty }, "B is mid-transfer")
    await p.a.send(.cancelOutbound(messageHash: msg.hash))
    await p.a.receive(.delegate(.deliveryCancelled(messageHash: msg.hash)))
    // DEVIATION (documented in the task report): `cancelOutbound`'s reducer merges TWO sibling
    // effects — the `.deliveryCancelled` delegate above, and a separate `.cancelResource` delegate
    // that is what actually clears the link's `transfers` entry a few hops later. Receiving the
    // former does not guarantee the latter's cascade has also been synced into this snapshot yet.
    // One more explicit sync (harmless here — nothing else is being asserted by action identity at
    // this exact point) settles it before checking `transfers.isEmpty`.
    await p.a.skipReceivedActions(strict: false)
    #expect(p.a.state.router.pendingDeliveries[key] == nil)
    #expect(p.a.state.endpoint.links.allSatisfy { $0.transfers.isEmpty })
    // Deliver the RESOURCE_ICL (and whatever was already in flight) until B's transfer is gone.
    let peerFailed = await p.pump(skipEvery: 5, until: { p.b.state.endpoint.links.allSatisfy { $0.transfers.isEmpty } })
    #expect(peerFailed, "the cancel never reached B")
    #expect(!p.b.state.router.seen.contains(msg.hash))
    #expect(p.b.state.inboundProgress.isEmpty)
    #expect(!p.a.state.router.succeededMessages.contains(msg.hash))
    await p.stop()
}

/// F8: the non-rejected-failure recovery through the real endpoint, in one test. Our transfer fails →
/// the router closes the link → the endpoint closes it and reports `linkClosed` → the router
/// re-establishes → a fresh link comes up → the retry starts a fresh transfer on THAT link.
/// Lives here rather than beside the mapping tests because it needs a real peer to answer the new
/// link's handshake, which only this file's `TransferPair` provides.
@Test(.timeLimit(.minutes(5))) @MainActor func nodeTransferFailedTransferRetriesOnAFreshLinkThroughTheEndpoint() async {
    let p = TransferPair()
    await p.connectAndIntroduce()
    let msg = p.attachmentMessage(bytes: transferIncompressible(count: 200_000))
    let key = LXMFRouter.DeliveryKey.delivery(msg.hash)
    await p.a.send(.sendMessage(message: msg, fallbackToPropagation: false))
    let started = await p.pump(skipEvery: 5, until: { (p.a.state.transferProgress[key] ?? 0) >= 0.2 })
    #expect(started, "the first transfer never got going")
    await p.a.skipReceivedActions(strict: false)
    guard let oldLink = p.a.state.directLinks[p.bDeliveryHash],
          let ours = p.a.state.outboundTransfers[oldLink] else {
        Issue.record("no transfer of ours in flight on a link to B")
        return
    }
    #expect(p.a.state.router.pendingDeliveries[key]?.attempts == 1)
    // Our transfer fails without a rejection (as when the receiver times out).
    await p.a.send(.endpoint(.delegate(.resourceFailed(linkID: oldLink, resourceHash: ours, rejected: false))))
    await p.a.receive(.router(.resourceFailedOnLink(linkID: oldLink, rejected: false)))
    await p.a.receive(.router(.delegate(.closeLink(destinationHash: p.bDeliveryHash))))
    await p.a.receive(.endpoint(.closeLink(linkID: oldLink)))
    await p.a.receive { if case .endpoint(.delegate(.linkClosed(oldLink, _))) = $0 { return true }; return false }
    await p.a.receive(.router(.linkClosed(destinationHash: p.bDeliveryHash)))
    await p.a.receive(.router(.delegate(.requestLink(destinationHash: p.bDeliveryHash))))
    // Carry the new link's handshake across until A has it.
    var freshLink: Data?
    let linked = await p.pump(skipEvery: 5, until: {
        if let l = p.a.state.directLinks[p.bDeliveryHash], l != oldLink { freshLink = l; return true }
        return false
    })
    #expect(linked, "no fresh link came up")
    guard let fresh = freshLink else { return }
    #expect(p.a.state.router.directLinks[p.bDeliveryHash] == .active(linkID: fresh))
    #expect(p.a.state.router.pendingDeliveries[key]?.phase == .retrying)
    // The copy waits out its retry, then starts a fresh transfer on the fresh link: attempt 2.
    await p.clock.advance(by: .seconds(LXMFDelivery.retryWaitSeconds))
    await p.a.receive(.router(.retryDue(messageHash: msg.hash, leg: .delivery)))
    await p.a.receive(.router(.delegate(.sendDirect(linkID: fresh, data: msg.packed, asResource: true))))
    #expect(fresh != oldLink)
    #expect(p.a.state.router.pendingDeliveries[key]?.attempts == 2)
    #expect(p.a.state.router.linkResourceInFlight[fresh] == key)
    await p.stop()
}

/// With a propagation node configured and the recipient offline, the propagated copy is NOT sent
/// with the delivery copy: it starts only when the delivery copy's third attempt is spent (spec A2),
/// and its acceptance is the message's success. The node's side of its transfer is played by the
/// delegates the endpoint would emit; nothing A writes ever reaches B.
@Test(.timeLimit(.minutes(5))) @MainActor func transferEndToEndWithAPropagationNodeFallsBackAfterTheThirdAttempt() async {
    let pn = Data(repeating: 0xBB, count: 16)
    let pnLink = Data(repeating: 0xC0, count: 16)
    let propagationCosts = LockIsolated<[Double]>([])
    let p = TransferPair(configureA: { state in
        state.router.outboundPropagationNode = pn
        state.router.directLinks[pn] = .active(linkID: pnLink)
        state.directLinks[pn] = pnLink
        state.endpoint.transport.learned[pn] = LearnedDestination(
            identity: Identity(),
            appData: PNAnnounce(timebase: 0, nodeState: true, perTransferLimit: 1000, perSyncLimit: 1000,
                                targetStampCost: 4, stampCostFlexibility: 0, peeringCost: 0).packed,
            ratchet: nil, interfaceID: InterfaceID("pn"), hops: 1, nextHop: nil, announceEmitted: 0)
    }, stampGeneratorA: fixedStampGenerator(propagationCosts: propagationCosts))
    await p.connectAndIntroduce()
    let msg = p.attachmentMessage(bytes: transferIncompressible(count: 100_000))
    let bDest = p.bDeliveryHash
    #expect(msg.packed.count < 1000 * 1000)                                 // under the node's limit
    await p.a.send(.sendMessage(message: msg, fallbackToPropagation: true))
    await p.a.skipReceivedActions(strict: false)
    #expect(p.a.state.router.fallbackEligible.contains(msg.hash))
    #expect(p.a.state.router.pendingPropagatedCopies.isEmpty)               // only the delivery copy is out
    // B never answers, so each link attempt to it times out. Step the clock a second at a time and
    // record how many attempts the delivery copy had spent while it was still only eligible.
    var spentWhileEligible = 0
    var handedOff = false
    for _ in 0..<600 {
        await p.clock.advance(by: .seconds(1))
        await p.a.skipReceivedActions(strict: false)
        if !p.a.state.router.fallbackEligible.contains(msg.hash) { handedOff = true; break }
        spentWhileEligible = p.a.state.router.establishAttempts[bDest] ?? 0
        #expect(p.a.state.router.pendingDeliveries[.propagated(msg.hash)] == nil)
    }
    #expect(handedOff, "the delivery copy never handed off")
    #expect(spentWhileEligible == LXMFDelivery.propagationFallbackAfterAttempts - 1)
    #expect(p.a.state.router.establishAttempts[bDest] == LXMFDelivery.propagationFallbackAfterAttempts)
    // The propagated copy's stamp job runs in an effect; wait for its hand-over.
    for _ in 0..<1_000 where p.a.state.router.linkResourceInFlight[pnLink] != .propagated(msg.hash) {
        await Task.megaYield()
        await p.a.skipReceivedActions(strict: false)
    }
    #expect(p.a.state.router.linkResourceInFlight[pnLink] == .propagated(msg.hash))
    #expect(propagationCosts.value == [4], "packed once, at the node's advertised stamp cost")
    let pnResource = Data(repeating: 0x9C, count: 32)
    await p.a.send(.endpoint(.delegate(.resourceProgress(linkID: pnLink, resourceHash: pnResource, role: .sender,
                                                         bytesDone: 0, bytesTotal: 10, segment: 1, segments: 1))))
    await p.a.send(.endpoint(.delegate(.resourceConcluded(linkID: pnLink, resourceHash: pnResource))))
    await p.a.receive(.delegate(.propagationAccepted(messageHash: msg.hash)))
    #expect(p.a.state.router.succeededMessages.contains(msg.hash))
    #expect(p.a.state.pendingFallbacks.isEmpty)
    #expect(!p.b.state.router.seen.contains(msg.hash))
    await p.stop()
}

// MARK: The gap between asking for a Resource and advertising it
//
// Live, an outgoing Resource is prepared (compressed, encrypted, cut into parts) away from the
// reducer and advertised when the result comes back (`ResourcePreparer`). In every other scenario
// of this bundle the test default prepares it in place, so that gap has no width. These two hold
// it open with a `PreparationGate` on A and let the two things a person can do in it happen there:
// cancel the message, and lose the link. A message over a megabyte has the same gap again before
// each later segment; `SplitDeliveryCancelledBetweenSegmentsTests`, at the end of this file,
// cancels the message there. The session's own behaviour in the gap is covered in
// ReTiCATransportTests (ResourcePreparationOffMainTests, whose header has the scenario matrix).

/// A message cancelled while its Resource is still being prepared: the preparation is dropped,
/// nothing of it reaches the wire or B, nothing is left behind on the link, and the next message on
/// that same link is delivered, once.
@Test(.timeLimit(.minutes(5))) @MainActor func transferEndToEndCancelWhileTheResourceIsPreparedFreesTheLink() async {
    let gate = PreparationGate()
    let p = TransferPair(preparerA: gate.preparer)
    await p.connectAndIntroduce()
    let msg = p.attachmentMessage(bytes: transferIncompressible(count: 200_000))
    let key = LXMFRouter.DeliveryKey.delivery(msg.hash)
    await p.a.send(.sendMessage(message: msg, fallbackToPropagation: false))
    let held = await p.pump(skipEvery: 5, until: { gate.started.count == 1 })
    #expect(held, "the Resource was never handed to the preparer")
    await p.settle()
    guard let link = p.a.state.directLinks[p.bDeliveryHash] else {
        Issue.record("no link to B")
        return
    }
    // The copy is on the link and known by its hash before anything is advertised.
    #expect(p.a.state.router.linkResourceInFlight[link] == key)
    #expect(p.a.state.outboundTransfers[link] != nil, "the cancel has a hash to name")
    #expect(p.b.state.endpoint.links.allSatisfy { $0.transfers.isEmpty }, "nothing was advertised")
    let wrote = p.sentA.value.count

    await p.a.send(.cancelOutbound(messageHash: msg.hash))
    await p.a.receive(.delegate(.deliveryCancelled(messageHash: msg.hash)))
    await p.settle()
    #expect(gate.cancelled == 1 && gate.waiting == 0, "the preparation was dropped, not finished")
    #expect(p.sentA.value.count == wrote, "a Resource never advertised has nothing to take back")
    #expect(p.a.state.router.pendingDeliveries[key] == nil)
    #expect(p.a.state.outboundTransfers.isEmpty && p.a.state.router.linkResourceInFlight.isEmpty)
    #expect(p.a.state.transferProgress[key] == nil)
    #expect(p.a.state.endpoint.links.allSatisfy { $0.transfers.isEmpty })
    #expect(p.b.state.endpoint.links.allSatisfy { $0.transfers.isEmpty } && p.b.state.inboundProgress.isEmpty)

    // The link is free: the next message goes out on it.
    let next = p.attachmentMessage(bytes: transferIncompressible(count: 50_000))
    let nextKey = LXMFRouter.DeliveryKey.delivery(next.hash)
    await p.a.send(.sendMessage(message: next, fallbackToPropagation: false))
    let heldAgain = await p.pump(skipEvery: 5, until: { gate.started.count == 2 })
    #expect(heldAgain, "the next message never reached the preparer")
    #expect(gate.release())
    let delivered = await p.pump(skipEvery: 5, until: {
        p.a.state.router.succeededMessages.contains(next.hash) && p.b.state.router.seen.contains(next.hash)
    })
    #expect(delivered, "the next message was not delivered")
    await p.settle()
    #expect(p.shownToB.value == [next.hash], "B is shown the second message once, and never the cancelled one")
    #expect(p.a.state.directLinks[p.bDeliveryHash] == link, "on the same link")
    #expect(p.a.state.router.pendingDeliveries[nextKey] == nil && !p.a.state.router.succeededMessages.contains(msg.hash))
    #expect(gate.started.count == 2 && gate.cancelled == 1, "one preparation per message, none repeated")
    #expect(p.a.state.outboundTransfers.isEmpty && p.a.state.router.linkResourceInFlight.isEmpty)
    await p.stop()
}

/// The link closes (the peer tears it down) while a message's Resource is still being prepared:
/// the preparation is dropped, and the message goes the way a transfer cut off by a closing link
/// always went: a fresh link, the retry wait, a second attempt, delivered once.
@Test(.timeLimit(.minutes(5))) @MainActor func transferEndToEndLinkClosingWhileTheResourceIsPreparedRetriesOnAFreshLink() async {
    let gate = PreparationGate()
    let p = TransferPair(preparerA: gate.preparer)
    await p.connectAndIntroduce()
    let msg = p.attachmentMessage(bytes: transferIncompressible(count: 200_000))
    let key = LXMFRouter.DeliveryKey.delivery(msg.hash)
    await p.a.send(.sendMessage(message: msg, fallbackToPropagation: false))
    let held = await p.pump(skipEvery: 5, until: { gate.started.count == 1 })
    #expect(held, "the Resource was never handed to the preparer")
    await p.settle()
    guard let oldLink = p.a.state.directLinks[p.bDeliveryHash] else {
        Issue.record("no link to B")
        return
    }
    #expect(p.a.state.router.pendingDeliveries[key]?.attempts == 1)

    // B tears the link down; its LINKCLOSE reaches A while the preparation is still held.
    await p.b.send(.endpoint(.closeLink(linkID: oldLink)))
    var freshLink: Data?
    let linked = await p.pump(skipEvery: 5, until: {
        if let l = p.a.state.directLinks[p.bDeliveryHash], l != oldLink { freshLink = l; return true }
        return false
    })
    #expect(linked, "no fresh link came up")
    guard let fresh = freshLink else { return }
    await p.settle()
    #expect(gate.cancelled == 1 && gate.waiting == 0, "the preparation went with the link")
    #expect(p.a.state.outboundTransfers[oldLink] == nil && p.a.state.router.linkResourceInFlight[oldLink] == nil)
    #expect(p.a.state.router.pendingDeliveries[key]?.phase == .retrying)
    #expect(p.shownToB.value.isEmpty)

    // The copy waits out its retry, then is prepared again for the fresh link: attempt 2.
    await p.clock.advance(by: .seconds(LXMFDelivery.retryWaitSeconds))
    let heldAgain = await p.pump(skipEvery: 5, until: { gate.started.count == 2 })
    #expect(heldAgain, "the retry never reached the preparer")
    await p.a.skipReceivedActions(strict: false)
    #expect(p.a.state.router.pendingDeliveries[key]?.attempts == 2)
    #expect(p.a.state.router.linkResourceInFlight[fresh] == key)
    #expect(gate.release())
    let delivered = await p.pump(skipEvery: 5, until: {
        p.a.state.router.succeededMessages.contains(msg.hash) && p.b.state.router.seen.contains(msg.hash)
    })
    #expect(delivered, "the retry was not delivered")
    await p.settle()
    #expect(p.shownToB.value == [msg.hash], "delivered once")
    #expect(gate.started.count == 2 && gate.cancelled == 1, "one preparation per attempt")
    #expect(p.a.state.outboundTransfers.isEmpty && p.a.state.router.linkResourceInFlight.isEmpty)
    await p.stop()
}

/// Bytes bzip2 shrinks to a few percent, so a megabyte of them crosses the link in a few hundred
/// packets while the message that carries them is still over MAX_EFFICIENT_SIZE and is split.
private func transferCompressible(count: Int) -> Data {
    var result = Data(capacity: count)
    var i = 0
    while result.count < count {
        let line = Data("row \(i): the same few words over and over, as a log or a table has them\n".utf8)
        result.append(line.prefix(count - result.count))
        i += 1
    }
    return result
}

/// The node-level cell of the "a split send is cancelled" matrix (ResourcePreparationOffMainTests'
/// header, ReTiCATransportTests): a message over a megabyte, cancelled after its first segment has
/// arrived and while its second is still being prepared. Not the fix's regression scenario (that
/// one is in the main run at the session's level), so it runs in the comprehensive run.
@Suite(.comprehensive, .tags(.comprehensive), .timeLimit(.minutes(5)))
@MainActor
struct SplitDeliveryCancelledBetweenSegmentsTests {
    /// What the two people see. A's message is cancelled, and reported cancelled, at once. B, whose
    /// node held the first segment and showed a transfer coming in, stops showing it and keeps
    /// nothing of it: the second segment is advertised and cancelled the moment it is prepared (two
    /// frames, and B's request for its parts goes unanswered). A's next message on the same link
    /// waits behind that one preparation, then is delivered, once, and is the only thing B is shown.
    @Test func aMessageCancelledBetweenItsSegmentsIsDroppedByTheRecipientAndTheNextOneArrives() async {
        let gate = PreparationGate()
        let p = TransferPair(configureB: { $0.deliveryTransferLimitKB = 4000 }, preparerA: gate.preparer)
        await p.connectAndIntroduce()
        let msg = p.attachmentMessage(bytes: transferCompressible(count: 1_100_000))
        #expect(msg.packed.count > LinkSession.maxEfficientSize && msg.packed.count < 2 * LinkSession.maxEfficientSize,
                "two segments")
        let key = LXMFRouter.DeliveryKey.delivery(msg.hash)
        await p.a.send(.sendMessage(message: msg, fallbackToPropagation: false))
        let held = await p.pump(skipEvery: 5, until: { gate.started.count == 1 })
        #expect(held, "the first segment was never handed to the preparer")
        #expect(gate.release())
        let between = await p.pump(skipEvery: 5, until: { gate.started.count == 2 })
        #expect(between, "the first segment was never proven")
        await p.settle()
        guard let link = p.a.state.directLinks[p.bDeliveryHash] else {
            Issue.record("no link to B")
            return
        }
        #expect(gate.started.map(\.segmentIndex) == [1, 2] && gate.waiting == 1, "the second segment is being prepared")
        #expect(p.a.state.router.linkResourceInFlight[link] == key && p.a.state.outboundTransfers[link] != nil)
        #expect(p.b.state.endpoint.links.contains { !$0.incomingSegments.isEmpty }, "B holds the first segment")
        #expect(p.b.state.inboundProgress[link] != nil, "and shows a transfer coming in")
        #expect(p.b.state.endpoint.links.allSatisfy { $0.transfers.isEmpty }, "nothing is on the wire")
        let wrote = p.sentA.value.count

        await p.a.send(.cancelOutbound(messageHash: msg.hash))
        await p.a.receive(.delegate(.deliveryCancelled(messageHash: msg.hash)))
        await p.settle()
        #expect(gate.cancelled == 0 && gate.waiting == 1, "the preparation is finished, not dropped")
        #expect(p.sentA.value.count == wrote, "nothing can be written yet")
        #expect(p.a.state.router.pendingDeliveries[key] == nil && p.a.state.transferProgress[key] == nil)
        #expect(p.a.state.outboundTransfers.isEmpty && p.a.state.router.linkResourceInFlight.isEmpty,
                "for A's node the link is free at once")

        // The next message is asked for while the cancelled segment is still being prepared.
        let next = p.attachmentMessage(bytes: transferIncompressible(count: 50_000))
        let nextKey = LXMFRouter.DeliveryKey.delivery(next.hash)
        await p.a.send(.sendMessage(message: next, fallbackToPropagation: false))
        await p.settle()
        #expect(gate.started.count == 2 && p.sentA.value.count == wrote, "it waits behind that one preparation")

        #expect(gate.release())
        let nextHeld = await p.pump(skipEvery: 5, until: { gate.started.count == 3 })
        #expect(nextHeld, "the next message never reached the preparer")
        await p.settle()
        #expect(p.sentA.value.count == wrote + 2, "the advertisement and its cancel, and no answer to B's request")
        #expect(p.b.state.endpoint.links.allSatisfy { $0.incomingSegments.isEmpty && $0.transfers.isEmpty },
                "B drops the segment it held")
        #expect(p.b.state.inboundProgress.isEmpty, "and no longer shows a transfer coming in")
        #expect(p.shownToB.value.isEmpty)
        #expect(p.a.state.transferProgress[nextKey] == LXMFNode.linkActiveProgress,
                "the next message's progress is a message's that has just started, not the cancelled segment's")

        #expect(gate.release())
        let delivered = await p.pump(skipEvery: 5, until: {
            p.a.state.router.succeededMessages.contains(next.hash) && p.b.state.router.seen.contains(next.hash)
        })
        #expect(delivered, "the next message was not delivered")
        await p.settle()
        #expect(p.shownToB.value == [next.hash], "B is shown the next message once, and never the cancelled one")
        #expect(p.a.state.directLinks[p.bDeliveryHash] == link, "on the same link")
        #expect(p.a.state.router.pendingDeliveries[nextKey] == nil && !p.a.state.router.succeededMessages.contains(msg.hash))
        #expect(gate.started.count == 3 && gate.cancelled == 0 && gate.waiting == 0,
                "one preparation per segment asked for and one for the next message")
        #expect(p.a.state.outboundTransfers.isEmpty && p.a.state.router.linkResourceInFlight.isEmpty)
        #expect(p.a.state.endpoint.links.allSatisfy { $0.transfers.isEmpty && $0.cancelledTransferIDs.isEmpty })
        await p.stop()
    }
}
