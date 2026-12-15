import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCATransport
@testable import ReTiCA

// A link's traffic timers on a paced radio take an rtt never below its handshake's airtime at the
// interface's bitrate (`LinkSession.State.timingRTT`, `LinkTiming.handshakeAirtime`), so the timers
// reference derives from the rtt (the link packet receipt, Packet.py:430; the request deadline,
// Link.py:577; a Resource's, Resource.py:387, :572) outlive the paced packets they guard. IS-21 (a link packet's receipt timed out at 11.25 s while the packet
// took 3 × 8 s on LongFast) and IS-25 (a sync `/get`'s deadline fired before the request crossed the
// radio). The harness measures the handshake of an idle paced queue as 0 s, as the frozen date here does.

private let pacedEpoch = Date(timeIntervalSince1970: 0)
/// Meshtastic LongFast's paced bitrate (one 202 B fragment per 8 s) and MeshCore's in the harness.
private let longFast = 202
private let meshCore = 473

@MainActor
private func nextTransmit(_ store: TestStore<LinkSession.State, LinkSession.Action>) async -> Data {
    let captured = LockIsolated<Data?>(nil)
    await store.receive { action in
        if case let .delegate(.transmit(_, raw)) = action { captured.setValue(raw); return true }
        return false
    }
    return captured.value!
}

/// An initiator driven to `.active` with its first hop at `bitrate`, its proof arriving at once.
@MainActor
private func pacedInitiator(owner: Identity, bitrate: Int?, clock: TestClock<Duration>)
    async -> (store: TestStore<LinkSession.State, LinkSession.Action>, requestBytes: Int, proofBytes: Int)
{
    var state = LinkSession.State(initiatorTo: Identity(publicKey: owner.publicKey)!,
                                  destinationHash: Data(repeating: 0x55, count: 16), interfaceID: InterfaceID("radio"))
    state.interfaceBitrate = bitrate
    let store = TestStore(initialState: state) { LinkSession() } withDependencies: {
        $0.date = .constant(pacedEpoch); $0.continuousClock = clock; $0.uuid = .incrementing
    }
    store.exhaustivity = .off
    await store.send(.establish)
    let request = await nextTransmit(store)
    let proof = Link.buildProof(linkID: store.state.linkID, responderEphemeral: Identity(), destinationIdentity: owner)
    let proofRaw = try! Packet(headerType: .header1, packetType: .proof, transportType: .broadcast,
                               destinationType: .link, context: .linkRequestProof, contextFlag: false, hops: 0,
                               destinationHash: store.state.linkID, transportId: nil, payload: proof).packed()
    await store.send(.received(proofRaw))
    _ = await nextTransmit(store)                                       // LRRTT
    await store.receive { if case .delegate(.established) = $0 { return true }; return false }
    return (store, request.count, proofRaw.count)
}

@MainActor
private func advance(_ clock: TestClock<Duration>, _ seconds: Int,
                     _ store: TestStore<LinkSession.State, LinkSession.Action>) async {
    for _ in 0..<seconds {
        await clock.advance(by: .seconds(1))
        await store.skipReceivedActions(strict: false)
    }
}

@Test @MainActor func aPacedLinksRttIsItsHandshakesAirtimeWhenItMeasuresLess() async throws {
    let clock = TestClock<Duration>()
    let (store, requestBytes, proofBytes) = await pacedInitiator(owner: Identity(), bitrate: longFast, clock: clock)
    // Reference's establishment cost: the LINKREQUEST and the LRPROOF (Link.py:401, :496).
    #expect(store.state.establishmentCost == requestBytes + proofBytes)
    #expect(store.state.establishmentCost == 204)
    // Measured 0 s (the proof came at once); the timers' rtt is floored at 204 B · 8 / 202 bit/s
    // ≈ 8.08 s, about one 8 s LongFast delay, what reference measures behind landandair's write loop.
    #expect(store.state.rtt == 0)
    let rtt = try #require(store.state.timingRTT)
    #expect(abs(rtt - 204.0 * 8 / 202) < 1e-9)
    await store.send(.close)
}

