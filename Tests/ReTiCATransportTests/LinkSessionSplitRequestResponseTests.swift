import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCATransport
@testable import ReTiCA

// Split requests and responses (IS-31, ruling S37), with two real `LinkSession`s on one link whose
// packets are carried between them, so the sender's segments are the ones the receiver gets.
//
// Reference splits EVERY Resource over MAX_EFFICIENT_SIZE = 1,048,575 B (RNS 1.6.0 Resource.py:117,
// :278-312), a request (Link.py:592) and a response (Link.py:939) included, and carries the request
// id and the response flag into each segment (Resource.py:787-797). Its receiver hands the request or
// response callback the whole only after the last segment (Resource.py:742-757; Link.py:972-999).
// A reference receiver refuses an UNSPLIT advertisement whose transfer size is over
// MAX_EFFICIENT_SIZE·3 (Resource.py:1407) and tears the link down on it (Link.py:1164-1166), so
// ReTiCA's sender must split as well as its receiver reassemble.

private let splitKey = Data(repeating: 0x07, count: 64)
private let splitLinkID = Data(repeating: 0xC1, count: 16)

/// The delegate events these tests read.
private enum Event: Equatable, Sendable {
    case requestSent(Data)
    case requestReceived(id: Data, data: Data)
    case responseReceived(id: Data, data: Data)
    case requestFailed(Data)
}

/// One end of the link: a `LinkSession` whose transmits and delegate events are recorded.
@MainActor
private final class End {
    let store: StoreOf<LinkSession>
    let out = LockIsolated<[Data]>([])
    let events = LockIsolated<[Event]>([])

    init(_ role: LinkSession.Role, clock: TestClock<Duration>) {
        var s: LinkSession.State = role == .initiator
            ? LinkSession.State(initiatorTo: Identity(), destinationHash: Data(repeating: 0x02, count: 16),
                                interfaceID: InterfaceID("i"))
            : LinkSession.State(responderFor: Identity(), destinationHash: Data(repeating: 0x02, count: 16),
                                interfaceID: InterfaceID("i"))
        s.status = .active
        s.sessionKey = splitKey
        s.linkID = splitLinkID
        s.rtt = 0.01
        let (out, events) = (out, events)
        store = Store(initialState: s) {
            Reduce<LinkSession.State, LinkSession.Action> { _, action in
                if case let .delegate(d) = action {
                    if case let .transmit(_, raw) = d { out.withValue { $0.append(raw) } }
                    let event: Event? = switch d {
                    case let .requestSent(id, _): .requestSent(id)
                    case let .requestReceived(id, _, data): .requestReceived(id: id, data: data)
                    case let .responseReceived(id, data): .responseReceived(id: id, data: data)
                    case let .requestFailed(id): .requestFailed(id)
                    default: nil
                    }
                    if let event { events.withValue { $0.append(event) } }
                }
                return .none
            }
            LinkSession()
        } withDependencies: {
            $0.date = .constant(Date(timeIntervalSince1970: 1_700_000_000))
            $0.continuousClock = clock
            $0.uuid = .incrementing
            $0.randomBytes = .liveValue
        }
    }

    func take() -> [Data] { out.withValue { let o = $0; $0 = []; return o } }

    var requestsReceived: [(id: Data, data: Data)] {
        events.value.compactMap { if case let .requestReceived(id, data) = $0 { (id, data) } else { nil } }
    }
    func responses(to id: Data) -> [Data] {
        events.value.compactMap { if case let .responseReceived(rid, data) = $0, rid == id { data } else { nil } }
    }
    func failed(_ id: Data) -> Bool { events.value.contains(.requestFailed(id)) }
    var anyFailed: Bool { events.value.contains { if case .requestFailed = $0 { true } else { false } } }
}

