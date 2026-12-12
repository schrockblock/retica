import Foundation
import ComposableArchitecture
import ReTiCA

/// A single-segment Reticulum Resource transfer (one instance per resource) as a TCA feature.
/// Interface-agnostic: raw resource-packet bytes arrive via `advertise`/`accept`/`received`;
/// outbound bytes leave via `delegate(.transmit)`. Uses the pure `Resource` primitives + the
/// link's session key. Windowed receiver: requests parts a window at a time, grows the window
/// as rounds complete, retransmits on timeout, and fails after MAX_RETRIES.
@Reducer
public struct ResourceTransfer {
    public enum Role: Equatable, Sendable { case sender, receiver }
    public enum Status: Equatable, Sendable { case idle, advertised, requesting, transferring, awaitingProof, complete, failed }

    @ObservableState
    public struct State: Equatable, Identifiable {
        public let id: UUID
        public var role: Role
        public var status: Status
        public var interfaceID: InterfaceID
        public var linkID: Data
        public var sessionKey: Data
        public var resourceHash: Data
        // sender
        public var parts: [Data]
        public var partMapHashes: [Data]
        public var advertisement: ResourceAdvertisement?
        public var expectedProof: Data
        /// Sender: what this segment is still to be prepared from (`init(preparing:)`); nil once it
        /// is prepared, and always nil for a sender built whole (`init(sending:)`) and a receiver.
        /// While it is set the transfer has a `resourceHash` but no parts and no advertisement, and
        /// nothing of it has been sent.
        public var preparation: ResourcePreparation.Request? = nil
        /// Sender: the preparation is running (`.advertise` started it, `.prepared` ends it).
        public var isPreparing: Bool = false
        // receiver
        public var randomHash: Data
        public var expectedParts: UInt64
        public var receivedParts: [Int: Data]
        // windowing / retransmission (receiver)
        public var window: ResourceWindow
        public var consecutiveCompletedHeight: Int
        public var outstanding: Set<Int>
        public var retriesLeft: Int
        public var partTimeoutFactor: Int
        public var receivedFirstPart: Bool
        /// The LINK's rtt (reference `link.rtt`). The sender's advertisement timer, the floor of its
        /// own rtt (`senderRTT`) and the receiver's first expected rate are made from it.
        public var rtt: Duration
        // rate measurement (receiver), reference Resource.py:358-367 and the expected in-flight
        // rate (`update_eifr`, :565-575) that drives the receiver watchdog (:611-646).
        /// Bytes of one part, reference `self.sdu` (Resource.py:346-347: link MTU 500 − 35 − 1).
        public var sdu: Int = Const.defaultSDU
        /// Bytes of the link's handshake, reference `link.establishment_cost` (Link.py:215, :401,
        /// :459, :496): the receiver's expected rate before it has measured one is
        /// `establishmentCost·8 / rtt`.
        public var establishmentCost: Int = Const.nominalEstablishmentCost
        /// The window and expected rate the link's last completed incoming resource ended with
        /// (`link.get_last_resource_window/eifr`, Resource.py:219-224; Link.py:1344-1348).
        public var previousWindow: Int? = nil
        public var previousEIFR: Double? = nil
        /// `last_activity`: the last request sent or part received, in seconds since 1970.
        public var lastActivity: Double = 0
        /// `req_sent` and `req_sent_bytes`: when the last part request went out and its raw size.
        public var requestSentAt: Double? = nil
        public var requestSentBytes: Int = 0
        /// `req_resp == None`: no part has arrived yet since the last request.
        public var awaitingRoundResponse: Bool = false
        /// The receiver's own rtt (`self.rtt`): the link's at the first part, then moved at most 5%
        /// a round toward each round's request-to-first-part time (Resource.py:859-865).
        public var transferRTT: Double? = nil
        /// `rtt_rxd_bytes` and `rtt_rxd_bytes_at_part_req`: part bytes received in all, and when
        /// the last request went out.
        public var receivedBytes: Int = 0
        public var receivedBytesAtRequest: Int = 0
        /// `req_resp_rtt_rate` and `req_data_rtt_rate`, bytes per second (Resource.py:869, :926).
        public var requestResponseRate: Double = 0
        public var requestDataRate: Double = 0
        /// `eifr`, the expected in-flight rate in BITS per second, as of the last watchdog arming.
        public var eifr: Double? = nil
        // sender timers
        /// Sender: when the advertisement last went out, in seconds since 1970 (reference `adv_sent`,
        /// set at the advertisement and at each re-advertisement, Resource.py:552, :604).
        public var advertisedAt: Double? = nil
        /// Sender: the advertisement's wait before PROCESSING_GRACE when the creator gave one
        /// (reference's `timeout` argument, Resource.py:386: a request sent as a Resource passes its
        /// own, Link.py:592). nil: `link.rtt · TRAFFIC_TIMEOUT_FACTOR` (:387).
        public var advertisementTimeout: Duration? = nil
        /// Sender: reference's own `self.rtt`, nil from the advertisement (Resource.py:553) until the
        /// first part request, then the time from the advertisement to it (`request`,
        /// Resource.py:1011-1013). It, not the link's, drives TRANSFERRING (:649) and AWAITING_PROOF
        /// (:661). Never below the link's `rtt` (lenient: reference takes the measurement alone).
        public var senderRTT: Double? = nil
        public var sentIndices: Set<Int>
        public var advRetriesLeft: Int
        public var proofRetriesLeft: Int
        /// F19 `req_hashlist`: hashes of RESOURCE_REQ packets already served on this SENDER transfer.
        /// Keyed on the ENCRYPTED packet (`packet.packetHash`) so a byte-identical replay is deduped
        /// while a genuine re-request (fresh random IV → new packet) is served. Transfer-scoped;
        /// no cap, matching reference's per-resource list.
        public var servedRequestHashes: Set<Data> = []
        /// Highest whole percent already reported through `.delegate(.progress)`; -1 before the
        /// first report. The rate limit of spec §3: report only on crossing a new percent.
        public var lastProgressPercent: Int = -1
        // hashmap-update (receiver)
        public var knownHashmap: Data
        public var hashmapHeight: Int
        public var waitingForHMU: Bool