@Test @MainActor func aResponderOnAPacedRadioFloorsTheRttItIsSent() async {
    let clock = TestClock<Duration>()
    let owner = Identity()
    let request = try! Packet(headerType: .header1, packetType: .linkRequest, transportType: .broadcast,
                              destinationType: .single, context: .none, contextFlag: false, hops: 0,
                              destinationHash: Data(repeating: 0x66, count: 16), transportId: nil,
                              payload: Identity().publicKey + Link.signallingBytes).packed()
    var state = LinkSession.State(responderFor: owner, destinationHash: Data(repeating: 0x66, count: 16),
                                  interfaceID: InterfaceID("radio"))
    state.interfaceBitrate = meshCore
    let store = TestStore(initialState: state) { LinkSession() } withDependencies: {
        $0.date = .constant(pacedEpoch); $0.continuousClock = clock; $0.uuid = .incrementing
    }
    store.exhaustivity = .off
    await store.send(.acceptRequest(request))
    let proof = await nextTransmit(store)
    #expect(store.state.establishmentCost == request.count + proof.count)   // Link.py:215, :459
    let rtt = Link.encrypt(MsgPack.encode(0.0), sessionKey: store.state.sessionKey)
    await store.send(.received(try! Packet(headerType: .header1, packetType: .data, transportType: .broadcast,
                                           destinationType: .link, context: .linkRequestRTT, contextFlag: false,
                                           hops: 0, destinationHash: store.state.linkID, transportId: nil,
                                           payload: rtt).packed()))
    let floored = Double((request.count + proof.count) * 8) / Double(meshCore)
    #expect(store.state.rtt == 0)                                        // what it was sent
    #expect(store.state.timingRTT == floored)                            // ≈ 3.45 s for its timers
    await store.send(.close)
}

/// M2: the responder's rtt is reference's `max(measured, rtt)` (Link.py:604-608), the measurement
/// running from the LINKREQUEST's arrival (`request_time`, Link.py:222) to the LRRTT's.
@Test(arguments: [(0.0, 20.0), (30.0, 30.0)])
@MainActor func aRespondersRttIsTheLargerOfItsMeasurementAndTheOneSent(sent: Double, expected: Double) async {
    let clock = TestClock<Duration>()
    let now = LockIsolated<Double>(0)
    let owner = Identity()
    let request = try! Packet(headerType: .header1, packetType: .linkRequest, transportType: .broadcast,
                              destinationType: .single, context: .none, contextFlag: false, hops: 0,
                              destinationHash: Data(repeating: 0x66, count: 16), transportId: nil,
                              payload: Identity().publicKey + Link.signallingBytes).packed()
    let state = LinkSession.State(responderFor: owner, destinationHash: Data(repeating: 0x66, count: 16),
                                  interfaceID: InterfaceID("tcp"))
    let store = TestStore(initialState: state) { LinkSession() } withDependencies: {
        $0.date = DateGenerator { Date(timeIntervalSince1970: now.value) }
        $0.continuousClock = clock; $0.uuid = .incrementing
    }
    store.exhaustivity = .off
    await store.send(.acceptRequest(request))
    _ = await nextTransmit(store)                                       // LRPROOF
    now.setValue(20)
    let rtt = Link.encrypt(MsgPack.encode(sent), sessionKey: store.state.sessionKey)
    await store.send(.received(try! Packet(headerType: .header1, packetType: .data, transportType: .broadcast,
                                           destinationType: .link, context: .linkRequestRTT, contextFlag: false,
                                           hops: 0, destinationHash: store.state.linkID, transportId: nil,
                                           payload: rtt).packed()))
    #expect(store.state.status == .active)
    #expect(store.state.rtt == expected)
    await store.send(.close)
}

/// IS-21: bob's proof of a 431 B link packet reached alice 32 s after she sent it on LongFast. On
/// MeshCore the same packet is four 148 B fragments 2.5 s apart (7.5 s) and a proof: 15 s allowed.
@Test(arguments: [(longFast, 32), (meshCore, 15)])
@MainActor func aLinkPacketsReceiptOnAPacedRadioOutlivesItsAirtime(bitrate: Int, proofAfter: Int) async throws {
    let clock = TestClock<Duration>()
    let owner = Identity()
    let (store, _, _) = await pacedInitiator(owner: owner, bitrate: bitrate, clock: clock)
    let token = Data("msg".utf8)
    await store.send(.sendWithReceipt(data: Data(repeating: 0x42, count: 400), token: token))
    let packetHash = try #require(store.state.pendingDataReceipts.first(where: { $0.value == token })?.key)
    await advance(clock, proofAfter, store)
    #expect(store.state.pendingDataReceipts[packetHash] == token, "the receipt is still pending")
    let proof = try! Packet(headerType: .header1, packetType: .proof, transportType: .broadcast,
                            destinationType: .link, context: .none, contextFlag: false, hops: 0,
                            destinationHash: store.state.linkID, transportId: nil,
                            payload: packetHash + owner.sign(packetHash)).packed()
    await store.send(.received(proof))
    await store.receive(.delegate(.packetDelivered(token: token)))
    await store.send(.close)
}

