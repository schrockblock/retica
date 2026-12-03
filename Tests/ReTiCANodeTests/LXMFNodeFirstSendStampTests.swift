import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCATransport

// A first message to someone we have never heard from.
//
// The cost a peer requires arrives in the same announce that gives us a path to it. Reading the cost
// at send time, before that announce, means sending unstamped to a peer that may enforce stamps, and
// MeshChatX enforces by default. The peer proves the packet before checking the stamp
// (LXMRouter.py:2263, LXMF 1.3.0), so we would report it delivered as well.
//
// Reference has this gap: `handle_outbound` reads the cost once (LXMRouter.py:2080-2084). Deliberate
// divergence: we wait for the path first. Observed live against a reference LXMF 1.3.0 router.

private let iface = InterfaceID("first-send-iface")
private let sentAt: TimeInterval = 1700000000.5
/// MeshChatX's default. A real search (the one test that runs one) stays quick, and random bytes
/// pass only 1 time in 256.
private let cheapCost: Double = 8

/// Counted in a reducer: with exhaustivity off, `store.send` skips actions before a later `receive`
/// predicate could see them.
private struct PathRequestCountingNode: Reducer {
    typealias State = LXMFNode.State
    typealias Action = LXMFNode.Action
    let pathRequests: LockIsolated<Int>
    let transmitted: Transmitted

    var body: some Reducer<State, Action> {
        Reduce { state, action in
            if case .endpoint(.requestPath) = action { pathRequests.withValue { $0 += 1 } }
            // Transport drops a send to a destination it has not learned (`sendFailed(.notLearned)`),
            // so only one it has learned can reach the wire.
            if case let .endpoint(.send(dest, plaintext, _)) = action, state.endpoint.learned[dest] != nil {
                transmitted.opportunistic.withValue { $0.append(plaintext) }
            }
            if case .cancelDeliveryStamps = action { transmitted.handOvers.withValue { $0.append(nil) } }
            if case let .router(.send(m, _)) = action, m.stamp != nil {
                transmitted.handOvers.withValue { $0.append(m.hash) }
            }
            if case let .router(.delegate(.sendDirect(_, data, _))) = action {
                transmitted.overLink.withValue { $0.append(data) }
            }
            if case let .delegate(outcome) = action {
                switch outcome {
                case .deliveryFailed, .deliveryConfirmed, .propagationAccepted, .deliveryRejected, .deliveryCancelled:
                    let described = String(describing: outcome)
                    transmitted.terminals.withValue { $0.append(described) }
                default: break
                }
            }
            return .none
        }
        LXMFNode()
    }
}

/// What could actually leave the node: opportunistic payloads sent to a learned destination, and
/// packed messages sent over a link. Also every terminal outcome reported to the app.
private struct Transmitted {
    let opportunistic = LockIsolated<[Data]>([])
    let overLink = LockIsolated<[Data]>([])
    /// Described, because `LXMFNode.Action.Delegate` is not `Sendable`.
    let terminals = LockIsolated<[String]>([])
    /// Each stamped message handed to the router, in order, with nil where `.cancelDeliveryStamps` came.
    let handOvers = LockIsolated<[Data?]>([])
}

private func described(_ outcome: LXMFNode.Action.Delegate) -> String { String(describing: outcome) }

/// The ceiling (`maxDeliveryStampCost`), so a search does start. The tests that use it hold the
/// search open on a `StampGate`, so it is still running when the test cancels it.
private let slowCost = LXMFNode.maxDeliveryStampCost
/// A cost within the ceiling, for a test whose searches are held open on a `StampGate`.
private let quickButNotInstantCost: Double = 14