        /// Sender: build the resource from `data` over the link's session key, here and now. The
        /// whole preparation runs in this initializer (`ResourcePreparation.make`), so it is for a
        /// test or a caller already off the main thread; a reducer uses `init(preparing:)`.
        public init(sending data: Data, linkID: Data, sessionKey: Data, interfaceID: InterfaceID,
                    prefix: Data, randomHash: Data, sdu: Int, requestID: Data? = nil, isResponse: Bool = false,
                    segmentIndex: UInt64 = 1, totalSegments: UInt64 = 1, originalHash: Data? = nil,
                    totalDataSize: UInt64? = nil, rtt: Duration = .seconds(1),
                    advertisementTimeout: Duration? = nil, id: UUID = UUID()) {
            let request = ResourcePreparation.Request(
                data: data, sessionKey: sessionKey, prefix: prefix, randomHash: randomHash, sdu: sdu,
                requestID: requestID, isResponse: isResponse, segmentIndex: segmentIndex,
                totalSegments: totalSegments, originalHash: originalHash, totalDataSize: totalDataSize)
            self.init(preparing: request, linkID: linkID, interfaceID: interfaceID, rtt: rtt,
                      advertisementTimeout: advertisementTimeout, id: id)
            self.adopt(ResourcePreparation.make(request))
        }

        /// Sender: host the resource `request` describes without preparing it. The transfer has its
        /// `resourceHash` (one SHA-256 over the data) and nothing else; `.advertise` has it prepared
        /// by the `resourcePreparer` dependency and advertises when `.prepared` brings the result.
        public init(preparing request: ResourcePreparation.Request, linkID: Data, interfaceID: InterfaceID,
                    rtt: Duration = .seconds(1), advertisementTimeout: Duration? = nil, id: UUID = UUID()) {
            self.id = id
            self.role = .sender
            self.advertisementTimeout = advertisementTimeout
            self.status = .idle
            self.interfaceID = interfaceID
            self.linkID = linkID
            self.sessionKey = request.sessionKey
            self.randomHash = request.randomHash
            self.preparation = request
            self.parts = []
            self.partMapHashes = []
            self.resourceHash = request.resourceHash
            self.expectedProof = Data()
            self.expectedParts = 0
            self.receivedParts = [:]
            self.advertisement = nil
            self.window = ResourceWindow()
            self.consecutiveCompletedHeight = -1
            self.outstanding = []
            self.retriesLeft = Const.maxRetries
            self.partTimeoutFactor = Const.partTimeoutFactor
            self.receivedFirstPart = false
            self.rtt = rtt
            self.sentIndices = []
            self.advRetriesLeft = Const.maxAdvRetries
            self.proofRetriesLeft = Const.proofRetries
            self.knownHashmap = Data()
            self.hashmapHeight = 0
            self.waitingForHMU = false
        }

        /// Sender: take the finished pieces. The transfer is then what `init(sending:)` builds.
        mutating func adopt(_ prepared: ResourcePreparation) {
            parts = prepared.parts
            partMapHashes = prepared.partMapHashes
            resourceHash = prepared.resourceHash
            expectedProof = prepared.expectedProof
            expectedParts = UInt64(prepared.parts.count)
            advertisement = prepared.advertisement
            preparation = nil
            isPreparing = false
        }

        /// What the advertisement says of this transfer, or will say once it is prepared: a sender
        /// still to be prepared has no advertisement, and its owner still has to tell a request's
        /// or a response's Resource from a plain one.
        public var requestID: Data? { advertisement?.requestID ?? preparation?.requestID }
        public var isRequest: Bool { advertisement?.isRequest ?? preparation?.isRequest ?? false }
        public var isResponse: Bool { advertisement?.isResponse ?? preparation?.isResponse ?? false }

        /// Receiver: accept an inbound resource on the given link. `establishmentCost`,
        /// `previousWindow` and `previousEIFR` are the link's (see their properties).
        public init(receivingOn linkID: Data, sessionKey: Data, interfaceID: InterfaceID,
                    rtt: Duration = .seconds(1), establishmentCost: Int = Const.nominalEstablishmentCost,
                    previousWindow: Int? = nil, previousEIFR: Double? = nil, id: UUID = UUID()) {
            self.establishmentCost = establishmentCost
            self.previousWindow = previousWindow
            self.previousEIFR = previousEIFR
            self.id = id
            self.role = .receiver
            self.status = .idle
            self.interfaceID = interfaceID
            self.linkID = linkID
            self.sessionKey = sessionKey
            self.resourceHash = Data()
            self.parts = []
            self.partMapHashes = []
            self.advertisement = nil
            self.expectedProof = Data()
            self.randomHash = Data()
            self.expectedParts = 0
            self.receivedParts = [:]
            self.window = ResourceWindow()
            self.consecutiveCompletedHeight = -1
            self.outstanding = []
            self.retriesLeft = Const.maxRetries
            self.partTimeoutFactor = Const.partTimeoutFactor
            self.receivedFirstPart = false
            self.rtt = rtt
            self.sentIndices = []
            self.advRetriesLeft = Const.maxAdvRetries
            self.proofRetriesLeft = Const.proofRetries
            self.knownHashmap = Data()
            self.hashmapHeight = 0
            self.waitingForHMU = false
        }
    }

