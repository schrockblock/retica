import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCATransport
@testable import ReTiCA

// A hub answers a client's path request for the client's OWN destination with the announce it
// cached (RNS 1.6 Transport.py:3809-3871, sent at :921-954 as a PATH_RESPONSE on the asking interface
// only). That answer is the only way a client can tell the hub heard its announce. These tests pin
// what Transport does with it, the per-interface path request that asks for it, and that ReTiCA's own
// relay answers such a request as reference does.

private let hub = InterfaceID("tcp:hub")
private let lan = InterfaceID("auto:en0/fe80::2")

/// Transport, with every frame it transmits recorded in order.
private struct Recording: Reducer {
    let sent: LockIsolated<[Sent]>
    struct Sent: Sendable {
        let interface: InterfaceID
        let raw: Data
        var packet: Packet { Packet(raw: raw)! }
    }

    var body: some Reducer<Transport.State, Transport.Action> {
        Reduce { _, action in
            if case let .delegate(.transmit(id, raw)) = action, Packet(raw: raw) != nil {
                sent.withValue { $0.append(Sent(interface: id, raw: raw)) }
            }
            return .none
        }
        Transport()
    }
}

@MainActor
private func makeStore(_ sent: LockIsolated<[Recording.Sent]>) -> TestStore<Transport.State, Transport.Action> {
    let draws = LockIsolated<UInt8>(0)
    let store = TestStore(initialState: Transport.State()) { Recording(sent: sent) } withDependencies: {
        $0.continuousClock = ImmediateClock()
        $0.transportDate = .constant(Date(timeIntervalSince1970: 1_700_000_000))
        // A different byte string on every draw, so two path requests carry two tags.
        $0.randomBytes = RandomBytesGenerator { count in
            let n = draws.withValue { value -> UInt8 in
                value &+= 1
                return value
            }
            return Data(repeating: n, count: count)
        }
    }
    store.exhaustivity = .off
    return store
}

/// What a transport hub sends back for `ours`: the cached announce, HEADER_2 with its transport id,
/// context PATH_RESPONSE (RNS 1.6 Transport.py:940-948).
private func pathResponse(replaying ours: Packet, hops: UInt8 = 1) -> Data {
    try! Packet(headerType: .header2, packetType: .announce, transportType: .transport,
                destinationType: ours.destinationType, context: .pathResponse, contextFlag: ours.contextFlag,
                hops: hops, destinationHash: ours.destinationHash,
                transportId: Data(repeating: 0x77, count: 16), payload: ours.payload).packed()
}

/// Registers `dest`, connects the hub, announces once and returns the announce as sent.
@MainActor
private func announceOurselves(_ store: TestStore<Transport.State, Transport.Action>, _ dest: Destination,
                               _ sent: LockIsolated<[Recording.Sent]>) async -> Packet {
    await store.send(.interfaceConnected(hub, .tcpClient))
    await store.send(.registerLocalDestination(dest))
    await store.send(.announce(destinationHash: dest.hash, appData: Data("me".utf8)))
    await store.skipReceivedActions(strict: false)
    return sent.value.last { $0.packet.packetType == .announce }!.packet
}

@Suite @MainActor struct OwnAnnounceEchoTests {

    /// Our own announce coming back as a path response on interface X is reported as an echo on X,
    /// and nothing else happens: no path to ourselves, no relay, no table touched.
    @Test func aPathResponseCarryingOurOwnAnnounceIsReportedAsAnEchoAndChangesNothing() async {
        let me = Identity()
        let dest = Destination(kind: .single, direction: .in, appName: "app", aspects: ["svc"], identity: me)!
        let sent = LockIsolated<[Recording.Sent]>([])
        let store = makeStore(sent)
        let ours = await announceOurselves(store, dest, sent)
        let before = store.state
        let transmitted = sent.value.count

        await store.send(.received(hub, pathResponse(replaying: ours)))
        store.exhaustivity = .on
        await store.receive(.delegate(.ownAnnounceEchoed(destinationHash: dest.hash, interfaceID: hub)))
        #expect(store.state == before, "no table changes")
        #expect(sent.value.count == transmitted, "nothing is sent")
    }