@MainActor
private func makeNode(_ identity: Identity, _ clock: TestClock<Duration>,
                      countingPathRequestsIn pathRequests: LockIsolated<Int> = LockIsolated(0),
                      recordingIn transmitted: Transmitted = Transmitted(),
                      stamps: LXMFStampGenerator? = nil,
                      seed: (inout LXMFNode.State) -> Void = { _ in }) async -> TestStoreOf<LXMFNode> {
    var initial = LXMFNode.State(identity: identity, endpoint: TransportEndpoint.State())
    seed(&initial)
    let store = TestStore(initialState: initial) {
        PathRequestCountingNode(pathRequests: pathRequests, transmitted: transmitted)
    } withDependencies: {
        $0.continuousClock = clock
        $0.date = .constant(Date(timeIntervalSince1970: sentAt))
        $0.uuid = .incrementing
        if let stamps { $0.lxmfStampGenerator = stamps }
    }
    store.exhaustivity = .off
    await store.send(.endpoint(.transport(.interfaceConnected(iface, .tcp))))
    return store
}

private func deliveryAnnounce(of peer: Identity, stampCost: Double?) -> Data {
    let dest = Destination(kind: .single, direction: .in, appName: LXMessage.appName,
                           aspects: LXMessage.deliveryAspects, identity: peer)!
    let randomHash = Announce.randomHash(now: 1_700_000_000, randomPrefix: Data(repeating: 0x02, count: 5))
    let payload = Announce.buildPayload(identity: peer, destinationHash: dest.hash, nameHash: dest.nameHash,
                                        randomHash: randomHash,
                                        appData: LXMFAnnounceData.pack(displayName: "Peer", stampCost: stampCost))
    return try! Packet.announce(from: dest, payload: payload).packed()
}

private func message(from me: Identity, to peer: Identity, _ text: String = "hi") -> LXMessage {
    LXMessage.create(source: me, destinationHash: LXMessage.deliveryHash(identityHash: peer.hash), timestamp: sentAt,
                     title: Data(), content: Data(text.utf8))
}

/// The next message handed to the router. The assertions are on this, not on state, so a stamp
/// computed and then dropped on the way cannot pass.
@MainActor
private func nextHandedToRouter(_ store: TestStoreOf<LXMFNode>) async -> LXMessage? {
    let captured = LockIsolated<LXMessage?>(nil)
    await store.receive({ action in
        guard case let .router(.send(m, _)) = action else { return false }
        captured.setValue(m)
        return true
    }, timeout: .seconds(30))
    return captured.value
}

@MainActor
private func isHandedOver(_ store: TestStoreOf<LXMFNode>, _ m: LXMessage) async -> Bool {
    await store.skipReceivedActions(strict: false)
    return store.state.router.hasOutboundState(for: m.hash)
}

@Suite @MainActor struct LXMFNodeFirstSendStampTests {
    /// The stamp is the subject here: the live search, at the peer's cost, gives a stamp that
    /// validates. Every other test in this suite takes a controlled search (ControlledStampGenerators).
    @Test func aFirstSendWaitsForThePeersCostAndCarriesAValidStamp() async throws {
        let me = Identity(), peer = Identity()
        let store = await makeNode(me, TestClock(), stamps: .liveValue)
        let m = message(from: me, to: peer)

        await store.send(.sendMessage(message: m, fallbackToPropagation: false))
        #expect(await isHandedOver(store, m) == false, "no stamp exists yet, so it must not go out")

        await store.send(.endpoint(.transport(.received(iface, deliveryAnnounce(of: peer, stampCost: cheapCost)))))
        let handed = try #require(await nextHandedToRouter(store))
        #expect(handed.hash == m.hash)
        #expect(handed.stamp != nil)
        #expect(handed.validateStamp(targetCost: cheapCost))
    }

    @Test func aFirstSendRequestsAPathWhileItWaits() async {
        let me = Identity(), peer = Identity()
        let store = await makeNode(me, TestClock())
        await store.send(.sendMessage(message: message(from: me, to: peer), fallbackToPropagation: false))
        let dest = LXMessage.deliveryHash(identityHash: peer.hash)
        await store.receive { action in
            if case .endpoint(.requestPath(destinationHash: dest)) = action { return true }
            return false
        }
    }

