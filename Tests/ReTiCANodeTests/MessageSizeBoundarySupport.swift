import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCAInterfaces
@testable import ReTiCATransport

// Support for the MessageSizeBoundary suites: what a sender put on the wire for one message (the
// method and the cost), read back from everything its node wrote, and the session keys needed to
// read a Resource advertisement (it travels encrypted on the link).

/// How a message went, as the wire shows it.
enum WireMethod: Equatable, Sendable, CustomStringConvertible {
    /// One DATA packet to the recipient's delivery destination (no link).
    case opportunistic
    /// One link packet on a link to the recipient.
    case linkPacket
    /// A Resource on a link: `parts` parts in all, `segments` advertisements, `hashmapUpdates`
    /// hashmap updates sent, the first segment `compressed` or not.
    case resource(parts: Int, segments: Int, hashmapUpdates: Int, compressed: Bool)

    var description: String {
        switch self {
        case .opportunistic: "packet"
        case .linkPacket: "link packet"
        case let .resource(parts, segments, hmus, compressed):
            "Resource \(parts) part\(parts == 1 ? "" : "s")"
                + (segments > 1 ? ", \(segments) segments" : "")
                + (hmus > 0 ? ", \(hmus) HMU" : "")
                + (compressed ? ", bz2" : "")
        }
    }
}

/// Link session keys and far ends, by link id, of every link the watched nodes held while a
/// scenario ran (a link that closes leaves the table, so they are gathered as the run goes).
@MainActor
final class LinkKeys {
    private(set) var keys: [Data: (destination: Data, key: Data)] = [:]

    func harvest(_ links: IdentifiedArrayOf<LinkSession.State>) {
        for link in links where !link.sessionKey.isEmpty {
            keys[link.linkID] = (link.destinationHash, link.sessionKey)
        }
    }

    func harvest(_ nodes: [Messenger]) {
        for node in nodes {
            harvest(node.store.state.endpoint.linkPlane.links)
            // Links that opened and closed between two harvests (a refused upload's link does).
            for (id, entry) in node.sampledLinkKeys where keys[id] == nil { keys[id] = entry }
        }
    }

    func destination(of linkID: Data) -> Data? { keys[linkID]?.destination }
    func key(of linkID: Data) -> Data? { keys[linkID]?.key }
}

/// What a node wrote toward one destination, counted from its own writes.
struct SentWire: Equatable, CustomStringConvertible {
    /// DATA packets to the destination itself (opportunistic copies).
    var packets = 0
    var linkRequests = 0
    /// DATA packets with no context on a link to the destination: a message in one link packet.
    var linkPackets = 0
    /// The Resource advertisements on links to the destination, decrypted, in the order written.
    var advertisements: [ResourceAdvertisement] = []
    var parts = 0
    var hashmapUpdates = 0

    var description: String {
        "packets \(packets), link requests \(linkRequests), link packets \(linkPackets), "
            + "advertisements \(advertisements.count), parts \(parts), HMU \(hashmapUpdates)"
    }

    /// The method this wire shows, nil when it shows none or more than one.
    var method: WireMethod? {
        switch (packets > 0, linkPackets > 0, !advertisements.isEmpty) {
        case (true, false, false): return .opportunistic
        case (false, true, false): return .linkPacket
        case (false, false, true):
            return .resource(parts: parts, segments: advertisements.count, hashmapUpdates: hashmapUpdates,
                             compressed: advertisements[0].isCompressed)
        default: return nil
        }
    }
}

extension MessagingWorld {
    /// Every packet the node wrote at or after `since` on TCP (any connection) and as a LAN unicast
    /// data datagram, lost writes included, in no particular order between media.
    func packetsWritten(by port: NetworkPort, since: Duration) -> [Packet] {
        var packets: [Packet] = []
        for socket in port.wiring.sockets.values {
            for (frame, at) in socket.out.value where at >= since {
                var deframer = HDLCDeframer()
                packets += deframer.ingest(frame).compactMap { Packet(raw: $0) }
            }
        }
        for (datagram, at) in zip(port.wiring.lanOut.value, port.wiring.lanOutAt.value) where at >= since {
            if case let .unicast(_, dataPort, payload) = datagram, dataPort == AutoInterfaceWire.defaultDataPort,
               let packet = Packet(raw: payload) { packets.append(packet) }
        }
        for send in port.wiring.listener.sends.value where send.at >= since {
            var deframer = HDLCDeframer()
            packets += deframer.ingest(send.frame).compactMap { Packet(raw: $0) }
        }
        return packets
    }

