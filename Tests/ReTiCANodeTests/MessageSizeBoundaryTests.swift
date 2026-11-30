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
// | delivery limit | 1000001 | compressible | sharedSegment | refused; first adv Resource 1 part, bz2 |
// | segment | 1048575 | compressible | sharedSegment | refused; first adv Resource 1 part, bz2 |
// | segment | 1048576 | compressible | sharedSegment | refused; first adv Resource 2 parts, 2 segments, bz2 |
// | opportunistic | 399 | compressible | throughRelay | packet |
// | opportunistic | 400 | compressible | throughRelay | link packet |
// | link packet | 431 | compressible | throughRelay | link packet |
// | link packet | 431 | incompressible | throughRelay | link packet |
// | link packet | 432 | compressible | throughRelay | Resource 1 part, bz2 |
// | link packet | 432 | incompressible | throughRelay | Resource 2 parts |
// | hashmap | 34283 | incompressible | throughRelay | Resource 74 parts |
// | hashmap | 34284 | incompressible | throughRelay | Resource 75 parts, 1 HMU |
// | delivery limit | 1000000 | compressible | throughRelay | Resource 1 part, bz2 |
// | delivery limit | 1000001 | compressible | throughRelay | refused; first adv Resource 1 part, bz2 |
// | segment | 1048575 | compressible | throughRelay | refused; first adv Resource 1 part, bz2 |
// | segment | 1048576 | compressible | throughRelay | refused; first adv Resource 2 parts, 2 segments, bz2 |
// | opportunistic | 399 | compressible | lan | packet |
// | opportunistic | 400 | compressible | lan | link packet |
// | link packet | 431 | compressible | lan | link packet |
// | link packet | 431 | incompressible | lan | link packet |
// | link packet | 432 | compressible | lan | Resource 1 part, bz2 |
// | link packet | 432 | incompressible | lan | Resource 2 parts |
// | hashmap | 34283 | incompressible | lan | Resource 74 parts |
// | hashmap | 34284 | incompressible | lan | Resource 75 parts, 1 HMU |
// | delivery limit | 1000000 | compressible | lan | Resource 1 part, bz2 |
// | delivery limit | 1000001 | compressible | lan | refused; first adv Resource 1 part, bz2 |
// | segment | 1048575 | compressible | lan | refused; first adv Resource 1 part, bz2 |
// | segment | 1048576 | compressible | lan | refused; first adv Resource 2 parts, 2 segments, bz2 |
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
// | delivery limit | 999967 + stamp | compressible | sharedSegment | refused; first adv Resource 1 part, bz2 |
// | opportunistic | 365 + stamp | compressible | lan | packet |
// | opportunistic | 366 + stamp | compressible | lan | link packet |
// | link packet | 397 + stamp | compressible | lan | link packet |
// | link packet | 398 + stamp | compressible | lan | Resource 1 part, bz2 |
// | delivery limit | 70000 | incompressible | sharedSegment, bob's limit 70 KB | Resource 151 parts, 2 HMU |
// | delivery limit | 70001 | incompressible | sharedSegment, bob's limit 70 KB | refused; first adv Resource 151 parts, 2 HMU |
// | delivery limit | 70000 | incompressible | throughRelay, bob's limit 70 KB | Resource 151 parts, 2 HMU |
// | delivery limit | 70001 | incompressible | throughRelay, bob's limit 70 KB | refused; first adv Resource 151 parts, 2 HMU |
// | delivery limit | 70000 | incompressible | lan, bob's limit 70 KB | Resource 151 parts, 2 HMU |
// | delivery limit | 70001 | incompressible | lan, bob's limit 70 KB | refused; first adv Resource 151 parts, 2 HMU |
//
// The compressed hashmap edge (theCompressedHashmapEdge): content of r seeded random bytes then
// 'x' filler (80,000 B in all), r found at test time by bisection so the bz2 stream is 74 / 75 parts:
// | hashmap (bz2) | searched: r random B + filler, 80,000 B content | mixed | sharedSegment | Resource 74 parts, bz2 |
// | hashmap (bz2) | searched: r random B + filler, 80,000 B content | mixed | sharedSegment | Resource 75 parts, 1 HMU, bz2 |
// | hashmap (bz2) | searched: r random B + filler, 80,000 B content | mixed | throughRelay | Resource 74 parts, bz2 |
// | hashmap (bz2) | searched: r random B + filler, 80,000 B content | mixed | throughRelay | Resource 75 parts, 1 HMU, bz2 |
// | hashmap (bz2) | searched: r random B + filler, 80,000 B content | mixed | lan | Resource 74 parts, bz2 |
// | hashmap (bz2) | searched: r random B + filler, 80,000 B content | mixed | lan | Resource 75 parts, 1 HMU, bz2 |
//
// Off (MessageSizeBoundaryOfflineTests; production topology: phones and node behind one relay).
// The node-copy method column is ReTiCA's rule (container ≤ Link.mdu 431). Reference cuts at 319
// (LXMessage.py:434, 445-446), packed 191 / 192: the "reference 319" rows assert ReTiCA's ACTUAL
// behaviour (a link packet on both sides); the band 192...303 is IS-13, a departure that is faster
// than reference and interop-safe (`propagation_packet` has no size check, LXMRouter.py:2569-2595),
// recorded and NOT wrapped.
// | opportunistic | 399 | compressible | off, fallback | 526 → Resource 2 parts; collected |
// | opportunistic | 400 | compressible | off, fallback | 542 → Resource 2 parts; collected |
// | propagated cut (reference 319) | 191 | compressible | off, fallback | 318 → link packet; collected |
// | propagated cut (reference 319) | 192 | compressible | off, fallback | 334 → link packet; collected |
// | propagated cut (reference 319) | 157 + stamp | compressible | off, fallback | 318 → link packet; collected |
// | propagated cut (reference 319) | 158 + stamp | compressible | off, fallback | 334 → link packet; collected |
// | propagated cut | 303 | compressible | off, fallback | 430 → link packet; collected |
// | propagated cut | 304 | compressible | off, fallback | 446 → Resource 2 parts; collected |
// | propagated cut | 269 + stamp | compressible | off, fallback | 430 → link packet; collected |
// | propagated cut | 270 + stamp | compressible | off, fallback | 446 → Resource 2 parts; collected |
// | hashmap | 34143 | incompressible | off, fallback | 34270 → Resource 74 parts; collected |
// | hashmap | 34144 | incompressible | off, fallback | 34286 → Resource 75 parts, 1 HMU; collected |
// | PN transfer limit | 256000 | incompressible | off, fallback | 256144 → Resource 553 parts, 7 HMU; collected |
// | PN transfer limit | 256001 | incompressible | off, fallback | 256144 → Resource 553 parts, 7 HMU; collected |
// | PN transfer limit | 256000 + stamp | incompressible | off, fallback | 256176 → Resource 553 parts, 7 HMU; collected |
// | PN transfer limit | 256001 + stamp | incompressible | off, fallback | 256176 → Resource 553 parts, 7 HMU; collected |
// | pull cap | 69839 | compressible | off, explicit, bob's limit 70 KB | 69968 → Resource 151 parts, 2 HMU; collected |
// | pull cap | 69840 | compressible | off, explicit, bob's limit 70 KB | 69984 → Resource 151 parts, 2 HMU; kept by the node |
// | pull cap | 69871 | compressible | off, explicit, bob's limit 70 KB | 70000 → Resource 151 parts, 2 HMU; kept by the node |
// | pull cap | 69872 | compressible | off, explicit, bob's limit 70 KB | 70016 → Resource 152 parts, 2 HMU; kept by the node |
// | PN sync limit | 69871 | compressible | off, explicit, node's limits 64 / 70 KB | 70000 → Resource 151 parts, 2 HMU; collected |
// | PN sync limit | 69872 | compressible | off, explicit, node's limits 64 / 70 KB | 70016 → refused at the advertisement; retried, failed |
// | PN sync limit | 69872 | compressible | off, fallback, node's limits 64 / 70 KB | 70016 → refused at the advertisement; retried, failed |
// | segment | 1048431 | compressible | off, explicit | 1048560 → Resource 2260 parts, 30 HMU; kept by the node |
// | segment | 1048432 | compressible | off, explicit | 1048576 → Resource 2261 parts, 2 segments, 30 HMU; kept by the node |
//
// Asleep (MessageSizeBoundaryPushTests; production topology, the hub's push batching MODELLED):
// | push | 399 | compressible | asleep | pushed (1 DATA, 1 push), shown from the push |
// | push | 400 | compressible | asleep | not pushed; from the node |
// | push | 365 + stamp | compressible | asleep | pushed (1 DATA, 1 push), shown from the push |
// | push | 366 + stamp | compressible | asleep | not pushed; from the node |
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
// | fragments | 111 (179 B packet) | compressible | ble, direct | link packet, 1 fragment |
// | fragments | 112 (195 B packet) | compressible | ble, direct | link packet, 2 fragments |
// | fragments | 127 (195 B packet) | compressible | meshtastic(shortTurbo), direct | link packet, 1 fragment |
// | fragments | 128 (211 B packet) | compressible | meshtastic(shortTurbo), direct | link packet, 2 fragments |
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
// - The compressible hashmap edge: covered by the bz2 rows above (searched at test time, since its
//   location is a property of the compressor, not a constant). The 'x' rows show that 34,283 /
//   34,284 B of 'x' is 1 part either side.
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
// - Hashmap, delivery limit, segment asleep: a Resource needs a link; the hub pushes a message
//   only as DATA (an alert push). It also SILENT-pushes LINKREQUEST packets (rns-push
//   interface.py:23, 224), which can wake the app to answer a link, and sends a "propagated" alert
//   with no packet when its store watcher sees mail arrive at the node (interface.py:397-399,
//   dispatcher.py:34-37, 71). Neither carries the message, and neither is modelled here
//   (`PushHubModel`); PushedLinkRequestTests covers the link-request push.
// - PN per-transfer limit against the container (limit × 1000 vs the stored entry + 16): applied
//   only when one node offers to a peer node (LXMPeer.py:364-381); one node here, no peering. GAP.
// - PN per-SYNC limit at its default, 10,240 KB (LXMRouter.py:72, 2555-2559; lxmd.py:184): one
//   cell (packed 10,239,871, ~22,071 parts) ran over 17 minutes. The edge runs at a configured
//   70 KB instead (the "PN sync limit" rows; IS-14, fixed); the default is pinned in
//   `theEdgesAreWhereTheProductionCodePutsThem`. The floor (sync never below per-transfer,
//   LXMRouter.py:185-186) is a unit test (IncomingResourceLimitTests).
// - The pull cap at its default, 1000 KB: the same edge runs at bob's configured 70 KB (the 1 MB
//   cells took 73-137 s each); the default and the `/get` carrying the configured value are unit
//   tests (LXMFNodeSyncTests).
// - Stamped rows at the configured 70 KB delivery limit: not run; the stamp shifts the edge by
//   34 B as on the 999,966 / 999,967 rows.
// - Stamped segment and pull-cap rows: GAP. The stamp is part of `packed` and shifts them by 34 B
//   as on the stamped rows that run, but the pull-cap pair is not re-checked with a delivery stamp.
// - MAX_B64 3500 as an exact byte pair: it bounds a sum of base64 lengths (multiples of 4) of
//   packets that grow in 16 B steps; only the count edge (5 / 6 full packets) is reachable.
// - Fragments on hub, uplink, tcpServer, LAN: no fragmentation (HDLC frames, AutoInterface MTU).
// - MeshCore one fragment vs two for a message: the smallest message packs to 111 B; its
//   opportunistic packet is 195 B and its direct link packet 179 B (83 + 16·⌊P/16⌋), both over
//   148; an announce is at least 173 B. The rows move to the 2 / 3 edge. (BLE's 1 / 2 edge IS
//   reached by a direct message: the "direct" rows, 179 / 195 B.)
// - RNode fragment edge: an RNode carries whole packets (one frame each, up to the 500 B MTU).
// - Radio rows through a relay, off or asleep: relays and nodes are TCP-only in MessagingWorld.