    public enum Action: Equatable {
        /// Sender: send the advertisement. A sender still to be prepared (`init(preparing:)`) first
        /// has itself prepared away from the reducer and advertises at `.prepared`; a second
        /// `.advertise` while that runs does nothing.
        case advertise
        /// Internal: the `resourcePreparer` finished. The sender takes the pieces and advertises.
        case prepared(ResourcePreparation)
        case accept(Data)
        case received(Data)
        case receiverDeadline
        case senderDeadline
        case cancel
        case delegate(Delegate)
        public enum Delegate: Equatable {
            case transmit(InterfaceID, Data)
            case received(Data)
            case concluded
            /// The transfer is over without success. `rejected` is true only when the peer REFUSED
            /// it: a RESOURCE_RCL reaching the sender, whether it answered the advertisement
            /// (reference `Resource.reject`, RNS/Resource.py:155-159) or cancelled mid-transfer.
            /// Reference `Link.receive` routes every RCL on an outgoing resource to `_rejected()`
            /// (RNS/Link.py:1114-1121), and LXMF treats REJECTED as terminal (LXMessage.py:597-606).
            case failed(rejected: Bool)
            /// How far the transfer has got. Sender: bytes of the parts served so far; receiver: bytes
            /// of the parts received. `bytesTotal` is the whole segment's stream size. `segment` and
            /// `segments` are this segment's 1-based index and the count (1 and 1 unless split).
            /// Emitted with `bytesDone == 0` when the transfer starts, then only when the done
            /// fraction crosses a new whole percent, so a transfer reports at most 101 times.
            case progress(bytesDone: Int, bytesTotal: Int, segment: Int, segments: Int)
        }
    }

    public init() {}

    @Dependency(\.continuousClock) var clock
    @Dependency(\.date) var date
    @Dependency(\.resourcePreparer) var preparer

    public enum Const {
        static let maxRetries = 16
        static let maxAdvRetries = 4
        static let proofRetries = 3
        static let partTimeoutFactor = 4
        static let partTimeoutFactorAfterRTT = 2
        static let proofTimeoutFactor = 3
        /// `Link.TRAFFIC_TIMEOUT_FACTOR`: the advertisement waits `link.rtt · 6` (Resource.py:387).
        static let trafficTimeoutFactor = 6
        /// HMU_WAIT_FACTOR (Resource.py:130).
        static let hmuWaitFactor = 3.5
        static let retryGrace: Duration = .milliseconds(250)
        static let perRetryDelay: Duration = .milliseconds(500)
        static let senderGrace: Duration = .seconds(10)
        /// `max_extra_wait = Σ (r+1) · PER_RETRY_DELAY` over MAX_RETRIES (Resource.py:648): 68 s.
        static let maxExtraWait: Duration = perRetryDelay * ((1...maxRetries).reduce(0, +))
        static let processingGrace: Duration = .seconds(1)
        /// A link's part size: MTU 500 − HEADER_MAXSIZE 35 − IFAC_MIN_SIZE 1 (Resource.py:346).
        public static let defaultSDU = 464
        /// A handshake's bytes when the link's own are not given: a LINKREQUEST (19-byte header,
        /// 64-byte keys, 3 signalling bytes) and its LRPROOF (19 + 64 signature + 32 key + 3).
        public static let nominalEstablishmentCost = 86 + 118
    }

    static func seconds(_ d: Duration) -> Double {
        Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }

    /// Reference `update_eifr` (Resource.py:565-575), in bits per second: the measured per-round
    /// data rate once there is one, else the link's previous resource's, else the handshake's
    /// bytes over the rtt. An rtt of 0 (a frozen test clock) gives an unbounded rate, so the
    /// watchdog falls back to its fixed grace terms, as the rtt-only watchdog did at rtt 0.
    static func updateEIFR(_ s: inout State) {
        let rtt = s.transferRTT ?? seconds(s.rtt)
        let eifr: Double
        if s.requestDataRate != 0 {
            eifr = s.requestDataRate * 8
        } else if let previous = s.previousEIFR, previous > 0 {
            eifr = previous
        } else {
            eifr = rtt > 0 ? Double(max(s.establishmentCost, 1) * 8) / rtt : .infinity
        }
        s.eifr = eifr
    }

