import Foundation
import ComposableArchitecture
import ReTiCA

/// The Reticulum Link establishment handshake as a TCA feature (one instance per link).
/// Drives the initiator and responder roles through PENDING→HANDSHAKE→ACTIVE via the
/// three-packet handshake (LINKREQUEST → LRPROOF → LRRTT). Interface-agnostic: raw packet
/// bytes arrive via `received`/`acceptRequest`; outbound bytes leave via `delegate(.transmit)`.
/// After establishment the link can carry encrypted application data (DATA/NONE) and be
/// explicitly closed (LINKCLOSE). A clock-driven watchdog times out hung handshakes, sends
/// keepalives (initiator 0xFF / responder 0xFE) to keep active links alive, and tears down
/// links that go silent (all via cancellable timer effects, cancelled on close).
@Reducer
public struct LinkSession {
    public enum Role: Equatable, Sendable { case initiator, responder }
    public enum Status: Equatable, Sendable { case pending, handshake, active, closed }
    public enum CloseReason: Equatable, Sendable {
        case initiatorClosed, destinationClosed, timedOut
        /// A channel envelope went unproven through `ChannelConstants.maxTries` sends, and the
        /// channel tore the link down (RNS Channel.py:469-483 → `LinkChannelOutlet.timed_out`).
        case channelRetriesExhausted
    }

    /// Why establishment failed. The distinction is load-bearing above: a timeout is evidence
    /// about the PATH, a rejection is evidence about the PEER.
    public enum EstablishmentFailure: Equatable, Sendable {
        /// No LINKPROOF within `establishmentTimeout`. Usually means our PATH is wrong (peer moved,
        /// relay gone, peer absent) rather than that the peer refused — the peer never spoke at all.
        case timedOut
        /// The peer ANSWERED but the handshake did not validate (bad proof, empty session key,
        /// undecodable handshake data). The path demonstrably works; the problem is at the peer.
        case handshakeRejected
    }

    static let keepaliveByte: UInt8 = 0xFF
    static let keepaliveReplyByte: UInt8 = 0xFE
    /// Reference RNS's keepalive derivation (RNS/Link.py:83-94, 795-797): the cadence scales
    /// with measured RTT and is clamped into this range. Both ends of a link derive the SAME
    /// cadence, because the initiator ships its measured RTT to the responder in the LRRTT
    /// packet — which is why a link's keepalives always fit inside its peer's stale window.
    static let keepaliveMaxRTTRatio = 360.0 / 1.75   // KEEPALIVE_MAX / KEEPALIVE_MAX_RTT
    static let keepaliveMin: TimeInterval = 5        // KEEPALIVE_MIN
    static let keepaliveMax: TimeInterval = 360      // KEEPALIVE_MAX
    /// Most packets a responder holds while waiting for the LRRTT. The initiator's legitimate
    /// pre-RTT burst is an identify plus a request or two; the cap stops a session-key holder
    /// from growing the buffer without bound during the establishment window.
    static let handshakeBacklogLimit = 8
    /// One inbound packet held in `State.handshakeBacklog`, with the interface it arrived on.
    struct BufferedPacket: Equatable, Sendable {
        var data: Data
        var arrivalInterface: InterfaceID?
    }
    static let resourceSDU = 464
    static let requestMDU = 431
    public static let maxEfficientSize = 1_048_575

    /// Reference's segments of `data` (RNS Resource.py:302-324): one while it is at most
    /// MAX_EFFICIENT_SIZE, else ((count − 1) / MAX_EFFICIENT_SIZE) + 1 of MAX_EFFICIENT_SIZE bytes
    /// each, the last holding the rest.
    static func segments(of data: Data) -> [Data] {
        guard data.count > maxEfficientSize else { return [data] }
        var segments: [Data] = []
        var off = data.startIndex
        while off < data.endIndex {
            let end = data.index(off, offsetBy: maxEfficientSize, limitedBy: data.endIndex) ?? data.endIndex
            segments.append(Data(data[off ..< end]))
            off = end
        }
        return segments
    }

    /// Whether a segment's advertisement could come from a reference sender, so that what a split
    /// holds in memory is bounded by its `d`. Unsplit advertisements pass. A reference sender sets
    /// `l` = ((d − 1) // MAX_EFFICIENT_SIZE) + 1 from the whole object's size `d`, which every
    /// segment repeats (Resource.py:300, :310, :787-797), marks the split iff `l` > 1
    /// (:207-208, :305, :312) and numbers the segments 1...l (:311). Every advertisement's `t` is at
    /// most MAX_EFFICIENT_SIZE·3 there (`ResourceAdvertisement.unpack`, Resource.py:1407); for a
    /// segment that is reference's own bound. Reference checks none of the rest, as it writes the
    /// segments to a file (Resource.py:202, :725-727); ReTiCA holds them in memory, so a segment
    /// count no `d` gives (`l` = 2^32 with `d` = 1) is refused instead of accumulated.
    static func splitIsSound(_ adv: ResourceAdvertisement, _ held: State.SegmentAccumulator?) -> Bool {
        guard adv.isSplit || adv.totalSegments > 1 else { return true }
        let mes = UInt64(maxEfficientSize)
        guard adv.isSplit, adv.totalSegments > 1, adv.dataSize > 0,
              adv.totalSegments == (adv.dataSize - 1) / mes + 1,
              adv.segmentIndex >= 1, adv.segmentIndex <= adv.totalSegments,
              adv.transferSize <= mes * 3
        else { return false }
        if let held {
            guard held.total == adv.totalSegments,
                  held.dataSize == .max || held.dataSize == adv.dataSize else { return false }
        }
        return true
    }

    @ObservableState
    public struct State: Equatable {
        public let id: UUID
        public var role: Role
        public var status: Status
        public var interfaceID: InterfaceID
        public var linkID: Data
        public var ephemeral: Identity
        public var destinationHash: Data
        public var destinationIdentity: Identity?   // initiator: peer identity that signs the proof
        public var owningIdentity: Identity?         // responder: local identity owning the destination
        public var peerX25519Pub: Data?
        /// Responder only: the initiator's per-link Ed25519 public key, link-request bytes 32..<64.
        /// RNS loads it as `peer_sig_pub` (Link.py:411-416) to validate the initiator's packet proofs.
        public var peerSigningPub: Data? = nil
        public var sessionKey: Data
        public var requestedAt: Double?
        public var rtt: Double?
        public var activatedAt: Double?
        public var lastInbound: Double?
        /// Last time an AUTHENTICATED non-keepalive packet arrived — i.e. one that actually
        /// decrypted under the session key. `LinkPlane` evicts responder links in order of this
        /// clock, so it must not be advanceable by an unauthenticated peer.
        ///
        /// RNS keeps the same keepalive-vs-data distinction (`if packet.context != KEEPALIVE:
        /// self.last_data = self.last_inbound`) but stamps it BEFORE it decrypts. We deliberately
        /// diverge: without the decryption requirement, an attacker advances this with garbage and
        /// the eviction policy protects exactly the wrong links.
        public var lastData: Double?
        /// Set by a LOCAL interface disconnect: permits ONE re-home from an unauthenticated
        /// packet, because a reconnected BLE peer's only traffic on an idle link is a plaintext
        /// keepalive. A remote attacker cannot forge a local disconnect. One-shot by design —
        /// it clears on the re-home it authorises, so a disconnect does not permanently downgrade
        /// this element to unauthenticated re-homing.
        public var rehomePermitted: Bool = false
        public var remoteIdentity: Identity?
        public var pendingRequests: Set<Data>
        public var transfers: IdentifiedArrayOf<ResourceTransfer.State> = []
        public struct SegmentedSend: Equatable, Sendable {
            public var remaining: [Data]        // segment payloads not yet sent (index order, cursor at front)
            public var nextIndex: UInt64         // 1-based index of the NEXT segment to send
            public var total: UInt64
            public var originalHash: Data
            public var totalDataSize: UInt64
            public var currentTransferID: UUID   // the hosted transfer for the segment in flight
            /// A split request or response carries its request id into every segment, as
            /// reference's `__prepare_next_segment` does (RNS Resource.py:787-797).
            public var requestID: Data? = nil
            public var isResponse: Bool = false
        }
        public var segmentedSend: SegmentedSend? = nil
        /// Split requests and responses being sent, one entry per split (a plain split is
        /// `segmentedSend`). Reference splits every Resource over MAX_EFFICIENT_SIZE, requests and
        /// responses included (RNS Resource.py:278-312, reached from Link.py:592 and :939).
        public var segmentedReplies: [SegmentedSend] = []
        /// The largest response, in bytes of its advertised data size `d`, each pending request
        /// accepts (reference `RequestReceipt.max_response_size`, RNS Link.py:559-596, checked at
        /// :1135-1140). A request without one accepts any size.
        public var responseLimits: [Data: Int] = [:]
        /// Transfers ended by `.cancelResource`. Their `.failed` is not surfaced as
        /// `resourceFailed`: the owner asked for the cancel, so it is not news, and a late report
        /// could otherwise be mistaken for the failure of whatever the owner sends next. A later
        /// segment of a split send cancelled while it was still to be prepared stays here, and in
        /// `transfers`, until it has been prepared, advertised and cancelled (or the link closes).
        public internal(set) var cancelledTransferIDs: Set<UUID> = []
        public struct SegmentAccumulator: Equatable, Sendable {
            public var total: UInt64
            public var parts: [UInt64: Data]     // segmentIndex (1-based) -> segment data
            /// The whole object's advertised size `d`, which every segment repeats (reference
            /// `total_size`, RNS Resource.py:300). The segments held never add up to more.
            public var dataSize: UInt64 = .max
            /// Bytes held in `parts`.
            public var bytes: Int = 0
        }
        public var incomingSegments: [Data: SegmentAccumulator] = [:]   // keyed by originalHash
        public var pendingDataReceipts: [Data: Data] = [:]              // sentPacketHash(32) → caller token
        public var establishmentTimeout: TimeInterval
        /// The configured keepalive cadence, and the fallback until RTT is measured. Every
        /// arming site runs after the handshake sets `rtt`, so in practice this is the floor of
        /// `staleTime` below rather than the cadence — see `effectiveKeepalive` for why using it
        /// as the cadence breaks RNS interop.
        public var keepaliveInterval: TimeInterval
        /// The cadence this link actually keeps alive: RNS's RTT-derived value once the
        /// handshake has measured one. A fixed 30 s cannot interoperate, because RNS clamps its
        /// own derivation to a 5 s floor on a fast link and reaps a link silent for twice that —
        /// so a peer's tightest stale window is 10 s, and a 30 s keepalive never arrives in time.
        /// Derived from `timingRTT`: on a paced radio, reference's cadence for the rtt it measures
        /// there (Link.py:883, 360 s on LongFast), not the 5 s floor of an rtt measured as ≈0, which
        /// put one paced fragment on the air every 5 s for as long as the link was up.
        var effectiveKeepalive: TimeInterval {
            guard let rtt = timingRTT else { return keepaliveInterval }
            return min(max(rtt * LinkSession.keepaliveMaxRTTRatio, LinkSession.keepaliveMin),
                       LinkSession.keepaliveMax)
        }
        /// How long this link tolerates INBOUND silence. Never shorter than the configured
        /// window, and never shorter than two of its own keepalives — the coupling RNS relies on
        /// so that a link still being kept alive is never reaped by its own watchdog, including
        /// on a slow link where the derived cadence is far longer than 30 s.
        var staleTime: TimeInterval { max(keepaliveInterval, effectiveKeepalive) * 2 }
        /// The rtt the link's timers use: the measured `rtt`, never below the handshake's airtime at
        /// `interfaceBitrate` (`LinkTiming.handshakeAirtime`, which says why). It sets the link packet
        /// receipt and the request deadline (reference's `rtt·6` terms, Packet.py:430, Link.py:577),
        /// the keepalive and stale time (Link.py:883-884), the rtt handed to every Resource on the
        /// link, and the rtt an initiator sends in its LRRTT, so the responder (whose own is at least
        /// it, as reference's `max(measured, rtt)`, Link.py:608) never reaps a link kept alive at
        /// this cadence. nil until the handshake measured one.
        ///
        /// `rtt` keeps the measurement. The channel and its stream writers use this one too.
        ///
        /// On LongFast this gives reference's 720 s stale time, so a link the peer has dropped is no
        /// longer reaped by unanswered 5 s keepalives after 60 s. LXMF tears its delivery link down
        /// when a link packet's proof times out, as reference does (LXMessage.py:638-643), which is
        /// what ends such a half-open link (`LXMFNode`'s `.packetDeliveryFailed`). The receipt here
        /// waits 6·timingRTT + 11.25 s where reference waits max(rtt·6, 5 ms) (Packet.py:430), so on
        /// a fast link LXMF's 10 s resend comes before it. LXMF therefore tears down on ANY send's
        /// lost proof, not only the latest's (IS-32); on the latest's alone it never fired there.
        public var timingRTT: Double? {
            rtt.map { max($0, LinkTiming.handshakeAirtime(bytes: establishmentCost, bitrate: interfaceBitrate)) }
        }
        public var relayNextHop: Data? = nil
        /// Responder only: authenticated link traffic (DATA/NONE, LINKIDENTIFY, REQUEST, CHANNEL) that
        /// arrived while still in `.handshake`, i.e. BEFORE the LRRTT that activates the link.
        /// Replayed in arrival order, right after `.established`, when the LRRTT lands. Bounded by
        /// `LinkSession.handshakeBacklogLimit`; dropped if the handshake times out.
        var handshakeBacklog: [BufferedPacket] = []
        /// This link's RNS `Channel`: nil until `.openChannel` (or `.registerChannelMessageType`),
        /// and nil again once the link closes, by any path.
        public var channel: ChannelState? = nil
        /// The largest plain Resource (not a request or a response) this link accepts, in bytes of
        /// its advertised data size (the uncompressed total across segments, reference
        /// `get_data_size`, RNS Resource.py:1317, :1346). nil: every one is accepted. One over it is
        /// refused at its advertisement with a RESOURCE_RCL, as reference's `ACCEPT_APP` callback
        /// refusing it does (RNS Link.py:1153-1159 → `Resource.reject`, Resource.py:157-162); the
        /// sender then sees the transfer REJECTED (Link.py:1208-1215, Resource.py:1148-1151).
        /// `LinkPlane` sets it on a responder link from `LinkPlane.State.incomingResourceLimits`.
        public var incomingResourceLimit: Int? = nil
        /// The bitrate of the interface the handshake crossed first (the next hop's for an
        /// initiator, the arrival interface's for a responder), nil when unknown. `timingRTT` (not
        /// the measured `rtt`) is never below the handshake's airtime at it
        /// (`LinkTiming.handshakeAirtime`).
        public var interfaceBitrate: Int? = nil
        /// Bytes of this link's handshake, reference `establishment_cost`: the LINKREQUEST and the
        /// LRPROOF (Link.py:215, :401, :459, :496).
        public var establishmentCost: Int = 0
        /// The window and expected rate this link's last completed incoming Resource ended with
        /// (reference `last_resource_window` / `last_resource_eifr`, Link.py:1344-1348); the next
        /// one starts from them (Resource.py:219-224).
        public var lastResourceWindow: Int? = nil
        public var lastResourceEIFR: Double? = nil
        /// Initiator: link to a known destination identity.
        public init(id: UUID = UUID(), initiatorTo destinationIdentity: Identity, destinationHash: Data,
                    interfaceID: InterfaceID, ephemeral: Identity = Identity(),
                    establishmentTimeout: TimeInterval = LinkTiming.defaultEstablishmentTimeout, keepaliveInterval: TimeInterval = 30,
                    relayNextHop: Data? = nil) {
            self.id = id
            self.role = .initiator
            self.status = .pending
            self.interfaceID = interfaceID
            self.linkID = Data()
            self.ephemeral = ephemeral
            self.destinationHash = destinationHash
            self.destinationIdentity = destinationIdentity
            self.owningIdentity = nil
            self.peerX25519Pub = nil
            self.sessionKey = Data()
            self.requestedAt = nil
            self.rtt = nil
            self.activatedAt = nil
            self.lastInbound = nil
            self.lastData = nil
            self.rehomePermitted = false
            self.remoteIdentity = nil
            self.pendingRequests = []
            self.establishmentTimeout = establishmentTimeout
            self.keepaliveInterval = keepaliveInterval
            self.relayNextHop = relayNextHop
        }

