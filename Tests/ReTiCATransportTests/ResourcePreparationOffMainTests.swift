import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCATransport
@testable import ReTiCA

// An outbound Resource is prepared away from the reducer (`ResourcePreparer`), and the reducer is
// handed the finished value (`ResourceTransfer.Action.prepared`).
//
// Before, `LinkSession` built the whole sender inside the action that asked for the send: bzip2 over
// the payload, the encryption, the part split and the hashes, on the main thread (a propagation
// node's main thread spent 15 percent of a ten-second sample there). Now the send hosts a sender that
// is still to be prepared, the work runs on another thread and the advertisement follows it. That
// opens a gap that did not exist: between "send this" and the advertisement leaving, anything can
// happen. These scenarios are about that gap, and about the change costing nothing on the wire.
//
// What a person sees, and what every scenario asserts: what they send arrives once and whole and
// they are told; what they cancel stops; what cannot be delivered fails the way it used to.
//
// SCENARIO MATRIX (a row on each side of every boundary; the test that holds the cell)
//
//  size          one packet                 a request or response at the link's MDU, and `.send`: no
//                                           preparation at all (`whatFitsInOnePacketIsNotPrepared`)
//                one Resource               `askingToSendPreparesNothingInTheReducer` (20,000 B)
//                split (two segments)       the same test (MAX_EFFICIENT_SIZE + 20,000 B), the cost
//                                           guard (a plain split in the main run; a request, a
//                                           response and incompressible data in the comprehensive
//                                           run), `aSplitSend…` (three scenarios)
//                a plain Resource has no one-packet side: `sendResource` always makes a Resource,
//                and a 1 B one is prepared the same way (none)
//  compressible  yes / no                   the cost guard runs both (the flag, the sizes and the
//                                           packet sequence equal the in-place run's)
//  kind          plain / request / response `askingToSend…`, the cost guard, `theLinkClosing…`
//  the gap       no gap (in place)          every older Resource test, and the in-place half of each
//                                           comparison here
//                held, then released        the cost guard; `aHeldSendWritesNothingAndItsTimersStart…`
//                the link closes            `theLinkClosing…` (by us, by the peer; three kinds),
//                                           `aSplitSendWhoseLinkClosesBetweenSegments…`
//                the send is cancelled      `cancellingASendStillBeingPrepared…` (one segment, the
//                                           first of a split), `aSplitSendCancelledBetweenSegments…`
//                                           a request or a response cannot be cancelled by its owner
//                                           (`cancelResource` skips them): none
//                another send is asked for  `sendsOnOneLinkArePreparedOneAtATime…`, and its live twin
//                a timer runs out           the requester's timeout while the response is prepared
//                                           (`aResponseStillBeingPrepared…`); the request's own
//                                           deadline and the advertisement watchdog start at the
//                                           advertisement (`aHeldRequestsDeadline…`, `aHeldSend…`)
//                a packet for it arrives    `anUnpreparedSenderTakesNoPacket`
//                a stray or second result   `aResultNobodyIsWaitingForIsIgnored`,
//                                           `aSecondAdvertiseWhilePreparingStartsNothing`
//  where it runs live (another thread)      `liveThePreparationIsNotPartOfTheAction`, the live twins;
//                                           which thread it is cannot be asserted in a test process
//                                           (see that test) and is checked by the Release bench
//                test default (in place)    every other suite, unchanged
//  role          sender                     all of the above
//                receiver                   not changed by this work: the receiver's completion
//                                           (decrypt, decompress, hash) still runs in the reducer.
//                                           It is measured at 2 to 15 ms per megabyte against the
//                                           sender's 55 to 125. The cost guard pins that it still
//                                           delivers once and whole (none beyond that)
//  level         ResourceTransfer           the three unit scenarios at the end
//                LinkSession                everything else here
//                LXMFNode                   `LXMFNodeTransferEndToEndTests`: a delivery cancelled, and
//                                           a link lost, while its Resource is prepared
//                world                      none: a world runs the test default, which prepares in
//                                           place, so no world scenario has a gap of any width
//
// What these do not model: a real radio or TCP link (packets are carried between two reducers in
// memory, in order, without loss), and how long a preparation takes. The held preparer makes the gap
// as wide as the scenario says, which no real thread would.
//
// Known issue, recorded below (`aSplitSendCancelledBetweenSegmentsLeavesTheReceiverUntold`): a cancel
// that lands while the NEXT segment of a split send is being prepared has no transfer on the wire to
// cancel, so the receiver keeps the segments it has until the link closes and is not told.

private let gapKey = Data(repeating: 0x09, count: 64)
private let gapLinkID = Data(repeating: 0xD4, count: 16)
private let answeredRequestID = Data(repeating: 0x55, count: 16)

/// What kind of Resource a scenario sends.
enum OffMainKind: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case plain, request, response
    var testDescription: String { rawValue }
}

/// One exchange of the cost guard.
struct OffMainShape: Sendable, CustomTestStringConvertible {
    var kind: OffMainKind
    var size: Int
    var compressible: Bool
    var segments: Int
    var testDescription: String {
        "\(kind.rawValue) \(size) B \(compressible ? "text" : "noise"), \(segments) segment(s)"
    }

    /// The main run's: every kind on each side of "compressible", and one split.
    static let everyday: [OffMainShape] = OffMainKind.allCases.flatMap { kind in
        [OffMainShape(kind: kind, size: 40_000, compressible: true, segments: 1),
         OffMainShape(kind: kind, size: 60_000, compressible: false, segments: 1)]
    } + [OffMainShape(kind: .plain, size: 1_200_000, compressible: true, segments: 2)]

    /// The comprehensive run's: the other splits, about two seconds each.
    static let large: [OffMainShape] = [
        OffMainShape(kind: .request, size: 1_200_000, compressible: true, segments: 2),
        OffMainShape(kind: .response, size: 1_200_000, compressible: true, segments: 2),
        // A split request and a split response of noise are carried end to end by
        // `LinkSessionSplitRequestResponseTests` (in place); here the plain one stands for the three.
        OffMainShape(kind: .plain, size: LinkSession.maxEfficientSize + 5_000, compressible: false, segments: 2),
    ]
}

/// What the link's owner is told (every delegate event but the packets).
private enum Told: Equatable, Sendable {
    case started(Data)
    case progress(hash: Data, role: ResourceTransfer.Role, done: Int, total: Int, segment: Int, segments: Int)
    case concluded(Data)
    case failed(Data, rejected: Bool)
    case received(Data)
    case requestSent(Data)
    case requestReceived(id: Data, data: Data)
    case responseReceived(id: Data, data: Data)
    case requestFailed(Data)
    case closed(LinkSession.CloseReason)