    /// What `port`'s node wrote toward `destination` at or after `since`: copies to it, link
    /// requests to it, and on links to it (by `keys`) link packets, Resource advertisements
    /// (decrypted with the link's key), parts and hashmap updates.
    func wire(from port: NetworkPort, to destination: Data, since: Duration, keys: LinkKeys) -> SentWire {
        var wire = SentWire()
        for packet in packetsWritten(by: port, since: since) {
            if packet.destinationHash == destination {
                if packet.packetType == .data, packet.context == .none { wire.packets += 1 }
                if packet.packetType == .linkRequest { wire.linkRequests += 1 }
                continue
            }
            guard packet.destinationType == .link, packet.packetType == .data,
                  keys.destination(of: packet.destinationHash) == destination else { continue }
            switch packet.context {
            case .none: wire.linkPackets += 1
            case .resource: wire.parts += 1
            case .resourceHashmapUpdate: wire.hashmapUpdates += 1
            case .resourceAdvertisement:
                if let key = keys.key(of: packet.destinationHash),
                   let plain = Link.decrypt(packet.payload, sessionKey: key),
                   let adv = ResourceAdvertisement.unpack(plain) {
                    wire.advertisements.append(adv)
                } else {
                    Issue.record("an advertisement on a link to the destination did not decrypt")
                }
            default: break
            }
        }
        return wire
    }
}

extension MessagingWorld {
    /// Two clients on `topology`, online and introduced, the relay too for `.throughRelay`. With a
    /// `recipientStampCost`, bob demands a delivery stamp of that cost, and alice heard it in his
    /// announce.
    func sizePair(on topology: Topology, recipientStampCost: Double? = nil,
                  recipientDeliveryLimitKB: UInt64? = nil) async -> (alice: Messenger, bob: Messenger) {
        let media: Set<Medium> = switch topology {
        case .sharedSegment: [.hub]
        case .throughRelay: [.uplink]
        case .lan: [.lan]
        }
        let alice = messenger("alice", on: media)
        let bob = messenger("bob", on: media, configure: { state in
            if let recipientStampCost { state.deliveryStampCost = recipientStampCost }
            if let recipientDeliveryLimitKB { state.deliveryTransferLimitKB = recipientDeliveryLimitKB }
        })
        if topology == .throughRelay {
            let hub = relay()
            await hub.comeOnline()
        }
        await bringOnline(alice, bob)
        return (alice, bob)
    }
}

/// A propagation node's per-transfer and per-sync limits, in KB.
struct NodeLimits: Sendable, Equatable {
    let transfer: Int
    let sync: Int
}

extension MessagingWorld {
    /// `production()` (two phones and a node behind one relay, ratchets on), with bob demanding a
    /// delivery stamp of `recipientStampCost` and holding a delivery limit of
    /// `recipientDeliveryLimitKB` (the cap his `/get` sends) when given.
    ///
    /// `nodeLimitsKB`: the node's per-transfer and per-sync limits (default 256 / 10,240 KB).
    func sizeProduction(recipientStampCost: Double?, recipientDeliveryLimitKB: UInt64? = nil,
                        nodeLimitsKB: NodeLimits? = nil,
                        nodeIgnoresClientLimit: Bool = false) async -> ProductionNetwork {
        let alice = messenger("alice", on: [.uplink], ratchets: true)
        let bob = messenger("bob", on: [.uplink], ratchets: true, configure: { state in
            if let recipientStampCost { state.deliveryStampCost = recipientStampCost }
            if let recipientDeliveryLimitKB { state.deliveryTransferLimitKB = recipientDeliveryLimitKB }
        })
        let node = propagationHost("node", on: [.uplink], ignoresClientLimit: nodeIgnoresClientLimit,
                                   configure: { state in
            if let nodeLimitsKB {
                state.propagationTransferLimitKB = nodeLimitsKB.transfer
                state.propagationSyncLimitKB = nodeLimitsKB.sync
            }
        })
        let hub = relay()
        await hub.comeOnline()
        await bringOnline(alice, bob)
        await node.comeOnline()
        await advance(seconds: 5)
        await alice.usePropagationNode(node)
        await bob.usePropagationNode(node)
        return ProductionNetwork(alice: alice, bob: bob, node: node, relay: hub)
    }
}