        /// Responder: accept links for a destination owned by `owningIdentity`.
        public init(id: UUID = UUID(), responderFor owningIdentity: Identity, destinationHash: Data,
                    interfaceID: InterfaceID, ephemeral: Identity = Identity(),
                    establishmentTimeout: TimeInterval = LinkTiming.defaultEstablishmentTimeout, keepaliveInterval: TimeInterval = 30) {
            self.id = id
            self.role = .responder
            self.status = .pending
            self.interfaceID = interfaceID
            self.linkID = Data()
            self.ephemeral = ephemeral
            self.destinationHash = destinationHash
            self.destinationIdentity = nil
            self.owningIdentity = owningIdentity
            self.peerX25519Pub = nil
            self.sessionKey = Data()
            self.requestedAt = nil
            self.rtt = nil
            self.activatedAt = nil
            self.lastInbound = nil
            self.lastData = nil
            self.rehomePermitted = false
            self.remoteIdentity = nil
            self.pendingRequests = []
            self.establishmentTimeout = establishmentTimeout
            self.keepaliveInterval = keepaliveInterval
        }
    }

    public enum Action: Equatable {
        case establish
        case acceptRequest(Data)
        /// `arrivalInterface` is the interface the packet actually arrived on. `nil` means the
        /// caller did not specify one — the session will not re-home. Defaulted so that callers
        /// testing session logic (rather than routing) need not thread it through.
        case received(Data, arrivalInterface: InterfaceID? = nil)
        case send(Data)
        case identify(Identity)
        case close
        case establishmentDeadline
        case keepaliveDeadline
        case inactivityDeadline
        case sendResource(Data)
        /// `maxResponseSize`: the largest response accepted, in bytes of its data size (reference
        /// `Link.request(max_response_size=)`, RNS Link.py:559-596). A larger one is refused at its
        /// advertisement and the request fails (Link.py:1135-1140). nil: any size.
        case sendRequest(path: String, data: Data, maxResponseSize: Int? = nil)
        case sendResponse(requestID: Data, data: Data)
        case requestDeadline(Data)
        case sendWithReceipt(data: Data, token: Data)
        case dataProofDeadline(packetHash: Data)
        /// Prove ONE inbound link data packet, by its `packetHash` (as surfaced with
        /// `delegate(.dataReceived)`). Mirrors reference `RNS.Packet.prove()` →
        /// `RNS.Link.prove_packet` (RNS 1.6.0 Link.py:463-474), in either link role. Deliberately an explicit command, not a
        /// policy flag: RNS proves per-destination (`proof_strategy`, default `PROVE_NONE`), so the
        /// decision belongs to whichever composition classified the packet — see `LXMFServiceNode`.
        case provePacket(packetHash: Data)
        /// Cancel OUR plain outbound Resource `hash` — the hash `resourceStarted`, `resourceProgress`
        /// and `resourceConcluded` report, i.e. a split send's original hash. The transfer in flight
        /// sends the standard RESOURCE_ICL (one not yet advertised has nothing on the wire to
        /// cancel and sends nothing), segments not yet sent are dropped, and no
        /// `resourceFailed` follows. Unknown hash: no-op. Mirrors reference `Resource.cancel()`
        /// (RNS/Resource.py:1084-1117) as driven by `LXMRouter.cancel_outbound`.
        ///
        /// One case goes beyond the reference. A split send cancelled BETWEEN segments (the last
        /// one proven, the next still to be prepared) has nothing on the wire, yet the receiver
        /// holds the proven segments and would keep them, untold, until the link closed. So the
        /// next segment's preparation is not stopped: when it is done the segment is advertised
        /// and its RESOURCE_ICL follows at once, which the receiver handles as any cancelled
        /// transfer. The owner sees no difference (the send is over when this returns); a later
        /// send on this link waits behind that one preparation.
        case cancelResource(hash: Data)
        /// Open this link's channel (RNS `Link.get_channel()`, Link.py:1007-1014). Idempotent; there
        /// is no wire handshake. Until a channel is open, inbound CHANNEL packets are dropped
        /// unproven (Link.py:1234-1236).
        case openChannel
        /// Accept envelopes of `type` on this link's channel, opening it first if needed.
        case registerChannelMessageType(ChannelMessageType)
        /// Send one channel message (RNS `Channel.send`, Channel.py:495-530). Answered by
        /// `channelMessageSent` or `channelSendRejected`, then `channelMessageDelivered` once the
        /// peer proves it.
        case sendChannelMessage(type: ChannelMessageType, payload: Data, token: Data)
        /// Internal: the retry timer of the outbound envelope `sequence` ran out.
        case channelDeadline(sequence: UInt16)
        /// Buffer (RNS `RawChannelReader`, Buffer.py:116-165): deliver stream data for `streamID` as
        /// `streamDataReceived`. Opens the channel and registers the stream message type `0xFF00`.
        /// An id above 0x3FFF registers nothing and is answered by `streamIDRejected`.
        case openStreamReader(streamID: UInt16)
        /// Stop delivering `streamID`. Its data is then dropped, still advancing the ring; `0xFF00`
        /// stays registered (`RawChannelReader.close`, Buffer.py:188-191).
        case closeStreamReader(streamID: UInt16)
        /// Buffer (RNS `RawChannelWriter.write`, Buffer.py:232-267): send ONE chunk of `data` on
        /// `streamID`, answered by `streamWritten(token, consumed)`. Call again with the rest. A
        /// chunk that went out is also reported by `channelMessageDelivered(token)` once proven. An
        /// id above 0x3FFF is answered by `streamIDRejected` instead.
        case writeStream(streamID: UInt16, data: Data, token: Data)
        /// Buffer (RNS `RawChannelWriter.close`, Buffer.py:269-280): send an empty EOF chunk, once the
        /// channel is ready or after a wait, and mark every later write to `streamID` EOF. Answered
        /// by `streamWritten(token, consumed: 0)` whether or not the EOF went out; an id above
        /// 0x3FFF by `streamIDRejected`, at once and with nothing marked.
        case closeStreamWriter(streamID: UInt16, token: Data)
        /// Internal: the wait of the pending EOF for `streamID` / `token` ran out.
        case streamEOFDeadline(streamID: UInt16, token: Data)
        case transfer(IdentifiedActionOf<ResourceTransfer>)
        case delegate(Delegate)

