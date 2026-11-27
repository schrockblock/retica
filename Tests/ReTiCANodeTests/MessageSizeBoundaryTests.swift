import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCAInterfaces
@testable import ReTiCATransport

// Both sides of every message-size edge where behaviour changes, crossed with topology and the
// recipient's state (online; off, stored on the node and collected later; asleep, pushed), and,
// for the fragment rows, each paced medium. Sizes are `LXMessage.packed.count` without the stamp
// ("+ stamp": the recipient demands a delivery stamp, which adds 34 B). Each cell asserts what the
// person sees, the method, arrival exactly once, and the cost on the wire (packets, parts, HMUs,
// segments, fragments, pushes). Expectations are the reference rules (RNS 1.6.0, LXMF 1.3.0) as
// literal numbers, so changing a production constant moves the scenario, not its oracle. The
// arithmetic for every edge is in `theEdgesAreWhereTheProductionCodePutsThem` and the task 9 report.
//
// MATRIX. Every row below is a parameter-list entry; `theMatrixInTheHeaderIsTheParameterLists`
// fails when a list and this table disagree. Columns: threshold | size | payload | topology or
// state | expected.
//
// Online (MessageSizeBoundaryTests.eachSideOfAnEdgeArrivesOnceByItsMethod):
// | opportunistic | 399 | compressible | sharedSegment | packet |
// | opportunistic | 400 | compressible | sharedSegment | link packet |
// | link packet | 431 | compressible | sharedSegment | link packet |
// | link packet | 431 | incompressible | sharedSegment | link packet |
// | link packet | 432 | compressible | sharedSegment | Resource 1 part, bz2 |
// | link packet | 432 | incompressible | sharedSegment | Resource 2 parts |
// | hashmap | 34283 | incompressible | sharedSegment | Resource 74 parts |
// | hashmap | 34284 | incompressible | sharedSegment | Resource 75 parts, 1 HMU |
// | delivery limit | 1000000 | compressible | sharedSegment | Resource 1 part, bz2 |
// | delivery limit | 1000001 | compressible | sharedSegment | refused (IS-10); first adv Resource 1 part, bz2 |
// | segment | 1048575 | compressible | sharedSegment | refused (IS-10); first adv Resource 1 part, bz2 |
// | segment | 1048576 | compressible | sharedSegment | refused (IS-10); first adv Resource 2 parts, 2 segments, bz2 |
// | opportunistic | 399 | compressible | throughRelay | packet |
// | opportunistic | 400 | compressible | throughRelay | link packet |
// | link packet | 431 | compressible | throughRelay | link packet |
// | link packet | 431 | incompressible | throughRelay | link packet |
// | link packet | 432 | compressible | throughRelay | Resource 1 part, bz2 |
// | link packet | 432 | incompressible | throughRelay | Resource 2 parts |
// | hashmap | 34283 | incompressible | throughRelay | Resource 74 parts |
// | hashmap | 34284 | incompressible | throughRelay | Resource 75 parts, 1 HMU |
// | delivery limit | 1000000 | compressible | throughRelay | Resource 1 part, bz2 |
// | delivery limit | 1000001 | compressible | throughRelay | refused (IS-10); first adv Resource 1 part, bz2 |
// | segment | 1048575 | compressible | throughRelay | refused (IS-10); first adv Resource 1 part, bz2 |
// | segment | 1048576 | compressible | throughRelay | refused (IS-10); first adv Resource 2 parts, 2 segments, bz2 |
// | opportunistic | 399 | compressible | lan | packet |
// | opportunistic | 400 | compressible | lan | link packet |
// | link packet | 431 | compressible | lan | link packet |
// | link packet | 431 | incompressible | lan | link packet |
// | link packet | 432 | compressible | lan | Resource 1 part, bz2 |
// | link packet | 432 | incompressible | lan | Resource 2 parts |
// | hashmap | 34283 | incompressible | lan | Resource 74 parts |
// | hashmap | 34284 | incompressible | lan | Resource 75 parts, 1 HMU |
// | delivery limit | 1000000 | compressible | lan | Resource 1 part, bz2 |
// | delivery limit | 1000001 | compressible | lan | refused (IS-10); first adv Resource 1 part, bz2 |
// | segment | 1048575 | compressible | lan | refused (IS-10); first adv Resource 1 part, bz2 |
// | segment | 1048576 | compressible | lan | refused (IS-10); first adv Resource 2 parts, 2 segments, bz2 |
// | hashmap | 34283 | compressible | sharedSegment | Resource 1 part, bz2 |
// | hashmap | 34284 | compressible | sharedSegment | Resource 1 part, bz2 |
// | opportunistic | 365 + stamp | compressible | sharedSegment | packet |
// | opportunistic | 366 + stamp | compressible | sharedSegment | link packet |
// | link packet | 397 + stamp | compressible | sharedSegment | link packet |
// | link packet | 398 + stamp | compressible | sharedSegment | Resource 1 part, bz2 |
// | opportunistic | 365 + stamp | compressible | throughRelay | packet |
// | opportunistic | 366 + stamp | compressible | throughRelay | link packet |
// | link packet | 397 + stamp | compressible | throughRelay | link packet |
// | link packet | 398 + stamp | compressible | throughRelay | Resource 1 part, bz2 |
// | hashmap | 34249 + stamp | incompressible | sharedSegment | Resource 74 parts |
// | hashmap | 34250 + stamp | incompressible | sharedSegment | Resource 75 parts, 1 HMU |
// | delivery limit | 999966 + stamp | compressible | sharedSegment | Resource 1 part, bz2 |
// | delivery limit | 999967 + stamp | compressible | sharedSegment | refused (IS-10); first adv Resource 1 part, bz2 |
//
// Off (MessageSizeBoundaryOfflineTests; production topology: phones and node behind one relay):
// | opportunistic | 399 | compressible | off, fallback | 526 → Resource 2 parts; collected |
// | opportunistic | 400 | compressible | off, fallback | 542 → Resource 2 parts; collected |
// | propagated cut | 303 | compressible | off, fallback | 430 → link packet; collected |
// | propagated cut | 304 | compressible | off, fallback | 446 → Resource 2 parts; collected |
// | propagated cut | 269 + stamp | compressible | off, fallback | 430 → link packet; collected |
// | propagated cut | 270 + stamp | compressible | off, fallback | 446 → Resource 2 parts; collected |
// | hashmap | 34143 | incompressible | off, fallback | 34270 → Resource 74 parts; collected |
// | hashmap | 34144 | incompressible | off, fallback | 34286 → Resource 75 parts, 1 HMU; collected |
// | PN transfer limit | 256000 | incompressible | off, fallback | 256144 → Resource 553 parts, 7 HMU; collected |
// | PN transfer limit | 256001 | incompressible | off, fallback | 256144 → Resource 553 parts, 7 HMU; collected (IS-11) |
// | pull cap | 999839 | compressible | off, explicit | 999968 → Resource 2156 parts, 29 HMU; collected |
// | pull cap | 999840 | compressible | off, explicit | 999984 → Resource 2156 parts, 29 HMU; kept by the node (IS-12) |
// | pull cap | 999871 | compressible | off, explicit | 1000000 → Resource 2156 parts, 29 HMU; kept by the node (IS-12) |
// | pull cap | 999872 | compressible | off, explicit | 1000016 → Resource 2156 parts, 29 HMU; kept by the node |
// | segment | 1048431 | compressible | off, explicit | 1048560 → Resource 2260 parts, 30 HMU; kept by the node |
// | segment | 1048432 | compressible | off, explicit | 1048576 → Resource 2261 parts, 2 segments, 30 HMU; kept by the node |
//
// Asleep (MessageSizeBoundaryPushTests; production topology, the hub's push batching MODELLED):
// | push | 399 | compressible | asleep | pushed (1 DATA, 1 push), shown from the push |
// | push | 400 | compressible | asleep | not pushed; from the node |
// | push batch | 5 × 399 (483 B packets) | compressible | asleep | pushes 5 |
// | push batch | 6 × 399 (483 B packets) | compressible | asleep | pushes 5 + 1 |
// | push batch | 8 × 120 (211 B packets) | compressible | asleep | pushes 8 |
// | push batch | 9 × 120 (211 B packets) | compressible | asleep | pushes 8 + 1 |
//
// Paced media (MessageSizeBoundaryRadioTests; two nodes on that medium alone):
// | fragments | 111 (195 B packet) | compressible | meshtastic(shortTurbo) | packet, 1 fragment |
// | fragments | 112 (211 B packet) | compressible | meshtastic(shortTurbo) | packet, 2 fragments |
// | fragments | 303 (387 B packet) | compressible | meshtastic(shortTurbo) | packet, 2 fragments |
// | fragments | 304 (403 B packet) | compressible | meshtastic(shortTurbo) | packet, 3 fragments |
// | fragments | 207 (291 B packet) | compressible | meshCore | packet, 2 fragments |
// | fragments | 208 (307 B packet) | compressible | meshCore | packet, 3 fragments |
// | fragments | 271 (355 B packet) | compressible | ble | packet, 2 fragments |
// | fragments | 272 (371 B packet) | compressible | ble | packet, 3 fragments |
// | fragments | 399 (483 B packet) | compressible | rnode | packet, 1 frame |
// | fragments | announce 199 B | n/a | meshtastic(shortTurbo) | 1 fragment |
// | fragments | announce 200 B | n/a | meshtastic(shortTurbo) | 2 fragments |
// | fragments | announce 296 B | n/a | meshCore | 2 fragments |
// | fragments | announce 297 B | n/a | meshCore | 3 fragments |
// | fragments | announce 180 B | n/a | ble | 1 fragment |
// | fragments | announce 181 B | n/a | ble | 2 fragments |
//
// n/a cells, each with its reason:
// - Compression on the opportunistic and link-packet edges: no packet is compressed; bz2 is tried
//   only on a Resource (ResourceTransfer.swift:70-74), and the choice is made on the packed size
//   (LXMessage.py:404-431). The 431/432 rows still run both payloads, since the Resource's parts differ.
// - Compression on the delivery-limit and segment edges: both compare the UNcompressed data size
//   (`get_data_size` = total_size, Resource.py:300/329, 1242-1246; LinkSession.swift:999), so an
//   incompressible payload sits on the same edge and only costs ~2,200 parts more per cell.
// - The compressible hashmap edge's location: it is wherever bz2's output of the message reaches
//   34,283 B, a property of the compressor, not of a constant; the compressible rows show the
//   74-part edge does not apply to 'x' content (1 part either side).
// - Compression on every propagated (off) edge: the container is ciphertext, which bz2 cannot
//   shrink; the content's compressibility never reaches it.
// - Propagated cut, PN limit, pull cap online: no node copy is made while the recipient confirms
//   (the copy is built at `propagationFallbackDue`, after the delivery copy fails).
// - Off and asleep on shared segment and LAN: every off-path edge is on the container or link MDU,
//   which no medium changes (link MTU is not negotiated, Link.swift:16-21); the rows run on the
//   shipping topology (relay). Online rows cover all three topologies.
// - 431/432 off and asleep: both sides need a link, so the delivery copy is link requests either
//   way and the node copy is a Resource either way (containers 558/574): the same as the 400 rows.
//   Covered by ProductionTopologyTests (sizes 431, 432 off).
// - Propagated cut asleep: 303/304 are opportunistic, so the push carries the delivery copy (the
//   399 push row) and the cut applies only to the node copy (the off rows).
// - Hashmap, delivery limit, segment asleep: a Resource needs a link; the hub pushes DATA and
//   LINKREQUEST only (rns-push interface.py:23, 222-224), so nothing carrying it is pushed.
// - PN per-transfer limit against the container (limit × 1000 vs the stored entry + 16): applied
//   only when one node offers to a peer node (LXMPeer.py:364-381); one node here, no peering. GAP.
// - Stamped multi-segment and pull-cap rows: the stamp shifts them by 34 B exactly as on the rows
//   that are run (it is part of `packed`); not run, to keep the 1 MB uploads to six cells.
// - MAX_B64 3500 as an exact byte pair: it bounds a sum of base64 lengths (multiples of 4) of
//   packets that grow in 16 B steps; only the count edge (5 / 6 full packets) is reachable.
// - Fragments on hub, uplink, tcpServer, LAN: no fragmentation (HDLC frames, AutoInterface MTU).
// - MeshCore and BLE one fragment vs two for a message: the smallest message packs to 111 B, a
//   195 B packet, over both 148 and 180; the rows move to the 2 / 3 edge. For an announce on
//   MeshCore likewise (the smallest is 173 B > 148).
// - RNode fragment edge: an RNode carries whole packets (one frame each, up to the 500 B MTU).
// - Radio rows through a relay, off or asleep: relays and nodes are TCP-only in MessagingWorld.