    @Test func aFirstSendToAPeerWithNoCostGoesOutUnstampedWhenThePathArrives() async throws {
        let me = Identity(), peer = Identity()
        let store = await makeNode(me, TestClock())
        let m = message(from: me, to: peer)

        await store.send(.sendMessage(message: m, fallbackToPropagation: false))
        #expect(await isHandedOver(store, m) == false)

        await store.send(.endpoint(.transport(.received(iface, deliveryAnnounce(of: peer, stampCost: nil)))))
        let handed = try #require(await nextHandedToRouter(store))
        #expect(handed.hash == m.hash)
        #expect(handed.stamp == nil)
    }

    /// Everything waiting on that peer goes out, on one path request.
    @Test func severalFirstSendsShareOnePathRequestAndAllGetStamped() async throws {
        let me = Identity(), peer = Identity()
        let requests = LockIsolated(0)
        let store = await makeNode(me, TestClock(), countingPathRequestsIn: requests, stamps: .instantDelivery)
        let one = message(from: me, to: peer, "one"), two = message(from: me, to: peer, "two")

        await store.send(.sendMessage(message: one, fallbackToPropagation: false))
        await store.send(.sendMessage(message: two, fallbackToPropagation: false))
        await store.send(.endpoint(.transport(.received(iface, deliveryAnnounce(of: peer, stampCost: cheapCost)))))

        let handed = LockIsolated<[Data: LXMessage]>([:])
        for _ in 0..<2 {
            await store.receive({ action in
                if case let .router(.send(m, _)) = action {
                    handed.withValue { $0[m.hash] = m }
                    return true
                }
                return false
            }, timeout: .seconds(30))
        }
        #expect(handed.value[one.hash]?.stamp == controlledStamp(one.hash, cost: cheapCost))
        #expect(handed.value[two.hash]?.stamp == controlledStamp(two.hash, cost: cheapCost))
        #expect(requests.value == 1)
    }

    /// The wait is bounded: with no path at all, the router's own path budget takes over. Three
    /// requests, seven seconds apart.
    @Test func aFirstSendIsHandedOverUnstampedWhenNoPathArrives() async throws {
        let me = Identity(), peer = Identity(), clock = TestClock()
        let requests = LockIsolated(0)
        let store = await makeNode(me, clock, countingPathRequestsIn: requests)
        let m = message(from: me, to: peer)

        await store.send(.sendMessage(message: m, fallbackToPropagation: false))
        await clock.advance(by: .seconds(20))
        #expect(await isHandedOver(store, m) == false, "still inside the wait")
        #expect(requests.value == 3)

        await clock.advance(by: .seconds(1))
        let handed = try #require(await nextHandedToRouter(store))
        #expect(handed.hash == m.hash)
        #expect(handed.stamp == nil)
    }

    /// With a slow interface online (MeshCore, 473 bit/s) the wait's requests share the router's 60 s
    /// debounce (reference `request_path`, LXMRouter.py:1986-1999; it has no such wait and asks once,
    /// :2104-2108): one request in the first minute, where the wait used to send three, 7 s apart,
    /// and the router a fourth at the hand-over (Task 11c fix round 1, ruling S23). The hand-over
    /// still comes at 21 s, and the copy still goes once the path arrives.
    @Test func onASlowInterfaceTheWaitAsksOncePerDebounceWindow() async throws {
        let me = Identity(), peer = Identity(), clock = TestClock()
        let requests = LockIsolated(0)
        let store = await makeNode(me, clock, countingPathRequestsIn: requests)
        await store.send(.endpoint(.transport(.interfaceConnected(InterfaceID("meshcore-radio"),
                                                                  InterfaceProfile(name: "meshcore", bitrate: 473)))))
        let m = message(from: me, to: peer)

        await store.send(.sendMessage(message: m, fallbackToPropagation: false))
        await clock.advance(by: .seconds(21))
        let handed = try #require(await nextHandedToRouter(store))
        #expect(handed.hash == m.hash, "the hand-over is not delayed by the debounce")
        await clock.advance(by: .seconds(38))
        await store.skipReceivedActions(strict: false)
        #expect(requests.value == 1, "one path request in the 60 s window: \(requests.value)")
        // The window over, the router asks again at its next pathless attempt.
        await clock.advance(by: .seconds(60))
        await store.skipReceivedActions(strict: false)
        #expect(requests.value == 2, "the next request comes after the window: \(requests.value)")
    }