        public enum Delegate: Equatable {
            case transmit(InterfaceID, Data)
            case established(linkID: Data, sessionKey: Data)
            case establishmentFailed(EstablishmentFailure)
            /// An inbound application data packet. `packetHash` is the 32-byte hash the sender
            /// records as its pending receipt — pass it back to `.provePacket` to prove the packet.
            /// (Mirrors the reference callback signature `LXMRouter.propagation_packet(data, packet)`,
            /// which receives BOTH the decoded payload and the packet it must prove.)
            case dataReceived(data: Data, packetHash: Data)
            case closed(CloseReason)
            case resourceReceived(Data)
            /// A plain outbound Resource was taken on by `.sendResource`, under `hash`: what its
            /// `resourceProgress`, `resourceConcluded` and `resourceFailed` will carry and what
            /// `.cancelResource` takes. Emitted at once, before the Resource is prepared and so
            /// before anything of it is sent: its owner can name it while it is being prepared.
            case resourceStarted(hash: Data)
            case resourceConcluded(Data)
            /// A plain Resource on this link failed. `rejected` is true when the peer refused it (see
            /// `ResourceTransfer.Action.Delegate.failed`). Not emitted for a `.cancelResource`.
            case resourceFailed(Data, rejected: Bool)
            /// Progress of a plain (non-request, non-response) Resource, either direction. `hash` is
            /// what `resourceConcluded`/`resourceFailed` carry: a split Resource's original hash.
            case resourceProgress(hash: Data, role: ResourceTransfer.Role, bytesDone: Int,
                                  bytesTotal: Int, segment: Int, segments: Int)
            case identified(Identity)
            /// A request went out under `requestID` (RNS `RequestReceipt.request_id`): what its
            /// `responseReceived` / `requestFailed` will carry, so the sender can route the answer to
            /// the request it asked rather than to whatever else waits on the link.
            case requestSent(requestID: Data, path: String)
            case responseReceived(requestID: Data, data: Data)
            case requestFailed(requestID: Data)
            case requestReceived(requestID: Data, pathHash: Data, data: Data)
            case packetDelivered(token: Data)
            case packetDeliveryFailed(token: Data)
            /// The session rebound to a new interface. `LinkPlane` re-homes in-flight transfers.
            case rehomed(InterfaceID)
            /// This link's linkID is now assigned — register it so Transport treats it as local
            /// (never relays or shadows it). Emitted for both initiator (.establish) and responder
            /// (.acceptRequest).
            case linkIDAssigned(Data)
            /// A channel envelope of a registered type was delivered in sequence order.
            case channelMessageReceived(msgType: UInt16, payload: Data)
            /// A channel message went out under `sequence`.
            case channelMessageSent(token: Data, sequence: UInt16)
            /// The peer proved the channel message sent with `token`.
            case channelMessageDelivered(token: Data)
            /// `sendChannelMessage` sent nothing.
            case channelSendRejected(token: Data, reason: ChannelSendRejection)
            /// A chunk of stream `streamID`, in order, for an open reader: inflated if it came
            /// compressed. `eof` is the chunk's own bit; the reference reader makes it sticky.
            case streamDataReceived(streamID: UInt16, data: Data, eof: Bool)
            /// What `writeStream` / `closeStreamWriter` did: `consumed` input bytes went out. 0 when
            /// nothing did (no channel, link not active, window full),
            /// as `RawChannelWriter.write` returns 0 on ME_LINK_NOT_READY (Buffer.py:264-267).
            case streamWritten(token: Data, consumed: Int)
            /// `openStreamReader` (`token` nil), `writeStream` or `closeStreamWriter` named a stream
            /// id above 0x3FFF and did nothing. Not a "retry": the reference raises ValueError
            /// (Buffer.py:74-75).
            case streamIDRejected(streamID: UInt16, token: Data?)
        }
    }

    @Dependency(\.date) var date
    @Dependency(\.continuousClock) var clock
    @Dependency(\.uuid) var uuid
    @Dependency(\.randomBytes) var randomBytes

    enum CancelID: Hashable {
        case establishment, keepalive, inactivity, request(Data), receipt(Data)
        /// The retry timer of outbound channel envelope `sequence` (`LinkSession+Channel.swift`).
        case channel(UInt16)
        /// The wait of a pending stream EOF (`LinkSession+Stream.swift`).
        case streamEOF(streamID: UInt16, token: Data)
    }

    public init() {}

    /// The identity whose signature proves a packet WE sent on this link, i.e. RNS's
    /// `peer_sig_pub` (Link.py:1279-1283). An initiator loads it from the destination identity
    /// (Link.py:492); a responder from the link request's Ed25519 half (Link.py:411-416), paired
    /// here with the request's X25519 half only so `Identity` can hold it.
    func proofValidator(_ state: State) -> Identity? {
        switch state.role {
        case .initiator:
            return state.destinationIdentity
        case .responder:
            guard let x = state.peerX25519Pub, let ed = state.peerSigningPub else { return nil }
            return Identity(publicKey: x + ed)
        }
    }

    /// Transmit a proof of the inbound link packet `packetHash`, or nothing when the F4 guards
    /// refuse. Reference RNS 1.6.0 Link.py:463-474 `prove_packet`:
    ///   signature  = self.sign(packet.packet_hash)
    ///   proof_data = packet.packet_hash + signature
    ///   RNS.Packet(self, proof_data, RNS.Packet.PROOF).send()   # context NONE, unencrypted
    /// `self.sign` uses the link's `sig_prv` (Link.py:1276-1277): on a RESPONDER the owning
    /// destination's identity key (Link.py:303), on an INITIATOR the per-link Ed25519 key
    /// (Link.py:316) whose public half went out in the LINKREQUEST — which is `state.ephemeral`, sent
    /// whole by `.establish`. The peer validates against whichever it loaded (`proofValidator`).
    /// F4 guard set: the signer is read from session state, never from an action argument; the link
    /// must be `.active`; and the signer must hold a private key, because `Identity.sign`
    /// `preconditionFailure`s without one. A keyless signer can be seeded by a direct-composition
    /// caller, so guard the crash site itself, which also defends every caller (`.provePacket` and
    /// the channel's prove-on-receive).
    func proofTransmit(_ state: State, packetHash: Data) -> Effect<Action> {
        let signer: Identity? = state.role == .initiator ? state.ephemeral : state.owningIdentity
        guard state.status == .active, let signer, signer.privateKey != nil else { return .none }
        let proofData = packetHash + signer.sign(packetHash)
        let proofPacket = Packet(headerType: .header1, packetType: .proof,
                                 transportType: .broadcast, destinationType: .link,
                                 context: .none, contextFlag: false, hops: 0,
                                 destinationHash: state.linkID, transportId: nil,
                                 payload: proofData)
        guard let raw = try? proofPacket.packed() else { return .none }
        return .send(.delegate(.transmit(state.interfaceID, raw)))
    }

    /// Host the first segment of an outbound request or response Resource carrying `packed`, and,
    /// when it is split, record the rest in `segmentedReplies`; returns the transfer to advertise.
    /// Reference sends each next segment once the previous one is proven, with the request id and
    /// the response flag carried over (Resource.py:529, :783-797, :807-820).
    func startReplySend(_ state: inout State, _ packed: Data, requestID: Data, isResponse: Bool,
                        advertisementTimeout: Duration?) -> UUID {
        let segments = Self.segments(of: packed)
        let newID = hostReplySegment(&state, segments[0], index: 1, total: UInt64(segments.count),
                                     originalHash: nil, totalDataSize: UInt64(packed.count),
                                     requestID: requestID, isResponse: isResponse,
                                     advertisementTimeout: advertisementTimeout)
        if segments.count > 1 {
            state.segmentedReplies.append(State.SegmentedSend(
                remaining: Array(segments.dropFirst()), nextIndex: 2, total: UInt64(segments.count),
                originalHash: state.transfers[id: newID]?.resourceHash ?? Data(),
                totalDataSize: UInt64(packed.count), currentTransferID: newID,
                requestID: requestID, isResponse: isResponse))
        }
        return newID
    }

    func hostReplySegment(_ state: inout State, _ data: Data, index: UInt64, total: UInt64,
                          originalHash: Data?, totalDataSize: UInt64, requestID: Data, isResponse: Bool,
                          advertisementTimeout: Duration?) -> UUID {
        let rnd = Data(randomBytes(8))
        let prefix = Data(rnd[rnd.startIndex ..< rnd.startIndex + 4])
        let randomHash = Data(rnd[rnd.startIndex + 4 ..< rnd.startIndex + 8])
        let newID = uuid()
        state.transfers.append(ResourceTransfer.State(
            preparing: ResourcePreparation.Request(
                data: data, sessionKey: state.sessionKey, prefix: prefix, randomHash: randomHash,
                sdu: Self.resourceSDU, requestID: requestID, isResponse: isResponse,
                segmentIndex: index, totalSegments: total, originalHash: originalHash,
                totalDataSize: totalDataSize),
            linkID: state.linkID, interfaceID: state.interfaceID, rtt: .seconds(state.timingRTT ?? 1),
            advertisementTimeout: advertisementTimeout, id: newID))
        return newID
    }

    /// Have the link's next outbound Resource prepared and advertised: the first sender still to
    /// be prepared, and only when none is being prepared now.
    ///
    /// An outbound Resource is hosted unprepared (`ResourceTransfer.State.init(preparing:)`): the
    /// compression, encryption and hashing happen away from the reducer, and the advertisement goes
    /// out when they are done. One at a time, in the order the sends were asked for, so the
    /// advertisements leave the link in that order however long each preparation takes. Every place
    /// that hosts a sender returns this, and so does every place a preparation ends (`.prepared`, or
    /// the transfer failing first).
    func advertiseNext(_ state: State) -> Effect<Action> {
        guard !state.transfers.contains(where: { $0.isPreparing }),
              let next = state.transfers.first(where: {
                  $0.role == .sender && $0.status == .idle && $0.preparation != nil
              })
        else { return .none }
        return .send(.transfer(.element(id: next.id, action: .advertise)))
    }

    public var body: some ReducerOf<Self> {
        // LATE CHILD ACTIONS. A transfer can be removed (GC on `.received`/`.concluded`/`.failed`,
        // or reaped on close below) while actions for it are still queued: TCA drains effect
        // actions breadth-first, so a sibling packet's chain (e.g. a LINKCLOSE that arrived in
        // the same TCP read as a resource proof) can remove the element one level before the
        // transfer's own delegate lands. `.forEach` would `reportIssue` for such an action —
        // which is a test failure, and was the "missing element" at this file's `.forEach` in
        // Nbhd's live suite. Nothing can be done with an action for an element that no longer
        // exists, so drop it quietly. Removal itself still cancels the element's running effects
        // (the watchdog timers), so this only catches actions already emitted.
        IgnoringActionsForRemovedElements(withTransfers) { (state: State, action: Action) -> Bool in
            guard case let .transfer(.element(id, _)) = action else { return false }
            return state.transfers[id: id] == nil
        }
    }

    private var withTransfers: some ReducerOf<Self> {
        sessionAndReaper.forEach(\.transfers, action: \.transfer) { ResourceTransfer() }
    }

