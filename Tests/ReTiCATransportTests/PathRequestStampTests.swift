import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCATransport
@testable import ReTiCA

// RNS 1.6.0 path requests (Transport.py:3685-3722, 3975-4050). A request is always
// `destination + sender ID + tag` (48 bytes); with stamping on it also carries the 16-byte extension
// `0xC1, flags, stamp` (64 bytes), the stamp mined over `destination + tag`. A relay forwards the
// extension it received, and while stamping marks an unstamped request with `0xC1 0xFF` and 14 zero
// bytes (Transport.py:3935-3936, 3955-3956).

private let tag = Data(repeating: 0xAB, count: 16)
private let destHash = Data(repeating: 0x22, count: 16)

/// Every `.delegate(.transmit)` the store sees, and every finished stamp search, counted in a
/// wrapping reducer: a `receive` predicate cannot count what an earlier `send` skipped.
private final class Recorder: Sendable {
    let transmits = LockIsolated<[(InterfaceID, Data)]>([])
    let searchesEnded = LockIsolated(0)

    var payloads: [Data] { transmits.value.compactMap { Packet(raw: $0.1)?.payload } }
}

@MainActor
private func makeStore(_ initial: Transport.State = Transport.State(), clock: TestClock<Duration> = TestClock(),
                       recorder: Recorder = Recorder(),
                       randomBytes: RandomBytesGenerator = RandomBytesGenerator { _ in tag },
                       pathRequestStampGenerator: PathRequestStampGenerator? = nil)
    -> TestStore<Transport.State, Transport.Action> {
    let store = TestStore(initialState: initial) {
        CombineReducers {
            Reduce<Transport.State, Transport.Action> { _, action in
                if case let .delegate(.transmit(id, raw)) = action { recorder.transmits.withValue { $0.append((id, raw)) } }
                if case .pathRequestStampSearchEnded = action { recorder.searchesEnded.withValue { $0 += 1 } }
                return .none
            }
            Transport()
        }
    } withDependencies: {
        $0.randomBytes = randomBytes
        $0.continuousClock = clock
        $0.transportDate = .constant(Date(timeIntervalSince1970: 1000))
        if let pathRequestStampGenerator { $0.pathRequestStampGenerator = pathRequestStampGenerator }
    }
    store.exhaustivity = .off
    return store
}

/// The next path request the store transmits.
@MainActor
private func nextPathRequest(_ store: TestStore<Transport.State, Transport.Action>) async -> Packet? {
    let captured = LockIsolated<Data?>(nil)
    await store.receive({ action in
        guard case let .delegate(.transmit(_, raw)) = action,
              Packet(raw: raw)?.destinationHash == Transport.pathRequestDestinationHash else { return false }
        captured.setValue(raw)
        return true
    }, timeout: .seconds(30))
    return captured.value.flatMap { Packet(raw: $0) }
}

private func pathRequest(_ payload: Data) -> Data {
    try! Packet(headerType: .header1, packetType: .data, transportType: .broadcast,
                destinationType: .plain, context: .none, contextFlag: false, hops: 0,
                destinationHash: Transport.pathRequestDestinationHash, transportId: nil,
                payload: payload).packed()
}

/// A real RNS 1.6.0 path request pair: see Vectors/generate_path_request_fixtures.py.
private struct Fixture: Decodable {
    let identity_private_key: String
    let app_name: String
    let aspects: [String]
    let destination_hash: String
    let transport_id: String
    let tag: String
    let ext_payload: String
    let pr_cost: Double
    let path_request_destination_hash: String
    let stamped_raw: String
    let unstamped_raw: String

    var destinationHash: Data { Data(hexString: destination_hash)! }
    var requestTag: Data { Data(hexString: tag)! }
    var ext: Data { Data(hexString: ext_payload)! }
    var stampedRaw: Data { Data(hexString: stamped_raw)! }
    var unstampedRaw: Data { Data(hexString: unstamped_raw)! }

    static func load() throws -> Fixture {
        let url = try #require(Bundle.module.url(forResource: "path_request_fixtures", withExtension: "json"))
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }

    func destination() throws -> Destination {
        let identity = try #require(Identity(privateKey: Data(hexString: identity_private_key)!))
        let dest = try #require(Destination(kind: .single, direction: .in, appName: app_name, aspects: aspects,
                                            identity: identity))
        try #require(dest.hash == destinationHash)
        return dest
    }
}