    /// Suspended, nothing can answer a path request, so time spent held must not use up the wait.
    /// Otherwise the message goes out unstamped as soon as the app comes back.
    @Test func timeSpentHeldDoesNotUseUpTheWait() async throws {
        let me = Identity(), peer = Identity(), clock = TestClock()
        let store = await makeNode(me, clock, stamps: .instantDelivery)
        let m = message(from: me, to: peer)

        await store.send(.holdOutbound(true))
        await store.send(.sendMessage(message: m, fallbackToPropagation: false))
        // Stepped, because each elapsed interval arms the next timer only once it has been received.
        for _ in 0..<8 {
            await clock.advance(by: .seconds(7))
            await store.skipReceivedActions(strict: false)
        }
        #expect(await isHandedOver(store, m) == false, "held: the wait must not have run out")

        await store.send(.holdOutbound(false))
        await store.send(.endpoint(.transport(.received(iface, deliveryAnnounce(of: peer, stampCost: cheapCost)))))
        let handed = try #require(await nextHandedToRouter(store))
        #expect(handed.stamp == controlledStamp(m.hash, cost: cheapCost))
    }

    @Test func cancellingAWaitingSendReportsCancelledAndNeverSendsIt() async {
        let me = Identity(), peer = Identity()
        let store = await makeNode(me, TestClock())
        let m = message(from: me, to: peer)

        await store.send(.sendMessage(message: m, fallbackToPropagation: false))
        await store.send(.cancelOutbound(messageHash: m.hash))
        await store.receive(.delegate(.deliveryCancelled(messageHash: m.hash)))
        // Checked here because the router also refuses a cancelled message, which would hide a leak.
        #expect(store.state.waitingForPeerCost.isEmpty)

        await store.send(.endpoint(.transport(.received(iface, deliveryAnnounce(of: peer, stampCost: nil)))))
        #expect(await isHandedOver(store, m) == false)
        #expect(store.state.inFlightDeliveryStamps.isEmpty)
    }

    @Test func cancelDeliveryStampsFailsAWaitingSendAndNeverSendsIt() async {
        let me = Identity(), peer = Identity()
        let store = await makeNode(me, TestClock())
        let m = message(from: me, to: peer)

        await store.send(.sendMessage(message: m, fallbackToPropagation: false))
        await store.send(.cancelDeliveryStamps)
        await store.receive(.delegate(.deliveryFailed(messageHash: m.hash)))

        await store.send(.endpoint(.transport(.received(iface, deliveryAnnounce(of: peer, stampCost: nil)))))
        #expect(await isHandedOver(store, m) == false)
    }

    /// A cost restored from a previous session needs no path to be known, so nothing waits.
    @Test func aPersistedCostSkipsTheWait() async throws {
        let me = Identity(), peer = Identity()
        let store = await makeNode(me, TestClock(), stamps: .instantDelivery)
        let m = message(from: me, to: peer)
        await store.send(.rehydrateLearnedPeers([m.destinationHash: LXMFNode.LearnedPeer(
            displayName: nil, stampCost: cheapCost, supportsCompression: true, learnedAt: Date(timeIntervalSince1970: sentAt))]))

        await store.send(.sendMessage(message: m, fallbackToPropagation: false))
        let handed = try #require(await nextHandedToRouter(store))
        #expect(handed.stamp == controlledStamp(m.hash, cost: cheapCost))
    }