// MARK: Radio fragments

/// One packet a node put on a paced medium, put back together from its fragments.
struct AiredPacket {
    let raw: Data
    let fragments: Int
    /// When its last fragment went on the air.
    var at: Duration = .zero
    var packet: Packet? { Packet(raw: raw) }
}

extension MessagingWorld {
    /// The packets `node` put on `medium` at or after `since`, each reassembled from the frames it
    /// went out in, with how many there were: Meshtastic `[index][pos][body]` frames (the last pos
    /// negative), MeshCore 14-byte-header datagrams (`index`, `total` at bytes 12 and 13), one BLE
    /// send's fragments (5-byte header), an RNode frame (a whole packet).
    func airedPackets(by node: Messenger, on medium: Medium, since: Duration = .zero) -> [AiredPacket] {
        let wiring = node.port.wiring
        var out: [AiredPacket] = []
        switch medium {
        case .meshtastic:
            var body = Data(), count = 0
            for (frame, at) in wiring.mesh.out.value where at >= since {
                guard frame.count >= 2 else { continue }
                body.append(frame.dropFirst(2))
                count += 1
                if Int8(bitPattern: frame[frame.startIndex + 1]) < 0 {
                    out.append(AiredPacket(raw: body, fragments: count, at: at))
                    body = Data()
                    count = 0
                }
            }
        case .meshCore:
            var body = Data(), count = 0
            for (frame, at) in wiring.core.out.value where at >= since {
                let f = Data(frame)
                guard f.count >= ScotMeshRawCodec.headerSize else { continue }
                body.append(f.dropFirst(ScotMeshRawCodec.headerSize))
                count += 1
                if Int(f[12]) == Int(f[13]) - 1 {
                    out.append(AiredPacket(raw: body, fragments: count, at: at))
                    body = Data()
                    count = 0
                }
            }
        case .ble:
            for (call, at) in wiring.ble.calls.value where at >= since {
                guard case let .send(_, fragments) = call else { continue }
                let raw = fragments.reduce(into: Data()) { $0.append(Data($1).dropFirst(BLEFragmenter.headerLength)) }
                out.append(AiredPacket(raw: raw, fragments: fragments.count, at: at))
            }
        case .rnode:
            for (frame, at) in wiring.rnode.out.value where at >= since {
                out.append(AiredPacket(raw: frame, fragments: 1, at: at))
            }
        case .hub, .uplink, .lan, .tcpServer:
            break
        }
        return out
    }
}

// MARK: The push hub's batching (MODELLED)

/// rns-push's dispatcher batching, MODELLED from `rns_push/dispatcher.py` (read, not run):
/// `MAX_PACKETS = 8`, `MAX_B64 = 3500` (:10-11). `_add` (:116-129) base64-encodes each packet for a
/// destination; when the batch's encoded size plus the new entry would exceed `MAX_B64` the batch is
/// flushed as one push first, and a batch that reaches `MAX_PACKETS` is flushed at once. Not
/// modelled: the 0.5 s window (`WINDOW`, :9; every packet here is taken as arriving in one window),
/// the alert and silent rate limits (20 and 6 a minute, :12-14); the SILENT pushes rns-push also
/// sends for LINKREQUEST packets (interface.py:23, 224; batched apart, keyed `(destination,
/// silent)`); and the "propagated" alert it sends when its store watcher sees a message for the
/// phone arrive at the node (interface.py:397-399, dispatcher.py:34-37, 71), which carries no
/// packet and only tells the app to sync.
enum PushHubModel {
    static let maxPackets = 8
    static let maxBase64 = 3500

    /// The pushes the hub would send for `packets` handed to it in one window, in order.
    static func batches(_ packets: [Data]) -> [[Data]] {
        var pushes: [[Data]] = []
        var batch: [Data] = []
        var size = 0
        for raw in packets {
            let entry = raw.base64EncodedString().count
            if !batch.isEmpty, size + entry > maxBase64 {
                pushes.append(batch)
                batch = []
                size = 0
            }
            batch.append(raw)
            size += entry
            if batch.count >= maxPackets {
                pushes.append(batch)
                batch = []
                size = 0
            }
        }
        if !batch.isEmpty { pushes.append(batch) }
        return pushes
    }
}