    @ReducerBuilder<State, Action>
    private var sessionAndReaper: some ReducerOf<Self> {
        Reduce { [date, clock, uuid, randomBytes] state, action in
            func establishmentTimer(_ t: TimeInterval) -> Effect<Action> {
                .run { send in try await clock.sleep(for: .seconds(t)); await send(.establishmentDeadline) }
                    .cancellable(id: CancelID.establishment, cancelInFlight: true)
            }
            func inactivityTimer(_ t: TimeInterval) -> Effect<Action> {
                .run { send in try await clock.sleep(for: .seconds(t)); await send(.inactivityDeadline) }
                    .cancellable(id: CancelID.inactivity, cancelInFlight: true)
            }
            func keepaliveTimer(_ t: TimeInterval) -> Effect<Action> {
                .run { send in while true { try await clock.sleep(for: .seconds(t)); await send(.keepaliveDeadline) } }
                    .cancellable(id: CancelID.keepalive, cancelInFlight: true)
            }
            // MUST be a function, NOT a `let`. `Effect.cancel(id:)` is EAGER: it is built with
            // `.publisher { ... }`, whose closure runs at CONSTRUCTION
            // (ComposableArchitecture/Effects/Publisher.swift:8-10 —
            // `Self(operation: .publisher(createPublisher().eraseToAnyPublisher()))`), and that
            // closure performs `_cancellationCancellables.withValue { $0.cancel(id:path:) }`
            // (ComposableArchitecture/Effects/Cancellation.swift:106-117). Swift evaluates all
            // three `.merge` arguments eagerly, so binding this as a `let` at the top of the
            // `Reduce` closure cancelled establishment + keepalive + inactivity on EVERY action,
            // whether or not the branch returned it. Three consequences, each reproduced by
            // re-introducing the `let` and watching a named test go red:
            //   • the keepalive `while true` loop was cancelled by the very `.keepaliveDeadline`
            //     it had just emitted, so an initiator sent exactly ONE keepalive per link
            //     (activeInitiatorEmitsKeepaliveEveryInterval);
            //   • any action arriving mid-handshake killed the establishment timer, so the
            //     session hung in `.pending` with no deadline — never `.closed`, so never reaped
            //     (strayPacketDoesNotDisarmTheEstablishmentTimer);
            //   • any action with no re-arm behind it killed the inactivity timer — notably the
            //     `.delegate(.transmit)` echo of our own `.send` — so links never timed out
            //     (outboundSendDoesNotDisarmTheInactivityTimer).
            // Note what was NOT broken, since it misleads: inbound packets kept working, because
            // the re-arm hoisted into `.received` re-registers the timer the same action had just
            // destroyed. Only an action that cancels WITHOUT re-arming is observable.
            // Do NOT "simplify" this back to a stored property.
            func cancelAll() -> Effect<Action> {
                .merge(.cancel(id: CancelID.establishment),
                       .cancel(id: CancelID.keepalive),
                       .cancel(id: CancelID.inactivity))
            }
            // The per-link half of every close path's cleanup (`cancelAll` is the fixed timers):
            // pending requests, and the channel with every retry timer it has armed (RNS
            // `link_closed` → `Channel._shutdown`, Link.py:775), so no channel delegate can follow
            // `.closed`. Like `cancelAll`, a function, so its eager cancels run only when called.
            func cancelPending(_ state: inout State) -> Effect<Action> {
                let cancels = state.pendingRequests.map { Effect<Action>.cancel(id: CancelID.request($0)) }
                state.pendingRequests.removeAll()
                state.responseLimits.removeAll()
                return .merge(cancels + [closeChannel(&state)])
            }
            func linkPacket(_ linkID: Data, _ context: PacketContext, _ payload: Data) -> Data? {
                let p = Packet(headerType: .header1, packetType: .data, transportType: .broadcast,
                               destinationType: .link, context: context, contextFlag: false, hops: 0,
                               destinationHash: linkID, transportId: nil, payload: payload)
                return try? p.packed()
            }
            // Close an ACTIVE link from this end: LINKCLOSE out, `.closed(reason)`, everything
            // cancelled. One copy for `.close`, the inactivity deadline and channel retry exhaustion.
            func closeActive(_ state: inout State, _ reason: CloseReason) -> Effect<Action> {
                let cipher = Link.encrypt(state.linkID, sessionKey: state.sessionKey)
                state.status = .closed
                let closedAction = Action.delegate(.closed(reason))
                let pending = cancelPending(&state)
                guard let raw = linkPacket(state.linkID, .linkClose, cipher) else {
                    return .merge(.send(closedAction), cancelAll(), pending)
                }
                return .merge(.send(.delegate(.transmit(state.interfaceID, raw))), .send(closedAction), cancelAll(), pending)
            }

            switch action {
            case .establish:
                guard state.role == .initiator, state.status == .pending, state.linkID.isEmpty
                else { return .none }
                let payload = state.ephemeral.publicKey + Link.signallingBytes
                let packet: Packet
                if let relay = state.relayNextHop {
                    // Destination is via a relay → HEADER_2 LINKREQUEST to the next hop.
                    packet = Packet(headerType: .header2, packetType: .linkRequest, transportType: .transport,
                                    destinationType: .single, context: .none, contextFlag: false, hops: 0,
                                    destinationHash: state.destinationHash, transportId: relay, payload: payload)
                } else {
                    packet = Packet(headerType: .header1, packetType: .linkRequest, transportType: .broadcast,
                                    destinationType: .single, context: .none, contextFlag: false, hops: 0,
                                    destinationHash: state.destinationHash, transportId: nil, payload: payload)
                }
                state.linkID = Link.linkID(requestPacket: packet)     // header-independent — same id either way
                state.requestedAt = date.now.timeIntervalSince1970
                // LEAK GUARD: `packed()` has THREE throws — a non-16-byte `destinationHash`, an MTU
                // overflow, and (on the HEADER_2 relay branch directly above) a `transportId` that
                // is nil or not 16 bytes. That third one is the mode specific to this branch and is
                // the easiest to overlook. Whichever fires, `linkID` and `requestedAt` have already
                // been written and
                // no timer has been armed — bailing to `.none` would leave the element permanently
                // unreachable and unreapable. Emit `establishmentFailed` so `LinkPlane` removes it.
                //
                // `.handshakeRejected` is a DELIBERATE approximation, adjudicated rather than
                // defaulted to. No handshake was attempted — the failure is local packet assembly —
                // so strictly none of the `EstablishmentFailure` cases fit. `.timedOut` would be
                // actively harmful (it routes as path-shaped and solicits a path that cannot help).
                // `.handshakeRejected` routes as peer-shaped, so the caller retries the link: also
                // wrong in principle, but the OUTCOME is right — every retry fails identically and
                // synchronously, so the destination reaches `giveUp` and the message reaches
                // `deliveryFailed`, which is the correct terminal answer. The only cost is wasted
                // attempts on a path that is unreachable through every public endpoint.
                //
                // REVISIT IF this becomes reachable — i.e. if any composition can hand `openLink` a
                // non-16-byte destination hash, a relay `nextHop` that is nil or not 16 bytes, or
                // an MTU shrinks enough for a LINKREQUEST to overflow. Then add a terminal
                // `EstablishmentFailure` case that neither retries nor requests a path.
                // `LinkPlane`'s mapping is an exhaustive switch precisely so that addition is a
                // compile error and a deliberate routing decision.
                //
                // Practically unreachable: `openLink` requires a `transport.learned` identity,
                // which the parser always produces with exactly 16-byte hashes; `packed()` would
                // only throw on a misconfigured caller. The fix is defensive.
                guard let raw = try? packet.packed()
                else { return .send(.delegate(.establishmentFailed(.handshakeRejected))) }
                state.establishmentCost = raw.count                      // Link.py:401
                let id = state.interfaceID
                // Register our linkID with Transport (so it never relays or shadows this link) in
                // the same reducer turn as the transmit. This defeats the reflected-LINKREQUEST
                // attack (F13) NOT because of ordering within this `.merge` — TCA does not guarantee
                // the order in which sibling effects' emitted actions are processed — but because a
                // reflection is an inbound NETWORK event: it cannot arrive until the transmit has
                // left the device and an attacker has observed and echoed it, a full round-trip
                // after this register action was already dispatched.
                return .merge(.send(.delegate(.linkIDAssigned(state.linkID))),
                              .send(.delegate(.transmit(id, raw))),
                              establishmentTimer(state.establishmentTimeout))

            case let .acceptRequest(data):
                // Split into two guards with distinct semantics.
                //
                // INTERNAL invariants: reaching here in the wrong role/status, or with
                // `owningIdentity` nil, means the action was misrouted — a bug on our side, not
                // something a remote peer can trigger. Leave the element alone.
                // (`owningIdentity` is set by `LinkPlane.acceptLinkRequest` from
                // `localDestinations`; it is nil only if the session was misconfigured locally.)
                guard state.role == .responder, state.status == .pending,
                      let owner = state.owningIdentity
                else { return .none }
                // PEER-CONTROLLED validation: a malformed request is remotely triggerable. Any
                // peer that has heard our announce can send wrong-sized payloads. If this guard
                // fails we MUST reap the element — `LinkPlane` appended it before dispatching
                // `.acceptRequest` and only removes elements on a delegate. Bailing to `.none`
                // here would leak the element forever, and `routeLinkPacket` linear-scans
                // `state.links` on every inbound packet.
                //
                // `.establishmentFailed(.handshakeRejected)` is the existing "over, cannot
                // recover" signal. `LinkPlane` gates `linkFailed` on `role == .initiator`, so a
                // responder emitting it removes the element without producing a spurious
                // `linkFailed` for our own served destination.
                guard let packet = Packet(raw: data), packet.packetType == .linkRequest,
                      (packet.payload.count == 64 || packet.payload.count == 67)
                else { return .send(.delegate(.establishmentFailed(.handshakeRejected))) }
                let linkID = Link.linkID(requestPacket: packet)
                let peerPub = Data(packet.payload.prefix(32))
                let ourPriv = Data((state.ephemeral.privateKey ?? Data()).prefix(32))
                let key = Link.sessionKey(ephemeralPrivateX25519: ourPriv,
                                          peerPublicX25519: peerPub, linkID: linkID)
                guard !key.isEmpty else { return .send(.delegate(.establishmentFailed(.handshakeRejected))) }
                state.linkID = linkID
                state.peerX25519Pub = peerPub
                // RNS `load_peer(peer_pub_bytes, peer_sig_pub_bytes)` takes both halves of the
                // request's key (Link.py:411-416); the Ed25519 half validates the initiator's
                // packet proofs.
                state.peerSigningPub = Data(packet.payload[(packet.payload.startIndex + 32)..<(packet.payload.startIndex + 64)])
                state.sessionKey = key
                state.status = .handshake
                let proof = Link.buildProof(linkID: linkID, responderEphemeral: state.ephemeral,
                                            destinationIdentity: owner)
                let packetOut = Packet(headerType: .header1, packetType: .proof,
                                       transportType: .broadcast, destinationType: .link,
                                       context: .linkRequestProof, contextFlag: false, hops: 0,
                                       destinationHash: linkID, transportId: nil, payload: proof)
                // LEAK GUARD: `packed()` throws only if `linkID` is not 16 bytes or the payload
                // overflows MTU. By this point `state.linkID`, `sessionKey`, and `status` have all
                // been written and the session is in `.handshake` with no timer armed — bailing to
                // `.none` would leave the element permanently unreachable and unreapable. Same class
                // of defect as Task 1's responder `packed()` guard; the fix is the same shape.
                //
                // In practice this path is currently unreachable: `Link.linkID(requestPacket:)`
                // always produces 16 bytes (it is a `Crypto.truncatedHash` result), and
                // `Link.buildProof` always returns exactly 99 bytes — far below the 500-byte MTU.
                // No test drives this failure because no public API lets a caller produce a
                // 99-byte proof with a non-16-byte linkID without seeding invalid state directly;
                // seeding state defeats the purpose of the test (see task-2-report.md for
                // the full analysis). The fix is defensive: if the invariants ever break
                // (e.g. a future API change changes `buildProof`'s output size), the element is
                // reaped rather than leaked. `.handshakeRejected` on a responder is suppressed by
                // `LinkPlane`'s role gate, so no spurious `linkFailed` escapes.
                guard let raw = try? packetOut.packed()
                else { return .send(.delegate(.establishmentFailed(.handshakeRejected))) }
                state.establishmentCost = data.count + raw.count         // Link.py:215, :459
                state.requestedAt = date.now.timeIntervalSince1970       // request_time, Link.py:222
                let id = state.interfaceID
                // Register our responder linkID before the proof transmit — same F13 timing
                // guarantee as the initiator path in `.establish`: a reflection is a post-transmit
                // network event, not a within-turn `.merge` ordering concern.
                return .merge(.send(.delegate(.linkIDAssigned(linkID))),
                              .send(.delegate(.transmit(id, raw))),
                              establishmentTimer(state.establishmentTimeout))

            case let .received(data, arrivalInterface):
                guard let packet = Packet(raw: data), packet.destinationHash == state.linkID
                else { return .none }
                let now = date.now.timeIntervalSince1970
                // Initiator's own keepalive echo arrives back on the same link and must NOT count
                // as proof of life from the peer (RNS/Link.py:931 gates the entire receive block
                // on this condition). Drop it before the inactivity re-arm logic.
                if state.role == .initiator, packet.packetType == .data, packet.context == .keepalive,
                   packet.payload == Data([LinkSession.keepaliveByte]) { return .none }
                // Every other inbound packet (including ones that fail decryption) resets the
                // inactivity clock (RNS/Link.py:935 stamps `last_inbound` before decryption).
                // The re-arm is hoisted above the switch deliberately: re-arming per-branch is
                // how the 60s mid-transfer teardown got in — DATA, RESOURCE, REQUEST, RESPONSE,
                // and LINKIDENTIFY each silently omitted it. Adding a new context must not
                // require remembering this.
                // ONE copy of the "did this packet authenticate" policy. Every branch that
                // decrypts must go through this helper rather than calling `Link.decrypt`
                // directly, so that adding a new decrypting context cannot silently forget to
                // advance `lastData`. (The same reasoning as hoisting the inactivity re-arm
                // below: per-branch bookkeeping is how the mid-transfer teardown bug got in.)
                var sawAuthenticatedData = false
                // `sawGenuineData` gates ONLY the `lastData` eviction clock (below). It is a strict
                // subset of `sawAuthenticatedData`, which still gates re-home authentication and must
                // stay set for advertisements. Advertisements authenticate but are not genuine use of
                // the slot, so they set `sawAuthenticatedData` but NOT `sawGenuineData` — otherwise a
                // peer advertising resources it never sends would look "recently active" and outrank
                // quiet legitimate peers in the eviction LRU (F11).
                var sawGenuineData = false
                func authDecrypt(_ payload: Data, _ key: Data) -> Data? {
                    guard let plain = Link.decrypt(payload, sessionKey: key) else { return nil }
                    sawAuthenticatedData = true
                    sawGenuineData = true
                    return plain
                }
                func authDecryptAdvertisement(_ payload: Data, _ key: Data) -> Data? {
                    guard let plain = Link.decrypt(payload, sessionKey: key) else { return nil }
                    sawAuthenticatedData = true    // still counts for re-home
                    return plain                   // NOT sawGenuineData → does not advance lastData
                }
                func dispatch(_ state: inout State) -> Effect<Action> {
                switch (state.role, state.status, packet.packetType, packet.context) {
                case (.initiator, .pending, .proof, .linkRequestProof):
                    // UNAUTHENTICATED INPUT — the initiator-side mirror of the responder RTT
                    // branch below. `linkID` rides unencrypted in every link packet header and
                    // `Transport` routes link-addressed packets ahead of `seenPacketHashes`, so
                    // any observer can inject a packet that lands here.
                    //
                    // Reaping on a bad proof cost us twice: `LinkPlane` removed our own outbound
                    // element, AND `.handshakeRejected` is the one PEER-shaped `LinkFailure`, so
                    // `LXMFNode` answered by retrying the link instead of requesting a path —
                    // spending the whole establishment budget against a route that works.
                    //
                    // Ignore it and let `establishmentDeadline` decide. The establishment timer is
                    // already armed, so the element stays reapable; and the failure then arrives
                    // as `.timedOut` → `.establishmentTimedOut`, which is PATH-shaped and triggers
                    // a path request.
                    guard let destID = state.destinationIdentity,
                          let peerPub = Link.validateProof(proofData: packet.payload,
                                                           linkID: state.linkID,
                                                           destinationIdentity: destID)
                    else { return .none }
                    let ourPriv = Data((state.ephemeral.privateKey ?? Data()).prefix(32))
                    let key = Link.sessionKey(ephemeralPrivateX25519: ourPriv,
                                              peerPublicX25519: peerPub, linkID: state.linkID)
                    guard !key.isEmpty else { return .none }
                    state.peerX25519Pub = peerPub
                    state.sessionKey = key
                    state.status = .active
                    state.activatedAt = now
                    state.lastInbound = now
                    state.establishmentCost += data.count                // Link.py:496
                    state.rtt = now - (state.requestedAt ?? now)         // Link.py:504
                    // The LRRTT carries the timers' rtt (see `timingRTT`), so the responder's stale
                    // window is never shorter than two of our keepalives.
                    let cipher = Link.encrypt(MsgPack.encode(state.timingRTT ?? 0), sessionKey: key)
                    let established = Action.delegate(.established(linkID: state.linkID, sessionKey: key))
                    let extra = Effect<Action>.merge(.cancel(id: CancelID.establishment),
                                                     inactivityTimer(state.staleTime),
                                                     keepaliveTimer(state.effectiveKeepalive))
                    guard let raw = linkPacket(state.linkID, .linkRequestRTT, cipher) else {
                        return .merge(.send(established), extra)
                    }
                    return .merge(.send(.delegate(.transmit(state.interfaceID, raw))), .send(established), extra)

                case (.responder, .handshake, .data, .linkRequestRTT):
                    // UNAUTHENTICATED INPUT: link packets are routed by cleartext linkID ahead of
                    // Transport's seenPacketHashes dedup, and linkID rides unencrypted in every link
                    // packet header — so any observer can inject a packet that lands here. Reaping
                    // on a decrypt failure would let ONE injected packet silently kill a legitimate
                    // establishment (LinkPlane removes the element on .establishmentFailed, and
                    // suppresses linkFailed for responders, so the death is invisible).
                    //
                    // Ignore it instead and let `establishmentDeadline` decide. Same policy as the
                    // (_, .active, .data, .none) branch below: corrupt/foreign data is ignored and
                    // the element stays alive. The establishment timer is already armed, so the
                    // element is still reapable — the §1b invariant holds.
                    guard let plain = authDecrypt(packet.payload, state.sessionKey),
                          let rtt = MsgPack.decodeDouble(plain)
                    else { return .none }
                    // Reference `max(measured_rtt, rtt)` (Link.py:604-608): the responder's own time
                    // from the LINKREQUEST, or the initiator's, whichever is longer.
                    state.rtt = max(now - (state.requestedAt ?? now), rtt)
                    state.status = .active
                    state.activatedAt = now
                    state.lastInbound = now
                    // Replay anything that beat the LRRTT here (see the `.handshake` buffering
                    // branch below), AFTER `.established` and in arrival order, now that the
                    // `.active` branches will accept it.
                    let replays = state.handshakeBacklog.map {
                        Effect<Action>.send(.received($0.data, arrivalInterface: $0.arrivalInterface))
                    }
                    state.handshakeBacklog = []
                    let established = Effect<Action>.send(
                        .delegate(.established(linkID: state.linkID, sessionKey: state.sessionKey)))
                    return .merge(.concatenate([established] + replays),
                                  .cancel(id: CancelID.establishment), inactivityTimer(state.staleTime))

                case (.responder, .handshake, .data, .none),
                     (.responder, .handshake, .data, .linkIdentify),
                     (.responder, .handshake, .data, .request),
                     (.responder, .handshake, .data, .channel):
                    // Authenticated traffic that overtook the LRRTT. The initiator goes `.active`
                    // on the proof and may send DATA/identify/request immediately after the RTT;
                    // nothing guarantees they arrive after it (TCPClientInterface once reordered
                    // its own frames; a multi-path mesh still can). These used to fall to
                    // `default: .none` — the request was silently lost and the initiator's
                    // request timed out ~11 s later.
                    //
                    // Reference RNS (RNS/Link.py `__receive`) gates only on `status != CLOSED`:
                    // it processes LINKIDENTIFY and DATA during HANDSHAKE, but `handle_request`
                    // requires `status == ACTIVE`, so a pre-RTT REQUEST is dropped there too. RNS
                    // does NOT promote a link to ACTIVE on data — only `rtt_packet` (or
                    // `validate_proof` on the initiator) does. So we do not promote either: we
                    // BUFFER, and replay once the LRRTT activates the link, which also keeps the
                    // RTT/keepalive derivation fed by the real RTT.
                    //
                    // Only packets that decrypt under the session key are held (injected junk is
                    // still ignored, as in the RTT branch above), and at most
                    // `handshakeBacklogLimit` of them. The establishment timer stays armed, so a
                    // link that never receives its RTT is still reaped and the buffer with it.
                    guard state.handshakeBacklog.count < LinkSession.handshakeBacklogLimit,
                          authDecrypt(packet.payload, state.sessionKey) != nil
                    else { return .none }
                    state.handshakeBacklog.append(
                        BufferedPacket(data: data, arrivalInterface: arrivalInterface))
                    return .none

                case (_, .active, .data, .none):
                    guard let plain = authDecrypt(packet.payload, state.sessionKey)
                    else { return .none }   // corrupt/foreign data is ignored, link stays active
                    return .send(.delegate(.dataReceived(data: plain, packetHash: packet.packetHash)))

                case (_, .active, .data, .channel):
                    return receiveChannelPacket(&state, packet, decrypt: authDecrypt)

                case (_, .active, .data, .linkClose):
                    guard let plain = authDecrypt(packet.payload, state.sessionKey),
                          plain == state.linkID
                    else { return .none }
                    state.status = .closed
                    let reason: CloseReason = state.role == .initiator ? .destinationClosed : .initiatorClosed
                    return .merge(.send(.delegate(.closed(reason))), cancelAll(), cancelPending(&state))

                case (.responder, .active, .data, .keepalive):
                    state.lastInbound = now
                    var effects: [Effect<Action>] = [inactivityTimer(state.staleTime)]
                    if packet.payload == Data([LinkSession.keepaliveByte]),
                       let raw = linkPacket(state.linkID, .keepalive, Data([LinkSession.keepaliveReplyByte])) {
                        effects.append(.send(.delegate(.transmit(state.interfaceID, raw))))
                    }
                    return .merge(effects)

                case (.initiator, .active, .data, .keepalive):
                    // Our own 0xFF loopback is already dropped by the `keepaliveByte` early return
                    // at the top of `.received`, before `dispatch` is entered at all, so anything
                    // reaching here is the peer's 0xFE reply. One copy of that policy, not two.
                    state.lastInbound = now
                    return inactivityTimer(state.staleTime)                                          // 0xFE reply resets inactivity

                case (_, .active, .data, .resourceAdvertisement):
                    guard let plain = authDecryptAdvertisement(packet.payload, state.sessionKey),
                          let adv = ResourceAdvertisement.unpack(plain) else { return .none }
                    if state.transfers.contains(where: { $0.resourceHash == adv.hash }) { return .none }
                    // Refused with the RCL reference's `Resource.reject` sends (the resource hash, on
                    // the link, context RESOURCE_RCL). No transfer is created, so a re-sent
                    // advertisement is refused again.
                    let (refuseOn, refuseKey, refuseVia) = (state.linkID, state.sessionKey, state.interfaceID)
                    func refuse() -> Effect<Action> {
                        guard let rcl = linkPacket(refuseOn, .resourceReceiverCancel,
                                                   Link.encrypt(adv.hash, sessionKey: refuseKey))
                        else { return .none }
                        return .send(.delegate(.transmit(refuseVia, rcl)))
                    }
                    // A response-Resource is only ours if its request_id is currently pending.
                    if adv.isResponse {
                        guard let rid = adv.requestID, state.pendingRequests.contains(rid) else { return .none }
                        // Over the size the request accepts, or an unsound split: refused, and the
                        // request fails (`response_rejected`, RNS Link.py:1135-1140, :1494-1502).
                        let overLimit = state.responseLimits[rid].map { $0 < 0 || adv.dataSize > UInt64($0) } ?? false
                        if overLimit || !LinkSession.splitIsSound(adv, state.incomingSegments[adv.originalHash]) {
                            state.pendingRequests.remove(rid)
                            state.responseLimits[rid] = nil
                            state.incomingSegments[adv.originalHash] = nil
                            return .merge(refuse(), .cancel(id: CancelID.request(rid)),
                                          .send(.delegate(.requestFailed(requestID: rid))))
                        }
                    } else if !LinkSession.splitIsSound(adv, state.incomingSegments[adv.originalHash]) {
                        // A request or a plain Resource whose segments could not be a reference
                        // sender's (`splitIsSound`): refused, and what was held of it dropped.
                        let held = state.incomingSegments.removeValue(forKey: adv.originalHash) != nil
                        if held, !adv.isRequest {
                            return .merge(refuse(), .send(.delegate(.resourceFailed(adv.originalHash, rejected: false))))
                        }
                        return refuse()
                    }
                    // Over this link's limit: refused. The limit is on `d`, which for a split
                    // Resource is the whole object's size, so every segment of a large one is.
                    if !adv.isRequest, !adv.isResponse, let limit = state.incomingResourceLimit,
                       limit < 0 || adv.dataSize > UInt64(limit) {
                        return refuse()
                    }
                    let newID = uuid()
                    let transferRTT: Duration = .seconds(state.timingRTT ?? 1)
                    state.transfers.append(ResourceTransfer.State(
                        receivingOn: state.linkID, sessionKey: state.sessionKey,
                        interfaceID: state.interfaceID, rtt: transferRTT,
                        establishmentCost: state.establishmentCost > 0
                            ? state.establishmentCost : ResourceTransfer.Const.nominalEstablishmentCost,
                        previousWindow: state.lastResourceWindow, previousEIFR: state.lastResourceEIFR,
                        id: newID))
                    state.transfers[id: newID]?.resourceHash = adv.hash
                    let accept = Effect<Action>.send(.transfer(.element(id: newID, action: .accept(data))))
                    if adv.isResponse, let rid = adv.requestID {
                        // Response is arriving; stop the request timeout while it downloads.
                        return .merge(accept, .cancel(id: CancelID.request(rid)))
                    }
                    return accept

                case (_, .active, .data, .resource),
                     (_, .active, .data, .resourceRequest),
                     (_, .active, .data, .resourceHashmapUpdate),
                     (_, .active, .data, .resourceInitiatorCancel),
                     (_, .active, .data, .resourceReceiverCancel):
                    return .merge(state.transfers.ids.map {
                        .send(.transfer(.element(id: $0, action: .received(data))))
                    })

                case (_, .active, .data, .resourceProof),
                     (_, .active, .proof, .resourceProof):
                    // OWNERSHIP ROUTING. `Resource.proofData` is `hash ‖ fullHash(data ‖ hash)`,
                    // so the leading 32 bytes ARE the resource hash. Fanning a proof out to every
                    // transfer meant one packet reached transfers that did not own it — and two of
                    // our OWN concurrent sends destroyed each other, with no attacker involved.
                    //
                    // Reference routes the same way in `Link.receive`, and scopes to
                    // `outgoing_resources` — sender-role only. Note a proof CANNOT be
                    // authenticated: `Packet.pack` has a branch dedicated to `RESOURCE_PRF`
                    // leaving resource proofs unencrypted, so ownership is the only discriminator
                    // available. `ResourceTransfer` therefore also does not destroy itself on a
                    // proof that fails to validate — that half landed in `0101a74`, and the two
                    // together are what make an unownable, unauthenticatable packet harmless.
                    //
                    // Only `.resourceProof` left the fan-out group. The FIVE contexts in the case
                    // directly above still fan out to every transfer. Four of them are safe to
                    // fan out because their `ResourceTransfer` branch decrypts and THEN compares
                    // against `state.resourceHash`, so a non-owner returns `.none`:
                    // `.resourceRequest`, `.resourceHashmapUpdate`, `.resourceInitiatorCancel`,
                    // `.resourceReceiverCancel`. The fifth, `.resource`, carries no resource hash
                    // at all — its only discriminator is `Resource.mapHash` under the per-transfer
                    // `randomHash`, which is narrower than the other four. See
                    // `docs/superpowers/2026-08-13-destructive-transition-sweep.md`.
                    // (`d0570ef`'s commit message says "the other six resource contexts"; it is
                    // five. The code was right, the message was not, and a pushed message cannot
                    // be corrected in place.)
                    // The length check is load-bearing, not a formality: `prefix(32)` yields a
                    // SHORT `Data` rather than trapping, so without it a truncated payload would
                    // reach the comparison below. `role == .sender` independently saves us today
                    // (sender hashes are always 32-byte SHA-256), but a RECEIVER's `resourceHash`
                    // is wire-controlled — `ResourceAdvertisement.unpack` does not validate `h`'s
                    // length — so an empty advertised hash plus an empty payload would compare
                    // EQUAL the moment the role gate is weakened. Two locks, deliberately.
                    guard packet.payload.count >= 32 else { return .none }
                    let owner = Data(packet.payload.prefix(32))
                    guard let target = state.transfers.first(where: {
                        $0.role == .sender && $0.resourceHash == owner
                    }) else { return .none }
                    return .send(.transfer(.element(id: target.id, action: .received(data))))

                case (_, .active, .data, .response):
                    guard let plain = authDecrypt(packet.payload, state.sessionKey),
                          case let .array(items)? = MsgPack.decodeValue(Data(plain)), items.count == 2,
                          case let .bin(requestID) = items[0],
                          state.pendingRequests.contains(requestID)
                    else { return .none }
                    let data = MsgPack.encode(items[1])
                    state.pendingRequests.remove(requestID)
                    state.responseLimits[requestID] = nil
                    return .merge(.cancel(id: CancelID.request(requestID)),
                                  .send(.delegate(.responseReceived(requestID: requestID, data: data))))

                case (_, .active, .data, .linkIdentify):
                    guard state.role == .responder,
                          let plain = authDecrypt(packet.payload, state.sessionKey)
                    else { return .none }
                    let p = Data(plain)
                    guard p.count == 128,
                          let peer = Identity(publicKey: Data(p[p.startIndex..<(p.startIndex + 64)])),
                          peer.validate(signature: Data(p[(p.startIndex + 64)..<(p.startIndex + 128)]),
                                        message: state.linkID + Data(p[p.startIndex..<(p.startIndex + 64)]))
                    else { return .none }
                    state.remoteIdentity = peer
                    return .send(.delegate(.identified(peer)))

                case (_, .active, .data, .request):
                    let requestID = packet.truncatedHash
                    guard let plain = authDecrypt(packet.payload, state.sessionKey),
                          case let .array(items)? = MsgPack.decodeValue(Data(plain)), items.count == 3,
                          case let .bin(pathHash) = items[1]
                    else { return .none }
                    let data = MsgPack.encode(items[2])
                    return .send(.delegate(.requestReceived(requestID: requestID, pathHash: pathHash, data: data)))

                case (_, .active, .proof, .none):
                    guard packet.payload.count == 96 else { return .none }
                    let proofHash = Data(packet.payload.prefix(32))
                    let signature = Data(packet.payload.suffix(64))
                    guard let token = state.pendingDataReceipts[proofHash] else {
                        return channelProofReceived(&state, proofHash: proofHash, signature: signature)
                    }
                    guard let peer = proofValidator(state),
                          peer.validate(signature: signature, message: proofHash)
                    else { return .none }
                    state.pendingDataReceipts[proofHash] = nil
                    return .merge(.cancel(id: CancelID.receipt(proofHash)),
                                  .send(.delegate(.packetDelivered(token: token))))

                default:
                    return .none
                }
                }
                var effect = dispatch(&state)
                // Re-arm only when the link is still active after dispatch: the LINKCLOSE branch
                // sets .closed and must not have an inactivity timer re-armed behind it.
                guard state.status == .active else { return effect }
                state.lastInbound = now
                if sawGenuineData { state.lastData = now }
                var extra: [Effect<Action>] = []
                // RE-HOME, gated on authentication OR a local-disconnect permission.
                //
                // Authentication gate: A BLE peer that reconnects gets a new InterfaceID by
                // construction, so the binding taken at creation goes stale and outbound would
                // fire at a dead interface. Re-homing on UNAUTHENTICATED input is link theft:
                // `linkID` rides unencrypted in every link packet header, so before this gate
                // merely OBSERVING one packet was enough to redirect a legitimate peer's traffic
                // to yourself.
                //
                // What the authentication gate actually establishes, stated precisely: this packet
                // ORIGINATED from a holder of the session key. It does NOT establish that the
                // party that just sent it holds that key. Nothing here dedupes inbound link
                // packets, so identical bytes decrypt identically however many times they
                // arrive, and from wherever.
                //
                // RESIDUAL, deliberately left open and recorded here because this is the only
                // site that reasons about it: an attacker who CAPTURES one authenticated data
                // packet can replay those exact bytes from its own interface and still re-home
                // the link. Link traffic reaches us ahead of Transport's replay dedup —
                // `Transport`'s `.received` returns `.delegate(.linkPacket(...))` for link
                // packets before it reaches the `seenPacketHashes.insert` guard, which sits
                // below that return — and `LinkSession` keeps no inbound packet-hash set of
                // its own (`pendingDataReceipts` is keyed by OUTBOUND packet hash, for proofs).
                // The vector is narrowed from "observe a linkID" to "capture a data packet",
                // not closed. Closing it needs per-packet replay rejection on the link, which
                // does not exist anywhere in the link path today.
                //
                // Local-disconnect permission (`rehomePermitted`): an idle link whose only
                // inbound traffic is plaintext keepalives can never set `sawAuthenticatedData`,
                // so a BLE peer that reconnects after an idle period would stay bound to the dead
                // interface and every outbound would fail. A LOCAL interface disconnect cannot be
                // forged by a remote attacker, so the TRIGGER is sound.
                //
                // The trigger being unforgeable does NOT make the CONSUMPTION authenticated, and
                // nothing below constrains who spends the grant. Recorded here because this block
                // is the only site that reasons about it: once `rehomePermitted` is set, the first
                // link-addressed packet arriving on ANY interface other than the stored one
                // re-homes the link with no authentication whatsoever. The reducer cannot tell the
                // reconnecting peer from anyone else — it sees only `arrivalInterface`.
                //
                // That is reachable, not theoretical. `BLEEndpoint.State.peerInterfaces` is a
                // multi-peer map (`[InterfaceID: Data]`), and BLEEndpoint's
                // `.transport(.delegate(.linkPacket))` handler routes EVERY peer's link packets
                // into `LinkPlane.routeLinkPacket` tagged with that peer's `InterfaceID`
                // (`Transport` passes through the `interfaceID` given to `.received`). Since
                // `linkID` rides in cleartext, a second connected BLE peer that has merely
                // OBSERVED one link packet can claim the grant ahead of the returning peer. Note
                // this residual has a WEAKER prerequisite than the replay residual above: that one
                // needs a captured authenticated packet, this one needs only an observed `linkID`.
                //
                // It is bounded to at most ONE re-home per local disconnect: the permission is
                // consumed on first use below, so a disconnect does not permanently downgrade this
                // element to unauthenticated re-homing.
                //
                // It is NOT usefully bounded by the inactivity watchdog, and an earlier version of
                // this comment claimed it was. The re-arm below `dispatch` fires for ANY packet
                // whose `destinationHash` matches `linkID` while the link is `.active` — including
                // one that fails to decrypt and one whose context has no branch at all — so the
                // party that spent the grant refreshes `staleTime` with junk for as long as it
                // likes. Nothing clears `rehomePermitted` except the re-home that spends it, so the
                // grant does not expire on its own either.
                //
                // Closing it properly needs the same thing the replay residual needs: authenticated
                // proof of liveness on the link, which does not exist in the link path today.
                // Accepted deliberately: without it a reconnected BLE peer is stranded on a dead
                // interface with no recovery short of link timeout.
                //
                // The `arrival != state.interfaceID` guard is load-bearing in BOTH branches: an
                // ordinary same-interface packet would otherwise burn the one-shot permission
                // before the reconnecting peer could use it.
                if let arrival = arrivalInterface, arrival != state.interfaceID,
                   sawAuthenticatedData || state.rehomePermitted {
                    let departed = state.interfaceID
                    state.rehomePermitted = false          // one-shot
                    state.interfaceID = arrival
                    // Replies to THIS packet (the channel proof, the keepalive answer) were built
                    // inside `dispatch`, which had to run first: only it knows whether the packet
                    // authenticated. They addressed the interface the peer just left, so point
                    // them at the one it arrived on. Every transmit `dispatch` builds reads
                    // `state.interfaceID`, so `departed` matches exactly those.
                    effect = effect.map { action in
                        guard case let .delegate(.transmit(id, raw)) = action, id == departed
                        else { return action }
                        return .delegate(.transmit(arrival, raw))
                    }
                    extra.append(.send(.delegate(.rehomed(arrival))))
                }
                return .merge([effect, inactivityTimer(state.staleTime)] + extra)

            case let .sendResource(data):
                guard state.status == .active else { return .none }
                let rnd = Data(randomBytes(8))
                let prefix = Data(rnd[rnd.startIndex ..< rnd.startIndex + 4])
                let randomHash = Data(rnd[rnd.startIndex + 4 ..< rnd.startIndex + 8])
                let newID = uuid()
                // Hosted unprepared: the hash names it at once (`resourceStarted`), the heavy work
                // runs away from the reducer and the advertisement follows it (`advertiseNext`).
                if data.count <= Self.maxEfficientSize {
                    let transfer = ResourceTransfer.State(
                        preparing: ResourcePreparation.Request(
                            data: data, sessionKey: state.sessionKey, prefix: prefix,
                            randomHash: randomHash, sdu: Self.resourceSDU),
                        linkID: state.linkID, interfaceID: state.interfaceID,
                        rtt: .seconds(state.timingRTT ?? 1), id: newID)
                    state.transfers.append(transfer)
                    return .concatenate(.send(.delegate(.resourceStarted(hash: transfer.resourceHash))),
                                        advertiseNext(state))
                }
                // Split into ceil(count / maxEfficientSize) segments (index order).
                var segments: [Data] = []
                var off = data.startIndex
                while off < data.endIndex {
                    let end = data.index(off, offsetBy: Self.maxEfficientSize, limitedBy: data.endIndex) ?? data.endIndex
                    segments.append(Data(data[off ..< end]))
                    off = end
                }
                let total = UInt64(segments.count)
                let seg0 = segments[0]
                let first = ResourceTransfer.State(
                    preparing: ResourcePreparation.Request(
                        data: seg0, sessionKey: state.sessionKey, prefix: prefix, randomHash: randomHash,
                        sdu: Self.resourceSDU, segmentIndex: 1, totalSegments: total,
                        originalHash: nil, totalDataSize: UInt64(data.count)),
                    linkID: state.linkID, interfaceID: state.interfaceID,
                    rtt: .seconds(state.timingRTT ?? 1), id: newID)
                state.transfers.append(first)
                let originalHash = first.resourceHash
                state.segmentedSend = State.SegmentedSend(
                    remaining: Array(segments.dropFirst()), nextIndex: 2, total: total,
                    originalHash: originalHash, totalDataSize: UInt64(data.count), currentTransferID: newID)
                return .concatenate(.send(.delegate(.resourceStarted(hash: originalHash))),
                                    advertiseNext(state))

            case let .identify(identity):
                guard state.role == .initiator, state.status == .active else { return .none }
                let payload = identity.publicKey + identity.sign(state.linkID + identity.publicKey)
                guard let raw = linkPacket(state.linkID, .linkIdentify,
                                           Link.encrypt(payload, sessionKey: state.sessionKey))
                else { return .none }
                return .send(.delegate(.transmit(state.interfaceID, raw)))

            case let .sendRequest(path, data, maxResponseSize):
                guard state.status == .active else { return .none }
                let pathHash = Crypto.truncatedHash(Data(path.utf8))
                let packed = MsgPack.encode(.array([.double(date.now.timeIntervalSince1970),
                                                    .bin(pathHash), MsgPack.decodeValue(data) ?? .null]))
                let ifID = state.interfaceID
                // Reference `rtt · TRAFFIC_TIMEOUT_FACTOR + RESPONSE_MAX_GRACE_TIME · 1.125` (Link.py:577).
                let timeout = (state.timingRTT ?? 0.5) * 6 + 11.25
                if packed.count <= Self.requestMDU {
                    let packet = Packet(headerType: .header1, packetType: .data, transportType: .broadcast,
                                        destinationType: .link, context: .request, contextFlag: false, hops: 0,
                                        destinationHash: state.linkID, transportId: nil,
                                        payload: Link.encrypt(packed, sessionKey: state.sessionKey))
                    let requestID = packet.truncatedHash
                    guard let raw = try? packet.packed() else { return .none }
                    state.pendingRequests.insert(requestID)
                    if let maxResponseSize { state.responseLimits[requestID] = maxResponseSize }
                    return .merge(
                        .concatenate(.send(.delegate(.requestSent(requestID: requestID, path: path))),
                                     .send(.delegate(.transmit(ifID, raw)))),
                        .run { send in
                            try await clock.sleep(for: .seconds(timeout)); await send(.requestDeadline(requestID))
                        }.cancellable(id: CancelID.request(requestID), cancelInFlight: true))
                } else {
                    // Large request: send as a request-Resource; request_id = truncatedHash(packed blob).
                    let requestID = Crypto.truncatedHash(packed)
                    state.pendingRequests.insert(requestID)
                    if let maxResponseSize { state.responseLimits[requestID] = maxResponseSize }
                    // The request's timeout is the advertisement's too (Link.py:592, Resource.py:386).
                    // Over MAX_EFFICIENT_SIZE it goes in segments, as every reference Resource does.
                    // The request's deadline starts when its first segment is prepared and advertised
                    // (`.prepared` below), as it did when that happened inside this action: the time
                    // the preparation takes is not taken out of it.
                    _ = startReplySend(&state, packed, requestID: requestID, isResponse: false,
                                       advertisementTimeout: .seconds(timeout))
                    return .concatenate(.send(.delegate(.requestSent(requestID: requestID, path: path))),
                                        advertiseNext(state))
                }

            case let .sendResponse(requestID, data):
                guard state.status == .active else { return .none }
                let packed = MsgPack.encode(.array([.bin(requestID), MsgPack.decodeValue(data) ?? .null]))
                if packed.count <= Self.requestMDU {
                    guard let raw = linkPacket(state.linkID, .response,
                                               Link.encrypt(packed, sessionKey: state.sessionKey))
                    else { return .none }
                    return .send(.delegate(.transmit(state.interfaceID, raw)))
                } else {
                    // Over the link MDU a Resource (Link.py:936-939), in segments over
                    // MAX_EFFICIENT_SIZE (Resource.py:278-312): a reference requester refuses an
                    // unsplit advertisement whose `t` is over MAX_EFFICIENT_SIZE·3 (Resource.py:1407)
                    // and tears the link down on it (Link.py:1164-1166).
                    _ = startReplySend(&state, packed, requestID: requestID, isResponse: true,
                                       advertisementTimeout: nil)
                    return advertiseNext(state)
                }

            case let .send(plaintext):
                guard state.status == .active else { return .none }
                let cipher = Link.encrypt(plaintext, sessionKey: state.sessionKey)
                let packet = Packet(headerType: .header1, packetType: .data, transportType: .broadcast,
                                    destinationType: .link, context: .none, contextFlag: false, hops: 0,
                                    destinationHash: state.linkID, transportId: nil, payload: cipher)
                guard let raw = try? packet.packed() else { return .none }
                let id = state.interfaceID
                return .send(.delegate(.transmit(id, raw)))

            case .close:
                // A close during `.handshake` still does not tear the link down (only an active
                // link has a session to close on the wire; the establishment deadline reaps it),
                // but it does drop anything held for replay — the owner no longer wants this
                // link's traffic, same as when the establishment deadline fires.
                if state.status == .handshake { state.handshakeBacklog = [] }
                guard state.status == .active else { return .none }
                return closeActive(&state, state.role == .initiator ? .initiatorClosed : .destinationClosed)

            case .establishmentDeadline:
                guard state.status == .pending || state.status == .handshake else { return .none }
                state.status = .closed
                state.handshakeBacklog = []
                // An INITIATOR's establishment timeout is an establishment FAILURE, and must be
                // delivered keyed by DESTINATION. Emitting .closed here instead surfaces as
                // linkClosed(linkID:), which LXMFNode cannot reverse-map — directLinks is written
                // only on linkEstablished (LXMFNode.swift:256) — so the destination would wedge at
                // .establishing forever with no timer, no retry and no deliveryFailed.
                //
                // A RESPONDER's timeout stays .closed. For a responder `destinationHash` is our OWN
                // served destination (`LinkPlane.acceptLinkRequest`), not a remote peer, so `linkFailed` for
                // it carries no useful reachability information — a timeout here says only that an
                // inbound handshake stalled. `.closed` is the accurate description of that.
                //
                // This is NOT a claim that a responder never emits `.establishmentFailed` — it
                // already does on a malformed handshake, carrying `.handshakeRejected`. Those are
                // now suppressed at the plane: `LinkPlane` gates `linkFailed` on
                // `role == .initiator`, because a responder's `destinationHash` is the destination
                // WE serve and reporting it as unreachable would misinform the delivery layer.
                // The point here is narrower: the timeout path should not ADD another such instance.
                if state.role == .initiator {
                    return .merge(.send(.delegate(.establishmentFailed(.timedOut))), cancelAll(), cancelPending(&state))
                }
                return .merge(.send(.delegate(.closed(.timedOut))), cancelAll(), cancelPending(&state))

            case .keepaliveDeadline:
                guard state.status == .active, state.role == .initiator else { return .none }
                guard let raw = linkPacket(state.linkID, .keepalive, Data([LinkSession.keepaliveByte]))
                else { return .none }
                return .send(.delegate(.transmit(state.interfaceID, raw)))

            case .inactivityDeadline:
                guard state.status == .active else { return .none }
                return closeActive(&state, .timedOut)

            case let .requestDeadline(requestID):
                guard state.pendingRequests.contains(requestID) else { return .none }
                state.pendingRequests.remove(requestID)
                state.responseLimits[requestID] = nil
                return .send(.delegate(.requestFailed(requestID: requestID)))

            case let .sendWithReceipt(data, token):
                guard state.status == .active else { return .none }
                let packet = Packet(headerType: .header1, packetType: .data, transportType: .broadcast,
                                    destinationType: .link, context: .none, contextFlag: false, hops: 0,
                                    destinationHash: state.linkID, transportId: nil,
                                    payload: Link.encrypt(data, sessionKey: state.sessionKey))
                let packetHash = packet.packetHash
                guard let raw = try? packet.packed() else { return .none }
                state.pendingDataReceipts[packetHash] = token
                // Reference `max(rtt · 6, 5 ms)` (Packet.py:430), with ReTiCA's 11.25 s grace on top.
                let timeout = (state.timingRTT ?? 0.5) * 6 + 11.25
                return .merge(
                    .send(.delegate(.transmit(state.interfaceID, raw))),
                    .run { [timeout] send in
                        try await clock.sleep(for: .seconds(timeout))
                        await send(.dataProofDeadline(packetHash: packetHash))
                    }.cancellable(id: CancelID.receipt(packetHash), cancelInFlight: true))

            case let .provePacket(packetHash):
                // Signing, F4 guards and the reference citations live in `proofTransmit`.
                return proofTransmit(state, packetHash: packetHash)

            case .openChannel:
                openChannel(&state)
                return .none

            case let .registerChannelMessageType(type):
                openChannel(&state)
                state.channel?.registered.insert(type.rawValue)
                return .none

            case let .sendChannelMessage(type, payload, token):
                return sendChannelMessage(&state, type: type, payload: payload, token: token)

            case let .channelDeadline(sequence):
                switch channelDeadline(&state, sequence: sequence) {
                case .ignored: return .none
                case let .resent(effect): return effect
                case .exhausted: return closeActive(&state, .channelRetriesExhausted)
                }

            case let .openStreamReader(streamID):
                return openStreamReader(&state, streamID: streamID)

            case let .closeStreamReader(streamID):
                state.channel?.streamReaders.remove(streamID)
                return .none

            case let .writeStream(streamID, data, token):
                return writeStream(&state, streamID: streamID, data: data, token: token)

            case let .closeStreamWriter(streamID, token):
                return closeStreamWriter(&state, streamID: streamID, token: token)

            case let .streamEOFDeadline(streamID, token):
                return streamEOFDeadline(&state, streamID: streamID, token: token)

            case let .dataProofDeadline(packetHash):
                guard let token = state.pendingDataReceipts[packetHash] else { return .none }
                state.pendingDataReceipts[packetHash] = nil
                return .send(.delegate(.packetDeliveryFailed(token: token)))

            case let .cancelResource(hash):
                if let send = state.segmentedSend, send.originalHash == hash {
                    // A split send: drop the segments not yet sent, then cancel the one in flight.
                    state.segmentedSend = nil
                    guard let current = state.transfers[id: send.currentTransferID] else { return .none }
                    state.cancelledTransferIDs.insert(send.currentTransferID)
                    // Between segments nothing is in flight: the next segment is still to be
                    // prepared, so there is no transfer on the wire to cancel, while the receiver
                    // holds every segment already proven. That segment stays, is prepared in its
                    // turn, and `.prepared` below cancels it the moment it is advertised: the one
                    // way to tell the receiver without a new packet type. (The FIRST segment still
                    // being prepared is cancelled here, as any send not yet advertised is: the
                    // receiver holds nothing of it.)
                    if let preparation = current.preparation, preparation.segmentIndex > 1 { return .none }
                    return .send(.transfer(.element(id: send.currentTransferID, action: .cancel)))
                }
                guard let target = state.transfers.first(where: {
                    $0.role == .sender && $0.resourceHash == hash && !$0.isRequest && !$0.isResponse
                }) else { return .none }
                state.cancelledTransferIDs.insert(target.id)
                return .send(.transfer(.element(id: target.id, action: .cancel)))

            case let .transfer(.element(elementID, .delegate(.progress(done, total, segment, segments)))):
                // Request/response Resources are this link's own plumbing, not deliveries. Nor is a
                // segment advertised only to be cancelled (`.cancelResource`) progress of anything:
                // its owner cancelled that send and may by now be watching another on this link.
                guard let t = state.transfers[id: elementID], let adv = t.advertisement,
                      !adv.isRequest, !adv.isResponse, !state.cancelledTransferIDs.contains(elementID)
                else { return .none }
                return .send(.delegate(.resourceProgress(hash: adv.isSplit ? adv.originalHash : t.resourceHash,
                                                         role: t.role, bytesDone: done, bytesTotal: total,
                                                         segment: segment, segments: segments)))
            case let .transfer(.element(elementID, .prepared)):
                // That sender is prepared and (the child ran first) advertised: the next one's turn.
                let next = advertiseNext(state)
                // A later segment of a split send whose owner cancelled it while it was still to be
                // prepared (`.cancelResource`): its advertisement has just gone out, and the
                // ordinary cancel follows it in the same step. The receiver matches the cancel to
                // the transfer it has just accepted, drops the segments it holds and reports the
                // failure. The transfer ends here, so nothing retransmits the advertisement and no
                // part request is answered.
                if state.cancelledTransferIDs.contains(elementID),
                   state.transfers[id: elementID]?.status == .advertised {
                    return .merge(.send(.transfer(.element(id: elementID, action: .cancel))), next)
                }
                // A request's deadline runs from its first advertisement (see `.sendRequest`). Until
                // then the request ends only with its transfer: a cancel, or the link closing.
                guard let t = state.transfers[id: elementID], let adv = t.advertisement,
                      adv.isRequest, adv.segmentIndex == 1, let requestID = adv.requestID,
                      state.pendingRequests.contains(requestID), let timeout = t.advertisementTimeout
                else { return next }
                return .merge(
                    next,
                    .run { send in
                        try await clock.sleep(for: timeout); await send(.requestDeadline(requestID))
                    }.cancellable(id: CancelID.request(requestID), cancelInFlight: true))
            case let .transfer(.element(_, .delegate(.transmit(ifID, raw)))):
                return .send(.delegate(.transmit(ifID, raw)))
            case let .transfer(.element(elementID, .delegate(.received(payload)))):
                let adv = state.transfers[id: elementID]?.advertisement
                // Reference `Link.resource_concluded` for an incoming resource (Link.py:1344-1348).
                if let done = state.transfers[id: elementID], done.role == .receiver {
                    state.lastResourceWindow = done.window.window
                    state.lastResourceEIFR = done.eifr
                }
                state.transfers.remove(id: elementID)          // GC the completed receiver
                // A split Resource is put back together BEFORE it is dispatched, whatever it is: a
                // request or a response is split like any other (Resource.py:278-312, :787-797),
                // and reference hands its callback the whole only after the last segment
                // (Resource.py:742-757, the request and response callbacks at Link.py:972-999).
                var whole = payload
                if adv?.isSplit == true, let a = adv {
                    var acc = state.incomingSegments[a.originalHash]
                        ?? State.SegmentAccumulator(total: a.totalSegments, parts: [:], dataSize: a.dataSize)
                    if acc.parts[a.segmentIndex] == nil {
                        // A segment is at most MAX_EFFICIENT_SIZE, and the segments never add up to
                        // more than the `d` they all advertised (`splitIsSound`).
                        guard payload.count <= Self.maxEfficientSize,
                              acc.dataSize == .max || UInt64(acc.bytes + payload.count) <= acc.dataSize
                        else {
                            state.incomingSegments[a.originalHash] = nil
                            if a.isResponse, let rid = a.requestID, state.pendingRequests.remove(rid) != nil {
                                state.responseLimits[rid] = nil
                                return .merge(.cancel(id: CancelID.request(rid)),
                                              .send(.delegate(.requestFailed(requestID: rid))))
                            }
                            if a.isRequest { return .none }
                            return .send(.delegate(.resourceFailed(a.originalHash, rejected: false)))
                        }
                        acc.parts[a.segmentIndex] = payload
                        acc.bytes += payload.count
                    }
                    guard UInt64(acc.parts.count) == acc.total else {
                        state.incomingSegments[a.originalHash] = acc
                        return .none    // wait for the next segment
                    }
                    // All segments in → concatenate in index order (1..total) → dispatch once.
                    state.incomingSegments[a.originalHash] = nil
                    whole = Data()
                    for i in 1...acc.total { whole.append(acc.parts[i] ?? Data()) }
                }
                if adv?.isRequest == true {
                    guard case let .array(items)? = MsgPack.decodeValue(whole), items.count == 3,
                          case let .bin(pathHash) = items[1] else { return .none }
                    let data = MsgPack.encode(items[2])
                    return .send(.delegate(.requestReceived(requestID: Crypto.truncatedHash(whole),
                                                            pathHash: pathHash, data: data)))
                } else if adv?.isResponse == true {
                    guard case let .array(items)? = MsgPack.decodeValue(whole), items.count == 2,
                          case let .bin(rid) = items[0],
                          state.pendingRequests.contains(rid) else { return .none }
                    let data = MsgPack.encode(items[1])
                    state.pendingRequests.remove(rid)
                    state.responseLimits[rid] = nil
                    return .merge(.cancel(id: CancelID.request(rid)),
                                  .send(.delegate(.responseReceived(requestID: rid, data: data))))
                }
                return .send(.delegate(.resourceReceived(whole)))
            case let .transfer(.element(elementID, .delegate(.concluded))):
                let adv = state.transfers[id: elementID]?.advertisement
                let hash = state.transfers[id: elementID]?.resourceHash
                state.transfers.remove(id: elementID)
                // A split request or response: its next segment goes once this one is proven.
                if let at = state.segmentedReplies.firstIndex(where: { $0.currentTransferID == elementID }) {
                    var send = state.segmentedReplies[at]
                    guard !send.remaining.isEmpty, let requestID = send.requestID else {
                        state.segmentedReplies.remove(at: at)
                        return .none
                    }
                    let nextData = send.remaining.removeFirst()
                    let nextID = hostReplySegment(&state, nextData, index: send.nextIndex, total: send.total,
                                                  originalHash: send.originalHash,
                                                  totalDataSize: send.totalDataSize, requestID: requestID,
                                                  isResponse: send.isResponse, advertisementTimeout: nil)
                    send.nextIndex += 1
                    send.currentTransferID = nextID
                    state.segmentedReplies[at] = send
                    return advertiseNext(state)
                }
                if adv?.isRequest == true || adv?.isResponse == true { return .none }   // internal req/resp delivery
                // Segmented send in progress on this element?
                if var send = state.segmentedSend, send.currentTransferID == elementID {
                    if send.remaining.isEmpty {
                        // last segment concluded → surface the whole once
                        state.segmentedSend = nil
                        return .send(.delegate(.resourceConcluded(send.originalHash)))
                    }
                    let nextData = send.remaining.removeFirst()
                    let idx = send.nextIndex
                    let rnd = Data(randomBytes(8))
                    let prefix = Data(rnd[rnd.startIndex ..< rnd.startIndex + 4])
                    let randomHash = Data(rnd[rnd.startIndex + 4 ..< rnd.startIndex + 8])
                    let nextID = uuid()
                    state.transfers.append(ResourceTransfer.State(
                        preparing: ResourcePreparation.Request(
                            data: nextData, sessionKey: state.sessionKey, prefix: prefix,
                            randomHash: randomHash, sdu: Self.resourceSDU, segmentIndex: idx,
                            totalSegments: send.total, originalHash: send.originalHash,
                            totalDataSize: send.totalDataSize),
                        linkID: state.linkID, interfaceID: state.interfaceID,
                        rtt: .seconds(state.timingRTT ?? 1), id: nextID))
                    send.nextIndex += 1
                    send.currentTransferID = nextID
                    state.segmentedSend = send
                    return advertiseNext(state)
                }
                guard let hash else { return .none }
                return .send(.delegate(.resourceConcluded(hash)))
            case let .transfer(.element(elementID, .delegate(.failed(rejected)))):
                let t = state.transfers[id: elementID]
                state.transfers.remove(id: elementID)
                // What the failure means to the link's owner. A sender that failed before it was
                // prepared has no advertisement, so what it is comes from `requestID`, `isRequest`
                // and `isResponse`, which fall back to what it was to be prepared from.
                func outcome(_ state: inout State) -> Effect<Action> {
                    // Ended by `.cancelResource`: the owner asked for it.
                    if state.cancelledTransferIDs.remove(elementID) != nil { return .none }
                    // A split request or response stops with any segment's failure (reference's next
                    // segment is prepared only from a proven one, Resource.py:807-820).
                    state.segmentedReplies.removeAll { $0.currentTransferID == elementID }
                    if let a = t?.advertisement, a.isSplit, t?.role == .receiver {
                        state.incomingSegments[a.originalHash] = nil
                    }
                    if let rid = t?.requestID, state.pendingRequests.contains(rid) {
                        state.pendingRequests.remove(rid)
                        state.responseLimits[rid] = nil
                        return .merge(.cancel(id: CancelID.request(rid)),
                                      .send(.delegate(.requestFailed(requestID: rid))))
                    }
                    if t?.isRequest == true || t?.isResponse == true { return .none }
                    // Segmented send in progress on this element?
                    if let send = state.segmentedSend, send.currentTransferID == elementID {
                        state.segmentedSend = nil
                        return .send(.delegate(.resourceFailed(send.originalHash, rejected: rejected)))
                    }
                    if let a = t?.advertisement, a.isSplit == true {
                        state.incomingSegments[a.originalHash] = nil
                        return .send(.delegate(.resourceFailed(a.originalHash, rejected: rejected)))
                    }
                    if let t, let p = t.preparation, p.isSplit {
                        return .send(.delegate(.resourceFailed(p.originalHash ?? t.resourceHash, rejected: rejected)))
                    }
                    guard let hash = t?.resourceHash else { return .none }
                    return .send(.delegate(.resourceFailed(hash, rejected: rejected)))
                }
                // The failure may have ended a preparation (a cancel before the advertisement), so
                // the next sender still to be prepared takes its turn.
                let result = outcome(&state)
                return .merge(result, advertiseNext(state))
            case .transfer:
                return .none

            case .delegate:
                return .none
            }
        }
        // CLOSE REAPS TRANSFERS, at the source. Whatever closed the session (`.close`, an inbound
        // LINKCLOSE, the inactivity or establishment deadline), its transfers are dead with it.
        // Removing them HERE — inside the reducer that `.forEach(\.transfers)` wraps — makes
        // `.forEach` cancel their effects in the same turn, so a closed session's watchdogs can
        // no longer fire `receiverDeadline`/`senderDeadline` and retransmit on a closed link.
        // Before this, they ran until `LinkPlane` removed the whole element, and a session used
        // standalone kept transmitting resource traffic after it closed.
        Reduce { state, _ in
            guard state.status == .closed, !state.transfers.isEmpty || !state.cancelledTransferIDs.isEmpty
            else { return .none }
            state.transfers.removeAll()
            state.cancelledTransferIDs.removeAll()
            state.segmentedReplies.removeAll()
            return .none
        }
    }
}

extension LinkSession.State: Identifiable {}