    /// The peer's phone is off for longer than the wait. The router then holds the message unstamped,
    /// and nothing has gone out: there was no path. The announce that finally brings the path brings
    /// the cost, so what goes out must carry a stamp at that cost. Before the fix the router's next
    /// retry sent the unstamped copy, and an enforcing peer proved it and dropped it.
    @Test func aSendHandedOverAfterTheWaitIsStampedWhenTheCostArrivesLater() async throws {
        let me = Identity(), peer = Identity(), clock = TestClock()
        let transmitted = Transmitted()
        let store = await makeNode(me, clock, recordingIn: transmitted, stamps: .instantDelivery)
        let m = message(from: me, to: peer)

        await store.send(.sendMessage(message: m, fallbackToPropagation: false))
        await waitOutTheCostWait(store, clock)
        #expect(await isHandedOver(store, m), "the wait ran out, so the router holds it")
        #expect(transmitted.opportunistic.value.isEmpty, "no path yet, so nothing can have gone out")

        await clock.advance(by: .seconds(9))     // 30 s in; the router's first retry is due at 31 s
        await store.skipReceivedActions(strict: false)
        await hearAnnounce(store, of: peer, stampCost: cheapCost)
        await waitForStampedHandOver(store)
        for _ in 0..<4 {
            await clock.advance(by: .seconds(10))
            await store.skipReceivedActions(strict: false)
        }

        #expect(!transmitted.opportunistic.value.isEmpty, "once the path is known the message must go out")
        for payload in transmitted.opportunistic.value {
            let copy = LXMessage.fromOpportunistic(destinationHash: m.destinationHash, payload: payload)
            #expect(copy?.hash == m.hash)
            #expect(copy?.stamp == controlledStamp(m.hash, cost: cheapCost), "every copy on the wire must be stamped")
        }
    }

    /// The same for a message too big for one packet: the router queues it behind a link it cannot
    /// open without a path, and drains the queue when the link comes up.
    @Test func aLinkSendHandedOverAfterTheWaitIsStampedWhenTheCostArrivesLater() async throws {
        let me = Identity(), peer = Identity(), clock = TestClock()
        let transmitted = Transmitted()
        let store = await makeNode(me, clock, recordingIn: transmitted, stamps: .instantDelivery)
        let m = message(from: me, to: peer, "large " + String(repeating: "x", count: 1000))
        #expect(!m.opportunisticFits)

        await store.send(.sendMessage(message: m, fallbackToPropagation: false))
        await waitOutTheCostWait(store, clock)
        #expect(await isHandedOver(store, m))

        await clock.advance(by: .seconds(9))
        await store.skipReceivedActions(strict: false)
        await hearAnnounce(store, of: peer, stampCost: cheapCost)
        await waitForStampedHandOver(store)
        await store.skipReceivedActions(strict: false)
        await store.send(.endpoint(.delegate(.linkEstablished(linkID: Data(repeating: 0x4C, count: 16),
                                                               destinationHash: m.destinationHash))))
        await store.skipReceivedActions(strict: false)

        #expect(!transmitted.overLink.value.isEmpty, "the link drains the queue")
        for data in transmitted.overLink.value {
            let copy = LXMessage.unpack(data)
            #expect(copy?.hash == m.hash)
            #expect(copy?.stamp == controlledStamp(m.hash, cost: cheapCost), "every copy on the wire must be stamped")
        }
    }

    /// Cancelled while its copy is back in a stamp search: one `deliveryCancelled`, and nothing sent.
    @Test func cancellingASendWhileItIsReStampedReportsCancelledOnceAndSendsNothing() async {
        let me = Identity(), peer = Identity(), clock = TestClock()
        let transmitted = Transmitted()
        let gate = StampGate()
        let store = await makeNode(me, clock, recordingIn: transmitted, stamps: .gated(delivery: gate))
        let m = message(from: me, to: peer)
        await store.send(.sendMessage(message: m, fallbackToPropagation: false))
        await waitOutTheCostWait(store, clock)
        await hearAnnounce(store, of: peer, stampCost: slowCost)
        #expect(store.state.inFlightDeliveryStamps == [m.hash], "the copy is back in a stamp search")
        await gate.waitUntilStarted(m.hash)

        await store.send(.cancelOutbound(messageHash: m.hash))
        await gate.waitUntilCancelled(m.hash)
        gate.end(m.hash)        // a search the cancel missed would now hand its copy over
        for _ in 0..<(2 * LXMFDelivery.maxAttempts) {
            await clock.advance(by: .seconds(LXMFDelivery.retryWaitSeconds))
            await store.skipReceivedActions(strict: false)
        }
        #expect(transmitted.terminals.value == [described(.deliveryCancelled(messageHash: m.hash))])
        #expect(transmitted.opportunistic.value.isEmpty)
        #expect(!store.state.router.hasOutboundState(for: m.hash))
    }