/// Carry every packet each end writes to the other until neither writes.
@MainActor
private func pump(_ a: End, _ b: End) async {
    for _ in 0..<1_000_000 {
        await Task.megaYield()
        let fromA = a.take(), fromB = b.take()
        if fromA.isEmpty, fromB.isEmpty { await Task.megaYield(); if a.out.value.isEmpty, b.out.value.isEmpty { return } }
        for raw in fromA { b.store.send(.received(raw)) }
        for raw in fromB { a.store.send(.received(raw)) }
    }
}

/// The advertisements `packets` carry, decrypted.
private func advertisements(_ packets: [Data]) -> [ResourceAdvertisement] {
    packets.compactMap { raw in
        guard let p = Packet(raw: raw), p.context == .resourceAdvertisement,
              let plain = Link.decrypt(p.payload, sessionKey: splitKey) else { return nil }
        return ResourceAdvertisement.unpack(plain)
    }
}

/// Carry packets as `pump` does, keeping a copy of what `from` wrote.
@MainActor
private func pumpRecording(_ from: End, _ to: End) async -> [Data] {
    var seen: [Data] = []
    for _ in 0..<1_000_000 {
        await Task.megaYield()
        let a = from.take(), b = to.take()
        if a.isEmpty, b.isEmpty {
            await Task.megaYield()
            if from.out.value.isEmpty, to.out.value.isEmpty { return seen }
            continue
        }
        seen += a
        for raw in a { to.store.send(.received(raw)) }
        for raw in b { from.store.send(.received(raw)) }
    }
    return seen
}

/// Random bytes, so bzip2 cannot shrink the data under the split.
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

/// A response value whose `[request_id, value]` packs to exactly `packed` bytes: one bin32 entry.
private func responseValue(packing packed: Int, seed: UInt8) -> Data {
    // [bin8(16) rid, bin32(n)] = 1 + 18 + 5 + n.
    MsgPack.encode(.bin(noise(packed - 24, seed: seed)))
}

@Suite @MainActor struct LinkSessionSplitRequestResponseTests {

