import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA

// The router asks about the path at every attempt of an opportunistic copy, as reference LXMF asks
// `RNS.Transport.has_path` (LXMF 1.3.0 LXMRouter.py:3111). Four rules, one test each, then the cost
// guard. REF = LXMF 1.3.0 in the `rns-latest` env.
//
//  (b) a path Transport removed leaves `knownPaths` (`.pathsRemoved`);
//  (e) a send with no path asks for one at once and waits for it (LXMRouter.py:2105-2108);
//  (c) a copy waiting for its path goes as soon as the path arrives (`attempt_due` :2014, the
//      delivery announce handler Handlers.py:23-32), not after the 7 s wait;
//  (d) the attempt after two sent on one path drops that path and rediscovers it (:3120-3135).
//
// What the router puts on the wire is recorded in a reducer wrapped around it, in order, so an
// absence is checked on the record (a `.off` TestStore drops stray actions silently).

/// What the router asked its host to do for the message, in order.
private enum Out: Equatable, CustomStringConvertible {
    case send, requestPath, rediscover, failed, confirmed
    var description: String {
        switch self {
        case .send: "send"
        case .requestPath: "requestPath"
        case .rediscover: "rediscover"
        case .failed: "failed"
        case .confirmed: "confirmed"
        }
    }
}

private struct RecordingRouter: Reducer {
    typealias State = LXMFRouter.State
    typealias Action = LXMFRouter.Action
    let out: LockIsolated<[Out]>
    var body: some Reducer<State, Action> {
        Reduce { _, action in
            guard case let .delegate(delegate) = action else { return .none }
            switch delegate {
            case .sendOpportunistic: out.withValue { $0.append(.send) }
            case .requestPath: out.withValue { $0.append(.requestPath) }
            case .rediscoverPath: out.withValue { $0.append(.rediscover) }
            case .deliveryFailed: out.withValue { $0.append(.failed) }
            case .deliveryConfirmed: out.withValue { $0.append(.confirmed) }
            default: break
            }
            return .none
        }
        LXMFRouter()
    }
}

private func makeMessage() -> LXMessage {
    LXMessage.create(source: Identity(),
                     destinationHash: LXMessage.deliveryHash(identityHash: Identity().hash),
                     timestamp: 1700000000.5, title: Data("t".utf8), content: Data("path parity".utf8))
}

@MainActor
private final class Harness {
    let clock = TestClock()
    let out = LockIsolated<[Out]>([])
    let store: TestStore<LXMFRouter.State, LXMFRouter.Action>
    let msg = makeMessage()
    var dest: Data { msg.destinationHash }

    init(pathKnown: Bool) {
        var state = LXMFRouter.State()
        if pathKnown { state.knownPaths.insert(msg.destinationHash) }
        let (clock, out) = (clock, out)
        store = TestStore(initialState: state) { RecordingRouter(out: out) } withDependencies: {
            $0.continuousClock = clock
        }
        store.exhaustivity = .off
    }

    /// A second message to the same destination, for the burst rows.
    lazy var second = LXMessage.create(source: Identity(), destinationHash: msg.destinationHash,
                                       timestamp: 1700000001.5, title: Data("t".utf8), content: Data("second".utf8))
    /// Virtual seconds since the harness started.
    private(set) var elapsed = 0
    /// When each `.failed` was recorded, in virtual seconds.
    private(set) var failedAt: [Int] = []

    func settle() async { await store.skipReceivedActions(strict: false) }
    func send() async {
        await store.send(.send(message: msg, desiredMethod: .opportunistic))
        await settle()
    }
    func sendSecond() async {
        await store.send(.send(message: second, desiredMethod: .opportunistic))
        await settle()
    }
    func advance(_ seconds: Int) async {
        // One second at a time: every timer that comes due is received before the next is armed.
        for _ in 0..<seconds {
            await clock.advance(by: .seconds(1))
            await settle()
            elapsed += 1
            let failures = out.value.filter { $0 == .failed }.count
            while failedAt.count < failures { failedAt.append(elapsed) }
        }
    }
    /// The record since `mark`.
    func since(_ mark: Int) -> [Out] { Array(out.value.dropFirst(mark)) }
    var attempts: Int? { store.state.pendingDeliveries[.delivery(msg.hash)]?.attempts }
    /// Settle the copy so no timer outlives the test.
    func finish() async {
        await store.send(.delivered(messageHash: msg.hash, leg: .delivery))
        await settle()
    }
}