/// A local destination of our own, and path requests for it of any payload length.
private func ownedDestination() -> Destination {
    Destination(kind: .single, direction: .in, appName: "retica", aspects: ["owned"], identity: Identity())!
}

private func isPathResponse(_ raw: Data, for dest: Data) -> Bool {
    guard let p = Packet(raw: raw) else { return false }
    return p.packetType == .announce && p.context == .pathResponse && p.destinationHash == dest
}

@Suite @MainActor struct PathRequestStampTests {
    @Test func aPathRequestAlwaysCarriesASenderID() async throws {
        #expect(Transport.State().stampPathRequests == false, "1.6.0 does not stamp by default")
        #expect(Transport.State().pathRequestSenderID == nil, "drawn at the first request, not at construction")
        // The tag is the first draw and the sender ID the second: told apart by their bytes.
        let senderID = Data(repeating: 0x5E, count: 16)
        let draws = LockIsolated(0)
        let store = makeStore(randomBytes: RandomBytesGenerator { _ in
            draws.withValue { $0 += 1; return $0 == 2 ? senderID : tag }
        })
        await store.send(.interfaceConnected(InterfaceID("i0")))
        await store.send(.requestPath(destinationHash: destHash))
        let request = try #require(await nextPathRequest(store))
        #expect(request.payload.count == 48)
        #expect(Data(request.payload.prefix(16)) == destHash)
        #expect(Data(request.payload.dropFirst(16).prefix(16)) == senderID,
                "a leaf has no transport identity, so it sends a sender ID from the randomBytes dependency")
        #expect(Data(request.payload.dropFirst(32)) == tag)
        #expect(store.state.pathRequestSenderID == senderID)
        // Kept: a second request reuses it (draws only the tag).
        await store.send(.requestPath(destinationHash: Data(repeating: 0x23, count: 16)))
        let second = try #require(await nextPathRequest(store))
        #expect(Data(second.payload.dropFirst(16).prefix(16)) == senderID)
        #expect(draws.value == 3)
    }

    @Test func aTransportIdentityIsTheSenderIDAndNothingIsDrawnForIt() async throws {
        let relay = Identity()
        let draws = LockIsolated(0)
        let store = makeStore(randomBytes: RandomBytesGenerator { _ in draws.withValue { $0 += 1 }; return tag })
        await store.send(.interfaceConnected(InterfaceID("i0")))
        await store.send(.setTransportIdentity(relay))
        await store.send(.requestPath(destinationHash: destHash))
        let request = try #require(await nextPathRequest(store))
        #expect(Data(request.payload.dropFirst(16).prefix(16)) == relay.hash)
        #expect(draws.value == 1, "only the tag")
        #expect(store.state.pathRequestSenderID == nil)
    }

    @Test func withNoInterfaceThereIsNoStampSearchButThePendingEntryIsWritten() async {
        var initial = Transport.State()
        initial.stampPathRequests = true
        initial.pathRequestValue = 100        // a search that started would still be running at `finish`
        let store = makeStore(initial)
        await store.send(.requestPath(destinationHash: destHash))
        #expect(store.state.pathRequests[destHash] != nil)
        #expect(store.state.stampingPathRequests.isEmpty, "no interface to send on, so nothing to search for")
        store.exhaustivity = .on
        await store.finish()
    }

    @Test func aCancelledSearchesLateEndDoesNotDisturbTheNewSearchForTheSameDestination() async throws {
        let clock = TestClock()
        let recorder = Recorder()
        var initial = Transport.State()
        initial.stampPathRequests = true
        initial.pathRequestValue = 100
        let draws = LockIsolated(0)
        let neverFinds = SearchGate()           // both searches run until cancelled or timed out
        let store = makeStore(initial, clock: clock, recorder: recorder, randomBytes: RandomBytesGenerator { n in
            Data(repeating: UInt8(draws.withValue { $0 += 1; return $0 }), count: n)
        }, pathRequestStampGenerator: neverFinds.pathRequest)
        await store.send(.interfaceConnected(InterfaceID("i0")))
        await store.send(.requestPath(destinationHash: destHash))
        let oldTag = try #require(store.state.stampingPathRequests[destHash])
        await store.send(.cancelPathRequestStamps)
        await store.send(.requestPath(destinationHash: destHash))
        let newTag = try #require(store.state.stampingPathRequests[destHash])
        #expect(newTag != oldTag)
        // The old search had already queued its end when it was cancelled.
        let oldRequest = destHash + Data(repeating: 1, count: 16) + oldTag
        await store.send(.pathRequestStampSearchEnded(destinationHash: destHash, tag: oldTag, request: oldRequest))
        #expect(store.state.stampingPathRequests[destHash] == newTag, "the new search is still the one recorded")
        #expect(recorder.payloads.isEmpty, "the old search's request is not transmitted")
        let newRequest = destHash + Data(repeating: 1, count: 16) + newTag
        await store.send(.pathRequestStampSearchEnded(destinationHash: destHash, tag: newTag, request: newRequest))
        await store.skipReceivedActions(strict: false)
        #expect(store.state.stampingPathRequests.isEmpty)
        #expect(recorder.payloads == [newRequest], "the new search transmits its own request, once")
        // Let the still-running search time out.
        await Task.megaYield()
        await clock.advance(by: .seconds(15))
        store.exhaustivity = .off
        await store.finish()
        #expect(recorder.payloads == [newRequest])
    }

    /// The race the hand-injected test above cannot reach: a search that FINISHES (returns a good stamp)
    /// after `.cancelPathRequestStamps` cancelled it, because its generator ignores cancellation, must
    /// still deliver no end action and transmit nothing (the `Task.isCancelled` guard in
    /// `startPathRequestStampSearch`). The guard is belt and braces: TCA's `Send` also drops an action
    /// sent from a cancelled task (Effect.swift:192), so this pins the behaviour, and the mutation that
    /// breaks it is the cancellation itself.
    @Test func aSearchThatFinishesAfterItsCancelDeliversNoEndAndSendsNothing() async throws {
        let started = LockIsolated(false)
        let release = LockIsolated(false)
        let returned = LockIsolated(false)
        let recorder = Recorder()
        var initial = Transport.State()
        initial.stampPathRequests = true
        let store = makeStore(initial, recorder: recorder, pathRequestStampGenerator: PathRequestStampGenerator { _, _ in
            started.setValue(true)
            // Deliberately ignores cancellation: it waits for the test, then returns a full-length stamp.
            while !release.value { try? await Task.sleep(for: .milliseconds(2)) }
            returned.setValue(true)
            return Data(repeating: 9, count: NetworkStamp.stampLength)
        })
        await store.send(.interfaceConnected(InterfaceID("i0")))
        await store.send(.requestPath(destinationHash: destHash))
        for _ in 0..<5000 where !started.value { try await Task.sleep(for: .milliseconds(2)) }
        try #require(started.value, "the search never started")
        await store.send(.cancelPathRequestStamps)
        release.setValue(true)
        for _ in 0..<5000 where !returned.value { try await Task.sleep(for: .milliseconds(2)) }
        try #require(returned.value, "the generator never returned")
        store.exhaustivity = .on
        await store.finish(timeout: .seconds(30))
        #expect(recorder.searchesEnded.value == 0, "a cancelled search delivered its end")
        #expect(recorder.payloads.isEmpty, "a cancelled search's request was transmitted")
    }

    @Test func aStampedPathRequestIs64BytesAndValidates() async throws {
        var initial = Transport.State()
        initial.stampPathRequests = true
        #expect(initial.pathRequestValue == 15.8)
        // The stamp is the subject: the live search, at the default value.
        let store = makeStore(initial, pathRequestStampGenerator: .liveValue)
        await store.send(.interfaceConnected(InterfaceID("i0")))
        await store.send(.requestPath(destinationHash: destHash))
        let request = try #require(await nextPathRequest(store))
        let payload = request.payload
        try #require(payload.count == 64)
        #expect(Data(payload.prefix(16)) == destHash)
        #expect(Data(payload.dropFirst(16).prefix(16)) == store.state.pathRequestSenderID)
        #expect(store.state.pathRequestSenderID?.count == 16)
        #expect(Data(payload.dropFirst(32).prefix(16)) == tag)
        #expect(payload[payload.startIndex + 48] == 0xC1)
        #expect(payload[payload.startIndex + 49] == 0x00, "flags 0x00 mark a real stamp")
        let stamp = Data(payload.dropFirst(50))
        #expect(stamp.count == 14)
        // A random 14 bytes meet 15.8 about one time in 57,000.
        #expect(NetworkStamp.isValid(stamp: stamp, cost: 15.8, material: destHash + tag))
        #expect(store.state.stampingPathRequests.isEmpty)
    }

    @Test func anUnansweredStampSearchGivesUpAfter15SecondsAndSendsNothing() async {
        let clock = TestClock()
        let recorder = Recorder()
        var initial = Transport.State()
        initial.stampPathRequests = true
        initial.pathRequestValue = 100
        let neverFinds = SearchGate()         // the search cannot finish; only the timeout ends it
        let store = makeStore(initial, clock: clock, recorder: recorder, pathRequestStampGenerator: neverFinds.pathRequest)
        await store.send(.interfaceConnected(InterfaceID("i0")))
        await store.send(.requestPath(destinationHash: destHash))
        #expect(store.state.pathRequests[destHash] != nil,
                "set before the search, so the answering announce is exempt from ingress holding")
        #expect(Set(store.state.stampingPathRequests.keys) == [destHash])
        // `advance` wakes only sleeps already registered: let the search's timeout sleep register.
        await Task.megaYield()
        await clock.advance(by: .seconds(14.9))
        #expect(Set(store.state.stampingPathRequests.keys) == [destHash], "still searching before the timeout")
        await clock.advance(by: .seconds(0.1))
        await store.receive({ if case .pathRequestStampSearchEnded = $0 { return true }; return false },
                            timeout: .seconds(5))
        #expect(store.state.stampingPathRequests.isEmpty)
        #expect(recorder.transmits.value.isEmpty, "a search that runs out sends nothing")
        store.exhaustivity = .on
        await store.finish()
    }

    @Test func aSecondRequestWhileSearchingDoesNotStartAnotherSearch() async {
        let clock = TestClock()
        let recorder = Recorder()
        var initial = Transport.State()
        initial.stampPathRequests = true
        initial.pathRequestValue = 100
        let neverFinds = SearchGate()
        let store = makeStore(initial, clock: clock, recorder: recorder, pathRequestStampGenerator: neverFinds.pathRequest)
        await store.send(.interfaceConnected(InterfaceID("i0")))
        await store.send(.requestPath(destinationHash: destHash))
        await store.send(.requestPath(destinationHash: destHash))
        await clock.advance(by: .seconds(15))
        await store.receive({ if case .pathRequestStampSearchEnded = $0 { return true }; return false },
                            timeout: .seconds(5))
        await clock.advance(by: .seconds(15))
        store.exhaustivity = .on
        await store.finish()
        #expect(recorder.searchesEnded.value == 1)
        #expect(neverFinds.started.value.count == 1, "one search for both requests")
    }

    @Test func cancellingStopsTheSearchAndSendsNothing() async {
        let recorder = Recorder()
        var initial = Transport.State()
        initial.stampPathRequests = true
        initial.pathRequestValue = 100
        let neverFinds = SearchGate()
        let store = makeStore(initial, recorder: recorder, pathRequestStampGenerator: neverFinds.pathRequest)
        await store.send(.interfaceConnected(InterfaceID("i0")))
        await store.send(.requestPath(destinationHash: destHash))
        #expect(Set(store.state.stampingPathRequests.keys) == [destHash])
        await neverFinds.waitForStarts(1)
        await store.send(.cancelPathRequestStamps)
        #expect(store.state.stampingPathRequests.isEmpty)
        // A search still running (it never finds) would keep its effect alive past `finish`.
        store.exhaustivity = .on
        await store.finish()
        #expect(neverFinds.cancelled.value == neverFinds.started.value, "the search was cancelled")
        #expect(recorder.transmits.value.isEmpty)
    }

    @Test func aStampedInboundRequestIsAnsweredWithTheRightTag() async throws {
        let f = try Fixture.load()
        #expect(Transport.pathRequestDestinationHash == Data(hexString: f.path_request_destination_hash)!)
        // Our validator agrees with the reference's on the reference's stamp.
        #expect(NetworkStamp.isValid(stamp: Data(f.ext.dropFirst(2)), cost: f.pr_cost,
                                     material: f.destinationHash + f.requestTag))
        let dest = try f.destination()
        let recorder = Recorder()
        let store = makeStore(recorder: recorder)
        await store.send(.registerLocalDestination(dest))
        await store.send(.received(InterfaceID("in"), f.stampedRaw))
        // The tag is bytes 32..<48, not everything after the sender ID: the unstamped request with
        // the same tag is a duplicate and goes unanswered.
        await store.send(.received(InterfaceID("in"), f.unstampedRaw))
        // A fresh tag is answered, so any answer to the duplicate would already have been seen.
        await store.send(.received(InterfaceID("in"), pathRequest(f.destinationHash + Data(repeating: 1, count: 32))))
        await store.skipReceivedActions(strict: false)
        let answers = recorder.transmits.value.filter { isPathResponse($0.1, for: dest.hash) }
        #expect(answers.count == 2)
        #expect(answers.allSatisfy { $0.0 == InterfaceID("in") })
    }

    @Test func aRelayForwardsTheExtensionUnchanged() async throws {
        let f = try Fixture.load()
        for stamping in [false, true] {
            let relay = Identity()
            let recorder = Recorder()
            var initial = Transport.State()
            initial.stampPathRequests = stamping
            let store = makeStore(initial, recorder: recorder)
            await store.send(.interfaceConnected(InterfaceID("i0")))
            await store.send(.interfaceConnected(InterfaceID("i1")))
            await store.send(.setTransportIdentity(relay))
            await store.send(.setRecursivePathRequests(true))
            await store.send(.received(InterfaceID("i0"), f.stampedRaw))
            await store.skipReceivedActions(strict: false)
            let forwarded = recorder.transmits.value
            #expect(forwarded.count == 1, "stamping \(stamping)")
            #expect(forwarded.first?.0 == InterfaceID("i1"))
            let payload = forwarded.first.flatMap { Packet(raw: $0.1)?.payload }
            #expect(payload == f.destinationHash + relay.hash + f.requestTag + f.ext,
                    "stamping \(stamping): the received extension, byte for byte")
        }
    }

    @Test func aRelayMarksAnUnstampedRequestLenientlyOnlyWhenStamping() async throws {
        let f = try Fixture.load()
        for stamping in [false, true] {
            let relay = Identity()
            let recorder = Recorder()
            var initial = Transport.State()
            initial.stampPathRequests = stamping
            let store = makeStore(initial, recorder: recorder)
            await store.send(.interfaceConnected(InterfaceID("i0")))
            await store.send(.interfaceConnected(InterfaceID("i1")))
            await store.send(.setTransportIdentity(relay))
            await store.send(.setRecursivePathRequests(true))
            await store.send(.received(InterfaceID("i0"), f.unstampedRaw))
            await store.skipReceivedActions(strict: false)
            let payloads = recorder.payloads
            #expect(payloads.count == 1, "stamping \(stamping)")
            let expected = f.destinationHash + relay.hash + f.requestTag
                + (stamping ? Data([0xC1, 0xFF]) + Data(repeating: 0, count: 14) : Data())
            #expect(payloads.first == expected, "stamping \(stamping)")
        }
    }

    @Test func oversizedPathRequestsAreIgnored() async {
        let dest = ownedDestination()
        let recorder = Recorder()
        let store = makeStore(recorder: recorder)
        await store.send(.registerLocalDestination(dest))
        for (n, size) in [65, 80, 400].enumerated() {
            let payload = dest.hash + Data(repeating: UInt8(n + 1), count: size - 16)
            await store.send(.received(InterfaceID("in"), pathRequest(payload)))
        }
        // The largest valid size is answered, so an answer to any oversized one would already be seen.
        await store.send(.received(InterfaceID("in"), pathRequest(dest.hash + Data(repeating: 0x77, count: 48))))
        await store.skipReceivedActions(strict: false)
        #expect(recorder.transmits.value.filter { isPathResponse($0.1, for: dest.hash) }.count == 1)
    }

    @Test func pathRequestsOfAnInvalidSizeAreIgnored() async {
        // Transport.py:2091-2093: only 32 (legacy), 48 and 64 bytes.
        let dest = ownedDestination()
        let recorder = Recorder()
        let store = makeStore(recorder: recorder)
        await store.send(.registerLocalDestination(dest))
        for (n, size) in [17, 31, 33, 47, 49, 63].enumerated() {
            await store.send(.received(InterfaceID("in"), pathRequest(dest.hash + Data(repeating: UInt8(n + 1), count: size - 16))))
        }
        for (n, size) in [32, 48, 64].enumerated() {
            await store.send(.received(InterfaceID("in"), pathRequest(dest.hash + Data(repeating: UInt8(n + 0x40), count: size - 16))))
        }
        await store.skipReceivedActions(strict: false)
        #expect(recorder.transmits.value.filter { isPathResponse($0.1, for: dest.hash) }.count == 3)
    }
}
