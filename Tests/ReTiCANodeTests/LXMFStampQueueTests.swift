import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCAInterfaces
@testable import ReTiCATransport

// One LXMF stamp search at a time, oldest first (reference `process_deferred_stamps` under
// `stamp_gen_lock`, LXMRouter.py:2944-3033, LXMF 1.3.0). Every search here is held open by a
// `StampGate` (ControlledStampGenerators.swift) until the test ends it, so the order searches start
// and end in is the test's choice, never a real search's luck.
//
// Absences ("its search never started", "handed over once") are proven by a probe, never by a
// sleep: a probe send queued after the moment of interest runs its own search and is handed over,
// and the queue is one search at a time, oldest first, so anything that wrongly sat ahead of it has
// started, and (pre-ended) been handed over, by then.

private let sentAt: TimeInterval = 1_700_000_000.5
private let propagationNodeHash = Data(repeating: 0xC0, count: 16)
private let propagationRecipient = Data(repeating: 0xA1, count: 16)
/// Peers that advertised a delivery stamp cost.
private let costlyPeer = Data(repeating: 0xD1, count: 16)
/// A peer whose path we hold and who advertised no cost.
private let freePeer = Data(repeating: 0xD2, count: 16)
/// A peer that gave us a ticket (and advertised a cost).
private let ticketPeer = Data(repeating: 0xD3, count: 16)

private struct Recorded: Equatable {
    let hash: Data
    let phase: LXMFNode.PreparingPhase
}

/// Counted in a reducer: with exhaustivity off, a `receive` cannot see what an earlier `send` skipped.
private struct RecordingNode: Reducer {
    typealias State = LXMFNode.State
    typealias Action = LXMFNode.Action
    let phases = LockIsolated<[Recorded]>([])
    let handOvers = LockIsolated<[Data]>([])
    let propagatedHandOvers = LockIsolated<[Data]>([])
    let failures = LockIsolated<[Data]>([])
    let cancellations = LockIsolated<[Data]>([])
    /// The messages handed to the router, with the stamp each carried.
    let handedOverMessages = LockIsolated<[LXMessage]>([])

    var body: some Reducer<State, Action> {
        Reduce { _, action in
            switch action {
            case let .delegate(.deliveryPreparing(hash, phase)):
                phases.withValue { $0.append(Recorded(hash: hash, phase: phase)) }
            case let .router(.send(m, _)):
                handOvers.withValue { $0.append(m.hash) }
                handedOverMessages.withValue { $0.append(m) }
            case let .router(.sendViaPropagation(m, _)): propagatedHandOvers.withValue { $0.append(m.hash) }
            case let .delegate(.deliveryFailed(hash)): failures.withValue { $0.append(hash) }
            case let .delegate(.deliveryCancelled(hash)): cancellations.withValue { $0.append(hash) }
            default: break
            }
            return .none
        }
        LXMFNode()
    }

    func phases(of hash: Data) -> [LXMFNode.PreparingPhase] { phases.value.filter { $0.hash == hash }.map(\.phase) }
}

private func learned(_ identity: Identity = Identity(), appData: Data? = nil) -> LearnedDestination {
    LearnedDestination(identity: identity, appData: appData, ratchet: nil, interfaceID: InterfaceID("tcp"),
                       hops: 1, nextHop: nil, announceEmitted: 0)
}