/// IS-25: a sync `/get` reached the node 32 s after it was sent on LongFast; on MeshCore 8-10 s, its
/// 230 B answer two 2.5 s fragments later (traced, task-8-report fix round 2): 15 s allowed.
@Test(arguments: [(longFast, 33), (meshCore, 15)])
@MainActor func aRequestOnAPacedRadioWaitsForItsAnswer(bitrate: Int, answerAfter: Int) async throws {
    let clock = TestClock<Duration>()
    let (store, _, _) = await pacedInitiator(owner: Identity(), bitrate: bitrate, clock: clock)
    await store.send(.sendRequest(path: "/get", data: MsgPack.encode(.null)))
    let requestID = try #require(store.state.pendingRequests.first)
    await advance(clock, answerAfter, store)
    #expect(store.state.pendingRequests.contains(requestID), "the request is still pending")
    let body = MsgPack.encode(.array([.bin(requestID), .bin(Data("answer".utf8))]))
    let response = try! Packet(headerType: .header1, packetType: .data, transportType: .broadcast,
                               destinationType: .link, context: .response, contextFlag: false, hops: 0,
                               destinationHash: store.state.linkID, transportId: nil,
                               payload: Link.encrypt(body, sessionKey: store.state.sessionKey)).packed()
    await store.send(.received(response))
    await store.receive { if case .delegate(.responseReceived(requestID, _)) = $0 { return true }; return false }
    await store.send(.close)
}

/// The cost side: on LongFast the initiator keeps the link alive at reference's cadence for that
/// rtt, KEEPALIVE_MAX 360 s (Link.py:883), not every 5 s, which put one 8 s fragment on the air
/// every 5 s for as long as the link was up (the queue grew by one fragment per 5 s while it drained
/// one per 8 s, delaying the traffic behind it).
@Test @MainActor func aPacedLinkKeepsAliveAtReferencesCadence() async {
    let clock = TestClock<Duration>()
    let (store, _, _) = await pacedInitiator(owner: Identity(), bitrate: longFast, clock: clock)
    #expect(store.state.effectiveKeepalive == 360)
    #expect(store.state.staleTime == 720)
    await store.send(.close)
}

/// The responder must not reap a link the initiator keeps alive at that cadence: the LRRTT carries
/// the floored rtt, and the responder takes at least it (reference `max(measured, rtt)`, Link.py:608).
@Test @MainActor func theLRRTTCarriesTheTimersRtt() async throws {
    let clock = TestClock<Duration>()
    let owner = Identity()
    var state = LinkSession.State(initiatorTo: Identity(publicKey: owner.publicKey)!,
                                  destinationHash: Data(repeating: 0x55, count: 16), interfaceID: InterfaceID("radio"))
    state.interfaceBitrate = longFast
    let store = TestStore(initialState: state) { LinkSession() } withDependencies: {
        $0.date = .constant(pacedEpoch); $0.continuousClock = clock; $0.uuid = .incrementing
    }
    store.exhaustivity = .off
    await store.send(.establish)
    _ = await nextTransmit(store)
    let proof = Link.buildProof(linkID: store.state.linkID, responderEphemeral: Identity(), destinationIdentity: owner)
    await store.send(.received(try Packet(headerType: .header1, packetType: .proof, transportType: .broadcast,
                                          destinationType: .link, context: .linkRequestProof, contextFlag: false,
                                          hops: 0, destinationHash: store.state.linkID, transportId: nil,
                                          payload: proof).packed()))
    let lrrtt = try #require(Packet(raw: await nextTransmit(store)))
    #expect(lrrtt.context == .linkRequestRTT)
    let plain = try #require(Link.decrypt(lrrtt.payload, sessionKey: store.state.sessionKey))
    let sent = try #require(MsgPack.decodeDouble(plain))
    #expect(sent == store.state.timingRTT)
    #expect(sent > 8)
    await store.send(.close)
}