    var isProgress: Bool { if case .progress = self { true } else { false } }
    var isFailure: Bool {
        switch self {
        case .failed, .requestFailed: true
        default: false
        }
    }
}

/// Random bytes, so bzip2 cannot shrink them.
private func noise(_ count: Int, seed: UInt8) -> Data {
    var out = Data(capacity: count)
    var i: UInt32 = 0
    while out.count < count {
        let h = Crypto.fullHash(Data([seed]) + withUnsafeBytes(of: i) { Data($0) })
        out.append(h.prefix(count - out.count))
        i &+= 1
    }
    return out
}

/// Four letters at random: bzip2 brings it to about a quarter.
private func text(_ count: Int, seed: UInt8) -> Data {
    let letters = Array("acgt".utf8)
    return Data(noise(count, seed: seed).map { letters[Int($0 & 0x03)] })
}

/// The same bytes on every run, so two runs of one scenario make the same hashes.
private func seededRandom(_ seed: UInt8) -> RandomBytesGenerator {
    let calls = LockIsolated<UInt8>(0)
    return RandomBytesGenerator { count in
        let call = calls.withValue { n -> UInt8 in n &+= 1; return n }
        return noise(count, seed: seed &* 31 &+ call)
    }
}

/// One end of a link: a `LinkSession` whose packets and delegate events are recorded.
@MainActor
private final class Peer {
    let store: StoreOf<LinkSession>
    /// Written and not yet carried to the other end.
    let out = LockIsolated<[Data]>([])
    /// Everything this end ever wrote.
    let wire = LockIsolated<[Data]>([])
    let told = LockIsolated<[Told]>([])

    init(_ role: LinkSession.Role, clock: TestClock<Duration>, preparer: ResourcePreparer = .inPlace,
         seed: UInt8 = 1) {
        var s: LinkSession.State = role == .initiator
            ? LinkSession.State(initiatorTo: Identity(), destinationHash: Data(repeating: 0x02, count: 16),
                                interfaceID: InterfaceID("i"))
            : LinkSession.State(responderFor: Identity(), destinationHash: Data(repeating: 0x02, count: 16),
                                interfaceID: InterfaceID("i"))
        s.status = .active
        s.sessionKey = gapKey
        s.linkID = gapLinkID
        s.rtt = 0.01
        let (out, wire, told) = (out, wire, told)
        store = Store(initialState: s) {
            Reduce<LinkSession.State, LinkSession.Action> { _, action in
                guard case let .delegate(d) = action else { return .none }
                if case let .transmit(_, raw) = d {
                    out.withValue { $0.append(raw) }
                    wire.withValue { $0.append(raw) }
                }
                let event: Told? = switch d {
                case let .resourceStarted(hash): .started(hash)
                case let .resourceProgress(hash, role, done, total, segment, segments):
                    .progress(hash: hash, role: role, done: done, total: total, segment: segment, segments: segments)
                case let .resourceConcluded(hash): .concluded(hash)
                case let .resourceFailed(hash, rejected): .failed(hash, rejected: rejected)
                case let .resourceReceived(data): .received(data)
                case let .requestSent(id, _): .requestSent(id)
                case let .requestReceived(id, _, data): .requestReceived(id: id, data: data)
                case let .responseReceived(id, data): .responseReceived(id: id, data: data)
                case let .requestFailed(id): .requestFailed(id)
                case let .closed(reason): .closed(reason)
                default: nil
                }
                if let event { told.withValue { $0.append(event) } }
                return .none
            }
            LinkSession()
        } withDependencies: {
            $0.date = .constant(Date(timeIntervalSince1970: 1_700_000_000))
            $0.continuousClock = clock
            $0.uuid = .incrementing
            $0.randomBytes = seededRandom(seed)
            $0.resourcePreparer = preparer
        }
    }

    func take() -> [Data] { out.withValue { let o = $0; $0 = []; return o } }

    var state: LinkSession.State { store.state }
    var received: [Data] { told.value.compactMap { if case let .received(data) = $0 { data } else { nil } } }
    var requestsReceived: [(id: Data, data: Data)] {
        told.value.compactMap { if case let .requestReceived(id, data) = $0 { (id, data) } else { nil } }
    }
    var responsesReceived: [Data] {
        told.value.compactMap { if case let .responseReceived(_, data) = $0 { data } else { nil } }
    }
    var concluded: [Data] { told.value.compactMap { if case let .concluded(hash) = $0 { hash } else { nil } } }
    var failures: [Told] { told.value.filter(\.isFailure) }
    var started: [Data] { told.value.compactMap { if case let .started(hash) = $0 { hash } else { nil } } }
}

/// Carry every packet each end writes to the other until neither writes. When the wire is quiet,
/// `whenQuiet` may do one more thing (end a held preparation) and say so; the carrying goes on.
@MainActor
private func carry(_ a: Peer, _ b: Peer, whenQuiet: () -> Bool = { false }) async {
    for _ in 0..<1_000_000 {
        await Task.megaYield()
        let fromA = a.take(), fromB = b.take()
        if fromA.isEmpty, fromB.isEmpty {
            await Task.megaYield()
            guard a.out.value.isEmpty, b.out.value.isEmpty else { continue }
            if whenQuiet() { continue }
            return
        }
        for raw in fromA { b.store.send(.received(raw)) }
        for raw in fromB { a.store.send(.received(raw)) }
    }
}

/// Wait in real time, at most `limit`, for something another thread is doing. Only the live
/// scenarios use it: they are about a real thread, and no outcome depends on how long it took.
@MainActor
private func eventually(within limit: Duration = .seconds(60), _ done: () -> Bool) async -> Bool {
    let start = ContinuousClock.now
    while !done() {
        if ContinuousClock.now - start > limit { return false }
        try? await Task.sleep(for: .milliseconds(1))
    }
    return true
}

/// `carry` for live ends: the wire going quiet does not mean the exchange is over, a thread may
/// still be preparing. Carries until `done`, at most a minute of real time.
@MainActor
private func carryLive(_ a: Peer, _ b: Peer, until done: () -> Bool) async -> Bool {
    await eventually {
        for raw in a.take() { b.store.send(.received(raw)) }
        for raw in b.take() { a.store.send(.received(raw)) }
        return done() && a.out.value.isEmpty && b.out.value.isEmpty
    }
}

private func contexts(_ packets: [Data]) -> [PacketContext] {
    packets.compactMap { Packet(raw: $0)?.context }
}