/// A node whose delivery searches wait on `delivery` and propagated packs on `propagation`.
@MainActor
private func makeNode(_ recorder: RecordingNode, delivery: StampGate, propagation: StampGate,
                      me: Identity, propagationNode: Destination? = nil,
                      ticketGivers: [Identity] = []) -> TestStoreOf<RecordingNode> {
    var ep = TransportEndpoint.State.tcp(TCPEndpoint.State(host: "h", port: 4242, reconnectOnDrop: false))
    ep.transport.learned[propagationRecipient] = learned()
    ep.transport.learned[freePeer] = learned()
    // Peers that advertised a cost and will give us a ticket while a stamp for them is pending.
    for giver in ticketGivers { ep.transport.learned[deliveryHash(giver)] = learned(giver) }
    let pnHash = propagationNode?.hash ?? propagationNodeHash
    ep.transport.learned[pnHash] = learned(propagationNode?.identity ?? Identity(), appData: pnAppData(cost: 8))
    var node = LXMFNode.State(identity: me, endpoint: ep)
    node.router.outboundPropagationNode = pnHash
    for peer in [costlyPeer, ticketPeer] + ticketGivers.map(deliveryHash) {
        node.learnedPeers[peer] = LXMFNode.LearnedPeer(displayName: nil, stampCost: 8, supportsCompression: false,
                                                       learnedAt: Date(timeIntervalSince1970: sentAt))
    }
    node.outboundTickets[ticketPeer] = LXMFNode.Ticket(ticket: Data(repeating: 0x7E, count: LXMessage.ticketLength),
                                                       expires: Date(timeIntervalSince1970: sentAt + 86_400))
    let store = TestStore(initialState: node) { recorder } withDependencies: {
        $0.date = .constant(Date(timeIntervalSince1970: sentAt))
        $0.continuousClock = TestClock()
        $0.uuid = .incrementing
        $0.tcpConnection = TCPConnection(open: { _, _ in AsyncStream { _ in } }, send: { _ in }, close: { })
        $0.lxmfStampGenerator = .gated(delivery: delivery, propagation: propagation)
    }
    store.exhaustivity = .off
    return store
}

private func pnAppData(cost: Double) -> Data {
    PNAnnounce(timebase: 0, nodeState: true, perTransferLimit: 0, perSyncLimit: 0,
               targetStampCost: cost, stampCostFlexibility: 0, peeringCost: 0).packed
}

/// The propagation node re-announces, now advertising `cost`.
@MainActor
private func hearPropagationNode(_ store: TestStoreOf<RecordingNode>, _ dest: Destination, identity: Identity,
                                 cost: Double) async {
    let iface = InterfaceID("queue-iface")
    let randomHash = Announce.randomHash(now: 1_700_000_000, randomPrefix: Data(repeating: 0x06, count: 5))
    let payload = Announce.buildPayload(identity: identity, destinationHash: dest.hash, nameHash: dest.nameHash,
                                        randomHash: randomHash, appData: pnAppData(cost: cost))
    await store.send(.endpoint(.transport(.interfaceConnected(iface, .tcp))))
    await store.send(.endpoint(.transport(.received(iface, try! Packet.announce(from: dest, payload: payload).packed()))))
    await store.skipReceivedActions(strict: false)
}

private func message(from me: Identity, to dest: Data, _ text: String) -> LXMessage {
    LXMessage.create(source: me, destinationHash: dest, timestamp: sentAt, title: Data(), content: Data(text.utf8))
}

@MainActor
private func send(_ store: TestStoreOf<RecordingNode>, _ m: LXMessage) async {
    await store.send(.sendMessage(message: m, fallbackToPropagation: false))
}

