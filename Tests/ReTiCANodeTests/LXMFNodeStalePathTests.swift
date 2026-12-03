import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCATransport

// IS-1 at the node: the real Transport and router together, the wire faked as packets handed in.
// What a removed or rediscovered path does to a send, and what the hub's copy of an announce already
// taken does for a send waiting for its peer's cost. REF = LXMF 1.3.0 / RNS 1.6.0 (`rns-latest`).

private let lan = InterfaceID("auto:en0/fe80::b0b")
private let hub = InterfaceID("tcp:hub:4242")
private let sentAt: TimeInterval = 1700000000.5
/// MeshChatX's default; a real search stays quick.
private let cheapCost: Double = 8

/// Bob's delivery announce as heard directly on the LAN, with his stamp cost.
private func deliveryAnnounce(of peer: Identity, stampCost: Double?) -> Data {
    let dest = Destination(kind: .single, direction: .in, appName: LXMessage.appName,
                           aspects: LXMessage.deliveryAspects, identity: peer)!
    let randomHash = Announce.randomHash(now: 1_700_000_000, randomPrefix: Data(repeating: 0x03, count: 5))
    let payload = Announce.buildPayload(identity: peer, destinationHash: dest.hash, nameHash: dest.nameHash,
                                        randomHash: randomHash,
                                        appData: LXMFAnnounceData.pack(displayName: "Bob", stampCost: stampCost))
    return try! Packet.announce(from: dest, payload: payload).packed()
}

/// The hub's answer to a path request: its cached copy of the same signed announce (the same random
/// blob), one hop away (RNS 1.6.0 Transport.py:921-954).
private func hubAnswer(to original: Data) -> Data {
    let orig = Packet(raw: original)!
    let p = Packet(headerType: .header2, packetType: .announce, transportType: .transport,
                   destinationType: orig.destinationType, context: .pathResponse,
                   contextFlag: orig.contextFlag, hops: 1, destinationHash: orig.destinationHash,
                   transportId: Data(repeating: 0x77, count: 16), payload: orig.payload)
    return try! p.packed()
}

/// Records, for each path request the node puts to its endpoint, whether Transport still held a
/// route to that destination when the request was made (read before the node reduces it).
private struct ObservingNode: Reducer {
    typealias State = LXMFNode.State
    typealias Action = LXMFNode.Action
    let requestsWithRouteHeld: LockIsolated<[Bool]>
    var body: some Reducer<State, Action> {
        Reduce { state, action in
            if case let .endpoint(.requestPath(dest)) = action {
                let held = state.endpoint.transport.learned[dest] != nil
                requestsWithRouteHeld.withValue { $0.append(held) }
            }
            return .none
        }
        LXMFNode()
    }
}

@MainActor
private func makeNode(_ state: LXMFNode.State, _ clock: TestClock<Duration>,
                      _ requests: LockIsolated<[Bool]> = LockIsolated([])) -> TestStoreOf<ObservingNode> {
    let store = TestStore(initialState: state) { ObservingNode(requestsWithRouteHeld: requests) } withDependencies: {
        $0.continuousClock = clock
        $0.date = .constant(Date(timeIntervalSince1970: sentAt))
        $0.uuid = .incrementing
        $0.lxmfStampGenerator = .liveValue      // the sends are checked stamped at the announced cost
    }
    store.exhaustivity = .off
    return store
}

/// A node on the LAN and the hub that heard bob's announce on the LAN, then lost the LAN peer:
/// Transport culled the route (blobs kept) and reported it.
@MainActor
private func nodeThatLostBobsLANPeer(_ me: Identity, _ bob: Identity, _ clock: TestClock<Duration>,
                                     announce raw: Data) async -> TestStoreOf<ObservingNode> {
    let store = makeNode(LXMFNode.State(identity: me, endpoint: TransportEndpoint.State()), clock)
    await store.send(.endpoint(.transport(.interfaceConnected(lan, .auto))))
    await store.send(.endpoint(.transport(.interfaceConnected(hub, .tcpClient))))
    await store.send(.endpoint(.transport(.received(lan, raw))))
    await store.receive({ if case .endpoint(.delegate(.pathLearned)) = $0 { return true }; return false },
                        timeout: .seconds(5))
    await store.skipReceivedActions(strict: false)
    await store.send(.endpoint(.transport(.interfaceDisconnected(lan))))
    await store.skipReceivedActions(strict: false)
    return store
}

@Suite @MainActor struct LXMFNodeStalePathTests {

    /// (b) at the node: Transport's report of a culled route reaches the router, which forgets the
    /// path, as reference's `has_path` stops answering for it (LXMRouter.py:3111).
    @Test func aRouteTransportCulledLeavesTheRoutersKnownPaths() async {
        let me = Identity(), bob = Identity()
        let dest = LXMessage.deliveryHash(identityHash: bob.hash)
        let clock = TestClock()
        let store = makeNode(LXMFNode.State(identity: me, endpoint: TransportEndpoint.State()), clock)
        await store.send(.endpoint(.transport(.interfaceConnected(lan, .auto))))
        await store.send(.endpoint(.transport(.received(lan, deliveryAnnounce(of: bob, stampCost: nil)))))
        await store.receive({ if case .endpoint(.delegate(.pathLearned)) = $0 { return true }; return false },
                            timeout: .seconds(5))
        await store.skipReceivedActions(strict: false)
        #expect(store.state.router.knownPaths.contains(dest), "premise: the router knows the LAN path")

        await store.send(.endpoint(.transport(.interfaceDisconnected(lan))))
        await store.skipReceivedActions(strict: false)
        #expect(store.state.endpoint.transport.learned[dest] == nil, "premise: Transport culled it")
        #expect(!store.state.router.knownPaths.contains(dest), "the router forgot the culled path")
    }