    /// A response is one Resource at MAX_EFFICIENT_SIZE and two segments one byte over, and the
    /// requester gets it once and whole either way. The 2 × 800 KB response is the reviewer's probe
    /// (`[rid, [800 KB, 800 KB]]`), which the requester used to drop.
    @Test(arguments: [(LinkSession.maxEfficientSize, 1), (LinkSession.maxEfficientSize + 1, 2), (0, 2)])
    func aResponseOnEachSideOfTheSplitArrivesOnceAndWhole(_ packed: Int, _ segments: Int) async {
        let clock = TestClock<Duration>()
        let requester = End(.initiator, clock: clock), server = End(.responder, clock: clock)
        requester.store.send(.sendRequest(path: "/get", data: MsgPack.encode(.null)))
        await pump(requester, server)
        guard let rid = server.requestsReceived.first?.id else { Issue.record("no request at the server"); return }
        let value = packed == 0
            ? MsgPack.encode(.array([.bin(noise(800_000, seed: 1)), .bin(noise(800_000, seed: 2))]))
            : responseValue(packing: packed, seed: 3)
        let whole = MsgPack.encode(.array([.bin(rid), MsgPack.decodeValue(value)!]))
        if packed != 0 { #expect(whole.count == packed) }
        server.store.send(.sendResponse(requestID: rid, data: value))
        let written = await pumpRecording(server, requester)

        let ads = advertisements(written)
        #expect(ads.count == segments, "\(segments) segment(s) for \(whole.count) B")
        #expect(ads.allSatisfy { $0.isResponse && $0.requestID == rid && $0.dataSize == UInt64(whole.count) })
        #expect(ads.map(\.segmentIndex) == (1...segments).map { UInt64($0) })
        #expect(ads.allSatisfy { $0.isSplit == (segments > 1) && $0.totalSegments == UInt64(segments) })
        let responses = requester.responses(to: rid)
        let anyFailed = requester.anyFailed
        #expect(responses == [value], "the response, once and whole")
        #expect(!anyFailed)
        #expect(requester.store.state.incomingSegments.isEmpty && requester.store.state.pendingRequests.isEmpty)
        #expect(server.store.state.segmentedReplies.isEmpty, "the split send finished")
    }

    /// A request over MAX_EFFICIENT_SIZE goes in segments too, and the server dispatches it once, whole,
    /// under the request id of the whole packed request (`truncated_hash(packed_request)`,
    /// Link.py:590, :974-976).
    @Test func aRequestOverTheSplitArrivesOnceAndWhole() async {
        let clock = TestClock<Duration>()
        let requester = End(.initiator, clock: clock), server = End(.responder, clock: clock)
        let data = MsgPack.encode(.bin(noise(LinkSession.maxEfficientSize + 10, seed: 4)))
        requester.store.send(.sendRequest(path: "/big", data: data))
        let written = await pumpRecording(requester, server)
        let ads = advertisements(written)
        #expect(ads.count == 2 && ads.allSatisfy { $0.isRequest && $0.isSplit && $0.totalSegments == 2 })
        guard case let .requestSent(sentID)? = requester.events.value.first else {
            Issue.record("no requestSent"); return
        }
        let received = server.requestsReceived.map { ($0.id, $0.data) }
        #expect(received.count == 1, "dispatched once")
        #expect(received.first?.0 == sentID, "under the whole request's id")
        #expect(received.first?.1 == data, "whole")
        #expect(server.store.state.incomingSegments.isEmpty)
    }

    /// The size a request accepts bounds its response (reference `max_response_size`, Link.py:1135-1140):
    /// at it, accepted; one over, refused at the first advertisement with an RCL, and the request fails.
    @Test(arguments: [(0, false), (1, true)])
    func aResponseOverTheSizeTheRequestAcceptsIsRefusedAndTheRequestFails(_ over: Int, _ refused: Bool) async {
        let clock = TestClock<Duration>()
        let requester = End(.initiator, clock: clock), server = End(.responder, clock: clock)
        let value = responseValue(packing: LinkSession.maxEfficientSize + 1, seed: 5)
        let size = LinkSession.maxEfficientSize + 1
        requester.store.send(.sendRequest(path: "/get", data: MsgPack.encode(.null), maxResponseSize: size - over))
        await pump(requester, server)
        guard let rid = server.requestsReceived.first?.id else { Issue.record("no request at the server"); return }
        server.store.send(.sendResponse(requestID: rid, data: value))
        let written = await pumpRecording(server, requester)
        let failed = requester.failed(rid)
        let got = !requester.responses(to: rid).isEmpty
        #expect(failed == refused && got == !refused)
        if refused {
            #expect(advertisements(written).count == 1, "refused at the first segment's advertisement")
            #expect(!written.contains { Packet(raw: $0)?.context == .resource }, "no part was sent")
        }
        #expect(requester.store.state.incomingSegments.isEmpty)
    }
}

// MARK: - A hostile split advertisement (F-5)

@MainActor
private func receiverStore(incomingResourceLimit: Int? = nil, pendingRequests: Set<Data> = [])
    -> TestStore<LinkSession.State, LinkSession.Action> {
    var s = LinkSession.State(responderFor: Identity(), destinationHash: Data(repeating: 0x02, count: 16),
                              interfaceID: InterfaceID("i"))
    s.status = .active
    s.sessionKey = splitKey
    s.linkID = splitLinkID
    s.rtt = 1
    s.incomingResourceLimit = incomingResourceLimit
    s.pendingRequests = pendingRequests
    let store = TestStore(initialState: s) { LinkSession() } withDependencies: {
        $0.date = .constant(Date(timeIntervalSince1970: 0))
        $0.continuousClock = TestClock()
        $0.uuid = .incrementing
    }
    store.exhaustivity = .off
    return store
}

private func advertisementPacket(_ adv: ResourceAdvertisement) -> Data {
    let p = Packet(headerType: .header1, packetType: .data, transportType: .broadcast,
                   destinationType: .link, context: .resourceAdvertisement, contextFlag: false, hops: 0,
                   destinationHash: splitLinkID, transportId: nil, payload: Link.encrypt(adv.pack(), sessionKey: splitKey))
    return try! p.packed()
}

private func splitAdvertisement(d: UInt64, l: UInt64, i: UInt64 = 1, t: UInt64 = 1000, flags: UInt8 = 0x05,
                                requestID: Data? = nil, original: UInt8 = 0x0A, hash: UInt8 = 0x0B) -> ResourceAdvertisement {
    ResourceAdvertisement(transferSize: t, dataSize: d, numberOfParts: (t + 463) / 464,
                          hash: Data(repeating: hash, count: 32), randomHash: Data([1, 2, 3, 4]),
                          originalHash: Data(repeating: original, count: 32), segmentIndex: i, totalSegments: l,
                          requestID: requestID, flags: flags, hashmap: Data())
}

private let mes = UInt64(LinkSession.maxEfficientSize)

@Suite @MainActor struct LinkSessionHostileSplitTests {