    /// Reference receiver watchdog, TRANSFERRING branch (Resource.py:611-646): how long after
    /// `lastActivity` the receiver re-requests. Before any part of the transfer has arrived it allows
    /// `partTimeoutFactor · 3·sdu / eifr` (reference's own units, bytes over bits per second); after,
    /// `partTimeoutFactor` times the outstanding parts' time at the expected rate, plus the hashmap
    /// update's when one is awaited; plus RETRY_GRACE_TIME and PER_RETRY_DELAY per retry used.
    static func receiverWatchdogWait(_ s: inout State) -> Double {
        updateEIFR(&s)
        let eifr = s.eifr ?? .infinity
        let sdu = Double(s.sdu)
        let extraWait = Double(Const.maxRetries - s.retriesLeft) * seconds(Const.perRetryDelay)
        let grace = seconds(Const.retryGrace)
        let factor = Double(s.partTimeoutFactor)
        if s.requestResponseRate != 0 {
            let hmuWait = (s.waitingForHMU || s.outstanding.isEmpty) ? sdu * 8 * Const.hmuWaitFactor / eifr : 0
            let timeOfFlight = Double(s.outstanding.count) * sdu * 8 / eifr
            return factor * timeOfFlight + hmuWait + grace + extraWait
        }
        return factor * (3 * sdu) / eifr + grace + extraWait
    }

    enum CancelID: Hashable { case watchdog, preparation }