@Suite @MainActor struct LXMFRouterPathParityTests {

    /// (b) Transport reports the path gone, so the next attempt asks for a path instead of sending
    /// into it (reference `has_path` is false at that attempt, LXMRouter.py:3111-3118).
    @Test func aRemovedPathIsForgottenByTheRouter() async {
        let h = Harness(pathKnown: true)
        await h.send()
        #expect(h.out.value == [.send], "a known path: the first attempt is sent")
        let other = Data(repeating: 0x5A, count: 16)
        await h.store.send(.pathsRemoved(destinationHashes: [h.dest, other]))
        await h.settle()
        #expect(!h.store.state.knownPaths.contains(h.dest), "the removed path is forgotten")

        let mark = h.out.value.count
        await h.advance(LXMFDelivery.retryWaitSeconds)
        #expect(h.since(mark) == [.requestPath], "the retry asks for the path and sends nothing")
        await h.finish()
    }

    /// (e) No path at the send: ask at once, send nothing, count nothing (reference requests and
    /// schedules the attempt `PATH_REQUEST_WAIT` later, without counting, LXMRouter.py:2105-2108,
    /// 2016-2020). When the wait runs out unanswered, the first attempt is made then, as reference
    /// makes it (its `delivery_attempts` is 0, below `MAX_PATHLESS_TRIES`, :3113, 3137-3143).
    @Test func aFirstSendWithNoPathRequestsOneAtOnce() async {
        let h = Harness(pathKnown: false)
        await h.send()
        #expect(h.out.value == [.requestPath], "asked for the path at the send, sent nothing")
        #expect(h.attempts == 0, "the request is not an attempt")

        await h.advance(LXMFDelivery.pathRequestWaitSeconds - 1)
        #expect(h.out.value == [.requestPath], "nothing more inside the path wait")
        await h.advance(1)
        #expect(h.out.value == [.requestPath, .send], "the wait ran out: the first attempt goes")
        #expect(h.attempts == 1)
        await h.finish()
    }

    /// (c) A copy waiting for its path goes the moment the path arrives, whether it waits from the
    /// send (e) or from a retry that found no path. Reference: `attempt_due` is true for a message
    /// awaiting its path once `has_path` is (LXMRouter.py:2014), and the delivery announce handler
    /// makes it due at once (Handlers.py:23-32). Its next retry is a full retry wait after that send,
    /// and the wait it was released from does not fire a second attempt.
    @Test(arguments: [false, true])
    func aCopyWaitingForItsPathIsSentWhenThePathArrives(fromARetry: Bool) async {
        let h = Harness(pathKnown: fromARetry)
        await h.send()
        if fromARetry {
            await h.store.send(.pathsRemoved(destinationHashes: [h.dest]))
            await h.advance(LXMFDelivery.retryWaitSeconds)
        }
        let mark = h.out.value.count
        #expect(h.out.value.last == .requestPath, "the copy is waiting for its path: \(h.out.value)")

        await h.advance(1)
        await h.store.send(.learnedPath(destinationHash: h.dest))
        await h.settle()
        #expect(h.since(mark) == [.send], "sent when the path arrived, not \(LXMFDelivery.pathRequestWaitSeconds) s later")

        // The released wait does not fire again; the next attempt is a retry wait after the send.
        await h.advance(LXMFDelivery.retryWaitSeconds - 1)
        #expect(h.since(mark) == [.send], "nothing more until the retry wait has run")
        await h.advance(1)
        #expect(h.since(mark) == [.send, .send], "the retry, a full retry wait after the send")
        await h.finish()
    }