    /// `.cancelDeliveryStamps` fails a send whose copy is back in a stamp search, once, and the router
    /// stops counting the copy.
    @Test func cancelDeliveryStampsFailsASendWhileItIsReStampedOnce() async {
        let me = Identity(), peer = Identity(), clock = TestClock()
        let transmitted = Transmitted()
        let gate = StampGate()
        let store = await makeNode(me, clock, recordingIn: transmitted, stamps: .gated(delivery: gate))
        let m = message(from: me, to: peer)
        await store.send(.sendMessage(message: m, fallbackToPropagation: false))
        await waitOutTheCostWait(store, clock)
        await hearAnnounce(store, of: peer, stampCost: slowCost)
        #expect(store.state.inFlightDeliveryStamps == [m.hash], "the copy is back in a stamp search")
        await gate.waitUntilStarted(m.hash)

        await store.send(.cancelDeliveryStamps)
        await gate.waitUntilCancelled(m.hash)
        gate.end(m.hash)        // a search the cancel missed would now hand its copy over
        for _ in 0..<(2 * LXMFDelivery.maxAttempts) {
            await clock.advance(by: .seconds(LXMFDelivery.retryWaitSeconds))
            await store.skipReceivedActions(strict: false)
        }
        #expect(transmitted.terminals.value == [described(.deliveryFailed(messageHash: m.hash))])
        #expect(transmitted.opportunistic.value.isEmpty)
        #expect(!store.state.router.hasOutboundState(for: m.hash), "the router must stop counting the copy")
    }

    /// A second send to the same peer waits for its cost while the first, handed over unstamped
    /// after the wait, is re-stamped at the announce. `.cancelDeliveryStamps` fails both, and neither
    /// may go out afterwards. The second search used to be chained after the first, so it started
    /// after the cancel, out of its reach, and the message was handed over after its failure.
    @Test func cancelDeliveryStampsDuringAReStampAlsoStopsASendThatWasWaiting() async throws {
        let me = Identity(), peer = Identity(), clock = TestClock()
        let transmitted = Transmitted()
        // Every search is held open until the test ends it, so the cancel certainly comes first.
        let gate = StampGate()
        let store = await makeNode(me, clock, recordingIn: transmitted, stamps: .gated(delivery: gate))
        let first = message(from: me, to: peer, "first")
        await store.send(.sendMessage(message: first, fallbackToPropagation: false))
        await waitOutTheCostWait(store, clock)
        let second = message(from: me, to: peer, "second")
        await store.send(.sendMessage(message: second, fallbackToPropagation: false))
        #expect(store.state.waitingForPeerCost[second.destinationHash]?.count == 1)

        await hearAnnounce(store, of: peer, stampCost: quickButNotInstantCost)
        // One search at a time: whichever of the two runs first is held open; the other waits.
        for _ in 0..<2000 where gate.started.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let running = try #require(gate.started.first, "no search started at the announce")
        #expect([first.hash, second.hash].contains(running))
        await store.send(.cancelDeliveryStamps)
        await gate.waitUntilCancelled(running)
        // A search the cancel missed, running or still to start, would now hand its message over.
        gate.end(first.hash)
        gate.end(second.hash)

        // The positive event after which a missed search would have shown: a send to another peer,
        // whose cost is known, runs its own search after the cancel and is handed over.
        let other = Identity()
        let probe = message(from: me, to: other, "probe")
        await store.send(.rehydrateLearnedPeers([probe.destinationHash: LXMFNode.LearnedPeer(
            displayName: nil, stampCost: cheapCost, supportsCompression: true, learnedAt: Date(timeIntervalSince1970: sentAt))]))
        gate.end(probe.hash)
        await store.send(.sendMessage(message: probe, fallbackToPropagation: false))
        let handedProbe = try #require(await nextHandedToRouter(store))
        #expect(handedProbe.hash == probe.hash)
        await store.skipReceivedActions(strict: false)

        let log = transmitted.handOvers.value
        let cancelAt = try #require(log.firstIndex(of: nil))
        #expect(log[..<cancelAt].isEmpty, "both searches were held open, so nothing went before the cancel")
        #expect(Array(log[(cancelAt + 1)...]) == [probe.hash], "handed over after the cancel")
        #expect(gate.started == [running, probe.hash], "the waiting send's search never started")
        #expect(transmitted.terminals.value.sorted()
                == [first, second].map { described(.deliveryFailed(messageHash: $0.hash)) }.sorted())
        for m in [first, second] {
            #expect(!store.state.router.hasOutboundState(for: m.hash), "a failed message must not be handed over")
        }
    }

    /// A message ends once. If a copy already succeeded, abandoning its delivery-stamp search
    /// reports nothing more; if a propagated copy is still out, that copy decides the outcome.
    /// Neither combination is reachable from the public actions today (a send that waits for its
    /// cost is never fallback-eligible), so the router state is constructed.
    @Test func cancelDeliveryStampsLeavesTheOutcomeToTheMessagesOtherCopy() async throws {
        let me = Identity(), peer = Identity(), clock = TestClock()
        let transmitted = Transmitted()
        let succeeded = message(from: me, to: peer, "succeeded")
        let stillOut = message(from: me, to: peer, "still out")
        let store = await makeNode(me, clock, recordingIn: transmitted) { state in
            state.router.succeededMessages.insert(succeeded.hash)
            state.router.pendingPropagatedCopies.insert(stillOut.hash)
        }
        await store.send(.sendMessage(message: succeeded, fallbackToPropagation: false))
        await store.send(.sendMessage(message: stillOut, fallbackToPropagation: false))
        #expect(Set(store.state.inFlightDeliveryStamps) == [succeeded.hash, stillOut.hash])

        await store.send(.cancelDeliveryStamps)
        await store.skipReceivedActions(strict: false)
        #expect(transmitted.terminals.value.isEmpty, "the other copy decides")

        // A stamped delivery copy a search hands over after the cancel is refused.
        await store.send(.router(.send(message: stillOut, desiredMethod: .opportunistic)))
        #expect(store.state.router.pendingDeliveries[.delivery(stillOut.hash)] == nil)

        await store.send(.router(.propagatedCopyFailed(messageHash: stillOut.hash)))
        await store.skipReceivedActions(strict: false)
        #expect(transmitted.terminals.value == [described(.deliveryFailed(messageHash: stillOut.hash))])
    }
}

