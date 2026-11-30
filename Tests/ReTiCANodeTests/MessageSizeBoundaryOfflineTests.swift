import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCAInterfaces
@testable import ReTiCATransport

// The size edges of the propagation-node path: the recipient is off, the message is left with the
// node, and the recipient collects it later. The matrix is in MessageSizeBoundaryTests.swift.
//
// The main run keeps one edge per fixed regression, the side that failed before the fix: IS-11
// (256,001 B, refused by the sender), IS-12 (69,871 B at bob's 70 KB, served though over the cap)
// and IS-14 (69,872 B over the node's sync limit, explicit). Every other edge is the family, in the
// comprehensive run (docs/comprehensive-tests.md).
private let offlineEdges = mainRunSplit(OfflineEdge.all, keep: [
    "PN transfer limit: 256001 incompressible fallback",
    "pull cap: 69871 compressible explicit (bob 70 KB)",
])
private let uploadRefusals = mainRunSplit(UploadRefusal.all, keep: ["PN sync limit: 69872 compressible explicit (node 64/70 KB)"])

@Suite(.worldExclusive(minutes: 30)) @MainActor struct MessageSizeBoundaryOfflineTests {

    @Test(.comprehensive, .tags(.comprehensive), arguments: offlineEdges.family)
    func eachSideOfAnEdgeIsLeftWithTheNodeOnceAndCollectedFamily(_ edge: OfflineEdge) async {
        await eachSideOfAnEdgeIsLeftWithTheNodeOnceAndCollected(edge)
    }

    @Test(.comprehensive, .tags(.comprehensive), arguments: uploadRefusals.family)
    func aCopyOverTheNodesSyncLimitIsRefusedRetriedAndFailsFamily(_ edge: UploadRefusal) async {
        await aCopyOverTheNodesSyncLimitIsRefusedRetriedAndFails(edge)
    }

    /// A message on one side of an edge, to a phone that is off: the node holds it once, the copy
    /// to the node went by the method the reference rules give for its container, and the phone
    /// collects it once (or, past the pull cap, the node keeps it).
    ///
    /// The node's per-sync limit and bob's pull cap run at configured 70 KB limits (the defaults'
    /// cells take minutes; see the matrix).
    @Test(arguments: offlineEdges.main)
    func eachSideOfAnEdgeIsLeftWithTheNodeOnceAndCollected(_ edge: OfflineEdge) async {
        let world = MessagingWorld()
        let net = await world.sizeProduction(recipientStampCost: edge.stamped ? 1 : nil,
                                             recipientDeliveryLimitKB: edge.recipientLimitKB,
                                             nodeLimitsKB: edge.nodeLimitsKB)
        let (alice, bob, node) = (net.alice, net.bob, net.node)

        world.unplug(bob.port)
        let content = alice.content(packing: edge.packed, edge.payload, to: bob)
        let keys = LinkKeys()
        let start = world.elapsed
        let sent = switch edge.send {
        case .fallback: await alice.send(content: content, to: bob, fallbackToPropagation: true)
        case .explicit: await alice.sendViaPropagation(content: content, to: bob)
        }
        let ended = await world.advance(upTo: 600, until: {
            keys.harvest([alice])
            return !alice.outcomes(of: sent).isEmpty
        })
        keys.harvest([alice])
        let up = world.wire(from: alice.port, to: node.address, since: start, keys: keys)
        let outcomes = alice.outcomes(of: sent)

        #expect(ended, "no outcome in 600 s")
        #expect(outcomes == [.acceptedByPropagationNode(sent)])
        #expect(node.storedCount == 1)
        #expect(up.linkRequests == 1, "one link to the node: \(up)")
        #expect(up.method == edge.nodeCopy, "to the node: \(up)")
        if case .resource = edge.nodeCopy {
            #expect(up.advertisements.first?.dataSize == UInt64(edge.container), "the container")
        } else {
            #expect(up.linkPackets == 1, "one link packet: \(up)")
        }
        #expect(bob.inbox.isEmpty)

        await world.advance(seconds: 300, step: 10)
        #expect(alice.outcomes(of: sent) == outcomes, "nothing more was reported")
        #expect(world.wire(from: alice.port, to: node.address, since: start, keys: keys).advertisements.count
                == up.advertisements.count, "the node copy was not sent again")
        // The delivery copy, which bob never answers, over its whole life: a packet while the
        // message fits one, else link requests; at most 5 attempts (reference
        // MAX_DELIVERY_ATTEMPTS, LXMRouter.py:37; LXMFDelivery.maxAttempts).
        let toBob = world.wire(from: alice.port, to: bob.address, since: start, keys: keys)
        if edge.send == .fallback {
            if edge.total <= 399 {
                #expect((1...5).contains(toBob.packets) && toBob.linkRequests == 0, "to bob: \(toBob)")
            } else {
                #expect(toBob.packets == 0 && (1...5).contains(toBob.linkRequests), "to bob: \(toBob)")
            }
        } else {
            #expect(toBob.packets == 0 && toBob.linkRequests == 0, "an explicit propagated send: \(toBob)")
        }
        let stored = node.storedCount

        world.plug(bob.port)
        let reports = bob.syncReports.count
        await bob.sync()
        let synced = await world.advance(upTo: 600, until: {
            !bob.inbox.isEmpty || bob.syncReports.dropFirst(reports).contains { !$0.state.isInProgress && $0.state != .idle }
        })
        #expect(synced, "the sync ended")
        let expected = Received(content: String(decoding: content, as: UTF8.self), from: alice.address,
                                validated: true, method: .propagated)
        if edge.collected {
            #expect(bob.inbox == [expected])
        } else {
            #expect(bob.inbox.isEmpty, "past the pull cap the node keeps it")
        }

        await world.advance(seconds: 90, step: 5)
        #expect(bob.inbox.count <= 1, "never shown twice")
        #expect(alice.outcomes(of: sent) == outcomes, "nothing more was reported")
        #expect(node.storedCount == stored, "stored once")
        await world.shutDown()
    }

    /// A node copy over the node's per-sync limit, to a phone that is off: the node refuses it at
    /// its advertisement (LXMRouter.py:2555-2559), the sender retries as reference does
    /// (`__propagation_resource_concluded` → OUTBOUND, LXMessage.py:630-636) and, its attempts run
    /// out, tells the person it failed. Nothing is stored and no part is ever sent.
    ///
    /// The count is ReTiCA's, not reference's: ReTiCA allows `LXMFDelivery.maxAttempts` = 5 transfers
    /// (one link and one advertisement each, LXMFRouter.swift:245-246), where reference opens at most
    /// 4 fresh links (`delivery_attempts < 5`, LXMRouter.py:3282-3286). Pinned at exactly 5, so a
    /// change in the retry count either way fails here.
    @Test(arguments: uploadRefusals.main)
    func aCopyOverTheNodesSyncLimitIsRefusedRetriedAndFails(_ edge: UploadRefusal) async {
        let world = MessagingWorld()
        let net = await world.sizeProduction(recipientStampCost: nil, nodeLimitsKB: edge.nodeLimitsKB)
        let (alice, bob, node) = (net.alice, net.bob, net.node)

        world.unplug(bob.port)
        let content = alice.content(packing: edge.packed, edge.payload, to: bob)
        let keys = LinkKeys()
        let start = world.elapsed
        let sent = switch edge.send {
        case .fallback: await alice.send(content: content, to: bob, fallbackToPropagation: true)
        case .explicit: await alice.sendViaPropagation(content: content, to: bob)
        }
        let ended = await world.advance(upTo: 900, until: {
            keys.harvest([alice])
            return !alice.outcomes(of: sent).isEmpty
        })
        keys.harvest([alice])
        let up = world.wire(from: alice.port, to: node.address, since: start, keys: keys)
        #expect(ended, "no outcome in 900 s")
        #expect(alice.outcomes(of: sent) == [.failed(sent)])
        #expect(node.storedCount == 0)
        #expect(up.parts == 0, "no part is sent: \(up)")
        #expect(!up.advertisements.isEmpty
                && up.advertisements.allSatisfy { $0.dataSize == UInt64(edge.container) }, "\(up)")
        #expect(up.advertisements.count == 5, "retried, 5 attempts: \(up)")
        #expect(up.linkRequests == 5, "one link per attempt: \(up)")

        await world.advance(seconds: 300, step: 10)
        #expect(alice.outcomes(of: sent) == [.failed(sent)], "nothing more was reported")
        #expect(world.wire(from: alice.port, to: node.address, since: start, keys: keys) == up,
                "nothing more was sent to the node")
        world.plug(bob.port)
        let reports = bob.syncReports.count
        await bob.sync()
        let synced = await world.advance(upTo: 600, until: {
            bob.syncReports.dropFirst(reports).contains { !$0.state.isInProgress && $0.state != .idle }
        })
        #expect(synced, "the sync ended")
        #expect(bob.inbox.isEmpty)
        await world.shutDown()
    }
}