    /// (d) Two attempts sent on one path, no proof: the third drops the path and asks for it again,
    /// sending nothing (reference `delivery_attempts == MAX_PATHLESS_TRIES + 1` with `sent_on_path`,
    /// LXMRouter.py:3120-3135). The answer sends the copy at once (c).
    @Test func afterTwoAttemptsOnAPathTheRouterDropsAndRediscoversIt() async {
        let h = Harness(pathKnown: true)
        await h.send()
        await h.advance(LXMFDelivery.retryWaitSeconds)
        #expect(h.out.value == [.send, .send], "two attempts on the path")
        await h.advance(LXMFDelivery.retryWaitSeconds)
        #expect(h.out.value == [.send, .send, .rediscover], "the third drops and rediscovers the path")
        #expect(!h.store.state.knownPaths.contains(h.dest), "the dropped path is forgotten")
        #expect(h.attempts == 3, "the rediscovery is an attempt, as in reference")

        await h.advance(1)
        await h.store.send(.learnedPath(destinationHash: h.dest))
        await h.settle()
        #expect(h.out.value == [.send, .send, .rediscover, .send], "the rediscovered path is used at once")
        await h.finish()
    }

    /// Cost guard: the path requests a stale message costs, from its send until its copy fails,
    /// are no more than reference's (LXMF 1.3.0), with nothing ever answering; and the copy does not
    /// give up before reference does (fewer requests by failing early is not cheaper, it is stricter).
    ///
    /// Reference, derived from the code (MAX_DELIVERY_ATTEMPTS 5 :37, the attempt loop
    /// `delivery_attempts <= attempt_limit` :3108, MAX_PATHLESS_TRIES 1 :44, PATH_REQUEST_WAIT 7 :40,
    /// DELIVERY_RETRY_WAIT 10 :39, `request_path`'s 7 s debounce :1986-1999):
    ///  - a path held but stale: attempts 0 and 1 send (0 s, 10 s); attempt 2 drops and rediscovers
    ///    (20 s, request 1, :3120-3135); attempts 3, 4 and 5 find no path and ask (27, 34, 41 s,
    ///    requests 2-4, :3113-3118); at 48 s `delivery_attempts` 6 > 5 fails it (:3147-3149). 4, 48 s.
    ///  - no path at the send: the pre-emptive request (0 s, :2105-2108); attempt 0 sends pathless
    ///    at 7 s (:3137); attempts 1-5 ask (17, 24, 31, 38, 45 s); 52 s fails. 6, 52 s.
    ///  - a burst of two messages to the destination, sent together: the same counts. Each message
    ///    makes its attempts at the same instants, and `request_path` asks once per destination per
    ///    7 s; in the held case the second finds the path the first dropped gone and asks, debounced
    ///    (:3113-3117).
    @Test(arguments: [true, false], [false, true])
    func pathRequestsPerStaleMessageAreAtMostReferences(pathHeldAtTheSend: Bool, burstOfTwo: Bool) async {
        let reference = pathHeldAtTheSend ? 4 : 6
        let referenceFailsAt = pathHeldAtTheSend ? 48 : 52
        let h = Harness(pathKnown: pathHeldAtTheSend)
        await h.send()
        if burstOfTwo { await h.sendSecond() }
        await h.advance(120)
        let requests = h.out.value.filter { $0 == .requestPath || $0 == .rediscover }.count
        let messages = burstOfTwo ? 2 : 1
        #expect(h.failedAt.count == messages, "every copy ran its course: \(h.out.value)")
        #expect(requests >= 1, "it looked for the path")
        #expect(requests <= reference, "\(requests) path requests, reference makes \(reference): \(h.out.value)")
        #expect(h.failedAt.allSatisfy { $0 >= referenceFailsAt },
                "failed at \(h.failedAt) s, reference fails at \(referenceFailsAt) s")
    }

    /// The opportunistic attempt budget is reference's six (`delivery_attempts` 0..5, :3108): a
    /// stale path the network answers gets five sends, and fails at 50 s, as in reference (sends at
    /// 0, 10 s, rediscovery at 20 s answered at once, sends at 20, 30, 40 s, failure at 50 s).
    @Test func anAnsweredRediscoveryLeavesReferencesFiveSends() async {
        let h = Harness(pathKnown: true)
        await h.send()
        await h.advance(2 * LXMFDelivery.retryWaitSeconds)
        #expect(h.out.value == [.send, .send, .rediscover])
        await h.store.send(.learnedPath(destinationHash: h.dest))
        await h.settle()
        await h.advance(60)
        #expect(h.out.value == [.send, .send, .rediscover, .send, .send, .send, .failed], "\(h.out.value)")
        #expect(h.failedAt == [50], "fails at reference's 50 s: \(h.failedAt)")
    }

    /// (d) with a request already pending (`path_request_pending`, LXMRouter.py:3125-3126): the
    /// rediscovery keeps the path and asks nothing, and since the path is held the copy is due on the
    /// next pass (`attempt_due`, :2014), 4 s later, not 7.
    @Test func aRediscoveryWhileARequestIsPendingKeepsThePathAndGoesOnTheNextPass() async {
        let h = Harness(pathKnown: true)
        await h.send()                                               // 0 s: m1 attempt 1
        await h.advance(15)                                          // 10 s: m1 attempt 2
        await h.store.send(.pathsRemoved(destinationHashes: [h.dest]))
        await h.sendSecond()                                         // 15 s: m2 asks (pending from 15 s)
        await h.advance(1)
        await h.store.send(.learnedPath(destinationHash: h.dest))   // 16 s: answered, m2 goes
        await h.settle()
        #expect(h.out.value == [.send, .send, .requestPath, .send])
        await h.advance(4)                                           // 20 s: m1 attempt 3
        #expect(h.out.value == [.send, .send, .requestPath, .send], "nothing dropped or asked at 20 s")
        #expect(h.store.state.knownPaths.contains(h.dest), "the path is kept")
        await h.advance(LXMFDelivery.processingIntervalSeconds - 1)
        #expect(h.out.value.count == 4, "not before the next pass")
        await h.advance(1)
        #expect(h.out.value == [.send, .send, .requestPath, .send, .send], "m1 goes on the next pass, 24 s")
        await h.store.send(.delivered(messageHash: h.second.hash, leg: .delivery))
        await h.finish()
    }

    /// I2: a burst to one destination with no path asks once, not once per message (reference's
    /// `request_path` debounce, LXMRouter.py:1986-1999).
    @Test func aBurstToADestinationWithNoPathAsksOnce() async {
        let h = Harness(pathKnown: false)
        await h.send()
        await h.sendSecond()
        #expect(h.out.value == [.requestPath], "one request for both: \(h.out.value)")
        await h.store.send(.learnedPath(destinationHash: h.dest))
        await h.settle()
        #expect(h.out.value == [.requestPath, .send, .send], "both go when the path arrives")
        await h.store.send(.delivered(messageHash: h.second.hash, leg: .delivery))
        await h.finish()
    }

    /// A copy that comes due while held and has no path asks for it at the release, even within the
    /// path request wait of a request made before the hold: that request may have died with the
    /// socket the hold stood for (the parks' release forces theirs for the same reason).
    @Test func aHoldReleaseAsksForAPathARequestBeforeTheHoldMayHaveLost() async {
        let h = Harness(pathKnown: true)
        await h.send()                                               // 0 s: m1 attempt 1, on the path
        await h.advance(1)
        await h.store.send(.pathsRemoved(destinationHashes: [h.dest]))
        await h.advance(4)
        await h.sendSecond()                                         // 5 s: m2, no path: asks
        #expect(h.out.value == [.send, .requestPath])
        await h.advance(1)
        await h.store.send(.setHold(true))                           // 6 s: the socket goes
        await h.advance(LXMFDelivery.retryWaitSeconds - 5)           // 11 s: m1's retry came due at 10 s
        #expect(h.out.value == [.send, .requestPath], "nothing while held")
        let mark = h.out.value.count
        await h.store.send(.setHold(false))                          // 11 s: 6 s after m2's request
        await h.settle()
        #expect(h.since(mark) == [.requestPath], "the release asks again, not debounced: \(h.out.value)")
        await h.store.send(.delivered(messageHash: h.second.hash, leg: .delivery))
        await h.finish()
    }
}