@Suite(.timeLimit(.minutes(20))) @MainActor struct MessageSizeBoundaryTests {

    /// A message on one side of an edge, to a recipient that is online: it arrives once, the sender
    /// is told so once, it went by the method the reference rules give for its size, and the wire
    /// shows that method's cost and nothing more for 90 s after.
    @Test(arguments: OnlineEdge.all)
    func eachSideOfAnEdgeArrivesOnceByItsMethod(_ edge: OnlineEdge) async {
        let world = MessagingWorld()
        let (alice, bob) = await world.sizePair(on: edge.topology, recipientStampCost: edge.stamped ? 1 : nil)
        let content = alice.content(packing: edge.packed, edge.payload, to: bob)
        let keys = LinkKeys()
        let start = world.elapsed
        let sent = await alice.send(content: content, to: bob)
        let ended = await world.advance(upTo: 120, until: {
            keys.harvest([alice])
            return !alice.outcomes(of: sent).isEmpty
        })
        keys.harvest([alice])
        #expect(ended, "no outcome in 120 s")
        let wire = world.wire(from: alice.port, to: bob.address, since: start, keys: keys)
        let outcomes = alice.outcomes(of: sent)
        let expected = Received(content: String(decoding: content, as: UTF8.self), from: alice.address,
                                validated: true, method: edge.method == .opportunistic ? .opportunistic : .direct)

        if case let .resource(_, segments, _, compressed) = edge.method, edge.refusedByReference {
            // What the sender's first advertisement declares does not depend on the answer.
            let first = wire.advertisements.first
            #expect(first?.dataSize == UInt64(edge.total), "the advertisement declares the whole message")
            #expect(first?.totalSegments == UInt64(segments), "\(wire)")
            #expect(first?.isCompressed == compressed)
            withKnownIssue("""
                IS-10: a reference recipient refuses an incoming DIRECT Resource whose data size is over \
                1,000,000 B (LXMRouter.py:2313-2320, delivery_resource_advertised, \
                delivery_per_transfer_limit 1000 KB), so the sender sees REJECTED (LXMessage.py:621-624). \
                ReTiCA's receiver accepts every advertisement (no delivery limit in LXMFNode/LinkSession), \
                so the message arrives and is confirmed.
                """) {
                #expect(outcomes == [.rejected(sent)])
                #expect(bob.inbox.isEmpty)
                #expect(wire.advertisements.count == 1, "\(wire)")
                #expect(wire.parts == 0, "\(wire)")
            }
        } else {
            #expect(outcomes == [.confirmed(sent)])
            #expect(bob.inbox == [expected])
            #expect(wire.method == edge.method, "\(wire)")
            switch edge.method {
            case .opportunistic:
                #expect(wire.packets == 1 && wire.linkRequests == 0, "one packet, no retry: \(wire)")
            case .linkPacket:
                #expect(wire.linkRequests == 1 && wire.linkPackets == 1, "\(wire)")
            case .resource:
                #expect(wire.linkRequests == 1, "\(wire)")
                #expect(wire.advertisements.first?.dataSize == UInt64(edge.total))
            }
        }

        await world.advance(seconds: 90, step: 5)
        #expect(bob.inbox.count <= 1, "never shown twice")
        if !edge.refusedByReference { #expect(bob.inbox.count == 1) }
        #expect(alice.outcomes(of: sent) == outcomes, "nothing more was reported")
        #expect(world.wire(from: alice.port, to: bob.address, since: start, keys: keys) == wire,
                "nothing more was sent")
        await world.shutDown()
    }

    /// Every edge the scenarios sit on, re-derived from the production code's own constants and
    /// builders, against the literal reference value the scenarios assume.
    @Test func theEdgesAreWhereTheProductionCodePutsThem() async {
        let world = MessagingWorld()
        let alice = world.messenger("alice"), bob = world.messenger("bob")
        func message(_ packed: Int, _ payload: Payload = .compressible) -> LXMessage {
            let m = LXMessage.create(source: alice.identity, destinationHash: bob.address,
                                     timestamp: world.now.timeIntervalSince1970, title: Data(),
                                     content: alice.content(packing: packed, payload, to: bob))
            #expect(m.packed.count == packed)
            return m
        }
        // One packet, one link packet.
        #expect(message(399).opportunisticFits && !message(400).opportunisticFits)
        #expect(message(431).packed.count <= Link.mdu && message(432).packed.count > Link.mdu)
        // The propagated container, built by the real helpers with a 32-byte stamp.
        func container(_ packed: Int) -> Int {
            let entry = LXMFPropagation.stamplessEntry(message: message(packed), recipientIdentity: bob.identity,
                                                       ratchet: nil, ephemeralPrivateKey: Data(repeating: 1, count: 32),
                                                       iv: Data(repeating: 2, count: 16)) + Data(count: LXStamper.stampSize)
            return LXMFPropagation.container(timestamp: world.now.timeIntervalSince1970, entries: [entry]).count
        }
        #expect(container(303) == 430 && container(303) <= Link.mdu)
        #expect(container(304) == 446 && container(304) > Link.mdu)
        #expect(container(34_143) == 34_270 && container(34_144) == 34_286)
        #expect(container(256_000) == 256_144)
        #expect(container(1_048_431) == 1_048_560 && container(1_048_432) == 1_048_576)
        #expect(container(1_048_431) <= LinkSession.maxEfficientSize && container(1_048_432) > LinkSession.maxEfficientSize)
        // Parts of a Resource of `size` bytes that bz2 does not shrink.
        func parts(_ size: Int) -> Int {
            Resource.parts(stream: Resource.buildStream(data: SeededBytes.make(size, seed: 9), prefix: Data(count: 4),
                                                        sessionKey: Data(repeating: 3, count: 64)),
                           sdu: LinkSession.resourceSDU).count
        }
        #expect(parts(34_283) == Resource.hashmapMaxLen && parts(34_284) == Resource.hashmapMaxLen + 1)
        #expect(parts(432) == 2 && parts(526) == 2 && parts(446) == 2 && parts(256_144) == 553)
        #expect(parts(999_968) == 2156 && parts(1_048_560) == 2260)
        // One segment.
        #expect(LinkSession.maxEfficientSize == 1_048_575)
        // The node's per-transfer limit and the client's pull cap, in bytes.
        #expect(LXMFPropagation.defaultPropagationTransferLimitKB * 1000 == 256_000)
        #expect(LXMFNode.propagationTransferLimitKB * 1000 == 1_000_000)
        // Radio fragments.
        let landandair = LandandairCodec()
        #expect(landandair.split(Data(count: 199), index: 0).count == 1)
        #expect(landandair.split(Data(count: 200), index: 0).count == 2)
        let scot = ScotMeshRawCodec()
        func meshCore(_ n: Int) -> Int {
            scot.split(Data(count: n), type: .rnsFragment, src: Data(count: 4), dst: Data(count: 4), packetID: 1, canRoute: false).count
        }
        #expect(meshCore(148) == 1 && meshCore(149) == 2 && meshCore(296) == 2 && meshCore(297) == 3)
        let ble = BLEFragmenter(mtu: WorldRadio.bleMTU)
        #expect((try? ble.fragment(Data(count: 180)).count) == 1 && (try? ble.fragment(Data(count: 181)).count) == 2)
        // The push hub's batches.
        let full = Data(count: 483).base64EncodedString().count
        #expect(full == 644 && 5 * full <= PushHubModel.maxBase64 && 6 * full > PushHubModel.maxBase64)
        #expect(PushHubModel.maxPackets == 8)
    }

    /// The matrix in this file's header is the parameter lists: every cell's row is in it.
    @Test func theMatrixInTheHeaderIsTheParameterLists() throws {
        let source = try String(contentsOfFile: #filePath, encoding: .utf8)
        let rows = OnlineEdge.all.map(\.row) + OfflineEdge.all.map(\.row)
            + [PushEdge(packed: 399, pushed: true), PushEdge(packed: 400, pushed: false)].map(\.row)
            + PushBurst.all.map(\.row) + FragmentEdge.messages.map(\.row) + FragmentEdge.announces.map(\.row)
        let missing = rows.filter { !source.contains("// " + $0) }
        let listing = missing.map { "// " + $0 }.joined(separator: "\n")
        #expect(missing.isEmpty, "rows missing from the header:\n\(listing)")
    }
}

/// One side of one edge for a recipient that is online.
struct OnlineEdge: Sendable, CustomTestStringConvertible {
    let threshold: String
    /// `LXMessage.packed.count` without any stamp.
    let packed: Int
    let payload: Payload
    let topology: Topology
    /// The recipient demands a delivery stamp (cost 1), which adds 34 B to what is sent.
    let stamped: Bool
    /// The method the reference rules give (for a refused Resource: what its first advertisement says).
    let method: WireMethod
    /// A reference recipient refuses it (IS-10).
    let refusedByReference: Bool

    init(_ threshold: String, _ packed: Int, _ payload: Payload, _ topology: Topology, _ method: WireMethod,
         stamped: Bool = false, refused: Bool = false) {
        self.threshold = threshold
        self.packed = packed
        self.payload = payload
        self.topology = topology
        self.method = method
        self.stamped = stamped
        self.refusedByReference = refused
    }

    /// What is sent: the stamp adds `.bin(32)` = 34 B to the payload array (LXMessage.swift:110-115).
    var total: Int { packed + (stamped ? 34 : 0) }

    var testDescription: String {
        "\(threshold): \(packed)\(stamped ? "+34" : "") \(payload) \(topology)"
    }

    var row: String {
        "| \(threshold) | \(packed)\(stamped ? " + stamp" : "") | \(payload) | \(topology) | "
            + (refusedByReference ? "refused (IS-10); first adv \(method)" : "\(method)") + " |"
    }

    static let topologies: [Topology] = [.sharedSegment, .throughRelay, .lan]

    static let all: [OnlineEdge] = topologies.flatMap { t -> [OnlineEdge] in [
        // Opportunistic: packed ≤ 399 (payload ≤ Packet.encryptedMDU 383; reference
        // LXMessage.py:404-408, content ≤ 287 = packed − 112). No packet is compressed.
        .init("opportunistic", 399, .compressible, t, .opportunistic),
        .init("opportunistic", 400, .compressible, t, .linkPacket),
        // One link packet: packed ≤ Link.mdu 431 (reference LXMessage.py:425-431, content ≤ 319).
        // The choice is made on the packed size; compression only changes the Resource's parts.
        .init("link packet", 431, .compressible, t, .linkPacket),
        .init("link packet", 431, .incompressible, t, .linkPacket),
        .init("link packet", 432, .compressible, t, .resource(parts: 1, segments: 1, hashmapUpdates: 0, compressed: true)),
        .init("link packet", 432, .incompressible, t, .resource(parts: 2, segments: 1, hashmapUpdates: 0, compressed: false)),
        // 74 map hashes fit the advertisement: stream = 64 + 16·⌊(4 + D)/16⌋ ≤ 74 · 464 = 34,336
        // ⇔ D ≤ 34,283 (D = data, uncompressed when bz2 does not shrink it).
        .init("hashmap", 34_283, .incompressible, t, .resource(parts: 74, segments: 1, hashmapUpdates: 0, compressed: false)),
        .init("hashmap", 34_284, .incompressible, t, .resource(parts: 75, segments: 1, hashmapUpdates: 1, compressed: false)),
        // The recipient's delivery limit: data size ≤ 1000 KB × 1000 (LXMRouter.py:2313-2320).
        .init("delivery limit", 1_000_000, .compressible, t, .resource(parts: 1, segments: 1, hashmapUpdates: 0, compressed: true)),
        .init("delivery limit", 1_000_001, .compressible, t, .resource(parts: 1, segments: 1, hashmapUpdates: 0, compressed: true),
              refused: true),
        // One segment: data ≤ 1,048,575 (Resource.py:117, 302-311). Both sides are over the
        // delivery limit, so a reference recipient refuses both at the first advertisement.
        .init("segment", 1_048_575, .compressible, t, .resource(parts: 1, segments: 1, hashmapUpdates: 0, compressed: true),
              refused: true),
        .init("segment", 1_048_576, .compressible, t, .resource(parts: 2, segments: 2, hashmapUpdates: 0, compressed: true),
              refused: true),
    ] }
    + [
        // The hashmap edge for content bz2 shrinks: both sides go as one part.
        .init("hashmap", 34_283, .compressible, .sharedSegment, .resource(parts: 1, segments: 1, hashmapUpdates: 0, compressed: true)),
        .init("hashmap", 34_284, .compressible, .sharedSegment, .resource(parts: 1, segments: 1, hashmapUpdates: 0, compressed: true)),
    ]
    + [Topology.sharedSegment, .throughRelay].flatMap { t -> [OnlineEdge] in [
        // A stamped recipient: every packed-size edge moves down by the stamp's 34 B.
        .init("opportunistic", 365, .compressible, t, .opportunistic, stamped: true),
        .init("opportunistic", 366, .compressible, t, .linkPacket, stamped: true),
        .init("link packet", 397, .compressible, t, .linkPacket, stamped: true),
        .init("link packet", 398, .compressible, t, .resource(parts: 1, segments: 1, hashmapUpdates: 0, compressed: true),
              stamped: true),
    ] }
    + [
        .init("hashmap", 34_249, .incompressible, .sharedSegment,
              .resource(parts: 74, segments: 1, hashmapUpdates: 0, compressed: false), stamped: true),
        .init("hashmap", 34_250, .incompressible, .sharedSegment,
              .resource(parts: 75, segments: 1, hashmapUpdates: 1, compressed: false), stamped: true),
        .init("delivery limit", 999_966, .compressible, .sharedSegment,
              .resource(parts: 1, segments: 1, hashmapUpdates: 0, compressed: true), stamped: true),
        .init("delivery limit", 999_967, .compressible, .sharedSegment,
              .resource(parts: 1, segments: 1, hashmapUpdates: 0, compressed: true), stamped: true, refused: true),
    ]
}