/// The advertisements `packets` carry, decrypted.
private func advertisements(_ packets: [Data]) -> [ResourceAdvertisement] {
    packets.compactMap { raw in
        guard let p = Packet(raw: raw), p.context == .resourceAdvertisement,
              let plain = Link.decrypt(p.payload, sessionKey: gapKey) else { return nil }
        return ResourceAdvertisement.unpack(plain)
    }
}

private func linkPacket(_ context: PacketContext, _ plain: Data) -> Data {
    let p = Packet(headerType: .header1, packetType: .data, transportType: .broadcast,
                   destinationType: .link, context: context, contextFlag: false, hops: 0,
                   destinationHash: gapLinkID, transportId: nil,
                   payload: Link.encrypt(plain, sessionKey: gapKey))
    return try! p.packed()
}

/// A request too large for one packet, and nothing more.
private let questionOverOnePacket = MsgPack.encode(.bin(noise(600, seed: 13)))

private func sendAction(_ kind: OffMainKind, _ bytes: Data) -> LinkSession.Action {
    switch kind {
    case .plain: .sendResource(bytes)
    case .request: .sendRequest(path: "/put", data: MsgPack.encode(.bin(bytes)))
    case .response: .sendResponse(requestID: answeredRequestID, data: MsgPack.encode(.bin(bytes)))
    }
}

/// What one step of virtual time brought: the packets an end wrote and what its owner was told.
private struct Moment: Equatable {
    var step: Int
    var packets: [PacketContext]
    var told: [Told]
}

/// Step virtual time a quarter second at a time and note what `peer` writes and says at each step.
@MainActor
private func watch(_ peer: Peer, _ clock: TestClock<Duration>, steps: Int) async -> [Moment] {
    var moments: [Moment] = []
    var wrote = peer.wire.value.count, said = peer.told.value.count
    for step in 1...steps {
        await clock.advance(by: .milliseconds(250))
        await Task.megaYield()
        let wire = peer.wire.value, told = peer.told.value
        if wire.count > wrote || told.count > said {
            moments.append(Moment(step: step, packets: contexts(Array(wire[wrote...])), told: Array(told[said...])))
            (wrote, said) = (wire.count, told.count)
        }
    }
    return moments
}

/// What the cost guard compares between an exchange prepared in place and one prepared in a gap.
private struct Exchange {
    var sent: Data
    var arrived: [Data]
    var toldA: [Told]
    var toldB: [Told]
    var wroteA: [PacketContext]
    var wroteB: [PacketContext]
    /// With the hashmap blanked: the encryption's IV is random, so the parts differ from run to run.
    var advertisements: [ResourceAdvertisement]
    var prepared: Int
    var leftOver: Int
}

private enum Preparing {
    case inPlace
    case held(PreparationGate)
    case live
}

/// One whole exchange between two ends: `a` sends (or, for a response, asks and `b` answers).
@MainActor
private func exchange(_ shape: OffMainShape, _ preparing: Preparing) async -> Exchange {
    let clock = TestClock<Duration>()
    let preparer: ResourcePreparer
    let release: () -> Bool
    let live: Bool
    switch preparing {
    case .inPlace: (preparer, release, live) = (.inPlace, { false }, false)
    case let .held(gate): (preparer, release, live) = (gate.preparer, { gate.release() }, false)
    case .live: (preparer, release, live) = (.liveValue, { false }, true)
    }
    let a = Peer(.initiator, clock: clock, preparer: preparer, seed: 1)
    let b = Peer(.responder, clock: clock, preparer: preparer, seed: 2)
    let payload = shape.compressible ? text(shape.size, seed: 11) : noise(shape.size, seed: 12)
    let value = MsgPack.encode(.bin(payload))
    let counter = ResourcePreparation.Counter()
    let arrived: [Data] = await ResourcePreparation.$counter.withValue(counter) {
        switch shape.kind {
        case .plain:
            a.store.send(.sendResource(payload))
            if live { _ = await carryLive(a, b) { !a.concluded.isEmpty } } else { await carry(a, b, whenQuiet: release) }
            return b.received
        case .request:
            a.store.send(.sendRequest(path: "/put", data: value))
            if live { _ = await carryLive(a, b) { !b.requestsReceived.isEmpty } } else { await carry(a, b, whenQuiet: release) }
            return b.requestsReceived.map(\.data)
        case .response:
            // The request is itself a (small) Resource, so its id is the hash of what it says. A
            // request that fits in one packet is named by the hash of its ENCRYPTED packet, which
            // differs from run to run, and with it the size a compressible response shrinks to.
            // (A response to a one-packet request, prepared in a gap, has its own scenario below.)
            a.store.send(.sendRequest(path: "/get", data: questionOverOnePacket))
            if live { _ = await carryLive(a, b) { !b.requestsReceived.isEmpty } } else { await carry(a, b, whenQuiet: release) }
            if let rid = b.requestsReceived.first?.id {
                b.store.send(.sendResponse(requestID: rid, data: value))
            }
            if live { _ = await carryLive(a, b) { !a.responsesReceived.isEmpty } } else { await carry(a, b, whenQuiet: release) }
            return a.responsesReceived
        }
    }
    return Exchange(
        sent: shape.kind == .plain ? payload : value, arrived: arrived,
        toldA: a.told.value, toldB: b.told.value,
        wroteA: contexts(a.wire.value), wroteB: contexts(b.wire.value),
        advertisements: advertisements(a.wire.value + b.wire.value).map { var adv = $0; adv.hashmap = Data(); return adv },
        prepared: counter.count,
        leftOver: a.state.transfers.count + b.state.transfers.count + a.state.incomingSegments.count
            + b.state.incomingSegments.count + a.state.segmentedReplies.count + b.state.segmentedReplies.count
            + (a.state.segmentedSend == nil ? 0 : 1))
}

/// A link closed while `a` has a Resource still to be advertised (in place: just advertised).
private struct ClosedMidway {
    var peer: Peer
    var transferID: UUID?
}

@MainActor
private func closing(_ kind: OffMainKind, byPeer: Bool, gate: PreparationGate?) async -> ClosedMidway {
    let clock = TestClock<Duration>()
    let a = Peer(.initiator, clock: clock, preparer: gate?.preparer ?? .inPlace, seed: 1)
    let b = Peer(.responder, clock: clock, seed: 2)
    a.store.send(sendAction(kind, noise(20_000, seed: 41)))
    let id = a.state.transfers.first?.id
    _ = a.take()                                    // an advertisement the peer never gets
    if byPeer {
        b.store.send(.close)
        await carry(a, b)
    } else {
        a.store.send(.close)
        await Task.megaYield()
    }
    return ClosedMidway(peer: a, transferID: id)
}