/// A node copy the node refuses: one side of the per-sync limit edge (the other is the
/// "PN sync limit" row of `OfflineEdge.all`).
struct UploadRefusal: Sendable, CustomTestStringConvertible {
    let packed: Int
    let payload: Payload
    let send: OfflineEdge.Send
    let container: Int
    let nodeLimitsKB: NodeLimits

    var testDescription: String {
        "PN sync limit: \(packed) \(payload) \(send.rawValue) (node \(nodeLimitsKB.transfer)/\(nodeLimitsKB.sync) KB)"
    }

    var row: String {
        "| PN sync limit | \(packed) | \(payload) | off, \(send.rawValue), node's limits "
            + "\(nodeLimitsKB.transfer) / \(nodeLimitsKB.sync) KB | \(container) → refused at the advertisement; "
            + "retried, failed |"
    }

    /// Container 70,016 > 70 KB × 1000 (P 69,872, the next 16-byte step past the 70,000 B container).
    static let all: [UploadRefusal] = [
        .init(packed: 69_872, payload: .compressible, send: .explicit, container: 70_016,
              nodeLimitsKB: NodeLimits(transfer: 64, sync: 70)),
        .init(packed: 69_872, payload: .compressible, send: .fallback, container: 70_016,
              nodeLimitsKB: NodeLimits(transfer: 64, sync: 70)),
    ]
}