/// I4: the channel takes the timers' rtt too. Reference's Channel reads `link.rtt` for its window
/// tier (Channel.py:249-252, RTT_SLOW 1.45 s) and its retry timeout
/// (`1.5^(tries-1) · max(rtt · 2.5, 0.025) · (len(tx_ring) + 1.5)`, Channel.py:461-463), and on a
/// paced radio that rtt carries the pacing. Measured ≈0 s, the channel opened at the medium
/// window and resent an envelope after 62.5 ms; at the 8.08 s floor it opens at the slow window of
/// one and waits 8.08 · 2.5 · 2.5 ≈ 50.5 s.
@Test @MainActor func aPacedLinksChannelUsesTheTimersRtt() async throws {
    let clock = TestClock<Duration>()
    let (store, _, _) = await pacedInitiator(owner: Identity(), bitrate: longFast, clock: clock)
    let rtt = try #require(store.state.timingRTT)
    await store.send(.openChannel)
    let channel = try #require(store.state.channel)
    #expect(channel.window.window == 1 && channel.window.windowMax == 1)
    let type = try #require(ChannelMessageType(0x0101))
    await store.send(.registerChannelMessageType(type))
    await store.send(.sendChannelMessage(type: type, payload: Data("hi".utf8), token: Data("t".utf8)))
    let sent = try #require(store.state.channel?.tx.first)
    #expect(abs(sent.timeout - rtt * 2.5 * 2.5) < 1e-9)
    // A stream writer's close waits for the full window `link.rtt · len(tx_ring)` (Buffer.py:270-280):
    // 8.08 s here, not 0.
    await store.send(.closeStreamWriter(streamID: 1, token: Data("eof".utf8)))
    await advance(clock, 7, store)
    #expect(store.state.channel?.pendingStreamEOFs.count == 1, "still waiting at 7 s")
    await advance(clock, 2, store)
    #expect(store.state.channel?.pendingStreamEOFs.isEmpty == true, "tried once the wait ran out")
    await store.send(.close)
}

/// M3: a request too large for a packet goes as a Resource whose advertisement waits the request's
/// own timeout, `rtt · 6 + RESPONSE_MAX_GRACE_TIME · 1.125` (Link.py:577, passed at :592 and kept
/// as `self.timeout`, Resource.py:386), plus PROCESSING_GRACE (:590): 12.25 s at rtt 0, not 1 s.
@Test @MainActor func aRequestSentAsAResourceWaitsTheRequestsTimeoutForItsAdvertisement() async throws {
    let clock = TestClock<Duration>()
    let (store, _, _) = await pacedInitiator(owner: Identity(), bitrate: nil, clock: clock)
    #expect(store.state.timingRTT == 0)
    await store.send(.sendRequest(path: "/big", data: MsgPack.encode(.bin(Data(repeating: 0x5A, count: 2_000)))))
    // The Resource is prepared away from the reducer and advertised when that is done.
    await store.receive { if case .transfer(.element(_, .prepared)) = $0 { return true }; return false }
    let transfer = try #require(store.state.transfers.first)
    #expect(transfer.advertisement?.requestID != nil)
    await clock.advance(by: .milliseconds(12_200))
    await store.skipReceivedActions(strict: false)
    #expect(store.state.transfers.first?.advRetriesLeft == ResourceTransfer.Const.maxAdvRetries)
    await clock.advance(by: .milliseconds(100))
    await store.skipReceivedActions(strict: false)
    #expect(store.state.transfers.first?.advRetriesLeft == ResourceTransfer.Const.maxAdvRetries - 1)
    await store.send(.close)
}

/// The guard: on TCP (10 Mbit/s) the floor is 0.16 ms, so the receipt still fails at 11.25 s, the
/// keepalive is still 5 s and the stale time 60 s.
@Test @MainActor func aFastLinksTimersAreUnchanged() async {
    let clock = TestClock<Duration>()
    let (store, _, _) = await pacedInitiator(owner: Identity(), bitrate: 10_000_000, clock: clock)
    #expect(store.state.effectiveKeepalive == 5)
    #expect(store.state.staleTime == 60)
    let token = Data("t".utf8)
    await store.send(.sendWithReceipt(data: Data(repeating: 0x42, count: 400), token: token))
    await clock.advance(by: .milliseconds(11_250))
    await store.skipReceivedActions(strict: false)
    #expect(store.state.pendingDataReceipts.values.contains(token))
    await clock.advance(by: .milliseconds(2))
    await store.receive(.delegate(.packetDeliveryFailed(token: token)))
    await store.send(.close)
}
