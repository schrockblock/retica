import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCATransport
@testable import ReTiCA

// The push hub pushes DATA and LINKREQUEST packets for a sleeping phone's delivery destination
// (ReTiCAPush `docs/server-contract.md` §2). Only the DATA is of use when the app drains its inbox:
// a LINK REQUEST is minutes old by then, its initiator gave up on it after its establishment
// timeout (15 s on TCP) and fell back to the propagation node. Accepting it would sign and send an
// LRPROOF nobody waits for and hold a half-open responder link for its establishment timeout, and
// would do so again on every drain, since link requests are deliberately not deduplicated by
// packet hash. So a pushed packet that is not DATA is not acted on, and is reported so the host can
// drop it from its inbox.

private let i0 = InterfaceID("i0")
private let push = InterfaceID("push")
private let start = Date(timeIntervalSince1970: 1_700_000_000)

private enum Logged: Equatable, Sendable {
    case linkRequest(Data)
    case transmit(InterfaceID)
    case ignored(packetHash: Data, interfaceID: InterfaceID)
    case other
}

private typealias DelegateLog = LockIsolated<[Logged]>

private struct ObservedTransport: Reducer {
    typealias State = Transport.State
    typealias Action = Transport.Action
    let log: DelegateLog

    var body: some Reducer<State, Action> {
        Reduce<State, Action> { _, action in
            guard case let .delegate(d) = action else { return .none }
            let entry: Logged
            switch d {
            case let .linkRequest(destinationHash, _, _): entry = .linkRequest(destinationHash)
            case let .transmit(id, _): entry = .transmit(id)
            case let .pushedPacketIgnored(packetHash, interfaceID): entry = .ignored(packetHash: packetHash, interfaceID: interfaceID)
            default: entry = .other
            }
            log.withValue { $0.append(entry) }
            return .none
        }
        Transport()
    }
}

@MainActor
private func makeStore(_ dest: Destination, _ log: DelegateLog) async -> TestStoreOf<Transport> {
    let store = TestStore(initialState: Transport.State()) { ObservedTransport(log: log) } withDependencies: {
        $0.continuousClock = ImmediateClock()
        $0.transportDate = .constant(start)
    }
    store.exhaustivity = .off
    await store.send(.interfaceConnected(i0, .default))
    await store.send(.registerLocalDestination(dest))
    return store
}

private func ownDestination() -> Destination {
    Destination(kind: .single, direction: .in, appName: "retica", aspects: ["pushed"], identity: Identity())!
}

/// A LINKREQUEST to `dest`: 64 bytes of initiator keys, as `Link` sends with no stamp.
private func linkRequest(to dest: Destination) -> Data {
    try! Packet(headerType: .header1, packetType: .linkRequest, transportType: .broadcast,
                destinationType: .single, context: .none, contextFlag: false, hops: 0,
                destinationHash: dest.hash, transportId: nil,
                payload: Data((0..<64).map { UInt8($0) })).packed()
}

@Suite @MainActor struct PushedLinkRequestTransportTests {
    /// The socket path still hands a link request up; the pushed one is reported and nothing else
    /// happens: no hand-up to the link plane, nothing transmitted.
    @Test func aPushedLinkRequestIsReportedAndNotHandedUp() async throws {
        let dest = ownDestination()
        let log = DelegateLog([])
        let store = await makeStore(dest, log)
        let request = linkRequest(to: dest)

        await store.send(.receivedPushed(push, request))
        await store.skipReceivedActions(strict: false)
        #expect(log.value == [.ignored(packetHash: Packet(raw: request)!.packetHash, interfaceID: push)])

        // The same request over the socket is an ordinary link request.
        await store.send(.received(i0, request))
        await store.skipReceivedActions(strict: false)
        #expect(log.value.last == .linkRequest(dest.hash))
    }

    /// The host drains its inbox again on every foreground, so a replay is reported every time, on
    /// the interface it was credited to.
    @Test func aPushedLinkRequestIsReportedEveryTimeItIsReplayed() async throws {
        let dest = ownDestination()
        let log = DelegateLog([])
        let store = await makeStore(dest, log)
        let request = linkRequest(to: dest)
        let hash = Packet(raw: request)!.packetHash

        await store.send(.receivedPushed(i0, request))
        await store.send(.receivedPushed(i0, request))
        await store.skipReceivedActions(strict: false)
        #expect(log.value == [.ignored(packetHash: hash, interfaceID: i0), .ignored(packetHash: hash, interfaceID: i0)])
    }
}