/// A split send whose first segment has arrived and whose second is held at the gate.
private struct SplitAtSegmentTwo {
    var a: Peer
    var b: Peer
    var gate: PreparationGate
    var data: Data
    var originalHash: Data
}

@MainActor
private func splitHeldAtSegmentTwo() async -> SplitAtSegmentTwo? {
    let clock = TestClock<Duration>()
    let gate = PreparationGate()
    let a = Peer(.initiator, clock: clock, preparer: gate.preparer, seed: 1)
    let b = Peer(.responder, clock: clock, seed: 2)
    let data = text(1_200_000, seed: 51)
    a.store.send(.sendResource(data))
    guard let originalHash = a.started.first else { Issue.record("the send was not started"); return nil }
    #expect(gate.started.map(\.segmentIndex) == [1], "only the first segment is asked for")
    gate.release()
    await carry(a, b)
    // The first segment is proven, and only now is the second asked for.
    #expect(gate.started.map(\.segmentIndex) == [1, 2])
    #expect(gate.started.last?.originalHash == originalHash)
    #expect(gate.waiting == 1)
    #expect(advertisements(a.wire.value).map(\.segmentIndex) == [1], "the second is not advertised yet")
    #expect(b.state.incomingSegments.count == 1 && b.received.isEmpty, "the receiver holds the first")
    #expect(a.state.transfers.count == 1 && a.state.transfers.allSatisfy(\.isPreparing))
    return SplitAtSegmentTwo(a: a, b: b, gate: gate, data: data, originalHash: originalHash)
}

@Suite @MainActor struct ResourcePreparationOffMainTests {

    // MARK: The regression: nothing is prepared in the reducer