/// One side of one edge on the node's path.
struct OfflineEdge: Sendable, CustomTestStringConvertible {
    enum Send: String, Sendable {
        /// `sendMessage(fallbackToPropagation: true)`: direct first, the node's copy when that fails.
        case fallback
        /// `sendViaPropagation`: the node's copy only.
        case explicit
    }
    let threshold: String
    let packed: Int
    let payload: Payload
    let send: Send
    let stamped: Bool
    /// How the copy reaches the node, by ReTiCA's rule: a link packet while the container is
    /// ≤ `Link.mdu` 431 B (LXMFRouter.swift:1456, 1650). Reference cuts lower, at
    /// `LINK_PACKET_MAX_CONTENT` = 431 − 112 = 319 B (LXMessage.py:434, 445-446): IS-13, a
    /// departure not wrapped (see `is13`).
    let nodeCopy: WireMethod
    /// The container's size (`msgpack([timestamp, [entry]])`), derived in the report.
    let container: Int
    /// Whether the node serves it to the phone's pull (reference rules).
    let collected: Bool
    /// bob's delivery limit (`LXMFNode.State.deliveryTransferLimitKB`, the cap his `/get` sends);
    /// nil: the default, 1000 KB.
    let recipientLimitKB: UInt64?
    /// The node's per-transfer / per-sync limits; nil: the defaults, 256 / 10,240 KB.
    let nodeLimitsKB: NodeLimits?

    init(_ threshold: String, _ packed: Int, _ payload: Payload, _ send: Send, _ nodeCopy: WireMethod,
         container: Int, collected: Bool = true, stamped: Bool = false, recipientLimitKB: UInt64? = nil,
         nodeLimitsKB: NodeLimits? = nil) {
        self.recipientLimitKB = recipientLimitKB
        self.nodeLimitsKB = nodeLimitsKB
        self.threshold = threshold
        self.packed = packed
        self.payload = payload
        self.send = send
        self.nodeCopy = nodeCopy
        self.container = container
        self.collected = collected
        self.stamped = stamped
    }