    /// (d) at the node: the router's rediscovery drops the route in Transport BEFORE asking for it
    /// (reference `drop_path`, then `request_path` 0.5 s later, LXMRouter.py:3129-3134), so the
    /// hub's answer, a copy of the announce the dropped route came from, is taken as the route and
    /// reaches the router.
    @Test func aRediscoveryDropsTheRouteBeforeAskingAndTheAnswerIsTaken() async {
        let me = Identity(), bob = Identity()
        let dest = LXMessage.deliveryHash(identityHash: bob.hash)
        let raw = deliveryAnnounce(of: bob, stampCost: nil)
        let clock = TestClock()
        let requests = LockIsolated<[Bool]>([])
        let store = makeNode(LXMFNode.State(identity: me, endpoint: TransportEndpoint.State()), clock, requests)
        await store.send(.endpoint(.transport(.interfaceConnected(hub, .tcpClient))))
        await store.send(.endpoint(.transport(.received(hub, raw))))
        await store.receive({ if case .endpoint(.delegate(.pathLearned)) = $0 { return true }; return false },
                            timeout: .seconds(5))
        await store.skipReceivedActions(strict: false)

        await store.send(.router(.delegate(.rediscoverPath(destinationHash: dest))))
        await store.skipReceivedActions(strict: false)
        #expect(requests.value == [false], "one request, made after the route was dropped: \(requests.value)")
        #expect(store.state.endpoint.transport.learned[dest] == nil, "the route was dropped")

        await store.send(.endpoint(.transport(.received(hub, hubAnswer(to: raw)))))
        await store.skipReceivedActions(strict: false)
        #expect(store.state.endpoint.transport.learned[dest]?.interfaceID == hub, "the answer is the route")
        #expect(store.state.router.knownPaths.contains(dest), "and the router heard of it")
    }

    /// The Task 1 review's case. A send to bob, whose peer row is not held, after his LAN route was
    /// culled, waits for his cost (`waitingForPeerCost`). The hub's answer is a copy of the announce
    /// already taken, reported only as `.pathConfirmed`. Reference runs its delivery announce handler
    /// on that copy (it forgot the blobs with the path) and makes the waiting message due at once
    /// (Handlers.py:15-32); here the send is released on the answer, stamped with the cost the
    /// route's announce carries, with no virtual time passing (it used to wait 3 x 7 s), and bob is
    /// not shown as freshly heard (no peer row written).
    @Test func aSendWaitingForItsPeersCostGoesWhenTheHubConfirmsACulledRoute() async throws {
        let me = Identity(), bob = Identity()
        let dest = LXMessage.deliveryHash(identityHash: bob.hash)
        let raw = deliveryAnnounce(of: bob, stampCost: cheapCost)
        let clock = TestClock()
        let first = await nodeThatLostBobsLANPeer(me, bob, clock, announce: raw)
        #expect(first.state.endpoint.transport.learned[dest] == nil, "premise: the LAN route was culled")
        #expect(first.state.endpoint.transport.announceBlobs[dest] != nil, "premise: its blobs are kept")
        // The situation: no peer row held for bob (not loaded, or never written).
        var state = first.state
        state.learnedPeers = [:]
        let store = makeNode(state, clock)

        let m = LXMessage.create(source: me, destinationHash: dest, timestamp: sentAt, title: Data(),
                                 content: Data("hi".utf8))
        await store.send(.sendMessage(message: m, fallbackToPropagation: false))
        await store.skipReceivedActions(strict: false)
        #expect(store.state.waitingForPeerCost[dest] != nil, "premise: the send waits for bob's cost")

        await store.send(.endpoint(.transport(.received(hub, hubAnswer(to: raw)))))
        let handed = LockIsolated<LXMessage?>(nil)
        await store.receive({ action in
            guard case let .router(.send(sent, _)) = action else { return false }
            handed.setValue(sent)
            return true
        }, timeout: .seconds(30))
        let sent = try #require(handed.value, "the waiting send was handed to the router")
        #expect(sent.hash == m.hash)
        #expect(sent.stamp != nil && sent.validateStamp(targetCost: cheapCost), "stamped at the announced cost")
        await store.skipReceivedActions(strict: false)
        #expect(store.state.waitingForPeerCost[dest] == nil)
        #expect(store.state.learnedPeers[dest] == nil, "a copy of an old announce is not bob being heard")

        // The next send to bob is stamped too: the cost the route's announce carries is kept, as
        // reference's handler keeps it (`update_stamp_cost`, Handlers.py:17-18), with no peer row.
        let next = LXMessage.create(source: me, destinationHash: dest, timestamp: sentAt + 1, title: Data(),
                                    content: Data("again".utf8))
        await store.send(.sendMessage(message: next, fallbackToPropagation: false))
        let handedNext = LockIsolated<LXMessage?>(nil)
        await store.receive({ action in
            guard case let .router(.send(sent, _)) = action, sent.hash == next.hash else { return false }
            handedNext.setValue(sent)
            return true
        }, timeout: .seconds(30))
        let secondSent = try #require(handedNext.value, "the next send was handed to the router")
        #expect(secondSent.stamp != nil && secondSent.validateStamp(targetCost: cheapCost),
                "the next send is stamped at the announced cost")
        await store.send(.cancelOutbound(messageHash: m.hash))
        await store.send(.cancelOutbound(messageHash: next.hash))
        await store.skipReceivedActions(strict: false)
    }
}