    public var body: some ReducerOf<Self> {
        Reduce { state, action in
            func linkPacket(_ type: PacketType, _ context: PacketContext, _ payload: Data) -> Data? {
                let p = Packet(headerType: .header1, packetType: type, transportType: .broadcast,
                               destinationType: .link, context: context, contextFlag: false, hops: 0,
                               destinationHash: state.linkID, transportId: nil, payload: payload)
                return try? p.packed()
            }

            // Read where the receiver measures or arms, and where the sender advertises and takes its
            // first request (its own rtt).
            var now: Double { date.now.timeIntervalSince1970 }

            // The deadline is `lastActivity` + the reference wait, re-armed at every activity, as
            // reference's polling watchdog re-reads `last_activity` (Resource.py:621-623).
            func armReceiverWatchdog(_ s: inout State) -> Effect<Action> {
                let wait = Self.receiverWatchdogWait(&s)
                let timeout = Duration.seconds(max(0, s.lastActivity + wait - now))
                let c = clock
                return .run { send in
                    try await c.sleep(for: timeout)
                    await send(.receiverDeadline)
                }.cancellable(id: CancelID.watchdog, cancelInFlight: true)
            }

            func armSenderWatchdog(_ s: State) -> Effect<Action> {
                let timeout: Duration
                // The resource's own rtt once a request has measured it (`senderRTT`), as reference's
                // TRANSFERRING and AWAITING_PROOF branches read `self.rtt` (Resource.py:649, :661).
                let rtt: Duration = s.senderRTT.map { .seconds($0) } ?? s.rtt
                switch s.status {
                case .advertised:
                    // Reference: `adv_sent + link.rtt · TRAFFIC_TIMEOUT_FACTOR + PROCESSING_GRACE`
                    // (Resource.py:387, :590), or the timeout the creator passed (:386).
                    timeout = (s.advertisementTimeout ?? s.rtt * Const.trafficTimeoutFactor) + Const.processingGrace
                case .transferring:
                    // Reference `rtt · timeout_factor · max_retries + SENDER_GRACE_TIME + max_extra_wait`
                    // (Resource.py:648-649), `timeout_factor` being the link's TRAFFIC_TIMEOUT_FACTOR
                    // (:351). On a fast link (rtt ≈ 0) that is 78 s, as reference.
                    timeout = rtt * Const.trafficTimeoutFactor * Const.maxRetries + Const.senderGrace
                        + Const.maxExtraWait
                case .awaitingProof:
                    timeout = rtt * Const.proofTimeoutFactor + Const.senderGrace
                default:
                    return .none
                }
                let c = clock
                return .run { send in
                    try await c.sleep(for: timeout)
                    await send(.senderDeadline)
                }.cancellable(id: CancelID.watchdog, cancelInFlight: true)
            }

            func senderCancel(_ s: State) -> Effect<Action> {
                guard let icl = linkPacket(.data, .resourceInitiatorCancel,
                                           Link.encrypt(s.resourceHash, sessionKey: s.sessionKey))
                else { return .none }
                return .send(.delegate(.transmit(s.interfaceID, icl)))
            }

            /// One `.progress` event when the done fraction has crossed a new whole percent since the
            /// last report (spec §3's rate limit), else nothing. The first call always reports
            /// (`lastProgressPercent` starts at -1), and the final part always reaches 100.
            func progress(_ s: inout State) -> Effect<Action> {
                let total: Int
                let done: Int
                switch s.role {
                case .sender:
                    total = s.parts.reduce(0) { $0 + $1.count }
                    done = s.sentIndices.reduce(0) { $0 + s.parts[$1].count }
                case .receiver:
                    // `t` is off the wire: clamp rather than trap (docs/wire-narrowing-inventory.md).
                    total = Int(clamping: s.advertisement?.transferSize ?? 0)
                    done = min(s.receivedParts.values.reduce(0) { $0 + $1.count }, total)
                }
                guard total > 0 else { return .none }
                let percent = Int(Double(done) * 100 / Double(total))
                guard percent > s.lastProgressPercent else { return .none }
                s.lastProgressPercent = percent
                let segments = max(1, Int(clamping: s.advertisement?.totalSegments ?? 1))
                let segment = min(max(1, Int(clamping: s.advertisement?.segmentIndex ?? 1)), segments)
                return .send(.delegate(.progress(bytesDone: done, bytesTotal: total,
                                                 segment: segment, segments: segments)))
            }

            func requestNextWindow(_ s: inout State) -> Effect<Action> {
                if s.waitingForHMU { return armReceiverWatchdog(&s) }  // await the HMU; don't spam REQs
                let received = Set(s.receivedParts.keys)
                let req = Resource.nextWindowRequest(
                    receivedIndices: received, hashmap: s.knownHashmap,
                    height: s.consecutiveCompletedHeight, window: s.window.window,
                    partCount: Int(s.expectedParts))
                s.outstanding = Set(req.indices)
                var payload: Data
                if req.exhausted, s.hashmapHeight > 0 {
                    let last = Data(s.knownHashmap.suffix(Resource.mapHashLength))   // knownHashmap[hashmapHeight-1]
                    payload = Data([0xFF]) + last + s.resourceHash + req.mapHashes
                    s.waitingForHMU = true
                } else {
                    payload = Data([0x00]) + s.resourceHash + req.mapHashes
                }
                let linkID = s.linkID
                let interfaceID = s.interfaceID
                let sessionKey = s.sessionKey
                let p = Packet(headerType: .header1, packetType: .data, transportType: .broadcast,
                               destinationType: .link, context: .resourceRequest, contextFlag: false, hops: 0,
                               destinationHash: linkID, transportId: nil,
                               payload: Link.encrypt(payload, sessionKey: sessionKey))
                guard let raw = try? p.packed() else { return .none }
                // Reference `request_next` after `request_packet.send()` (Resource.py:997-1001).
                s.lastActivity = now
                s.requestSentAt = now
                s.requestSentBytes = raw.count
                s.receivedBytesAtRequest = s.receivedBytes
                s.awaitingRoundResponse = true
                return .merge(.send(.delegate(.transmit(interfaceID, raw))), armReceiverWatchdog(&s))
            }

            // The advertisement goes out, the sender's timers start and the transfer reports 0 of the
            // whole: what `.advertise` does for a prepared sender, and `.prepared` once it is one.
            // (On the reducer's own `state`, like `linkPacket`: taking it `inout` would overlap that.)
            func advertiseNow() -> Effect<Action> {
                guard state.role == .sender, state.status == .idle, let adv = state.advertisement,
                      let raw = linkPacket(.data, .resourceAdvertisement,
                                           Link.encrypt(adv.pack(), sessionKey: state.sessionKey))
                else { return .none }
                state.status = .advertised
                state.advertisedAt = now                              // adv_sent (Resource.py:552)
                state.senderRTT = nil                                 // Resource.py:553
                let started = progress(&state)                      // 0 of the whole: the transfer starts
                return .merge(.send(.delegate(.transmit(state.interfaceID, raw))), armSenderWatchdog(state), started)
            }

            switch action {
            case .advertise:
                // Still to be prepared: the work goes to the preparer (live, away from the main
                // thread) and `.prepared` advertises. Nothing is sent and no timer runs until then.
                // The effect belongs to this transfer, so removing the transfer (the link closing)
                // cancels it and a late result is dropped.
                if let request = state.preparation {
                    guard state.role == .sender, state.status == .idle, !state.isPreparing else { return .none }
                    state.isPreparing = true
                    return preparer.prepare(request)
                        .map { Action.prepared($0) }
                        .cancellable(id: CancelID.preparation)
                }
                return advertiseNow()

            case let .prepared(prepared):
                guard state.role == .sender, state.status == .idle, state.isPreparing,
                      state.preparation != nil else { return .none }
                state.adopt(prepared)
                return advertiseNow()

            case let .accept(data):
                guard state.role == .receiver, state.status == .idle,
                      let packet = Packet(raw: data), packet.packetType == .data,
                      packet.context == .resourceAdvertisement,
                      let plain = Link.decrypt(packet.payload, sessionKey: state.sessionKey),
                      let adv = ResourceAdvertisement.unpack(plain)
                else { return .none }
                state.resourceHash = adv.hash
                state.randomHash = adv.randomHash
                // `n` is a raw UInt64 off the wire and unpack's magnitude gate bounds only `t`.
                // Every downstream use is `Int(state.expectedParts)`, which TRAPS above Int.max —
                // clamp once here so no use site can. Identity for any legitimate part count.
                state.expectedParts = min(adv.numberOfParts, UInt64(Int.max))
                state.advertisement = adv
                state.knownHashmap = Data(adv.hashmap)
                state.hashmapHeight = adv.hashmap.count / Resource.mapHashLength
                state.waitingForHMU = false
                state.window = ResourceWindow()
                // A link's next incoming resource starts at the window its last one ended with; the
                // ceiling stays the slow one (Resource.py:194-195, :219-222).
                if let previous = state.previousWindow, previous > 0 { state.window.window = previous }
                state.consecutiveCompletedHeight = -1
                state.retriesLeft = Const.maxRetries
                state.lastActivity = now
                state.status = .requesting
                let request = requestNextWindow(&state)
                return .merge(request, progress(&state))              // 0 of the whole: the transfer starts

            case let .received(data):
                // A sender still to be prepared has advertised nothing, so no packet is for it.
                guard state.preparation == nil,
                      let packet = Packet(raw: data), packet.destinationHash == state.linkID
                else { return .none }
                switch (state.role, packet.packetType, packet.context) {
                case (.sender, .data, .resourceRequest):
                    guard let plain = Link.decrypt(packet.payload, sessionKey: state.sessionKey) else { return .none }
                    let p = Data(plain)
                    guard let flag = p.first else { return .none }
                    let wantsHMU = flag == 0xFF
                    let pad = wantsHMU ? 1 + Resource.mapHashLength : 1      // 5 or 1
                    guard p.count >= pad + 32,
                          Data(p[(p.startIndex + pad)..<(p.startIndex + pad + 32)]) == state.resourceHash
                    else { return .none }
                    // F19: dedup on the ENCRYPTED request packet. A byte-identical replay has the
                    // same packetHash; a genuine re-request re-encrypts with a fresh random IV, so
                    // its packetHash differs and it is served. A replay must be a complete no-op —
                    // no re-send, no status/retry reset, and above all no watchdog re-arm, or it
                    // postpones the sender watchdog (the transfer's only self-terminator) without bound.
                    guard !state.servedRequestHashes.contains(packet.packetHash) else { return .none }
                    state.servedRequestHashes.insert(packet.packetHash)
                    // Reference `request` (Resource.py:1011-1013): the first request measures the
                    // resource's rtt from the last advertisement. On a paced radio that is the
                    // advertisement's and the request's airtime, far above the link's handshake rtt.
                    if state.senderRTT == nil {
                        state.senderRTT = max(now - (state.advertisedAt ?? now), Self.seconds(state.rtt))
                    }
                    state.status = .transferring
                    state.retriesLeft = Const.maxRetries
                    let reqHashes = Data(p.dropFirst(pad + 32))
                    var effects: [Effect<Action>] = []
                    var i = reqHashes.startIndex
                    while i + 4 <= reqHashes.endIndex {
                        let mh = Data(reqHashes[i..<(i + 4)])
                        if let idx = state.partMapHashes.firstIndex(of: mh),
                           let raw = linkPacket(.data, .resource, state.parts[idx]) {
                            state.sentIndices.insert(idx)
                            effects.append(.send(.delegate(.transmit(state.interfaceID, raw))))
                        }
                        i += 4
                    }
                    if wantsHMU {
                        let lastMapHash = Data(p[(p.startIndex + 1)..<(p.startIndex + 1 + Resource.mapHashLength)])
                        if let li = state.partMapHashes.firstIndex(of: lastMapHash) {
                            let partIndex = li + 1
                            if partIndex % Resource.hashmapMaxLen != 0 {
                                // sequencing error → cancel the transfer (matches RNS)
                                state.status = .failed
                                let icl = linkPacket(.data, .resourceInitiatorCancel,
                                                     Link.encrypt(state.resourceHash, sessionKey: state.sessionKey))
                                return .merge(.cancel(id: CancelID.watchdog),
                                              icl.map { Effect.send(.delegate(.transmit(state.interfaceID, $0))) } ?? .none,
                                              .send(.delegate(.failed(rejected: false))))
                            }
                            let chunk = partIndex / Resource.hashmapMaxLen
                            let lo = chunk * Resource.hashmapMaxLen
                            let hi = min((chunk + 1) * Resource.hashmapMaxLen, state.partMapHashes.count)
                            let chunkBytes = state.partMapHashes[lo..<hi].reduce(Data()) { $0 + $1 }
                            let hmu = state.resourceHash + MsgPack.encode(.array([.uint(UInt64(chunk)), .bin(chunkBytes)]))
                            if let raw = linkPacket(.data, .resourceHashmapUpdate,
                                                    Link.encrypt(hmu, sessionKey: state.sessionKey)) {
                                effects.append(.send(.delegate(.transmit(state.interfaceID, raw))))
                            }
                        }
                    }
                    if state.sentIndices.count == state.parts.count {
                        state.status = .awaitingProof
                        state.proofRetriesLeft = Const.proofRetries       // `retries_left = 3` (Resource.py:1106)
                    }
                    effects.append(progress(&state))
                    effects.append(armSenderWatchdog(state))
                    return .merge(effects)

                case (.sender, .proof, .resourceProof):
                    // A proof that does not validate is IGNORED, never destructive. Resource
                    // proofs are unencrypted by reference design (`Packet.pack` has a branch
                    // dedicated to `RESOURCE_PRF`), so nothing here is authenticated — the
                    // ownership routing in `LinkSession` keys on the resource hash, which is a
                    // SECRET carried in an encrypted advertisement, not an authenticator.
                    // Failing on a mismatch therefore made a leaked hash into a kill primitive,
                    // and it is how one junk packet aborted a transfer.
                    //
                    // Reference `Resource.validate_proof` has no else branch: the resource keeps
                    // its status and the sender watchdog terminates it.
                    guard Resource.validateProof(proofData: packet.payload,
                                                 expectedProof: state.expectedProof)
                    else { return .none }
                    state.status = .complete
                    return .merge(.cancel(id: CancelID.watchdog), .send(.delegate(.concluded)))

                case (.receiver, .data, .resource):
                    guard state.status == .requesting || state.status == .transferring,
                          let adv = state.advertisement else { return .none }
                    let chunk = packet.payload
                    let mh = Resource.mapHash(chunk: chunk, randomHash: state.randomHash)
                    let m = Data(state.knownHashmap)
                    var index: Int? = nil
                    var gi = 0
                    var j = m.startIndex
                    while j + 4 <= m.endIndex {
                        if Data(m[j..<(j + 4)]) == mh { index = gi; break }
                        gi += 1; j += 4
                    }
                    // Reference `receive_part` (Resource.py:850-875): any RESOURCE packet on the link
                    // is activity and restores the retries, another transfer's part included
                    // (Link.py:1229-1231 hands every one to every incoming resource, and the block
                    // runs before the part is looked up); the first one after a request measures
                    // the round trip, and its rate counts toward the fast window tier.
                    state.lastActivity = now
                    state.retriesLeft = Const.maxRetries
                    if state.awaitingRoundResponse {
                        state.awaitingRoundResponse = false
                        let rtt = now - (state.requestSentAt ?? now)
                        state.receivedFirstPart = true
                        state.partTimeoutFactor = Const.partTimeoutFactorAfterRTT
                        if let current = state.transferRTT {
                            if rtt < current { state.transferRTT = max(current - current * 0.05, rtt) }
                            else if rtt > current { state.transferRTT = min(current + current * 0.05, rtt) }
                        } else {
                            state.transferRTT = Self.seconds(state.rtt)
                        }
                        if rtt > 0 {
                            state.requestResponseRate = Double(data.count + state.requestSentBytes) / rtt
                            state.window = state.window.notingRequestResponseRate(state.requestResponseRate)
                        }
                    }
                    // Another transfer's part: only the activity counts.
                    guard let idx = index else { return armReceiverWatchdog(&state) }
                    // Already have it (a part re-sent after a re-request): only the activity counts.
                    guard state.receivedParts[idx] == nil else { return armReceiverWatchdog(&state) }
                    state.receivedParts[idx] = chunk
                    state.receivedBytes += chunk.count
                    state.outstanding.remove(idx)
                    state.status = .transferring
                    while state.receivedParts[state.consecutiveCompletedHeight + 1] != nil {
                        state.consecutiveCompletedHeight += 1
                    }
                    let reported = progress(&state)
                    guard state.outstanding.isEmpty else { return .merge(reported, armReceiverWatchdog(&state)) }
                    // round complete
                    if state.receivedParts.count < Int(state.expectedParts) {
                        state.window = state.window.grown()
                        // The round's data rate: what it brought since its request (Resource.py:921-940).
                        if let sentAt = state.requestSentAt {
                            let rtt = now - sentAt
                            if rtt != 0 {
                                state.requestDataRate = Double(state.receivedBytes - state.receivedBytesAtRequest) / rtt
                                Self.updateEIFR(&state)
                                state.receivedBytesAtRequest = state.receivedBytes
                                state.window = state.window.notingRoundDataRate(state.requestDataRate)
                            }
                        }
                        state.retriesLeft = Const.maxRetries
                        return .merge(reported, requestNextWindow(&state))
                    }
                    // all parts in: assemble, decompress if flagged, verify + prove (cancel the watchdog)
                    let ordered = (0..<Int(state.expectedParts)).compactMap { state.receivedParts[$0] }
                    guard ordered.count == Int(state.expectedParts),
                          let payload = Resource.assemble(parts: ordered, sessionKey: state.sessionKey)
                    else {
                        state.status = .failed
                        return .merge(.cancel(id: CancelID.watchdog), .send(.delegate(.failed(rejected: false))))
                    }
                    let out: Data
                    if adv.isCompressed {
                        // `adv.dataSize` (`d`) is a raw UInt64 off the wire, and unpack's magnitude gate
                        // bounds only `t` — so a plain `Int(adv.dataSize)` here would TRAP above Int.max,
                        // before Bzip2.decompress's own ceiling could ever reject it. Stay in UInt64 until
                        // the value is provably small.
                        let segmentExpectedSize: Int
                        if adv.isSplit {
                            // `d` is the WHOLE object's size for a split resource, and legitimately
                            // exceeds one segment. This segment holds at most maxEfficientSize bytes
                            // uncompressed, so that — not `d` — is what bounds the buffer.
                            segmentExpectedSize = Int(min(adv.dataSize, UInt64(LinkSession.maxEfficientSize)))
                        } else {
                            // `d` is this segment's own size. Above the auto-compress ceiling it is not
                            // a resource we could have produced, so fail rather than clamp-and-truncate.
                            guard adv.dataSize <= UInt64(Resource.autoCompressMaxSize) else {
                                state.status = .failed
                                return .merge(.cancel(id: CancelID.watchdog), .send(.delegate(.failed(rejected: false))))
                            }
                            segmentExpectedSize = Int(adv.dataSize)
                        }
                        guard let decompressed = Bzip2.decompress(payload, expectedSize: segmentExpectedSize)
                        else {
                            state.status = .failed
                            return .merge(.cancel(id: CancelID.watchdog), .send(.delegate(.failed(rejected: false))))
                        }
                        out = decompressed
                    } else {
                        out = payload
                    }
                    guard Resource.verify(data: out, randomHash: state.randomHash, hash: state.resourceHash)
                    else {
                        state.status = .failed
                        return .merge(.cancel(id: CancelID.watchdog), .send(.delegate(.failed(rejected: false))))
                    }
                    state.status = .complete
                    let proof = Resource.proofData(data: out, hash: state.resourceHash)
                    guard let praw = linkPacket(.proof, .resourceProof, proof)
                    else { return .merge(.cancel(id: CancelID.watchdog), reported, .send(.delegate(.received(out)))) }
                    return .merge(.cancel(id: CancelID.watchdog),
                                  reported,
                                  .send(.delegate(.transmit(state.interfaceID, praw))),
                                  .send(.delegate(.received(out))))

                case (.receiver, .data, .resourceInitiatorCancel):
                    guard let plain = Link.decrypt(packet.payload, sessionKey: state.sessionKey),
                          Data(plain) == state.resourceHash else { return .none }
                    state.status = .failed
                    return .merge(.cancel(id: CancelID.watchdog), .send(.delegate(.failed(rejected: false))))

                case (.sender, .data, .resourceReceiverCancel):
                    // The peer refused this transfer — at the advertisement or mid-transfer, which
                    // reference does not distinguish (RNS/Link.py:1114-1121 → `Resource._rejected`).
                    guard let plain = Link.decrypt(packet.payload, sessionKey: state.sessionKey),
                          Data(plain) == state.resourceHash else { return .none }
                    state.status = .failed
                    return .merge(.cancel(id: CancelID.watchdog), .send(.delegate(.failed(rejected: true))))

                case (.receiver, .data, .resourceHashmapUpdate):
                    guard let plain = Link.decrypt(packet.payload, sessionKey: state.sessionKey) else { return .none }
                    let p = Data(plain)
                    guard p.count >= 32,
                          Data(p[p.startIndex..<(p.startIndex + 32)]) == state.resourceHash else { return .none }
                    guard case let .array(items)? = MsgPack.decodeValue(Data(p.dropFirst(32))),
                          items.count == 2,
                          case let .uint(chunkIndex) = items[0],
                          case let .bin(chunkBytes) = items[1] else { return .none }
                    // Guard the product before the conversion: Int(chunkIndex) traps above Int.max,
                    // and Int(chunkIndex) * hashmapMaxLen * mapHashLength traps for any chunkIndex
                    // above roughly Int.max / 296 — the multiply evaluates BEFORE the contiguity
                    // check on the next line, so the contiguity check offers no protection here.
                    // (Recorded as the origin of plan Rule 2; see docs/wire-narrowing-inventory.md.)
                    let hmProduct = UInt64(Resource.hashmapMaxLen) * UInt64(Resource.mapHashLength)
                    guard chunkIndex <= UInt64(Int.max) / hmProduct else { return .none }
                    let offset = Int(chunkIndex) * Resource.hashmapMaxLen * Resource.mapHashLength
                    guard offset == state.knownHashmap.count else { return .none }   // must extend contiguously
                    state.knownHashmap.append(chunkBytes)
                    state.hashmapHeight = state.knownHashmap.count / Resource.mapHashLength
                    state.waitingForHMU = false
                    // Activity, and the retries restored (`hashmap_update_packet`, Resource.py:494-495).
                    state.lastActivity = now
                    state.retriesLeft = Const.maxRetries
                    return requestNextWindow(&state)

                default:
                    return .none
                }

            case .receiverDeadline:
                guard state.role == .receiver,
                      state.status == .requesting || state.status == .transferring else { return .none }
                guard state.retriesLeft > 0 else {
                    state.status = .failed
                    let rcl = linkPacket(.data, .resourceReceiverCancel,
                                         Link.encrypt(state.resourceHash, sessionKey: state.sessionKey))
                    return .merge(.cancel(id: CancelID.watchdog),
                                  rcl.map { Effect.send(.delegate(.transmit(state.interfaceID, $0))) } ?? .none,
                                  .send(.delegate(.failed(rejected: false))))
                }
                state.window = state.window.shrunk()
                state.retriesLeft -= 1
                state.waitingForHMU = false
                return requestNextWindow(&state)

            case .senderDeadline:
                guard state.role == .sender else { return .none }
                switch state.status {
                case .advertised:
                    guard state.advRetriesLeft > 0, let adv = state.advertisement,
                          let raw = linkPacket(.data, .resourceAdvertisement,
                                               Link.encrypt(adv.pack(), sessionKey: state.sessionKey))
                    else {
                        state.status = .failed
                        return .merge(.cancel(id: CancelID.watchdog), senderCancel(state), .send(.delegate(.failed(rejected: false))))
                    }
                    state.advRetriesLeft -= 1
                    state.advertisedAt = now                          // adv_sent (Resource.py:604)
                    return .merge(.send(.delegate(.transmit(state.interfaceID, raw))), armSenderWatchdog(state))
                case .transferring:
                    state.status = .failed
                    return .merge(.cancel(id: CancelID.watchdog), senderCancel(state), .send(.delegate(.failed(rejected: false))))
                case .awaitingProof:
                    guard state.proofRetriesLeft > 0 else {
                        state.status = .failed
                        return .merge(.cancel(id: CancelID.watchdog), senderCancel(state), .send(.delegate(.failed(rejected: false))))
                    }
                    state.proofRetriesLeft -= 1
                    return armSenderWatchdog(state)
                default:
                    return .none
                }

            case .cancel:
                guard state.status != .complete, state.status != .failed else { return .none }
                // Still to be prepared: nothing was advertised, so there is nothing to cancel on the
                // wire. The preparation is stopped (its result dropped) and the transfer fails.
                if state.preparation != nil {
                    state.status = .failed
                    state.isPreparing = false
                    return .merge(.cancel(id: CancelID.preparation), .send(.delegate(.failed(rejected: false))))
                }
                let context: PacketContext = state.role == .sender ? .resourceInitiatorCancel : .resourceReceiverCancel
                state.status = .failed
                let cancel = linkPacket(.data, context,
                                        Link.encrypt(state.resourceHash, sessionKey: state.sessionKey))
                return .merge(.cancel(id: CancelID.watchdog),
                              cancel.map { Effect.send(.delegate(.transmit(state.interfaceID, $0))) } ?? .none,
                              .send(.delegate(.failed(rejected: false))))

            case .delegate:
                return .none
            }
        }
    }
}