@MainActor
private func waitForHandOver(_ store: TestStoreOf<RecordingNode>, _ recorder: RecordingNode, _ hash: Data) async {
    for _ in 0..<2000 {
        await store.skipReceivedActions(strict: false)
        if recorder.handOvers.value.contains(hash) { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("never handed over")
}

/// The positive event that replaces a wait for an absence on the delivery queue: a probe send to
/// `costlyPeer`, made now, is queued behind everything sent before it, and its search (ended in
/// advance) runs and hands it over. Returns its hash.
@MainActor
private func probeTheDeliveryQueue(_ store: TestStoreOf<RecordingNode>, _ recorder: RecordingNode,
                                   _ delivery: StampGate, me: Identity) async -> Data {
    let probe = message(from: me, to: costlyPeer, "probe")
    delivery.end(probe.hash)
    await send(store, probe)
    await waitForHandOver(store, recorder, probe.hash)
    return probe.hash
}

/// The same for explicit propagated sends: a probe `.sendViaPropagation`, made now, runs its pack
/// (ended as soon as it is queued) and is handed over for propagation. Returns its hash.
@MainActor
private func probeThePropagationQueue(_ store: TestStoreOf<RecordingNode>, _ recorder: RecordingNode,
                                      _ propagation: StampGate) async -> Data? {
    let content = Data("probe".utf8)
    await store.send(.sendViaPropagation(destinationHash: propagationRecipient, title: Data(), content: content))
    let jobs = [store.state.runningStampJob].compactMap { $0 } + store.state.stampQueue
    guard let probe = jobs.first(where: { $0.message.content == content })?.message.hash else {
        Issue.record("the probe is not queued")
        return nil
    }
    propagation.end(probe)
    await waitForPropagatedHandOver(store, recorder, probe)
    return probe
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct LXMFStampQueueTests {
    /// Review Focus 4: three sends, their searches ended newest first, still reach the router in
    /// send order, and only one search runs at a time.
    @Test func threeQueuedSendsAreHandedOverInSendOrder() async {
        let me = Identity(), recorder = RecordingNode(), delivery = StampGate()
        let store = makeNode(recorder, delivery: delivery, propagation: StampGate(), me: me)
        let a = message(from: me, to: costlyPeer, "a"), b = message(from: me, to: costlyPeer, "b"),
            c = message(from: me, to: costlyPeer, "c")
        await send(store, a)
        await send(store, b)
        await send(store, c)
        await delivery.waitUntilStarted(a.hash)

        delivery.end(c.hash)
        delivery.end(b.hash)
        await store.skipReceivedActions(strict: false)
        #expect(recorder.handOvers.value.isEmpty, "nothing reaches the router before the oldest search ends")
        #expect(delivery.started == [a.hash], "one search at a time")
        #expect(store.state.stampQueue.map(\.message.hash) == [b.hash, c.hash])

        delivery.end(a.hash)
        await waitForHandOver(store, recorder, c.hash)
        #expect(recorder.handOvers.value == [a.hash, b.hash, c.hash])
        #expect(delivery.started == [a.hash, b.hash, c.hash])
        // Over the whole run, not a window: b's and c's searches (ended before they began) started
        // only once a's had returned, so neither could reach the router before a did.
        #expect(delivery.maxOpen == 1, "one search at a time")
        #expect(store.state.runningStampJob == nil && store.state.stampQueue.isEmpty)
    }

    /// The second send's phases: queued behind the first, stamping when its own search starts,
    /// handed over when it reaches the router.
    @Test func aSecondSendReportsQueuedThenStampingThenHandedOver() async {
        let me = Identity(), recorder = RecordingNode(), delivery = StampGate()
        let store = makeNode(recorder, delivery: delivery, propagation: StampGate(), me: me)
        let first = message(from: me, to: costlyPeer, "first"), second = message(from: me, to: costlyPeer, "second")
        await send(store, first)
        await send(store, second)
        #expect(recorder.phases(of: first.hash) == [.stamping])
        #expect(recorder.phases(of: second.hash) == [.queued])

        delivery.end(first.hash)
        await waitForHandOver(store, recorder, first.hash)
        #expect(recorder.phases(of: second.hash) == [.queued, .stamping])

        delivery.end(second.hash)
        await waitForHandOver(store, recorder, second.hash)
        #expect(recorder.phases(of: first.hash) == [.stamping, .handedOver])
        #expect(recorder.phases(of: second.hash) == [.queued, .stamping, .handedOver])
        #expect(store.state.preparingPhases.isEmpty)
    }

    /// Review Focus 1: a queued send that is cancelled leaves the queue without its search ever
    /// starting, and gets exactly one terminal outcome.
    @Test func aCancelledQueuedSendNeverStartsItsSearchAndEndsOnce() async {
        let me = Identity(), recorder = RecordingNode(), delivery = StampGate()
        let store = makeNode(recorder, delivery: delivery, propagation: StampGate(), me: me)
        let a = message(from: me, to: costlyPeer, "a"), b = message(from: me, to: costlyPeer, "b"),
            c = message(from: me, to: costlyPeer, "c")
        await send(store, a)
        await send(store, b)
        await send(store, c)

        await store.send(.cancelOutbound(messageHash: b.hash))
        await store.skipReceivedActions(strict: false)
        #expect(recorder.cancellations.value == [b.hash])
        #expect(store.state.stampQueue.map(\.message.hash) == [c.hash])

        delivery.end(b.hash)        // were its search to start anyway, it would hand over
        delivery.end(a.hash)
        delivery.end(c.hash)
        await waitForHandOver(store, recorder, c.hash)
        #expect(delivery.started == [a.hash, c.hash], "b's search never started")
        #expect(recorder.handOvers.value == [a.hash, c.hash])
        #expect(recorder.cancellations.value == [b.hash])
        #expect(recorder.failures.value.isEmpty)
    }

    /// Review Focus 1, by `.cancelDeliveryStamps`: running and queued sends are each failed once,
    /// and the queued one's search never starts.
    @Test func cancellingDeliveryStampsFailsAQueuedSendOnceWithoutStartingIt() async {
        let me = Identity(), recorder = RecordingNode(), delivery = StampGate()
        let store = makeNode(recorder, delivery: delivery, propagation: StampGate(), me: me)
        let a = message(from: me, to: costlyPeer, "a"), b = message(from: me, to: costlyPeer, "b")
        await send(store, a)
        await send(store, b)
        await delivery.waitUntilStarted(a.hash)

        await store.send(.cancelDeliveryStamps)
        await store.send(.cancelDeliveryStamps)       // nothing left to fail
        delivery.end(b.hash)                          // were its search to start, it would hand over
        let probe = await probeTheDeliveryQueue(store, recorder, delivery, me: me)
        #expect(recorder.failures.value.sorted { $0.lexicographicallyPrecedes($1) }
                == [a.hash, b.hash].sorted { $0.lexicographicallyPrecedes($1) })
        #expect(delivery.started == [a.hash, probe], "b's search never started")
        #expect(recorder.handOvers.value == [probe])
        #expect(store.state.runningStampJob == nil && store.state.stampQueue.isEmpty)
    }

    /// Review Focus 2: cancelling the running search starts the next queued one.
    @Test func cancellingTheRunningSearchStartsTheNext() async {
        let me = Identity(), recorder = RecordingNode(), delivery = StampGate()
        let store = makeNode(recorder, delivery: delivery, propagation: StampGate(), me: me)
        let a = message(from: me, to: costlyPeer, "a"), b = message(from: me, to: costlyPeer, "b")
        await send(store, a)
        await send(store, b)
        await delivery.waitUntilStarted(a.hash)
        #expect(delivery.started == [a.hash])

        await store.send(.cancelOutbound(messageHash: a.hash))
        await delivery.waitUntilStarted(b.hash)
        #expect(store.state.runningStampJob?.message.hash == b.hash)
        #expect(recorder.phases(of: b.hash) == [.queued, .stamping])

        delivery.end(b.hash)
        await waitForHandOver(store, recorder, b.hash)
        #expect(recorder.handOvers.value == [b.hash])
        #expect(recorder.cancellations.value == [a.hash])
    }

    /// Cancelling a running explicit propagated send starts the delivery search queued behind it.
    @Test func cancellingPropagationStampsStartsTheQueuedDeliverySearch() async {
        let me = Identity(), recorder = RecordingNode(), delivery = StampGate(), propagation = StampGate()
        let store = makeNode(recorder, delivery: delivery, propagation: propagation, me: me)
        await store.send(.sendViaPropagation(destinationHash: propagationRecipient, title: Data(), content: Data("p".utf8)))
        guard let explicit = store.state.runningStampJob?.message.hash else {
            Issue.record("the explicit send is not running"); return
        }
        let d = message(from: me, to: costlyPeer, "d")
        await send(store, d)
        await propagation.waitUntilStarted(explicit)
        #expect(recorder.phases(of: d.hash) == [.queued])

        await store.send(.cancelPropagationStamps)
        await delivery.waitUntilStarted(d.hash)
        delivery.end(d.hash)
        await waitForHandOver(store, recorder, d.hash)
        #expect(recorder.failures.value == [explicit])
        #expect(recorder.propagatedHandOvers.value.isEmpty)
        #expect(recorder.phases(of: d.hash) == [.queued, .stamping, .handedOver])
    }

    /// Review Focus 1 for explicit propagated sends: `.cancelPropagationStamps` fails the running
    /// one and the queued one once each, and the queued one's search never starts.
    @Test func cancellingPropagationStampsFailsAQueuedExplicitSendOnceWithoutStartingIt() async {
        let me = Identity(), recorder = RecordingNode(), propagation = StampGate()
        let store = makeNode(recorder, delivery: StampGate(), propagation: propagation, me: me)
        await store.send(.sendViaPropagation(destinationHash: propagationRecipient, title: Data(), content: Data("1".utf8)))
        await store.send(.sendViaPropagation(destinationHash: propagationRecipient, title: Data(), content: Data("2".utf8)))
        guard let running = store.state.runningStampJob?.message.hash,
              let queued = store.state.stampQueue.first?.message.hash else {
            Issue.record("expected one running and one queued explicit send"); return
        }
        await propagation.waitUntilStarted(running)
        #expect(recorder.phases(of: queued) == [.queued])

        await store.send(.cancelPropagationStamps)
        await store.send(.cancelPropagationStamps)       // nothing left to fail
        propagation.end(queued)                          // were its pack to start, it would hand over
        let probe = await probeThePropagationQueue(store, recorder, propagation)
        #expect(Set(recorder.failures.value) == [running, queued] && recorder.failures.value.count == 2)
        #expect(propagation.started == [running] + [probe].compactMap { $0 }, "the queued pack never started")
        #expect(recorder.propagatedHandOvers.value == [probe].compactMap { $0 })
        #expect(store.state.runningStampJob == nil && store.state.stampQueue.isEmpty)
        #expect(store.state.preparingPhases.isEmpty)
    }

    /// Review Focus 3: a ticketed send and a send to a peer with no cost go to the router at once,
    /// while another message's search is still running.
    @Test func ticketedAndCostlessSendsNeverWaitBehindTheQueue() async {
        let me = Identity(), recorder = RecordingNode(), delivery = StampGate()
        let store = makeNode(recorder, delivery: delivery, propagation: StampGate(), me: me)
        let held = message(from: me, to: costlyPeer, "held")
        await send(store, held)
        await delivery.waitUntilStarted(held.hash)

        let ticketed = message(from: me, to: ticketPeer, "ticketed"), free = message(from: me, to: freePeer, "free")
        await send(store, ticketed)
        await send(store, free)
        await store.skipReceivedActions(strict: false)
        #expect(recorder.handOvers.value == [ticketed.hash, free.hash])
        #expect(delivery.started == [held.hash])
        #expect(recorder.phases(of: ticketed.hash).isEmpty && recorder.phases(of: free.hash).isEmpty)
        await store.send(.cancelDeliveryStamps)
    }

    /// A search that ends without a stamp, uncancelled, fails its message once (reference
    /// `fail_message`, for that message) and starts the next search.
    @Test func aSearchThatFindsNothingFailsItsMessageAndStartsTheNext() async {
        let me = Identity(), recorder = RecordingNode(), delivery = StampGate()
        let store = makeNode(recorder, delivery: delivery, propagation: StampGate(), me: me)
        let a = message(from: me, to: costlyPeer, "a"), b = message(from: me, to: costlyPeer, "b")
        await send(store, a)
        await send(store, b)
        await delivery.waitUntilStarted(a.hash)
        #expect(delivery.started == [a.hash])

        delivery.end(a.hash, found: false)
        await delivery.waitUntilStarted(b.hash)
        delivery.end(b.hash)
        await waitForHandOver(store, recorder, b.hash)
        #expect(recorder.failures.value == [a.hash])
        #expect(recorder.handOvers.value == [b.hash])
        #expect(!store.state.inFlightDeliveryStamps.contains(a.hash))
    }

    /// The same message sent again while its search runs is not queued a second time (reference keys
    /// `pending_deferred_stamps` by message id): one search, one hand-over, and its phase never goes
    /// back to `.queued`.
    @Test func sendingAMessageAgainWhileItIsStampedDoesNotQueueItTwice() async {
        let me = Identity(), recorder = RecordingNode(), delivery = StampGate()
        let store = makeNode(recorder, delivery: delivery, propagation: StampGate(), me: me)
        let m = message(from: me, to: costlyPeer, "m"), later = message(from: me, to: costlyPeer, "later")
        await send(store, m)
        await send(store, m)
        await send(store, later)
        await send(store, later)
        #expect(store.state.stampQueue.map(\.message.hash) == [later.hash])
        #expect(recorder.phases(of: m.hash) == [.stamping])

        delivery.end(m.hash)
        delivery.end(later.hash)
        await waitForHandOver(store, recorder, later.hash)
        let probe = await probeTheDeliveryQueue(store, recorder, delivery, me: me)
        #expect(delivery.started == [m.hash, later.hash, probe])
        #expect(recorder.handOvers.value == [m.hash, later.hash, probe])
        #expect(recorder.phases(of: m.hash) == [.stamping, .handedOver])
        #expect(recorder.phases(of: later.hash) == [.queued, .stamping, .handedOver])
    }

    /// Review Focus 1 for a queued explicit `.sendViaPropagation`: `.cancelOutbound` reports exactly
    /// one `deliveryCancelled` and its search never starts.
    @Test func cancellingAQueuedExplicitSendReportsCancelledOnceAndNeverSearches() async {
        let me = Identity(), recorder = RecordingNode(), delivery = StampGate(), propagation = StampGate()
        let store = makeNode(recorder, delivery: delivery, propagation: propagation, me: me)
        let d = message(from: me, to: costlyPeer, "d")
        await send(store, d)
        await store.send(.sendViaPropagation(destinationHash: propagationRecipient, title: Data(), content: Data("p".utf8)))
        guard let explicit = store.state.stampQueue.first?.message.hash else {
            Issue.record("the explicit send is not queued"); return
        }
        #expect(recorder.phases(of: explicit) == [.queued])

        await store.send(.cancelOutbound(messageHash: explicit))
        await store.send(.cancelOutbound(messageHash: explicit))     // already cancelled: nothing more
        propagation.end(explicit)
        delivery.end(d.hash)
        await waitForHandOver(store, recorder, d.hash)
        let probe = await probeThePropagationQueue(store, recorder, propagation)
        #expect(recorder.cancellations.value == [explicit])
        #expect(recorder.failures.value.isEmpty)
        #expect(propagation.started == [probe].compactMap { $0 }, "its search never started")
        #expect(recorder.propagatedHandOvers.value == [probe].compactMap { $0 })
        #expect(store.state.preparingPhases.isEmpty)
    }

    /// The propagation cost is read when the job starts, as reference does: a node that re-announces
    /// a higher cost while the job waits gets a stamp at the new cost.
    @Test func aQueuedPropagatedSendUsesTheCostTheNodeAdvertisesWhenItStarts() async {
        let me = Identity(), pn = Identity(), recorder = RecordingNode(), delivery = StampGate(),
            propagation = StampGate()
        let pnDest = Destination(kind: .single, direction: .in, appName: LXMessage.appName,
                                 aspects: ["propagation"], identity: pn)!
        let store = makeNode(recorder, delivery: delivery, propagation: propagation, me: me, propagationNode: pnDest)
        let d = message(from: me, to: costlyPeer, "d")
        await send(store, d)
        await store.send(.sendViaPropagation(destinationHash: propagationRecipient, title: Data(), content: Data("p".utf8)))
        guard let explicit = store.state.stampQueue.first?.message.hash else {
            Issue.record("the explicit send is not queued"); return
        }

        await hearPropagationNode(store, pnDest, identity: pn, cost: 12)
        #expect(store.state.endpoint.learned[pnDest.hash]?.appData.flatMap(PNAnnounce.parse)?.targetStampCost == 12,
                "the re-announce must really replace the cost")
        delivery.end(d.hash)
        await propagation.waitUntilStarted(explicit)
        #expect(propagation.cost(of: explicit) == 12)
        propagation.end(explicit)
    }

    /// ...and one that now advertises a cost above our ceiling fails the waiting send once, without
    /// a search (reference fails the message when the cost is unusable, LXMRouter.py:3004-3008).
    @Test func aQueuedPropagatedSendFailsWithoutSearchingWhenTheNodesCostIsNowRefused() async {
        let me = Identity(), pn = Identity(), recorder = RecordingNode(), delivery = StampGate(),
            propagation = StampGate()
        let pnDest = Destination(kind: .single, direction: .in, appName: LXMessage.appName,
                                 aspects: ["propagation"], identity: pn)!
        let store = makeNode(recorder, delivery: delivery, propagation: propagation, me: me, propagationNode: pnDest)
        let d = message(from: me, to: costlyPeer, "d"), after = message(from: me, to: costlyPeer, "after")
        await send(store, d)
        await store.send(.sendViaPropagation(destinationHash: propagationRecipient, title: Data(), content: Data("p".utf8)))
        guard let explicit = store.state.stampQueue.first?.message.hash else {
            Issue.record("the explicit send is not queued"); return
        }
        await send(store, after)

        await hearPropagationNode(store, pnDest, identity: pn, cost: LXMFPropagation.maxPropagationStampCost + 1)
        propagation.end(explicit)
        delivery.end(d.hash)
        delivery.end(after.hash)
        await waitForHandOver(store, recorder, after.hash)
        #expect(recorder.failures.value == [explicit])
        #expect(propagation.started.isEmpty)
        #expect(recorder.propagatedHandOvers.value.isEmpty)
        #expect(store.state.preparingPhases.isEmpty)
    }
}

// MARK: - A ticket that arrives while a delivery stamp is pending

private func deliveryHash(_ identity: Identity) -> Data { LXMessage.deliveryHash(identityHash: identity.hash) }

private let givenTicket = Data(repeating: 0x3C, count: LXMessage.ticketLength)

/// The ticket stamp `m` gets from `givenTicket`.
private func ticketStamp(_ m: LXMessage) -> Data { LXMessage.ticketStamp(ticket: givenTicket, messageHash: m.hash) }

/// `giver` sends `me` a message carrying `givenTicket`, and the router delivers it.
@MainActor
private func receiveTicket(_ store: TestStoreOf<RecordingNode>, from giver: Identity, to me: Identity) async {
    let m = LXMessage.create(source: giver, destinationHash: deliveryHash(me), timestamp: sentAt, title: Data(),
                             content: Data("have a ticket".utf8),
                             fields: [.init(LXMessage.fieldTicket, .array([.double(sentAt + 86_400), .bin(givenTicket)]))])
    await store.send(.router(.delegate(.messageDelivered(message: m, signatureValidated: true, method: .opportunistic))))
}

@MainActor
private func waitForPropagatedHandOver(_ store: TestStoreOf<RecordingNode>, _ recorder: RecordingNode, _ hash: Data) async {
    for _ in 0..<2000 {
        await store.skipReceivedActions(strict: false)
        if recorder.propagatedHandOvers.value.contains(hash) { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("never handed over for propagation")
}

/// Ruling (parity follow-ups Task 3), beyond reference, which picks the ticket only in
/// `handle_outbound` (LXMRouter.py:2089-2094, LXMF 1.3.0): a ticket that arrives while a delivery
/// stamp for its peer is queued or being searched finishes that job with the ticket stamp.
@Suite(.timeLimit(.minutes(1))) @MainActor struct LXMFStampTicketArrivalTests {
    /// Review Focus: a queued send leaves the queue at once with the ticket stamp, its search never
    /// starts, and it is handed over exactly once.
    @Test func aTicketForAQueuedSendHandsItOverWithTheTicketStampOnce() async {
        let me = Identity(), giver = Identity(), recorder = RecordingNode(), delivery = StampGate()
        let store = makeNode(recorder, delivery: delivery, propagation: StampGate(), me: me, ticketGivers: [giver])
        let held = message(from: me, to: costlyPeer, "held"), queued = message(from: me, to: deliveryHash(giver), "queued")
        await send(store, held)
        await send(store, queued)
        await delivery.waitUntilStarted(held.hash)
        #expect(recorder.phases(of: queued.hash) == [.queued])

        await receiveTicket(store, from: giver, to: me)
        await store.skipReceivedActions(strict: false)
        #expect(recorder.handedOverMessages.value.map(\.hash) == [queued.hash])
        #expect(recorder.handedOverMessages.value.first?.stamp == ticketStamp(queued))
        #expect(recorder.phases(of: queued.hash) == [.queued, .handedOver])
        #expect(store.state.stampQueue.isEmpty)
        #expect(store.state.runningStampJob?.message.hash == held.hash, "another peer's search is untouched")
        #expect(!store.state.inFlightDeliveryStamps.contains(queued.hash))

        delivery.end(queued.hash)       // were its search to start after all, it would hand over again
        delivery.end(held.hash)
        await waitForHandOver(store, recorder, held.hash)
        let probe = await probeTheDeliveryQueue(store, recorder, delivery, me: me)
        #expect(delivery.started == [held.hash, probe], "the queued send's search never started")
        #expect(recorder.handOvers.value == [queued.hash, held.hash, probe])
        #expect(recorder.failures.value.isEmpty && recorder.cancellations.value.isEmpty)
    }

    /// Review Focus: the running search is cancelled, the send goes out with the ticket stamp exactly
    /// once, and the next queued search starts.
    @Test func aTicketForASendBeingStampedCancelsItsSearchAndHandsItOverWithTheTicketStampOnce() async {
        let me = Identity(), giver = Identity(), recorder = RecordingNode(), delivery = StampGate()
        let store = makeNode(recorder, delivery: delivery, propagation: StampGate(), me: me, ticketGivers: [giver])
        let running = message(from: me, to: deliveryHash(giver), "running"), next = message(from: me, to: costlyPeer, "next")
        await send(store, running)
        await send(store, next)
        await delivery.waitUntilStarted(running.hash)
        #expect(recorder.phases(of: running.hash) == [.stamping])

        await receiveTicket(store, from: giver, to: me)
        await delivery.waitUntilStarted(next.hash)
        await store.skipReceivedActions(strict: false)
        #expect(recorder.handedOverMessages.value.map(\.hash) == [running.hash])
        #expect(recorder.handedOverMessages.value.first?.stamp == ticketStamp(running))
        #expect(recorder.phases(of: running.hash) == [.stamping, .handedOver])
        #expect(store.state.runningStampJob?.message.hash == next.hash)

        delivery.end(running.hash)      // a search still running would now hand over a second copy
        delivery.end(next.hash)
        await waitForHandOver(store, recorder, next.hash)
        let probe = await probeTheDeliveryQueue(store, recorder, delivery, me: me)
        #expect(recorder.handOvers.value == [running.hash, next.hash, probe])
        #expect(recorder.failures.value.isEmpty && recorder.cancellations.value.isEmpty)
    }

    /// A ticket restored at launch does the same for a search already running.
    @Test func aRehydratedTicketFinishesARunningSearchWithTheTicketStamp() async {
        let me = Identity(), giver = Identity(), recorder = RecordingNode(), delivery = StampGate()
        let store = makeNode(recorder, delivery: delivery, propagation: StampGate(), me: me, ticketGivers: [giver])
        let running = message(from: me, to: deliveryHash(giver), "running")
        await send(store, running)
        await delivery.waitUntilStarted(running.hash)

        await store.send(.rehydrateTickets(
            outbound: [deliveryHash(giver): LXMFNode.Ticket(ticket: givenTicket,
                                                            expires: Date(timeIntervalSince1970: sentAt + 86_400))],
            inbound: [:], lastDeliveries: [:]))
        await store.skipReceivedActions(strict: false)
        delivery.end(running.hash)      // a search still running would now hand over a second copy
        let probe = await probeTheDeliveryQueue(store, recorder, delivery, me: me)
        #expect(recorder.handedOverMessages.value.map(\.hash) == [running.hash, probe])
        #expect(recorder.handedOverMessages.value.first?.stamp == ticketStamp(running))
        #expect(store.state.runningStampJob == nil)
    }

    /// Propagation-stamp jobs are untouched: an explicit propagated send to the peer keeps its job
    /// (and the delivery stamp search inside it) and is handed over once, for propagation.
    @Test func aTicketLeavesAPropagatedSendsStampJobAlone() async {
        let me = Identity(), giver = Identity(), recorder = RecordingNode(), delivery = StampGate(),
            propagation = StampGate()
        let store = makeNode(recorder, delivery: delivery, propagation: propagation, me: me, ticketGivers: [giver])
        await store.send(.sendViaPropagation(destinationHash: deliveryHash(giver), title: Data(), content: Data("p".utf8)))
        guard let explicit = store.state.runningStampJob?.message.hash else {
            Issue.record("the explicit send is not running"); return
        }
        await delivery.waitUntilStarted(explicit)       // its delivery stamp, inside the propagated job

        await receiveTicket(store, from: giver, to: me)
        await store.skipReceivedActions(strict: false)
        #expect(store.state.runningStampJob?.message.hash == explicit)
        #expect(recorder.handOvers.value.isEmpty)

        delivery.end(explicit)
        propagation.end(explicit)
        await waitForPropagatedHandOver(store, recorder, explicit)
        #expect(recorder.propagatedHandOvers.value == [explicit])
        #expect(recorder.handOvers.value.isEmpty)
        #expect(recorder.phases(of: explicit) == [.stamping, .handedOver])
    }
}