// The main run keeps IS-10's refused side at the configured 70 KB limit on the shared segment (it was
// delivered before the fix); every other edge is the family, in the comprehensive run
// (docs/comprehensive-tests.md).
private let onlineEdges = mainRunSplit(OnlineEdge.all, keep: ["delivery limit: 70001 incompressible sharedSegment (bob 70 KB)"])

@Suite(.worldExclusive(minutes: 20)) @MainActor struct MessageSizeBoundaryTests {

    @Test(.comprehensive, .tags(.comprehensive), arguments: onlineEdges.family)
    func eachSideOfAnEdgeArrivesOnceByItsMethodFamily(_ edge: OnlineEdge) async {
        await eachSideOfAnEdgeArrivesOnceByItsMethod(edge)
    }

    /// A message on one side of an edge, to a recipient that is online: it arrives once, the sender
    /// is told so once, it went by the method the reference rules give for its size, and the wire
    /// shows that method's cost and nothing more for 90 s after.
    @Test(arguments: onlineEdges.main)
    func eachSideOfAnEdgeArrivesOnceByItsMethod(_ edge: OnlineEdge) async {
        let world = MessagingWorld()
        let (alice, bob) = await world.sizePair(on: edge.topology, recipientStampCost: edge.stamped ? 1 : nil,
                                                recipientDeliveryLimitKB: edge.recipientLimitKB)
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
            // The recipient refuses it at the advertisement (LXMRouter.py:2313-2320) and the
            // sender is told REJECTED (LXMessage.py:623-624). IS-10, fixed; each effect is its own
            // expectation, as the four wrappers were.
            #expect(outcomes == [.rejected(sent)], "the sender is told it was refused")
            #expect(bob.inbox.isEmpty, "it never reaches the recipient's app")
            #expect(wire.advertisements.count == 1, "the transfer ends at its first advertisement: \(wire)")
            #expect(wire.parts == 0, "no part is sent: \(wire)")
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

    /// The 74-part edge for content bz2 shrinks: a message of seeded random bytes followed by
    /// filler, the random prefix searched at test time (bz2 is deterministic on the bytes it is
    /// given) so that the compressed stream is 74 parts on one side and 75 on the other. The
    /// exact message the search measured is the one sent.
    @Test(.comprehensive, .tags(.comprehensive), arguments: [Topology.sharedSegment, .throughRelay, .lan], [74, 75])
    func theCompressedHashmapEdge(_ topology: Topology, parts expected: Int) async {
        let world = MessagingWorld()
        let (alice, bob) = await world.sizePair(on: topology)
        guard let (below, above) = Self.compressedHashmapPair(from: alice, to: bob, at: world.now) else {
            Issue.record("no random prefix puts the compressed stream on the 74 / 75 part edge")
            return
        }
        let message = expected == 74 ? below : above
        let keys = LinkKeys()
        let start = world.elapsed
        await alice.store.send(.sendMessage(message: message, fallbackToPropagation: false))
        await world.settle()
        let sent = message.hash
        await world.advance(upTo: 120, until: {
            keys.harvest([alice])
            return !alice.outcomes(of: sent).isEmpty
        })
        keys.harvest([alice])
        let wire = world.wire(from: alice.port, to: bob.address, since: start, keys: keys)
        #expect(alice.outcomes(of: sent) == [.confirmed(sent)])
        #expect(bob.inbox == [Received(content: String(decoding: message.content, as: UTF8.self), from: alice.address,
                                       validated: true, method: .direct)])
        #expect(wire.method == .resource(parts: expected, segments: 1, hashmapUpdates: expected - 74, compressed: true),
                "\(wire)")
        #expect(wire.advertisements.first?.dataSize == UInt64(message.packed.count))
        await world.advance(seconds: 90, step: 5)
        #expect(bob.inbox.count == 1)
        #expect(world.wire(from: alice.port, to: bob.address, since: start, keys: keys) == wire, "nothing more was sent")
        await world.shutDown()
    }

    /// Two messages of 80,000 content bytes, `r` and `r + 1` seeded random bytes then 'x' filler,
    /// whose bz2-compressed Resource streams are 74 and 75 parts (searched by bisection on `r`; the
    /// pair returned is adjacent and measured, so it holds whatever bz2 does elsewhere).
    static func compressedHashmapPair(from alice: Messenger, to bob: Messenger, at now: Date) -> (LXMessage, LXMessage)? {
        let random = SeededBytes.make(80_000, seed: 74)
        func message(_ r: Int) -> LXMessage {
            LXMessage.create(source: alice.identity, destinationHash: bob.address, timestamp: now.timeIntervalSince1970,
                             title: Data(), content: random.prefix(r) + Data(repeating: UInt8(ascii: "x"), count: 80_000 - r))
        }
        func parts(_ m: LXMessage) -> Int {
            guard let compressed = Bzip2.compress(m.packed), compressed.count < m.packed.count else { return .max }
            return Resource.parts(stream: Resource.buildStream(data: compressed, prefix: Data(count: 4),
                                                               sessionKey: Data(repeating: 3, count: 64)),
                                  sdu: LinkSession.resourceSDU).count
        }
        var lo = 0, hi = 80_000
        var low = message(lo), high = message(hi)
        guard parts(low) <= 74, parts(high) > 74 else { return nil }
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            let m = message(mid)
            if parts(m) <= 74 { lo = mid; low = m } else { hi = mid; high = m }
        }
        guard parts(low) == 74, parts(high) == 75 else { return nil }
        return (low, high)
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
        // Reference's cut is LINK_PACKET_MAX_CONTENT = Link.MDU − 112 = 319 (LXMessage.py:434).
        #expect(container(191) == 318 && container(192) == 334)
        #expect(container(191) <= Link.mdu - 112 && container(192) > Link.mdu - 112)
        #expect(container(303) == 430 && container(303) <= Link.mdu)
        #expect(container(304) == 446 && container(304) > Link.mdu)
        #expect(container(34_143) == 34_270 && container(34_144) == 34_286)
        #expect(container(256_000) == 256_144)
        #expect(container(69_839) == 69_968 && container(69_840) == 69_984)
        #expect(container(69_871) == 70_000 && container(69_872) == 70_016)
        // The pull cap at 70 KB counts the stored entry (container − 16, its stamp included):
        // 24 + entry + 16 ≤ 70,000 holds for 69,839 and fails for 69,840.
        #expect(24 + (container(69_839) - 16) + 16 <= 70_000 && 24 + (container(69_840) - 16) + 16 > 70_000)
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
        #expect(parts(69_968) == 151 && parts(70_000) == 151 && parts(70_001) == 151 && parts(70_016) == 152)
        // The node's and the recipient's limits, by default (the cells run them at 70 KB).
        #expect(LXMFPropagation.defaultPropagationSyncLimitKB * 1000 == 10_240_000)
        let node = LXMFServiceNode.State(identity: bob.identity, endpoint: .tcp(TCPEndpoint.State(host: "h", port: 1, reconnectOnDrop: false)))
        #expect(node.effectivePropagationSyncLimitKB == 10_240 && node.propagationTransferLimitKB == 256)
        #expect(node.client.deliveryTransferLimitKB == 1000)
        // One segment.
        #expect(LinkSession.maxEfficientSize == 1_048_575)
        // The node's per-transfer limit and the client's pull cap, in bytes.
        #expect(LXMFPropagation.defaultPropagationTransferLimitKB * 1000 == 256_000)
        #expect(LXMFNode.deliveryTransferLimitKB * 1000 == 1_000_000)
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
        let rows = OnlineEdge.all.map(\.row) + OfflineEdge.all.map(\.row) + UploadRefusal.all.map(\.row)
            + PushEdge.all.map(\.row)
            + [Topology.sharedSegment, .throughRelay, .lan].flatMap { t in
                [74, 75].map { "| hashmap (bz2) | searched: r random B + filler, 80,000 B content | mixed | \(t.testDescription) | "
                    + "Resource \($0) parts\($0 == 75 ? ", 1 HMU" : ""), bz2 |" }
            }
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
    /// The recipient refuses it, as a reference recipient does (IS-10, fixed).
    let refusedByReference: Bool
    /// bob's delivery limit (`LXMFNode.State.deliveryTransferLimitKB`); nil: the default, 1000 KB.
    let recipientLimitKB: UInt64?

    init(_ threshold: String, _ packed: Int, _ payload: Payload, _ topology: Topology, _ method: WireMethod,
         stamped: Bool = false, refused: Bool = false, recipientLimitKB: UInt64? = nil) {
        self.recipientLimitKB = recipientLimitKB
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
            + (recipientLimitKB.map { " (bob \($0) KB)" } ?? "")
    }

    var row: String {
        let limit = recipientLimitKB.map { ", bob's limit \($0) KB" } ?? ""
        return "| \(threshold) | \(packed)\(stamped ? " + stamp" : "") | \(payload) | \(topology)\(limit) | "
            + (refusedByReference ? "refused; first adv \(method)" : "\(method)") + " |"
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
    + [Topology.sharedSegment, .throughRelay, .lan].flatMap { t -> [OnlineEdge] in [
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
    + OnlineEdge.topologies.flatMap { t -> [OnlineEdge] in [
        // The delivery limit at a configured 70 KB, incompressible, so the comparison is seen on a
        // Resource of many parts: data size 70,000 accepted, 70,001 refused (151 parts either way).
        .init("delivery limit", 70_000, .incompressible, t,
              .resource(parts: 151, segments: 1, hashmapUpdates: 2, compressed: false), recipientLimitKB: 70),
        .init("delivery limit", 70_001, .incompressible, t,
              .resource(parts: 151, segments: 1, hashmapUpdates: 2, compressed: false), refused: true,
              recipientLimitKB: 70),
    ] }
}