    var total: Int { packed + (stamped ? 34 : 0) }

    var testDescription: String {
        "\(threshold): \(packed)\(stamped ? "+34" : "") \(payload) \(send.rawValue)"
            + (recipientLimitKB.map { " (bob \($0) KB)" } ?? "")
            + (nodeLimitsKB.map { " (node \($0.transfer)/\($0.sync) KB)" } ?? "")
    }

    var row: String {
        let limit = (recipientLimitKB.map { ", bob's limit \($0) KB" } ?? "")
            + (nodeLimitsKB.map { ", node's limits \($0.transfer) / \($0.sync) KB" } ?? "")
        return "| \(threshold) | \(packed)\(stamped ? " + stamp" : "") | \(payload) | off, \(send.rawValue)\(limit) | "
            + "\(container) → \(nodeCopy); \(collected ? "collected" : "kept by the node") |"
    }

    /// IS-13 (a departure, NOT wrapped; the owner decides): reference sends a propagated copy as
    /// one link packet only while its container is ≤ `LINK_PACKET_MAX_CONTENT` = Link.MDU −
    /// LXMF_OVERHEAD = 319 B (LXMessage.py:63, 90, 434, 445-446; the stamp is already inside,
    /// LXMRouter.py:3013-3016), so packed 192...303 goes as a Resource there. ReTiCA compares the
    /// container with `Link.mdu` 431 (LXMFRouter.swift:1456, 1650) and sends that band as one link
    /// packet: faster than reference, and interop-safe, since a reference node's
    /// `propagation_packet` has no size check (LXMRouter.py:2569-2595).
    static let is13 = "IS-13"

