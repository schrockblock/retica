import Testing
import Foundation
import CryptoKit
import ComposableArchitecture
@testable import ReTiCATransport
@testable import ReTiCA

// A packet handed over out of band — a push the hub sent while our socket was closed, drained from
// the push inbox by the app — is decrypted with the WHOLE own-ratchet ring, whatever interface it is
// credited to and whatever that interface's deep-scan budget says. The ordinary `.received` path keeps
// its shallow-then-budgeted-deep decrypt (`ratchetShallowDepth`, `ratchetDeepScanBudgets`): that bound
// exists against floods on a live socket, and a push carries at most eight packets gated by APNs.
//
// Seen on a device (2026-11-17 19:40 EST): the app woke on a push before its hub socket was up, the
// packet was encrypted to a day-old ratchet of ours, and the inject ran on an unregistered interface,
// which gets no deep scan — so the packet the extension had already proved was dropped unreported.

private let i0 = InterfaceID("i0")
private let push = InterfaceID("push")
private let start = Date(timeIntervalSince1970: 1_700_000_000)

private enum Logged: Equatable, Sendable {
    case received(Data)
    case undecryptable(packetHash: Data, interfaceID: InterfaceID)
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
            case let .received(_, plaintext, _, _): entry = .received(plaintext)
            case let .undecryptable(_, packetHash, interfaceID): entry = .undecryptable(packetHash: packetHash, interfaceID: interfaceID)
            default: entry = .other
            }
            log.withValue { $0.append(entry) }
            return .none
        }
        Transport()
    }
}

/// A store with our destination registered, `i0` connected and `push` never connected.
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

private func newRatchetPrivate() -> Data { Curve25519.KeyAgreement.PrivateKey().rawRepresentation }

/// A DATA packet to `dest` encrypted to `ratchetPublic`, or to its identity key when nil.
private func dataPacket(to dest: Destination, _ plaintext: Data, ratchetPublic: Data?) -> Data {
    let recipient = Identity(publicKey: dest.identity!.publicKey)!
    return try! Packet(headerType: .header1, packetType: .data, transportType: .broadcast,
                       destinationType: .single, context: .none, contextFlag: false, hops: 0,
                       destinationHash: dest.hash, transportId: nil,
                       payload: recipient.encrypt(plaintext, ratchet: ratchetPublic)).packed()
}

private func delivered(_ log: DelegateLog) -> [Data] {
    log.value.compactMap { if case let .received(p) = $0 { return p }; return nil }
}

private func undecryptable(_ log: DelegateLog) -> [(Data, InterfaceID)] {
    log.value.compactMap { if case let .undecryptable(h, i) = $0 { return (h, i) }; return nil }
}

@Suite @MainActor struct PushedPacketDecryptTests {
    /// The device case: the same packet, to our 101st ratchet, arriving on an interface that was never
    /// connected. Over the socket path it is dropped (no deep scan without a registered interface);
    /// handed over as pushed, it decrypts.
    @Test func aPushedPacketToAnOldRatchetDecryptsOnAnUnregisteredInterface() async throws {
        let dest = ownDestination()
        let log = DelegateLog([])
        let store = await makeStore(dest, log)
        let ring = (0..<512).map { _ in newRatchetPrivate() }
        await store.send(.enableRatchets(destinationHash: dest.hash, ring: ring))
        let old = Identity.ratchetPublicKey(privateKey: ring[100])
        await store.send(.received(push, dataPacket(to: dest, Data("over the socket".utf8), ratchetPublic: old)))
        await store.send(.receivedPushed(push, dataPacket(to: dest, Data("pushed".utf8), ratchetPublic: old)))
        await store.skipReceivedActions(strict: false)
        #expect(delivered(log) == [Data("pushed".utf8)])
    }

    /// A pushed packet no key of ours opens is reported, so the host can stop keeping it; the socket
    /// path stays silent about such packets, as before (it sees junk by the thousand).
    @Test func aPushedPacketNoKeyOpensIsReportedUndecryptable() async throws {
        let dest = ownDestination()
        let log = DelegateLog([])
        let store = await makeStore(dest, log)
        await store.send(.enableRatchets(destinationHash: dest.hash, ring: [newRatchetPrivate()]))
        let foreign = Identity.ratchetPublicKey(privateKey: newRatchetPrivate())
        let junkPushed = dataPacket(to: dest, Data("junk 1".utf8), ratchetPublic: foreign)
        let junkSocket = dataPacket(to: dest, Data("junk 2".utf8), ratchetPublic: foreign)
        await store.send(.receivedPushed(push, junkPushed))
        await store.send(.received(i0, junkSocket))
        await store.skipReceivedActions(strict: false)
        #expect(delivered(log).isEmpty)
        let reports = undecryptable(log)
        #expect(reports.count == 1)
        #expect(reports.first?.0 == Packet(raw: junkPushed)!.packetHash)
        #expect(reports.first?.1 == push)
    }

    /// Pushed packets spend none of the receiving interface's deep-scan tokens: after eight of them to
    /// an old ratchet on `i0`, a socket packet to the same ratchet still finds a token.
    @Test func pushedPacketsLeaveTheDeepScanBudgetAlone() async throws {
        let dest = ownDestination()
        let log = DelegateLog([])
        let store = await makeStore(dest, log)
        let ring = (0..<512).map { _ in newRatchetPrivate() }
        await store.send(.enableRatchets(destinationHash: dest.hash, ring: ring))
        let old = Identity.ratchetPublicKey(privateKey: ring[100])
        for n in 0..<Transport.ratchetDeepScanBurst {
            await store.send(.receivedPushed(i0, dataPacket(to: dest, Data("pushed \(n)".utf8), ratchetPublic: old)))
        }
        await store.send(.received(i0, dataPacket(to: dest, Data("socket".utf8), ratchetPublic: old)))
        await store.skipReceivedActions(strict: false)
        #expect(delivered(log).last == Data("socket".utf8))
        #expect(delivered(log).count == Transport.ratchetDeepScanBurst + 1)
    }
}