    /// Advertisements no reference sender makes (Resource.py:300-312, :1407), each refused at once with
    /// an RCL and no transfer: the reviewer's `d = 1, l = 2^32`, a count `d` does not give, an index
    /// past the count, a split flag on one segment, and a segment over reference's transfer bound.
    /// The sound one beside them is accepted.
    struct Case: Sendable, CustomTestStringConvertible {
        let name: String, d: UInt64, l: UInt64, i: UInt64, t: UInt64, flags: UInt8, refused: Bool
        init(_ name: String, d: UInt64, l: UInt64, i: UInt64 = 1, t: UInt64 = 1000, flags: UInt8 = 0x05, refused: Bool) {
            (self.name, self.d, self.l, self.i, self.t, self.flags, self.refused) = (name, d, l, i, t, flags, refused)
        }
        var testDescription: String { name }
        var advertisement: ResourceAdvertisement { splitAdvertisement(d: d, l: l, i: i, t: t, flags: flags) }
    }

    @Test(arguments: [
        Case("d 1, l 2^32", d: 1, l: 1 << 32, refused: true),
        Case("l 3 for d of 2 segments", d: mes + 1, l: 3, refused: true),
        Case("i 3 of 2", d: mes + 1, l: 2, i: 3, refused: true),
        Case("i 0", d: mes + 1, l: 2, i: 0, refused: true),
        Case("split flag, l 1", d: 10, l: 1, refused: true),
        Case("l 2, no split flag", d: mes + 1, l: 2, flags: 0x01, refused: true),
        Case("t over 3·MES", d: mes + 1, l: 2, t: mes * 3 + 1, refused: true),
        Case("sound: d MES+1, l 2", d: mes + 1, l: 2, refused: false),
        Case("sound: d 3·MES, l 3, i 3, t 3·MES", d: mes * 3, l: 3, i: 3, t: mes * 3, refused: false),
    ])
    func anUnsoundSplitAdvertisementIsRefused(_ c: Case) async {
        let (name, adv, refused) = (c.name, c.advertisement, c.refused)
        let store = receiverStore()
        await store.send(.received(advertisementPacket(adv)))
        if refused {
            #expect(store.state.transfers.isEmpty, "\(name): no transfer")
            await store.receive { action in
                guard case let .delegate(.transmit(_, raw)) = action, let p = Packet(raw: raw) else { return false }
                return p.context == .resourceReceiverCancel && Link.decrypt(p.payload, sessionKey: splitKey) == adv.hash
            }
        } else {
            #expect(store.state.transfers.count == 1, "\(name): accepted")
            await store.send(.transfer(.element(id: store.state.transfers[0].id, action: .cancel)))
        }
        #expect(store.state.incomingSegments.isEmpty)
    }