/// Run the first-send wait out: three path requests, seven seconds apart. Stepped, because each
/// elapsed interval arms the next timer only once it has been received.
@MainActor
private func waitOutTheCostWait(_ store: TestStoreOf<LXMFNode>, _ clock: TestClock<Duration>) async {
    for _ in 0..<LXMFNode.peerCostPathRequests {
        await clock.advance(by: .seconds(LXMFDelivery.pathRequestWaitSeconds))
        await store.skipReceivedActions(strict: false)
    }
    #expect(store.state.waitingForPeerCost.isEmpty, "the wait must have run out")
    #expect(!store.state.unstampedHandOvers.isEmpty, "handed over unstamped, with the cost still unknown")
}

/// Deliver the peer's announce and wait until Transport has learned its path: the announce is
/// checked in an effect, so the state does not show it when `send` returns.
@MainActor
private func hearAnnounce(_ store: TestStoreOf<LXMFNode>, of peer: Identity, stampCost: Double?) async {
    await store.send(.endpoint(.transport(.received(iface, deliveryAnnounce(of: peer, stampCost: stampCost)))))
    await store.receive({ action in
        if case .endpoint(.delegate(.pathLearned)) = action { return true }
        return false
    }, timeout: .seconds(5))
}

/// The search runs in an effect, outside the test clock. Waits for its stamped hand-over, which
/// fails the test if it never comes. (Polling `store.state` does not work: the TestStore delivers an
/// effect's actions while it is awaited.)
@MainActor
private func waitForStampedHandOver(_ store: TestStoreOf<LXMFNode>) async {
    await store.receive({ action in
        if case let .router(.send(m, _)) = action, m.stamp != nil { return true }
        return false
    }, timeout: .seconds(10))
}