    static let all: [OfflineEdge] = [
        // Opportunistic edge with the recipient off: only the delivery copy's form changes; the
        // container (526 / 542 B) is a Resource either way.
        .init("opportunistic", 399, .compressible, .fallback,
              .resource(parts: 2, segments: 1, hashmapUpdates: 0, compressed: false), container: 526),
        .init("opportunistic", 400, .compressible, .fallback,
              .resource(parts: 2, segments: 1, hashmapUpdates: 0, compressed: false), container: 542),
        // The reference propagated-copy cut: container ≤ 319 (LXMessage.py:434, 445-446) ⇔ packed
        // ≤ 191 (containers 318 / 334). ReTiCA sends both as one link packet (IS-13, not wrapped).
        .init("propagated cut (reference 319)", 191, .compressible, .fallback, .linkPacket, container: 318),
        .init("propagated cut (reference 319)", 192, .compressible, .fallback, .linkPacket, container: 334),
        .init("propagated cut (reference 319)", 157, .compressible, .fallback, .linkPacket, container: 318, stamped: true),
        .init("propagated cut (reference 319)", 158, .compressible, .fallback, .linkPacket, container: 334, stamped: true),
        // ReTiCA's own cut: container = 158 + 16·⌊(packed − 16)/16⌋ ≤ Link.mdu 431 ⇔ packed ≤ 303.
        .init("propagated cut", 303, .compressible, .fallback, .linkPacket, container: 430),
        .init("propagated cut", 304, .compressible, .fallback,
              .resource(parts: 2, segments: 1, hashmapUpdates: 0, compressed: false), container: 446),
        .init("propagated cut", 269, .compressible, .fallback, .linkPacket, container: 430, stamped: true),
        .init("propagated cut", 270, .compressible, .fallback,
              .resource(parts: 2, segments: 1, hashmapUpdates: 0, compressed: false), container: 446, stamped: true),
        // 74 parts of the container (ciphertext, so bz2 never shrinks it): container ≤ 34,283.
        .init("hashmap", 34_143, .incompressible, .fallback,
              .resource(parts: 74, segments: 1, hashmapUpdates: 0, compressed: false), container: 34_270),
        .init("hashmap", 34_144, .incompressible, .fallback,
              .resource(parts: 75, segments: 1, hashmapUpdates: 1, compressed: false), container: 34_286),
        // The node's announced per-transfer limit, 256 KB: not an edge for a client's upload (no
        // sender-side check, LXMessage.py:433-451; it applies only between peered nodes,
        // LXMPeer.py:375), so both sides are stored and collected. ReTiCA refused 256,001 at the
        // sender until IS-11 was fixed; the rows stay to hold that.
        .init("PN transfer limit", 256_000, .incompressible, .fallback,
              .resource(parts: 553, segments: 1, hashmapUpdates: 7, compressed: false), container: 256_144),
        .init("PN transfer limit", 256_001, .incompressible, .fallback,
              .resource(parts: 553, segments: 1, hashmapUpdates: 7, compressed: false), container: 256_144),
        // Stamped (the old check read `message.packed`, before the delivery stamp).
        .init("PN transfer limit", 256_000, .incompressible, .fallback,
              .resource(parts: 553, segments: 1, hashmapUpdates: 7, compressed: false), container: 256_176,
              stamped: true),
        .init("PN transfer limit", 256_001, .incompressible, .fallback,
              .resource(parts: 553, segments: 1, hashmapUpdates: 7, compressed: false), container: 256_176,
              stamped: true),
        // The pull cap: the node serves while 24 + (stored + 16) ≤ bob's limit × 1000
        // (LXMRouter.py:1757-1768), stored = 144 + 16·⌊(packed − 16)/16⌋ WITH the stamp. Run at a
        // configured limit of 70 KB (the 1000 KB default is pinned in
        // `theEdgesAreWhereTheProductionCodePutsThem`; the cells there took 73-137 s each): reference
        // packed ≤ 69,839. 69,871 / 69,872 are the edge a node counting the entry WITHOUT its stamp
        // would put it on (IS-12, fixed), so both sides of both are kept.
        .init("pull cap", 69_839, .compressible, .explicit,
              .resource(parts: 151, segments: 1, hashmapUpdates: 2, compressed: false), container: 69_968,
              recipientLimitKB: 70),
        .init("pull cap", 69_840, .compressible, .explicit,
              .resource(parts: 151, segments: 1, hashmapUpdates: 2, compressed: false), container: 69_984,
              collected: false, recipientLimitKB: 70),
        .init("pull cap", 69_871, .compressible, .explicit,
              .resource(parts: 151, segments: 1, hashmapUpdates: 2, compressed: false), container: 70_000,
              collected: false, recipientLimitKB: 70),
        .init("pull cap", 69_872, .compressible, .explicit,
              .resource(parts: 152, segments: 1, hashmapUpdates: 2, compressed: false), container: 70_016,
              collected: false, recipientLimitKB: 70),
        // The node's per-sync limit, the one limit a node applies to an upload: data size ≤ limit
        // × 1000 (LXMRouter.py:2555-2559). Run at 70 KB (per-transfer 64, so reference's floor does
        // not raise it) instead of the 10,240 KB default, one cell of which ran over 17 minutes.
        // The container at P 69,871 is exactly 70,000; the other side is
        // `UploadRefusal.all` (refused, retried, failed).
        .init("PN sync limit", 69_871, .compressible, .explicit,
              .resource(parts: 151, segments: 1, hashmapUpdates: 2, compressed: false), container: 70_000,
              nodeLimitsKB: NodeLimits(transfer: 64, sync: 70)),
        // One segment of the upload: container ≤ 1,048,575 (container = 160 + 16·⌊(packed − 16)/16⌋
        // once the entry needs bin32). Both are past the pull cap, so the node keeps them.
        .init("segment", 1_048_431, .compressible, .explicit,
              .resource(parts: 2260, segments: 1, hashmapUpdates: 30, compressed: false), container: 1_048_560,
              collected: false),
        .init("segment", 1_048_432, .compressible, .explicit,
              .resource(parts: 2261, segments: 2, hashmapUpdates: 30, compressed: false), container: 1_048_576,
              collected: false),
    ]

}