    /// Not an echo: a plain rebroadcast of our announce (a neighbour passing it on is not an answer
    /// to our request), and a path response naming our hash that our identity did not sign.
    @Test(arguments: ["rebroadcast", "forged"])
    func aCopyThatIsNotAPathResponseOrNotSignedByUsIsNotAnEcho(kind: String) async {
        let me = Identity()
        let dest = Destination(kind: .single, direction: .in, appName: "app", aspects: ["svc"], identity: me)!
        let sent = LockIsolated<[Recording.Sent]>([])
        let store = makeStore(sent)
        let ours = await announceOurselves(store, dest, sent)
        let copy: Data
        if kind == "rebroadcast" {
            copy = try! Packet(headerType: .header2, packetType: .announce, transportType: .transport,
                               destinationType: ours.destinationType, context: .none, contextFlag: ours.contextFlag,
                               hops: 1, destinationHash: ours.destinationHash,
                               transportId: Data(repeating: 0x77, count: 16), payload: ours.payload).packed()
        } else {
            let other = Identity()
            let otherDest = Destination(kind: .single, direction: .in, appName: "app", aspects: ["svc"], identity: other)!
            let payload = Announce.buildPayload(identity: other, destinationHash: dest.hash, nameHash: otherDest.nameHash,
                                                randomHash: Announce.randomHash(now: 1, randomPrefix: Data(count: 5)))
            var forged = ours
            forged.payload = payload
            copy = pathResponse(replaying: forged)
        }
        let before = store.state
        await store.send(.received(hub, copy))
        // Exhaustive from here with nothing received: a stray delegate fails at teardown.
        store.exhaustivity = .on
        #expect(store.state == before)
    }

    /// The probe's request: one path request on the named interface only, a fresh tag each time (a
    /// hub drops a repeated destination+tag, RNS 1.6 Transport.py:2088-2097), and nothing at all when
    /// that interface is not connected.
    @Test func aPathRequestOnOneInterfaceGoesOutThereOnlyWithAFreshTagEachTime() async {
        let target = Data(repeating: 0xAB, count: 16)
        let sent = LockIsolated<[Recording.Sent]>([])
        let store = makeStore(sent)
        await store.send(.interfaceConnected(hub, .tcpClient))
        await store.send(.interfaceConnected(lan, .auto))
        await store.send(.requestPathOn(interface: hub, destinationHash: target))
        await store.send(.requestPathOn(interface: hub, destinationHash: target))
        await store.send(.requestPathOn(interface: InterfaceID("tcp:gone"), destinationHash: target))
        await store.skipReceivedActions(strict: false)

        let requests = sent.value.filter { $0.packet.destinationHash == Transport.pathRequestDestinationHash }
        #expect(requests.map(\.interface) == [hub, hub])
        #expect(requests.allSatisfy { $0.packet.payload.count == Transport.pathRequestLength })
        #expect(requests.allSatisfy { Data($0.packet.payload.prefix(16)) == target })
        let tags = requests.map { Data($0.packet.payload.suffix(16)) }
        #expect(tags.count == 2 && tags[0] != tags[1], "each request carries its own tag")
    }

    /// ReTiCA's relay (the scenario harness's hub) answers a client asking for the client's own
    /// destination on the interface the path came from, as reference does: the loop guard compares
    /// the requestor's id with the next hop (Transport.py:3825), and a client's next hop is its own
    /// destination hash, never its sender id.
    @Test func aRelayAnswersAClientAskingForItsOwnDestinationOnTheInterfaceItHeardItOn() async {
        let client = Identity()
        let dest = Destination(kind: .single, direction: .in, appName: "app", aspects: ["svc"], identity: client)!
        let payload = Announce.buildPayload(identity: client, destinationHash: dest.hash, nameHash: dest.nameHash,
                                            randomHash: Announce.randomHash(now: 1_700_000_000, randomPrefix: Data(count: 5)))
        let announce = try! Packet.announce(from: dest, payload: payload).packed()
        let sent = LockIsolated<[Recording.Sent]>([])
        let store = makeStore(sent)
        await store.send(.interfaceConnected(hub, .tcp))
        await store.send(.interfaceConnected(lan, .auto))
        await store.send(.setTransportIdentity(Identity()))
        await store.send(.received(hub, announce))
        await store.skipReceivedActions(strict: false)
        sent.setValue([])

        let senderID = Data(repeating: 0x42, count: 16)
        let request = try! Packet(headerType: .header1, packetType: .data, transportType: .broadcast,
                                  destinationType: .plain, context: .none, contextFlag: false, hops: 0,
                                  destinationHash: Transport.pathRequestDestinationHash, transportId: nil,
                                  payload: dest.hash + senderID + Data(repeating: 0x01, count: 16)).packed()
        await store.send(.received(hub, request))
        await store.skipReceivedActions(strict: false)

        // (Its own rebroadcast of the announce to the LAN may land here too; only path responses count.)
        let answers = sent.value.filter {
            $0.packet.packetType == .announce && $0.packet.destinationHash == dest.hash
                && $0.packet.context == .pathResponse
        }
        #expect(answers.map(\.interface) == [hub])
        #expect(answers.first?.packet.payload == Packet(raw: announce)?.payload)
    }
}