    /// The link's limit is on `d`, the whole split's size (reference `get_data_size`,
    /// Resource.py:1346): a segment of a split over it is refused, though the segment itself is small.
    @Test func aSegmentOfASplitOverTheLinksLimitIsRefused() async {
        let store = receiverStore(incomingResourceLimit: LinkSession.maxEfficientSize)
        await store.send(.received(advertisementPacket(splitAdvertisement(d: mes + 1, l: 2, t: 600))))
        #expect(store.state.transfers.isEmpty)
    }

    /// A later segment must repeat the first one's `d` and `l`; one that does not is refused and what
    /// was held of the split is dropped, reported as a failure of the whole.
    @Test func aLaterSegmentThatDisagreesWithTheFirstIsRefusedAndTheSplitDropped() async {
        let store = receiverStore()
        let oh = Data(repeating: 0x0A, count: 32)
        await store.send(.received(advertisementPacket(splitAdvertisement(d: mes * 2, l: 2))))
        #expect(store.state.transfers.count == 1)
        let first = store.state.transfers[0].id
        // Segment 1 completes: held, waiting for segment 2.
        await store.send(.transfer(.element(id: first, action: .delegate(.received(Data(repeating: 1, count: 100))))))
        #expect(store.state.incomingSegments[oh]?.bytes == 100)
        // Segment 2 claims a larger whole.
        await store.send(.received(advertisementPacket(splitAdvertisement(d: mes * 2 + 1, l: 3, i: 2, hash: 0x0C))))
        #expect(store.state.transfers.isEmpty, "refused")
        #expect(store.state.incomingSegments.isEmpty, "the held segment is dropped")
        await store.receive { if case .delegate(.resourceFailed(oh, rejected: false)) = $0 { true } else { false } }
    }

    /// Segments that add up to more than the `d` they advertised are dropped at the one that crosses
    /// it, and the whole fails, so memory held is bounded by `d` (which the limits bound).
    @Test func segmentsAddingUpToMoreThanTheirDataSizeAreDropped() async {
        let store = receiverStore()
        let oh = Data(repeating: 0x0A, count: 32)
        let d = mes + 1
        await store.send(.received(advertisementPacket(splitAdvertisement(d: d, l: 2))))
        await store.send(.transfer(.element(id: store.state.transfers[0].id,
                                            action: .delegate(.received(Data(repeating: 1, count: Int(mes)))))))
        #expect(store.state.incomingSegments[oh]?.bytes == Int(mes))
        await store.send(.received(advertisementPacket(splitAdvertisement(d: d, l: 2, i: 2, hash: 0x0C))))
        #expect(store.state.transfers.count == 1)
        // Segment 2 brings 2 B where 1 is left.
        await store.send(.transfer(.element(id: store.state.transfers[0].id,
                                            action: .delegate(.received(Data(repeating: 2, count: 2))))))
        #expect(store.state.incomingSegments.isEmpty)
        await store.receive { if case .delegate(.resourceFailed(oh, rejected: false)) = $0 { true } else { false } }
        #expect(store.state.transfers.isEmpty)
    }

    /// An unsound split RESPONSE fails its request (as reference's `response_rejected`,
    /// Link.py:1494-1502), so the requester is not left waiting.
    @Test func anUnsoundSplitResponseFailsItsRequest() async {
        let rid = Data(repeating: 0x5E, count: 16)
        let store = receiverStore(pendingRequests: [rid])
        await store.send(.received(advertisementPacket(splitAdvertisement(d: 1, l: 1 << 32, flags: 0x15, requestID: rid))))
        #expect(store.state.transfers.isEmpty)
        #expect(store.state.pendingRequests.isEmpty)
        await store.receive { if case .delegate(.requestFailed(rid)) = $0 { true } else { false } }
    }
}