    /// The action that asks for the send returns without preparing anything: no bzip2, no
    /// encryption, no hashing of parts ran inside it, nothing is on the wire, and the owner is told
    /// what it was told before. The work is asked of the preparer once, and when that ends the one
    /// advertisement leaves. Without the fix the preparation is counted inside the `store.send`.
    @Test(arguments: OffMainKind.allCases, [20_000, LinkSession.maxEfficientSize + 20_000])
    func askingToSendPreparesNothingInTheReducer(_ kind: OffMainKind, _ size: Int) {
        let gate = PreparationGate()
        let peer = Peer(.initiator, clock: TestClock(), preparer: gate.preparer)
        let counter = ResourcePreparation.Counter()
        ResourcePreparation.$counter.withValue(counter) {
            _ = peer.store.send(sendAction(kind, noise(size, seed: 7)))
        }
        #expect(counter.count == 0, "nothing was prepared inside the action")
        #expect(gate.started.count == 1, "the preparer was asked, once")
        #expect(peer.wire.value.isEmpty, "nothing is written before the Resource is prepared")
        let transfers = peer.state.transfers
        #expect(transfers.count == 1)
        #expect(transfers.allSatisfy {
            $0.preparation != nil && $0.isPreparing && $0.advertisement == nil && $0.status == .idle
                && $0.parts.isEmpty
        })
        switch kind {
        case .plain: #expect(peer.told.value == transfers.map { .started($0.resourceHash) })
        case .request:
            #expect(peer.told.value.count == 1)
            #expect(peer.told.value == peer.state.pendingRequests.map { .requestSent($0) })
        case .response: #expect(peer.told.value.isEmpty)
        }

        ResourcePreparation.$counter.withValue(counter) { _ = gate.release() }
        #expect(counter.count == 1, "one preparation for the one segment")
        #expect(gate.started.count == 1 && gate.waiting == 0)
        let ads = advertisements(peer.wire.value)
        #expect(peer.wire.value.count == 1 && ads.count == 1, "the advertisement, and nothing else")
        let split = size > LinkSession.maxEfficientSize
        #expect(ads.allSatisfy {
            $0.isRequest == (kind == .request) && $0.isResponse == (kind == .response)
                && $0.isSplit == split && $0.segmentIndex == 1 && $0.totalSegments == (split ? 2 : 1)
                && $0.isEncrypted && !$0.isCompressed
        })
        #expect(peer.state.transfers.allSatisfy { $0.preparation == nil && !$0.isPreparing && $0.status == .advertised })
    }

    /// Live, the preparation is not part of the action: none of it has run when the action
    /// returns, it runs once in the effect's own task, and the advertisement still leaves.
    ///
    /// Which THREAD ran it is not asserted here. A `TestStore` anywhere in the test process turns
    /// on the main serial executor (`uncheckedUseMainSerialExecutor`), which sends every job,
    /// `@concurrent` ones included, to the main thread, and tests run in parallel in one process.
    /// The thread is checked where no test hook exists: the lane's Release bench binds the same
    /// counter around a live `LinkSession` and reports `onMainThread`.
    @Test func liveThePreparationIsNotPartOfTheAction() async {
        let peer = Peer(.initiator, clock: TestClock(), preparer: .liveValue)
        let counter = ResourcePreparation.Counter()
        ResourcePreparation.$counter.withValue(counter) {
            _ = peer.store.send(.sendResource(noise(200_000, seed: 8)))
        }
        #expect(counter.count == 0, "nothing was prepared inside the action")
        #expect(peer.wire.value.isEmpty)
        let advertised = await eventually { !peer.wire.value.isEmpty }
        #expect(advertised, "the advertisement leaves once the other thread is done")
        #expect(counter.count == 1, "prepared once, after the action returned")
        #expect(advertisements(peer.wire.value).map(\.dataSize) == [200_000])
    }

    /// The other side of the size boundary: what fits in one packet is not a Resource and is never
    /// prepared. A response whose `[id, value]` packs to exactly the link's MDU goes at once in one
    /// packet, and one byte over it is a Resource for the preparer.
    @Test func whatFitsInOnePacketIsNotPrepared() {
        // [bin8(16) id, bin16(n)] = 1 + 18 + 3 + n.
        let fits = MsgPack.encode(.bin(noise(LinkSession.requestMDU - 22, seed: 9)))
        let over = MsgPack.encode(.bin(noise(LinkSession.requestMDU - 21, seed: 9)))
        #expect(MsgPack.encode(.array([.bin(answeredRequestID), MsgPack.decodeValue(fits)!])).count == LinkSession.requestMDU)

        let small: [(LinkSession.Action, PacketContext)] = [
            (.sendResponse(requestID: answeredRequestID, data: fits), .response),
            (.sendRequest(path: "/get", data: MsgPack.encode(.null)), .request),
            (.send(Data("hello".utf8)), .none),
        ]
        for (action, context) in small {
            let gate = PreparationGate()
            let peer = Peer(.initiator, clock: TestClock(), preparer: gate.preparer)
            let counter = ResourcePreparation.Counter()
            ResourcePreparation.$counter.withValue(counter) { _ = peer.store.send(action) }
            #expect(contexts(peer.wire.value) == [context], "it left at once, in one packet")
            #expect(counter.count == 0 && gate.started.isEmpty && peer.state.transfers.isEmpty)
        }

        let gate = PreparationGate()
        let peer = Peer(.initiator, clock: TestClock(), preparer: gate.preparer)
        peer.store.send(.sendResponse(requestID: answeredRequestID, data: over))
        #expect(peer.wire.value.isEmpty && gate.started.count == 1 && peer.state.transfers.count == 1)
    }

    // MARK: The guard: what the fix costs

    /// Preparing in a gap costs nothing a peer or a person can see. The same exchange is run
    /// prepared in place and prepared at a gate that opens only when the wire is quiet: the data
    /// arrives once and whole both times, both ends are told the same things in the same order, both
    /// write the same sequence of packets (no extra packet, no extra transfer), the advertisements
    /// say the same, and each segment is prepared exactly once. No virtual time passes in either.
    @Test(arguments: OffMainShape.everyday)
    func preparingInAGapChangesNothingOnTheWire(_ shape: OffMainShape) async {
        await comparePreparedInPlaceAndInAGap(shape)
    }

    /// The same guard over the larger splits (a request, a response, and incompressible data).
    @Test(.comprehensive, .tags(.comprehensive), arguments: OffMainShape.large)
    func preparingALargeSplitInAGapChangesNothingOnTheWire(_ shape: OffMainShape) async {
        await comparePreparedInPlaceAndInAGap(shape)
    }

    private func comparePreparedInPlaceAndInAGap(_ shape: OffMainShape) async {
        let before = await exchange(shape, .inPlace)
        let gate = PreparationGate()
        let after = await exchange(shape, .held(gate))

        #expect(before.arrived == [before.sent], "in place: once and whole")
        #expect(after.arrived == [after.sent], "in a gap: once and whole")
        #expect(after.toldA == before.toldA)
        #expect(after.toldB == before.toldB)
        #expect(after.wroteA == before.wroteA)
        #expect(after.wroteB == before.wroteB)
        #expect(after.advertisements == before.advertisements)
        // The response's exchange has one more Resource: the request it answers.
        let resources = shape.segments + (shape.kind == .response ? 1 : 0)
        let ads = before.advertisements.filter { $0.isResponse == (shape.kind == .response) }
        #expect(before.advertisements.count == resources && ads.count == shape.segments)
        #expect(ads.allSatisfy { $0.isCompressed == shape.compressible })
        #expect(ads.allSatisfy { $0.isRequest == (shape.kind == .request) && $0.isSplit == (shape.segments > 1) })
        #expect(before.prepared == resources && after.prepared == resources, "one preparation per segment")
        #expect(gate.started.count == resources && gate.waiting == 0 && gate.cancelled == 0)
        #expect(!before.toldA.contains(where: \.isFailure) && !after.toldA.contains(where: \.isFailure))
        #expect(!before.toldB.contains(where: \.isFailure) && !after.toldB.contains(where: \.isFailure))
        #expect(before.leftOver == 0 && after.leftOver == 0, "no transfer or segment is left at either end")
    }

    /// The same, live: prepared on another thread, the exchange ends as the in-place one does.
    @Test func livePreparingChangesNothingOnTheWire() async {
        let shape = OffMainShape(kind: .plain, size: 60_000, compressible: false, segments: 1)
        let before = await exchange(shape, .inPlace)
        let after = await exchange(shape, .live)
        #expect(after.arrived == [after.sent])
        #expect(after.toldA == before.toldA && after.toldB == before.toldB)
        #expect(after.wroteA == before.wroteA && after.wroteB == before.wroteB)
        #expect(after.advertisements == before.advertisements)
        #expect(after.prepared == 1)
    }

    /// A response prepared in a gap reaches the requester of an ordinary one-packet request, once.
    @Test func aResponseHeldAndReleasedReachesTheRequesterOnce() async {
        let clock = TestClock<Duration>()
        let gate = PreparationGate()
        let requester = Peer(.initiator, clock: clock, seed: 1)
        let server = Peer(.responder, clock: clock, preparer: gate.preparer, seed: 2)
        requester.store.send(.sendRequest(path: "/get", data: MsgPack.encode(.null)))
        await carry(requester, server)
        guard let rid = server.requestsReceived.first?.id else { Issue.record("no request at the server"); return }
        let value = MsgPack.encode(.bin(text(30_000, seed: 14)))
        let wrote = server.wire.value.count
        server.store.send(.sendResponse(requestID: rid, data: value))
        await carry(requester, server)
        #expect(server.wire.value.count == wrote && requester.responsesReceived.isEmpty, "held: nothing yet")
        await carry(requester, server, whenQuiet: { gate.release() })
        #expect(requester.told.value.filter { $0 == .responseReceived(id: rid, data: value) }.count == 1)
        #expect(requester.responsesReceived.count == 1 && requester.failures.isEmpty)
        #expect(gate.started.count == 1 && gate.cancelled == 0)
        #expect(requester.state.pendingRequests.isEmpty && requester.state.transfers.isEmpty
                && server.state.transfers.isEmpty)
    }

    // MARK: The gap

    /// While a send is being prepared nothing is written and no timer of it runs: an hour of
    /// virtual time changes nothing. Once it is prepared, everything that follows the advertisement
    /// (its retransmissions, the failure when nobody answers) comes at the same offsets from the
    /// advertisement as when the Resource was prepared in place.
    @Test func aHeldSendWritesNothingAndItsTimersStartAtTheAdvertisement() async {
        let data = noise(20_000, seed: 61)

        let clockBefore = TestClock<Duration>()
        let inPlace = Peer(.initiator, clock: clockBefore)
        inPlace.store.send(.sendResource(data))
        #expect(contexts(inPlace.wire.value) == [.resourceAdvertisement])
        let before = await watch(inPlace, clockBefore, steps: 60)

        let clock = TestClock<Duration>()
        let gate = PreparationGate()
        let held = Peer(.initiator, clock: clock, preparer: gate.preparer)
        held.store.send(.sendResource(data))
        let toldAtOnce = held.told.value
        #expect(toldAtOnce == inPlace.started.map { .started($0) }, "started, under the same hash")
        await clock.advance(by: .seconds(3600))
        await Task.megaYield()
        #expect(held.wire.value.isEmpty && held.told.value == toldAtOnce, "an hour held: nothing")
        #expect(held.state.transfers.count == 1 && held.state.transfers.allSatisfy(\.isPreparing))

        gate.release()
        #expect(contexts(held.wire.value) == [.resourceAdvertisement])
        #expect(held.told.value.filter(\.isProgress).count == 1, "0 of the whole, at the advertisement")
        let after = await watch(held, clock, steps: 60)

        #expect(after == before)
        #expect(before.contains { $0.packets.contains(.resourceAdvertisement) }, "it was advertised again")
        #expect(before.flatMap(\.told).filter(\.isFailure).count == 1, "and failed, once, unanswered")
        #expect(held.state.transfers.isEmpty)
    }

    /// The link closes while a Resource is being prepared, from either end. The owner is told what
    /// it was told when the Resource had just been advertised (less that advertisement's progress
    /// report); nothing is written but our own LINKCLOSE; the preparation is stopped; nothing is
    /// left behind; and a result arriving late changes nothing.
    @Test(arguments: OffMainKind.allCases, [false, true])
    func theLinkClosingWhileAResourceIsPreparedEndsItAsBefore(_ kind: OffMainKind, _ byPeer: Bool) async {
        let before = await closing(kind, byPeer: byPeer, gate: nil)
        let gate = PreparationGate()
        let now = await closing(kind, byPeer: byPeer, gate: gate)
        let peer = now.peer

        #expect(peer.told.value == before.peer.told.value.filter { !$0.isProgress })
        #expect(peer.told.value.last.map { if case .closed = $0 { true } else { false } } == true)
        #expect(contexts(peer.wire.value) == (byPeer ? [] : [.linkClose]))
        #expect(gate.started.count == 1 && gate.cancelled == 1 && gate.waiting == 0,
                "the preparation was stopped")
        #expect(peer.state.status == .closed)
        #expect(peer.state.transfers.isEmpty && peer.state.pendingRequests.isEmpty
                && peer.state.segmentedReplies.isEmpty && peer.state.cancelledTransferIDs.isEmpty)

        // The result arrives anyway (a thread that had already finished).
        guard let id = now.transferID, let request = gate.started.first else {
            Issue.record("no transfer was hosted"); return
        }
        let (wrote, said) = (peer.wire.value.count, peer.told.value)
        #expect(!gate.release(), "the gate has nothing left to hand over")
        peer.store.send(.transfer(.element(id: id, action: .prepared(ResourcePreparation.make(request)))))
        await Task.megaYield()
        #expect(peer.wire.value.count == wrote && peer.told.value == said && peer.state.transfers.isEmpty,
                "a late result is dropped")
    }

    /// A send cancelled while it is being prepared (a single Resource, and the first segment of a
    /// split one): nothing was advertised, so nothing is written at all; the caller, who asked, is
    /// not told it failed (as before); the preparation is stopped; and the send asked for after it
    /// takes its turn and arrives, alone.
    @Test(arguments: [20_000, LinkSession.maxEfficientSize + 5_000])
    func cancellingASendStillBeingPreparedSendsNothingAndLetsTheNextGo(_ size: Int) async {
        let clock = TestClock<Duration>()
        let gate = PreparationGate()
        let a = Peer(.initiator, clock: clock, preparer: gate.preparer, seed: 1)
        let b = Peer(.responder, clock: clock, seed: 2)
        let first = noise(size, seed: 21), second = noise(2_000, seed: 22)
        a.store.send(.sendResource(first))
        a.store.send(.sendResource(second))
        guard a.started.count == 2 else { Issue.record("two sends were not started"); return }
        let (firstHash, secondHash) = (a.started[0], a.started[1])
        #expect(gate.started.count == 1, "the second waits its turn")

        a.store.send(.cancelResource(hash: firstHash))
        #expect(a.wire.value.isEmpty, "nothing was advertised, so there is nothing to cancel on the wire")
        #expect(a.told.value == [.started(firstHash), .started(secondHash)], "the caller asked; it is not told")
        #expect(gate.cancelled == 1, "the cancelled preparation was stopped")
        #expect(gate.started.count == 2 && gate.started.last?.data == second, "the next one's turn")
        #expect(a.state.segmentedSend == nil && a.state.cancelledTransferIDs.isEmpty)
        #expect(a.state.transfers.map(\.resourceHash) == [secondHash])

        await carry(a, b, whenQuiet: { gate.release() })
        #expect(b.received == [second], "the peer gets the second, and never hears of the first")
        #expect(a.concluded == [secondHash])
        #expect(advertisements(a.wire.value).map(\.hash) == [secondHash])
        #expect(!contexts(a.wire.value).contains(.resourceInitiatorCancel))
        #expect(a.failures.isEmpty && b.failures.isEmpty)
        #expect(a.state.transfers.isEmpty && b.state.transfers.isEmpty && b.state.incomingSegments.isEmpty)
    }

    /// Three sends asked for on one link: they are prepared one at a time and advertised in the
    /// order asked, however long the first takes, and all three arrive once.
    @Test func sendsOnOneLinkArePreparedOneAtATimeAndAdvertisedInTheOrderAsked() async {
        let clock = TestClock<Duration>()
        let gate = PreparationGate()
        let a = Peer(.initiator, clock: clock, preparer: gate.preparer, seed: 1)
        let b = Peer(.responder, clock: clock, seed: 2)
        let big = noise(300_000, seed: 31), ask = MsgPack.encode(.bin(noise(30_000, seed: 32)))
        let small = noise(2_000, seed: 33)
        a.store.send(.sendResource(big))
        a.store.send(.sendRequest(path: "/put", data: ask))
        a.store.send(.sendResource(small))
        #expect(gate.started.map(\.data) == [big], "one preparation at a time")
        #expect(a.wire.value.isEmpty)

        gate.release()
        #expect(advertisements(a.wire.value).count == 1 && gate.started.count == 2)
        #expect(gate.started.last?.isRequest == true)
        gate.release()
        #expect(advertisements(a.wire.value).count == 2 && gate.started.count == 3)
        #expect(gate.started.last?.data == small)
        gate.release()
        let ads = advertisements(a.wire.value)
        #expect(a.wire.value.count == 3 && ads.count == 3, "three advertisements and nothing else")
        #expect(ads.map(\.isRequest) == [false, true, false])
        #expect(ads.map(\.hash) == [a.started.first, gate.started.dropFirst().first?.resourceHash, a.started.last])

        await carry(a, b)
        #expect(b.received.count == 2 && Set(b.received) == [big, small])
        #expect(b.requestsReceived.map(\.data) == [ask])
        #expect(Set(a.concluded) == Set(a.started) && a.concluded.count == 2)
        #expect(a.failures.isEmpty && b.failures.isEmpty)
        #expect(a.state.transfers.isEmpty && b.state.transfers.isEmpty)
    }

    /// The same order with real threads: the first takes far longer to prepare than the two after
    /// it, and its advertisement still leaves first.
    @Test func liveSendsAreAdvertisedInTheOrderAsked() async {
        let a = Peer(.initiator, clock: TestClock(), preparer: .liveValue)
        let ask = MsgPack.encode(.bin(noise(30_000, seed: 32)))
        a.store.send(.sendResource(noise(300_000, seed: 31)))
        a.store.send(.sendRequest(path: "/put", data: ask))
        a.store.send(.sendResource(noise(2_000, seed: 33)))
        let advertised = await eventually { advertisements(a.wire.value).count == 3 }
        #expect(advertised)
        let ads = advertisements(a.wire.value)
        #expect(ads.map(\.isRequest) == [false, true, false])
        #expect(ads.map(\.hash).first == a.started.first && ads.map(\.hash).last == a.started.last)
        #expect(a.wire.value.count == 3)
    }

    /// A split send: the second segment is asked of the preparer only once the first is proven, and
    /// the whole arrives once.
    @Test func aSplitSendPreparesItsNextSegmentOnceTheLastIsProven() async {
        guard let s = await splitHeldAtSegmentTwo() else { return }
        await carry(s.a, s.b, whenQuiet: { s.gate.release() })
        #expect(s.b.received == [s.data], "once and whole")
        #expect(s.a.concluded == [s.originalHash], "the sender is told once, for the whole")
        #expect(advertisements(s.a.wire.value).map(\.segmentIndex) == [1, 2])
        #expect(advertisements(s.a.wire.value).allSatisfy { $0.originalHash == s.originalHash && $0.isSplit })
        #expect(s.gate.started.count == 2 && s.gate.cancelled == 0)
        #expect(s.a.failures.isEmpty && s.b.failures.isEmpty)
        #expect(s.a.state.transfers.isEmpty && s.a.state.segmentedSend == nil)
        #expect(s.b.state.transfers.isEmpty && s.b.state.incomingSegments.isEmpty)
    }

    /// A split send cancelled while its second segment is being prepared. The sender's side is as
    /// before: nothing more is sent, nothing is left, the caller is not told. The receiver's is not.
    ///
    /// KNOWN ISSUE. Between segments there is no transfer on the wire, so the cancel has nothing to
    /// send, and the receiver keeps the first segment (up to a megabyte) until the link closes
    /// without being told the transfer failed. Before this work the next segment was advertised in
    /// the same step that proved the last, so a cancel always found a transfer to cancel and the
    /// receiver was told. (Reference RNS has the same hole, wider: its `cancel()` on a Resource
    /// whose segment has completed does nothing.) The window is the preparation of one segment.
    @Test func aSplitSendCancelledBetweenSegmentsLeavesTheReceiverUntold() async {
        guard let s = await splitHeldAtSegmentTwo() else { return }
        let wrote = s.a.wire.value.count
        s.a.store.send(.cancelResource(hash: s.originalHash))
        await carry(s.a, s.b)
        #expect(s.gate.cancelled == 1 && s.gate.waiting == 0, "the preparation was stopped")
        #expect(s.a.wire.value.count == wrote, "nothing more is sent")
        #expect(s.a.state.transfers.isEmpty && s.a.state.segmentedSend == nil
                && s.a.state.cancelledTransferIDs.isEmpty)
        #expect(s.a.failures.isEmpty && s.a.concluded.isEmpty, "the caller asked; it is not told")
        #expect(s.b.received.isEmpty, "the receiver never gets a part of the whole as the whole")
        withKnownIssue("a cancel between the segments of a split send does not reach the receiver") {
            #expect(s.b.state.incomingSegments.isEmpty, "the receiver drops the segment it holds")
            #expect(s.b.failures == [.failed(s.originalHash, rejected: false)], "and is told it failed")
        }
    }

    /// The link closes while the second segment is being prepared: the preparation is stopped and
    /// both ends' transfers are gone.
    @Test func aSplitSendWhoseLinkClosesBetweenSegmentsLeavesNothingRunning() async {
        guard let s = await splitHeldAtSegmentTwo() else { return }
        s.a.store.send(.close)
        await carry(s.a, s.b)
        #expect(s.gate.cancelled == 1 && s.gate.waiting == 0)
        #expect(contexts(s.a.wire.value).last == .linkClose)
        #expect(s.a.state.status == .closed && s.b.state.status == .closed)
        #expect(s.a.state.transfers.isEmpty && s.b.state.transfers.isEmpty)
        #expect(s.b.received.isEmpty && s.a.concluded.isEmpty)
        #expect(!s.gate.release())
    }

    /// A response is still being prepared when the requester's timeout runs out. The requester is
    /// told the request failed, once; the response that is advertised afterwards is not surfaced;
    /// and the server's transfer ends when its advertisement goes unanswered.
    @Test func aResponseStillBeingPreparedWhenTheRequestTimesOutIsNotSurfacedLate() async {
        let clock = TestClock<Duration>()
        let gate = PreparationGate()
        let requester = Peer(.initiator, clock: clock, seed: 1)
        let server = Peer(.responder, clock: clock, preparer: gate.preparer, seed: 2)
        requester.store.send(.sendRequest(path: "/get", data: MsgPack.encode(.null)))
        await carry(requester, server)
        guard let rid = server.requestsReceived.first?.id else { Issue.record("no request at the server"); return }
        let wrote = server.wire.value.count
        server.store.send(.sendResponse(requestID: rid, data: MsgPack.encode(.bin(noise(30_000, seed: 5)))))
        #expect(gate.started.count == 1 && server.wire.value.count == wrote)

        await clock.advance(by: .seconds(12))           // the request's timeout is 11.31 s
        await carry(requester, server)
        #expect(requester.failures == [.requestFailed(rid)])

        gate.release()
        #expect(advertisements(server.wire.value).map(\.requestID) == [rid], "the late response is advertised")
        for _ in 0..<60 where !server.state.transfers.isEmpty {
            await carry(requester, server)
            await clock.advance(by: .seconds(1))
        }
        await carry(requester, server)
        #expect(requester.responsesReceived.isEmpty, "a response after the timeout is not surfaced")
        #expect(requester.failures == [.requestFailed(rid)], "told once")
        #expect(requester.state.transfers.isEmpty && requester.state.pendingRequests.isEmpty)
        #expect(server.state.transfers.isEmpty && server.state.segmentedReplies.isEmpty)
    }

    /// A request sent as a Resource has its deadline run from its advertisement, not from the
    /// moment it was asked for: held a minute, it has not failed, and once advertised everything
    /// comes at the same offsets as when the request was prepared in place.
    @Test func aHeldRequestsDeadlineRunsFromItsAdvertisement() async {
        let data = MsgPack.encode(.bin(noise(30_000, seed: 62)))

        let clockBefore = TestClock<Duration>()
        let inPlace = Peer(.initiator, clock: clockBefore)
        inPlace.store.send(.sendRequest(path: "/put", data: data))
        let before = await watch(inPlace, clockBefore, steps: 120)

        let clock = TestClock<Duration>()
        let gate = PreparationGate()
        let held = Peer(.initiator, clock: clock, preparer: gate.preparer)
        held.store.send(.sendRequest(path: "/put", data: data))
        #expect(held.told.value == Array(inPlace.told.value.prefix(1)), "sent, under the same request id")
        await clock.advance(by: .seconds(60))
        await Task.megaYield()
        #expect(held.failures.isEmpty && held.wire.value.isEmpty, "a minute held: not failed")
        #expect(held.state.pendingRequests.count == 1)

        gate.release()
        let after = await watch(held, clock, steps: 120)
        #expect(after == before)
        #expect(before.flatMap(\.told).filter(\.isFailure).count == 1, "the request fails once, unanswered")
        #expect(held.state.pendingRequests.isEmpty)
        #expect(held.state.transfers.count == inPlace.state.transfers.count, "as in place")
    }

    // MARK: The transfer alone

    /// A sender still to be prepared has advertised nothing, so no packet is for it: a receiver's
    /// cancel naming its hash, or a request for its parts, changes nothing.
    @Test func anUnpreparedSenderTakesNoPacket() async {
        let gate = PreparationGate()
        let request = ResourcePreparation.Request(
            data: noise(5_000, seed: 71), sessionKey: gapKey, prefix: Data([0, 1, 2, 3]),
            randomHash: Data([4, 5, 6, 7]), sdu: 464)
        let store = TestStore(initialState: ResourceTransfer.State(
            preparing: request, linkID: gapLinkID, interfaceID: InterfaceID("i"))) {
            ResourceTransfer()
        } withDependencies: {
            $0.date = .constant(Date(timeIntervalSince1970: 1_700_000_000))
            $0.continuousClock = TestClock<Duration>()
            $0.resourcePreparer = gate.preparer
        }
        let cancel = linkPacket(.resourceReceiverCancel, request.resourceHash)
        let made = ResourcePreparation.make(request)
        let ask = linkPacket(.resourceRequest, Data([0x00]) + request.resourceHash + made.partMapHashes[0])
        await store.send(.received(cancel))
        await store.send(.received(ask))
        await store.send(.advertise) { $0.isPreparing = true }
        await store.send(.received(cancel))
        await store.send(.received(ask))
        // Cancelled before it is prepared: no packet, the preparation stopped, the owner told.
        await store.send(.cancel) {
            $0.status = .failed
            $0.isPreparing = false
        }
        await store.receive(.delegate(.failed(rejected: false)))
        #expect(gate.started.count == 1 && gate.cancelled == 1)
    }

    /// A result nobody is waiting for is ignored: by a sender already prepared, by a receiver, and
    /// by a sender cancelled before its result came.
    @Test func aResultNobodyIsWaitingForIsIgnored() async {
        let request = ResourcePreparation.Request(
            data: noise(5_000, seed: 72), sessionKey: gapKey, prefix: Data([0, 1, 2, 3]),
            randomHash: Data([4, 5, 6, 7]), sdu: 464)
        let other = ResourcePreparation.make(ResourcePreparation.Request(
            data: noise(900, seed: 73), sessionKey: gapKey, prefix: Data([9, 9, 9, 9]),
            randomHash: Data([8, 8, 8, 8]), sdu: 464))
        func store(_ state: ResourceTransfer.State) -> TestStoreOf<ResourceTransfer> {
            TestStore(initialState: state) { ResourceTransfer() } withDependencies: {
                $0.date = .constant(Date(timeIntervalSince1970: 1_700_000_000))
                $0.continuousClock = TestClock<Duration>()
                $0.resourcePreparer = PreparationGate().preparer
            }
        }

        var prepared = ResourceTransfer.State(preparing: request, linkID: gapLinkID, interfaceID: InterfaceID("i"))
        prepared.adopt(ResourcePreparation.make(request))
        await store(prepared).send(.prepared(other))

        let receiver = ResourceTransfer.State(receivingOn: gapLinkID, sessionKey: gapKey, interfaceID: InterfaceID("i"))
        await store(receiver).send(.prepared(other))

        let cancelled = store(ResourceTransfer.State(preparing: request, linkID: gapLinkID, interfaceID: InterfaceID("i")))
        await cancelled.send(.advertise) { $0.isPreparing = true }
        await cancelled.send(.cancel) {
            $0.status = .failed
            $0.isPreparing = false
        }
        await cancelled.receive(.delegate(.failed(rejected: false)))
        await cancelled.send(.prepared(ResourcePreparation.make(request)))

        // Never asked to advertise: a result is not taken either.
        let idle = store(ResourceTransfer.State(preparing: request, linkID: gapLinkID, interfaceID: InterfaceID("i")))
        await idle.send(.prepared(ResourcePreparation.make(request)))
    }

    /// A second `.advertise` while the first preparation runs asks for nothing more.
    @Test func aSecondAdvertiseWhilePreparingStartsNothing() async {
        let gate = PreparationGate()
        let request = ResourcePreparation.Request(
            data: noise(5_000, seed: 74), sessionKey: gapKey, prefix: Data([0, 1, 2, 3]),
            randomHash: Data([4, 5, 6, 7]), sdu: 464)
        let store = TestStore(initialState: ResourceTransfer.State(
            preparing: request, linkID: gapLinkID, interfaceID: InterfaceID("i"))) {
            ResourceTransfer()
        } withDependencies: {
            $0.date = .constant(Date(timeIntervalSince1970: 1_700_000_000))
            $0.continuousClock = TestClock<Duration>()
            $0.resourcePreparer = gate.preparer
        }
        await store.send(.advertise) { $0.isPreparing = true }
        await store.send(.advertise)
        #expect(gate.started.count == 1)
        await store.send(.cancel) {
            $0.status = .failed
            $0.isPreparing = false
        }
        await store.receive(.delegate(.failed(rejected: false)))
        #expect(gate.cancelled == 1)
    }
}
