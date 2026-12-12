import Foundation
import ComposableArchitecture
import OSLog
import ReTiCA
import ReTiCATransport

/// The first production composition connecting the decoupled `LXMFRouter` to real transport (LXMF-Node,
/// opportunistic 1:1). Composes `TransportEndpoint` (TCP or BLE) + `LXMFRouter` and translates their
/// delegates/actions: the app calls `.registerDelivery` then `.send(...)`, and receives
/// `.delegate(.messageReceived(...))`. Direct-over-link, path requests, delivery confirmation, and
/// propagation wiring are follow-ons.
@Reducer
public struct LXMFNode {
    /// Inbound drops the app is never told about (`.messageRejected`).
    static let log = Logger(subsystem: "com.retica", category: "lxmf")

    /// Where the propagation sync on a link stands: its list request, its download request, or the
    /// purge that follows a download (`[None, haves]`, which the node answers with an empty list).
    /// When the last answer is in, the router is told (`.syncFinished`) and may close the link.
    public enum SyncPhase: Equatable { case awaitingList, awaitingMessages, awaitingPurge }

    /// Data learned from a peer's delivery-destination announce (`lxmf.delivery` aspect).
    ///
    /// Mirrors reference's per-destination entry in `outbound_stamp_costs`
    /// (`LXMRouter.py:1029`, LXMF 1.1.0): `[time.time(), stamp_cost]`. We also carry
    /// `displayName` and `supportsCompression`, which the reference stores per-`delivery_destination`
    /// object rather than in a separate dict.
    ///
    /// **Expiry:** Entries older than `LXMFNode.stampCostExpiry` (45 days, reference
    /// `STAMP_COST_EXPIRY = 45 * 24 * 60 * 60`, LXMRouter.py:39) are swept when
    /// `.rehydrateLearnedPeers` restores the table at launch — reference's
    /// `clean_outbound_stamp_costs` (LXMRouter.py:1272-1285), which runs once per startup,
    /// immediately after the table is loaded (LXMRouter.py:276-277).
    ///
    /// **Do not spend `stampCost` without a ceiling check.** Announce app-data is unauthenticated;
    /// any reachable peer can advertise any value. Generating a delivery stamp is an
    /// **exponential proof-of-work** search — `LXStamper.generateStamp`'s own docstring warns that
    /// cancellation alone cannot prevent a hostile peer from pinning a core via a large cost. Before
    /// any caller feeds `stampCost` into stamp generation it MUST validate the value against a
    /// ceiling (analogous to `LXMFPropagation.maxPropagationStampCost`).
    ///
    /// Delivery stamps **are now generated** (this note previously said doing so was out of scope
    /// for its slice). The one caller that spends this field is `LXMFNode.deliverySend`, and it
    /// applies the ceiling via `LXMFNode.deliveryStampCost` → `LXMFNode.maxDeliveryStampCost`.
    /// The requirement above is therefore satisfied at that single site — and it stays stated here
    /// because the field is public and a *second* caller would have to satisfy it independently.
    public struct LearnedPeer: Equatable, Sendable {
        /// Display name from the peer's announce app-data, or nil if absent.
        public var displayName: String?
        /// Stamp cost the peer advertised, or nil. Fractional since LXMF 1.3.0.
        ///
        /// **Unauthenticated, potentially hostile.** See the note on this struct and on
        /// `LXMFAnnounceData.stampCost` before acting on this value. A value parsed from an announce
        /// is in `0 < cost < 100` (`LXMFAnnounceData.parse` gates it), but this initializer is public
        /// and a host restoring persisted rows can put anything here; it has NOT been validated
        /// against the outbound ceiling.
        public var stampCost: Double?
        /// Whether the peer's announce indicates compression support.
        public var supportsCompression: Bool
        /// Wall-clock time this entry was last written, from the `\.date` dependency.
        /// Matches reference, which stores `time.time()` alongside the cost (LXMRouter.py:1029).
        ///
        /// Consumed by `.rehydrateLearnedPeers`, which sweeps entries older than
        /// `LXMFNode.stampCostExpiry` (reference `STAMP_COST_EXPIRY = 45 days`,
        /// `LXMRouter.clean_outbound_stamp_costs`, LXMRouter.py:1272-1285) when it restores the
        /// table at launch.
        ///
        /// Deliberately separate from `LearnedDestination.learnedAt`, which records when the
        /// *path* was learned and is reset by the transport's own expiry sweep. This one records
        /// when the *peer's advertised LXMF parameters* were last refreshed; reference keeps the
        /// two in different structures for the same reason (`outbound_stamp_costs` vs the RNS
        /// path table), and a peer's stamp cost must not be considered fresh merely because a
        /// path to it was re-learned.
        public var learnedAt: Date

        public init(displayName: String?, stampCost: Double?, supportsCompression: Bool, learnedAt: Date) {
            self.displayName = displayName
            self.stampCost = stampCost
            self.supportsCompression = supportsCompression
            self.learnedAt = learnedAt
        }
    }

    /// An LXMF stamp ticket (LXMF 1.3.0): 16 bytes that let the holder stamp messages to the issuer
    /// with `LXMessage.ticketStamp` instead of proof-of-work, until `expires`.
    public struct Ticket: Equatable, Sendable {
        public var ticket: Data
        public var expires: Date

        public init(ticket: Data, expires: Date) {
            self.ticket = ticket
            self.expires = expires
        }
    }

    @ObservableState
    public struct State: Equatable {
        public var endpoint: TransportEndpoint.State
        public var router: LXMFRouter.State
        public var identity: Identity
        public var directLinks: [Data: Data] = [:]   // destinationHash → linkID (close/linkClosed correlation)
        public var syncPhase: [Data: SyncPhase] = [:]   // linkID → current download phase (one sync/link)
        /// linkID → the request id of the sync's latest `/get` on it (from the endpoint's
        /// `requestSent`). A response or failure carrying another id is not the sync's and is
        /// ignored, so nothing else on the link can be read as a sync answer.
        public var syncRequestIDs: [Data: Data] = [:]
        /// Links a failed sync request (`.requestFailed`) is tearing down, until their close is
        /// reported. A sync request in that gap is remembered (`LXMFRouter.State.syncWanted`) rather
        /// than sent on the closing link, and runs after the close.
        public var syncLinksClosing: Set<Data> = []
        /// linkID → the destination hash that link terminates on. For an inbound (responder) link this is
        /// OUR local destination; for an outbound link it is the remote one.
        public var linkDestinations: [Data: Data] = [:]
        /// Receipts outstanding for direct messages sent as one link packet: receipt token
        /// (`directReceiptToken`) → the message and the link it went out on. A proof under one of
        /// these tokens confirms that message's DELIVERY copy; any other link receipt is the
        /// propagated copy's (token = message hash).
        ///
        /// Bound: one entry per message (the token is derived from its hash), and only for a message
        /// the router still holds as a pending delivery copy — entries for any other are pruned at
        /// every insert. Emptied for a message on its outcome (confirmed, failed, rejected,
        /// cancelled) and on `cancelOutbound`, and for a link when it closes.
        var directPacketReceipts: [Data: DirectPacketReceipt] = [:]
        /// Counts direct link-packet sends, so each carries its own receipt token
        /// (`directReceiptToken(_:generation:)`).
        var directSendGeneration: UInt64 = 0
        /// Our served `lxmf.propagation` destination hash while node-mode is on (nil = not serving).
        /// Data arriving on a link to this destination is a propagation offer, not a direct message.
        public var propagationDestinationHash: Data?
        /// Our `lxmf.delivery` destination hash, set when `registerDelivery` is called (nil = not registered).
        /// Used to scope packet proving to inbound direct-delivery links only.
        public var deliveryDestinationHash: Data?
        /// Work held until a destination's rows load (normal mode, or during the full-table load):
        /// destination hash → the actions whose decision reads those rows, oldest first. See
        /// `LoadGate`. A queue exists only while its destination's load is in flight, and is run
        /// through the node, in order, in the reduce of the `.destinationsLoaded` that answers it.
        public var heldForLoad: [Data: [LXMFNode.Action]] = [:]

        /// Whether the hub on each outbound TCP client interface heard our delivery announce, by
        /// interface: see `AnnounceProbe`. Bound: one entry per connected interface whose profile
        /// `wantsTunnel`, removed when that interface disconnects, and all of them at `.endpoint(.stop)`
        /// and when the delivery destination is deregistered.
        public internal(set) var announceProbes: [InterfaceID: AnnounceProbe] = [:]
        /// Later-phase repairs (`AnnounceProbe`) that went unanswered in a row on each interface, since
        /// the hub there last answered a probe: at `maxUnansweredLaterRepairs` no later repair goes
        /// out until it answers again. Kept per interface id across reconnects, `.endpoint(.stop)`
        /// and deregistration (a TCP slot keeps its id across reconnects), so a hub that never
        /// answers path requests gets two later repairs in the life of the process however often it
        /// reconnects (ruling R52). Bound: one entry per interface id ever probed.
        public internal(set) var unansweredLaterRepairs: [InterfaceID: Int] = [:]
        /// When the probe's early repairs (the first `maxRepairAnnounces` of a connection) went out
        /// on each interface, within the last `fullAnnounceMinInterval`: an interface gets at most
        /// `maxRepairAnnounces` of them in any 30 minutes, across reconnects (review N4). Kept
        /// across reconnects and stop. Bound: one entry per probed interface id, each at most
        /// `maxRepairAnnounces` dates, pruned at every read.
        public internal(set) var earlyRepairsAt: [InterfaceID: [Date]] = [:]
        /// When every probe repair (early or later) went out on each interface, within the last 30
        /// minutes: at most `maxRepairsPerWindow` (4) in any 30 minutes, across reconnects (ruling
        /// R57). Kept across reconnects and stop. Bound: one entry per probed interface id, each at
        /// most 4 dates, pruned at every read.
        public internal(set) var repairsAt: [InterfaceID: [Date]] = [:]
        /// When the router last asked for a link to each destination (`.requestLink`), until the
        /// link is established or fails. Bound: one entry per destination with a link being opened.
        var linkRequestedAt: [Data: Date] = [:]
        /// The route Transport held for each destination when the router asked for its link (nil:
        /// none), until the link is established or fails: the route a PATH-shaped failure of that
        /// link argues against. Bound: as `linkRequestedAt`.
        var linkRequestRoutes: [Data: LearnedDestination] = [:]
        /// Per destination, the age of link key searches that ended `.pathStale` with nothing sent,
        /// carried over until it reaches one retry wait (`chargeUnsentLinkSearch`). Bound: one entry
        /// per destination with an establishment saga under way, each at most
        /// `LXMFDelivery.retryWaitSeconds`; cleared when a link to it is established or its saga
        /// ends (the pruning `Reduce` in `body`).
        var unsentLinkSearchTime: [Data: TimeInterval] = [:]

        // --- The announce governor (see `LXMFNode.fullAnnounceMinInterval`) ---

        /// Interfaces on which the host allows QUIET delivery announces (`.setQuietAnnouncesAllowed`).
        /// Empty by default: every announce is full. Kept across reconnects and `.endpoint(.stop)`;
        /// the host sets it at launch, before `.registerDelivery`.
        public internal(set) var quietAnnouncesAllowed: Set<InterfaceID> = []
        /// When a FULL delivery announce last went out on each interface: read from the frames
        /// Transport transmits, so it covers registration, `.announceDelivery`, a governed full
        /// announce and a probe repair alike. Restorable (`.rehydrateLastFullAnnounces`): the host
        /// persists it, keyed by `InterfaceID.rawValue`, so a relaunch does not re-flood. Entries
        /// older than `fullAnnounceMinInterval` are pruned whenever one is written.
        public internal(set) var lastFullAnnounce: [InterfaceID: Date] = [:]
        /// The content (`LXMFNode.announceContentDigest`: display name, stamp cost and ratchet
        /// public key) of the full announce in `lastFullAnnounce`, per interface. Persist and restore
        /// it with `lastFullAnnounce`.
        public internal(set) var lastFullAnnounceContent: [InterfaceID: Data] = [:]
        /// The newest emission second (the announce's own timestamp, 1 s resolution) of any delivery
        /// announce of ours this process put on the air or asked Transport for. A hub drops an
        /// announce whose second is not newer than the one it holds, so a governed announce is never
        /// sent in this second: it is deferred to the next.
        var lastDeliveryAnnounceSecond: UInt64?
        /// Governed announces waiting for the next second, by interface, with their kind
        /// (`DeferredAnnounce`). One entry and one timer per interface; cleared at `.endpoint(.stop)`
        /// and deregistration.
        var deferredAnnounces: [InterfaceID: DeferredAnnounce] = [:]

        /// The route Transport held for a destination when a link to it last failed PATH-shaped
        /// (`.noPath`, `.pathStale`, `.establishmentTimedOut`). While Transport still holds exactly
        /// this route, the router's path requests are not answered from Transport's table (see the
        /// `.requestPath` case): the router dropped that route on evidence and waits for another.
        /// Cleared when a link to the destination is established. One entry per destination a link
        /// has failed to, overwritten on each failure.
        public var failedRoutes: [Data: LearnedDestination] = [:]

        /// Learned peer data, keyed by `lxmf.delivery` destination hash.
        ///
        /// Populated by the `.endpoint(.delegate(.pathLearned))` handler for an announce whose
        /// destination hash equals `LXMessage.deliveryHash(identityHash:)` of the announced
        /// identity, and whose app-data is non-nil and parses as `LXMFAnnounceData`. That
        /// destination check is what restricts the table to delivery destinations —
        /// `.pathLearned` itself fires for every announce on the network, and
        /// `LXMFAnnounceData.parse` accepts every non-empty blob, so neither narrows anything on
        /// its own. Mirrors `LXMFDeliveryAnnounceHandler.received_announce` in reference LXMF
        /// 1.1.0 (Handlers.py:15-18) — whose own aspect filter is applied by the identical
        /// recomputed-hash comparison in `Transport.py:2077-2086` (RNS 1.4.2).
        ///
        /// **Expiry-bounded.** Entries older than `LXMFNode.stampCostExpiry` (45 days) are swept
        /// when `.rehydrateLearnedPeers` restores the table at launch — reference's
        /// `clean_outbound_stamp_costs`, which runs once per startup (LXMRouter.py:276-277) and
        /// never on a timer, so entries learned live during a session are swept at the NEXT launch.
        /// The table is therefore bounded by the distinct `lxmf.delivery` peers heard within one
        /// expiry window. The transport's own sweep does not reach this table: `maintenanceTick`
        /// expires `Transport.State.learned` (and piggybacks `announceBlobs` / `announceCache`) but
        /// has no signal this layer observes, so entries here outlive the path that produced them —
        /// the expiry above is what collects them.
        ///
        /// Apps may read `displayName` to show a sender's name, and in future may read `stampCost`
        /// to generate a delivery stamp. **Do not feed `stampCost` into stamp generation without a
        /// ceiling check first** — see `LXMFNode.LearnedPeer` for the security rationale.
        public var learnedPeers: SplitDictionary<Data, LXMFNode.LearnedPeer> = [:]
        /// Senders whose messages are dropped on delivery: `lxmf.delivery` destination hashes
        /// (what `LXMessage.sourceHash` carries), never raw identity hashes. Reference
        /// `LXMRouter.ignored_list` (LXMRouter.py, LXMF 1.1.1). The library holds the set in
        /// memory only; the host persists it and replays it with `.rehydrateIgnoredDestinations`
        /// on launch, like `rehydrateLearnedPeers`. Announces from an ignored peer still update
        /// `learnedPeers`: the library hides no peers, the host does.
        public var ignoredDestinations: Set<Data> = []

        /// Tickets peers gave us, by the peer's `lxmf.delivery` hash: one per peer, the newest
        /// received wins (reference `remember_ticket`'s upsert, `Storage.py:228-238`). Written only
        /// from a message whose signature validated that carries a well-formed, unexpired
        /// `FIELD_TICKET` (`LXMRouter.py:2176-2184`); reported as `.ticketReceived`. While unexpired,
        /// a send to that peer is stamped with the ticket — no cost wait, no search — even when the
        /// peer advertises no cost, as reference does (`LXMessage.py:303-310`). An expired entry is
        /// never used; it stays here for the rest of the session and is dropped by the next
        /// `.rehydrateTickets` (reference also culls every ~8 minutes; this library does not).
        public var outboundTickets: [Data: LXMFNode.Ticket] = [:]
        /// Tickets we issued, by the `lxmf.delivery` hash of the peer we issued them to. When we
        /// have a `deliveryStampCost`, an inbound message whose stamp is the ticket stamp of one of
        /// the unexpired tickets issued to ITS sender is valid without proof-of-work
        /// (`LXMRouter.py:2190-2193`, `Storage.py:290-301`). Tickets issued to anyone else do not count.
        /// Written when a ticket is minted for an outbound message (see `issueTickets` and
        /// `ticketFieldToIssue(destinationHash:now:)`), reported as `.ticketIssued`, and restored by
        /// `.rehydrateTickets`.
        public var inboundTickets: [Data: [LXMFNode.Ticket]] = [:]
        /// When a message carrying a ticket we issued was last confirmed delivered, by recipient
        /// `lxmf.delivery` hash (reference `ticket_deliveries`, `LXMRouter.py:3060-3067`). While
        /// less than `LXMessage.ticketInterval` (1 day) old, no ticket is put in messages to that
        /// peer. Reported as `.ticketDelivered`; restored by `.rehydrateTickets`.
        public var lastTicketDeliveries: [Data: Date] = [:]
        /// Whether messages this node builds (`.send`, `.sendViaPropagation`) carry a ticket for
        /// their recipient, by reference `generate_ticket` (`LXMRouter.py:1205-1228`). Reference
        /// leaves this to the client per message (`include_ticket`, default off); here it is one
        /// switch, **off by default**, set with `.setIssueTickets`. Host-built messages
        /// (`.sendMessage`) get theirs from `ticketFieldToIssue(destinationHash:now:)`.
        public var issueTickets: Bool = false
        /// Outbound messages that carry a ticket we issued, by message hash → recipient. Lets a
        /// delivery confirmation record `lastTicketDeliveries`. An entry goes at the message's
        /// delivery confirmation, or at the first sweep after it can no longer be confirmed. A sweep
        /// runs at every terminal outcome reported for any message and at every new ticket-carrying
        /// send, and costs O(entries + the router's outbound work). So entries are bounded by the
        /// messages still out, plus those ended silently since the last sweep (a delivery copy that
        /// ends after its propagated copy was accepted reports nothing).
        public internal(set) var ticketCarryingMessages: [Data: Data] = [:]
        /// Ticket-carrying messages whose propagated copy was accepted while their delivery copy was
        /// still out. Tells a sweep that the router's success for them has been handled here.
        public internal(set) var ticketMessagesAccepted: Set<Data> = []
        /// Ticket-carrying messages whose hand-over to the router (`.router(.send)`) is queued but not
        /// yet reduced. Nothing else holds such a message in that window, so a sweep reduced in it
        /// keeps it by this. Added where `deliverySend` hands a message straight over, removed by that
        /// `.router(.send)`, which always follows.
        var ticketHandOversQueued: Set<Data> = []

        /// Display name advertised in every delivery-destination announce.
        /// Nil means no name is encoded (the announce still carries the full app-data blob per
        /// reference parity — see `LXMFAnnounceData.pack` and `get_announce_app_data` in
        /// LXMF 1.1.0 LXMRouter.py:1034-1050 which always calls `msgpack.packb(peer_data)`).
        public var displayName: String?

        /// Delivery stamp cost advertised in every delivery-destination announce and demanded of
        /// inbound messages. Fractional (LXMF 1.3.0). `setDisplayName` keeps it in 1..<100; a value
        /// written here directly outside reference's `> 0 and < STAMP_COST_CAP` emit gate
        /// (LXMRouter.py:1172-1174) is announced as null.
        public var deliveryStampCost: Double?

        /// Whether to DROP inbound messages whose stamp fails validation (or is absent) when a
        /// `deliveryStampCost` is configured.
        ///
        /// **Defaults to `false`**, matching reference (`enforce_stamps=False` in `LXMRouter.__init__`,
        /// LXMRouter.py:99). With enforcement off, an invalid or absent stamp is logged but the
        /// message is delivered — exactly `LXMRouter.lxmf_delivery`'s else-branch at line 1878.
        ///
        /// Set to `true` to drop messages with invalid stamps, mirroring reference's `enforce_stamps()`
        /// call (LXMRouter.py:696-697). A stamp equal to the ticket stamp of an unexpired ticket in
        /// `inboundTickets` for the sender is valid too, as in reference `validate_stamp`
        /// (LXMessage.py:280-301, LXMF 1.3.0); a ticket only counts if this node holds it.
        public var enforceDeliveryStamps: Bool = false

        /// Our per-transfer delivery limit in KB, reference `delivery_per_transfer_limit` (default
        /// `LXMFNode.deliveryTransferLimitKB`, 1000). Reference uses the one value for two things,
        /// and so does this node:
        /// - a direct delivery Resource whose data size is over `limit × 1000` bytes is refused at
        ///   its advertisement (LXMF 1.3.0 LXMRouter.py:2313-2320), and its sender is told REJECTED;
        ///   kept in the link plane's `incomingResourceLimits` for our delivery destination;
        /// - it is the cap sent as the third element of the phase-2 `/get` (:1810), which a node
        ///   reads as `float(data[2])*1000` bytes and SKIPS every stored message over (:1746,
        ///   :1765), so 0 would mean "serve nothing".
        ///
        /// Never below 1: a 0 written here is stored as 1, so neither use can become "nothing".
        public var deliveryTransferLimitKB: UInt64 = LXMFNode.deliveryTransferLimitKB {
            didSet {
                if deliveryTransferLimitKB < 1 { deliveryTransferLimitKB = 1 }
                applyDeliveryLimit()
            }
        }

        /// Write `deliveryTransferLimitKB` into the link plane for our delivery destination. The
        /// links we open get it only when LXMF opens a direct delivery link (`requestLink`).
        mutating func applyDeliveryLimit() {
            let delivery = LXMessage.deliveryHash(identityHash: identity.hash)
            endpoint.linkPlane.incomingResourceLimits[delivery] = LXMFNode.bytes(kilobytes: deliveryTransferLimitKB)
        }

        /// Hashes of messages whose delivery-stamp search is currently in flight, oldest first.
        ///
        /// **This exists because a cancelled search cannot report its own failure.**
        /// `LXStamper.search` returns nil only when `Task.isCancelled`, and TCA's
        /// `Send.callAsFunction` opens with `guard !Task.isCancelled else { return }`
        /// (ComposableArchitecture Effect.swift:191-194) — so *every* `await send(...)` inside a
        /// cancelled `.run` body is a no-op, including one that tries to report the cancellation.
        /// Measured, not deduced: a probe emitting `.delegate(.deliveryFailed)` from the nil branch
        /// of `deliverySend` produced no action at all.
        ///
        /// The failure is therefore started by the `.cancelDeliveryStamps` reducer branch, which is
        /// not itself cancelled, over this list (through the router's `fail`). Reference works the same way: `cancel_outbound`
        /// only flags the message and calls `LXStamper.cancel_work` (LXMRouter.py:1719-1725,
        /// LXMF 1.1.0); the `failed_callback` is invoked later by `process_deferred_stamps` on the
        /// router's own thread, once `get_stamp()` has returned None (LXMRouter.py:2620-2630).
        ///
        /// Entries are appended when a delivery-stamp job enters `stampQueue` (whether it starts at
        /// once or waits) and removed when `.router(.send)` carries the message onward, so a search
        /// that already completed is never failed retroactively.
        ///
        /// A send in `waitingForPeerCost` is listed here too. It has not reached the router either,
        /// so the same cancel and fallback handling applies to it.
        public internal(set) var inFlightDeliveryStamps: [Data] = []

        /// The last `deliveryPreparing` phase reported per message that has not reached the router
        /// (`.waitingForPeer`, `.queued` or `.stamping`; `.handedOver` is never stored). Lets each
        /// phase be reported once, and `.handedOver` only for a message that reported an earlier phase.
        /// Removed at hand-over and at every terminal outcome or cancel.
        public internal(set) var preparingPhases: [Data: PreparingPhase] = [:]

        /// LXMF stamp jobs waiting for `runningStampJob` to end, oldest first. One search runs at a
        /// time, router-wide, as reference does (`process_deferred_stamps` takes `stamp_gen_lock` and
        /// works on the oldest entry of `pending_deferred_stamps`, LXMRouter.py:2944-3033, LXMF 1.3.0).
        /// When the running job ends — its stamp found, its search cancelled, or nothing found — the
        /// first job here starts in the same reduction.
        ///
        /// A queued job is "in flight" for every cancel: a delivery job is in `inFlightDeliveryStamps`
        /// and an explicit propagated send has its `preparingPhases` entry, from the moment it is
        /// queued, so `.cancelDeliveryStamps`, `.cancelPropagationStamps`, `.setPropagationNode`
        /// and `.cancelOutbound` report it exactly as they report a running one, and remove it here.
        /// Sends stamped with a ticket and sends to a peer with no cost never enter the queue. A
        /// delivery job whose peer gives us a ticket while it waits or runs leaves it then, stamped
        /// with the ticket (`finishDeliveryStampJobsWithTicket`).
        /// Link-request key searches are not LXMF stamps and are not queued here.
        public internal(set) var stampQueue: [StampJob] = []
        /// The one LXMF stamp search running, or nil. See `stampQueue`.
        public internal(set) var runningStampJob: StampJob?
        /// The serial the next `StampJob` gets. A search's effect is cancelled by its serial, and its
        /// result names it, so a result from a job that was stopped is never taken for another's.
        var nextStampJobSerial = 0

        /// First sends to a peer we have no path to and no cost for, by destination, oldest first.
        /// The announce that brings the path also brings the cost, so they wait for it instead of
        /// going out unstamped. See `deliverySend`.
        public internal(set) var waitingForPeerCost: [Data: [WaitingSend]] = [:]

        /// Sends whose wait ran out, handed to the router unstamped with their recipient's cost still
        /// unknown, by destination. Nothing of them has gone out: there is no path. At the first
        /// announce from that destination, if it brings a cost, each copy the router has not yet
        /// sent is taken back and handed over again stamped. See `restampUnsentHandOvers`.
        public internal(set) var unstampedHandOvers: [Data: [WaitingSend]] = [:]

        /// Messages sent with `fallbackToPropagation` whose propagated copy has not started: it is
        /// packed only when the router reports `propagationFallbackDue` (spec Amendment A2). Dropped
        /// at the hand-off and when the message ends any other way.
        public internal(set) var pendingFallbacks: [Data: LXMessage] = [:]

        /// linkID → the resource hash of OUR Resource in flight on that link, learned from the
        /// `resourceStarted` that follows the router starting a copy there (or, failing that, from
        /// the first sender-role `resourceProgress`). A conclusion or
        /// failure naming any other hash on that link is not our copy's: an inbound transfer's, or a
        /// cancelled one landing late.
        public internal(set) var outboundTransfers: [Data: Data] = [:]
        /// The last fraction reported per outbound copy, so `deliveryProgress` /
        /// `propagationProgress` never go backwards — a retry restarts the wire transfer, not the copy.
        public internal(set) var transferProgress: [LXMFRouter.DeliveryKey: Double] = [:]
        /// linkID → the last `inboundTransferProgress` fraction reported for the Resource arriving on it.
        public internal(set) var inboundProgress: [Data: Double] = [:]

        public init(identity: Identity, endpoint: TransportEndpoint.State) {
            self.identity = identity
            self.endpoint = endpoint
            self.router = LXMFRouter.State()
            applyDeliveryLimit()
        }

        /// Convenience: run this node over TCP.
        public init(identity: Identity, endpoint: TCPEndpoint.State) {
            self.init(identity: identity, endpoint: .tcp(endpoint))
        }

        /// Convenience: run this node over BLE.
        public init(identity: Identity, endpoint: BLEEndpoint.State) {
            self.init(identity: identity, endpoint: .ble(endpoint))
        }
    }

    public enum Action: Equatable {
        case endpoint(TransportEndpoint.Action)
        case router(LXMFRouter.Action)
        /// Restore `learnedPeers` from a previous session so that after a cold start we stamp
        /// outbound messages at the costs peers last advertised, instead of sending unstamped to
        /// every peer until each announce is re-heard — which a peer running `enforce_stamps()`
        /// drops. The app sends this on launch, mirroring `.rehydrateDedup` for the router's dedup
        /// sets (library holds state, app persists and replays).
        ///
        /// **Sweeps expired entries in the same pass.** Reference loads `outbound_stamp_costs`
        /// from disk at startup and immediately runs `clean_outbound_stamp_costs`
        /// (LXMRouter.py:276-277, 1272-1285), dropping entries older than
        /// `STAMP_COST_EXPIRY = 45 days` (LXMRouter.py:39). It runs no periodic sweep — the launch
        /// is the sweep. This action is that launch: an entry whose `learnedAt` is more than
        /// `LXMFNode.stampCostExpiry` before the current `\.date` is dropped, not restored. The
        /// comparison keeps an entry exactly one expiry old, matching reference's strict
        /// `time.time() > entry[0] + STAMP_COST_EXPIRY`.
        case rehydrateLearnedPeers([Data: LearnedPeer])
        /// Drop every message whose `sourceHash` equals this lxmf.delivery hash. State only.
        /// Reference `LXMRouter.ignore_destination`.
        case ignoreDestination(Data)
        /// Reverse of `ignoreDestination`. State only. Reference `LXMRouter.unignore_destination`.
        case unignoreDestination(Data)
        /// Replace the whole ignore set. The host sends it on launch next to
        /// `rehydrateLearnedPeers`; an empty set clears everything.
        case rehydrateIgnoredDestinations(Set<Data>)
        /// Turn ticket issuing on or off (`State.issueTickets`, default off). State only.
        case setIssueTickets(Bool)
        /// Restore ticket state from a previous session: `outbound` → `State.outboundTickets`,
        /// `inbound` → `State.inboundTickets`, `lastDeliveries` → `State.lastTicketDeliveries`.
        /// The host sends it on launch next to `rehydrateLearnedPeers`.
        ///
        /// Sweeps in the same pass, as reference `clean_available_tickets` does at startup
        /// (`LXMRouter.py:1498-1512`, cull `expires < cutoff`): an outbound ticket whose expiry is
        /// before now is dropped, and an inbound one whose expiry is more than
        /// `LXMessage.ticketGrace` (5 days) before now. Also dropped: a ticket that is not
        /// `LXMessage.ticketLength` bytes or whose expiry is not finite, and a delivery time that is
        /// not finite or is in the future (it would stop issuing to that peer until the clock caught up).
        ///
        /// A restored row never replaces live state: a live outbound ticket arrived this session, so
        /// it is the newest (reference keeps the newest received); an inbound ticket already held is
        /// not duplicated; a live delivery time at least as recent is kept.
        case rehydrateTickets(outbound: [Data: Ticket], inbound: [Data: [Ticket]], lastDeliveries: [Data: Date])
        case registerDelivery
        /// Update the display name and delivery stamp cost carried in the delivery-destination
        /// app data. **State only — this sends nothing.** Follow it with `.announceDelivery`
        /// when the edit is settled.
        ///
        /// The two are separate on purpose. This action previously broadcast on every interface as
        /// a side effect of the setter, and `Transport` does not pace locally-originated announces
        /// (its per-interface gate applies to RELAYED announces only), so a settings `TextField`
        /// bound straight through to this action would have put one announce on the air per
        /// keystroke. Reference draws the same line: `delivery_destination.display_name = x` is a
        /// plain assignment and `LXMRouter.announce(destination_hash)` is a separate explicit call.
        case setDisplayName(String?, stampCost: Double?)
        /// Announce the delivery destination now, carrying the current `displayName` and
        /// `deliveryStampCost`. Broadcasts on EVERY connected interface with no throttle, so call
        /// it when a change is settled — not on every keystroke of an edit.
        /// Requires `registerDelivery` to have been called first; silently ignored otherwise.
        /// For the interface-up re-announce use `.announceDeliveryOnInterface`.
        ///
        /// Always FULL, never governed. At once, unless a delivery announce of ours already went out
        /// in this wall-clock second: a hub would drop this one (equal hops, emission time not newer)
        /// while the governor recorded it as that hub's last full announce. Then it goes out full on
        /// each connected interface at the start of the next second (≤ 1 s), carrying the content
        /// as it is then; at once still on an interface that already had a full announce of this
        /// same content in this second (a duplicate: nothing is lost if a hub drops it).
        case announceDelivery
        /// Announce the delivery destination on ONE interface: the interface-up re-announce
        /// (2026-10-16 Meshtastic spec, Contract 4), so a node joining a slow link does not
        /// re-broadcast on every other interface too. Same app data and same no-op rule as
        /// `.announceDelivery`; transmits nothing when that interface is not connected.
        ///
        /// **Governed** (see `LXMFNode.fullAnnounceMinInterval`): FULL or QUIET by the governor's
        /// rule, and deferred to the next wall-clock second when a delivery announce of ours already
        /// went out in this one.
        case announceDeliveryOnInterface(InterfaceID)
        /// Announce the delivery destination FULL on ONE interface, whatever the governor would
        /// choose (the interval, the content, the host's consent): for a host announce whose job is
        /// to flood, such as moving peers off a path through a radio that just went down. Like a
        /// probe repair: deferred to the next wall-clock second when a delivery announce of ours
        /// already went out in this one, and recorded as that interface's last full announce.
        /// Transmits nothing when that interface is not connected.
        case announceDeliveryFullOnInterface(InterfaceID)
        /// Allow (`true`) or forbid quiet delivery announces on one interface. Default: forbidden,
        /// so every announce there is full. Allow it only for a hub that binds a client to the
        /// socket a path-response announce arrived on (a reference RNS 1.6 hub; rns-push only when
        /// its `/register` answer advertises `binds_path_responses`). State only.
        case setQuietAnnouncesAllowed(InterfaceID, Bool)
        /// Restore `lastFullAnnounce` and `lastFullAnnounceContent` from what the host saved, so a
        /// relaunch inside `fullAnnounceMinInterval` does not flood again. Send it at launch BEFORE
        /// `.registerDelivery` (whose announce is governed). An interface is restored only with both
        /// a time and a content; a time that is not finite, is in the future, or is
        /// `fullAnnounceMinInterval` or more old is dropped; a live entry at least as recent is kept.
        case rehydrateLastFullAnnounces(at: [InterfaceID: Date], content: [InterfaceID: Data])
        /// Internal: the second a governed announce on this interface was deferred to has come.
        case deferredAnnounceDue(InterfaceID)
        /// Build and send a message. With `State.issueTickets` on it carries a stamp ticket for its
        /// recipient when reference `generate_ticket` would include one (so does `.sendViaPropagation`).
        case send(destinationHash: Data, title: Data, content: Data, method: LXMFRouter.DeliveryMethod)
        case setPropagationNode(destinationHash: Data)
        case sendViaPropagation(destinationHash: Data, title: Data, content: Data)
        /// Send `message` directly. With `fallbackToPropagation`, a copy goes to the propagation node
        /// only if the direct copy stalls (its third attempt) or fails. Its size is not checked
        /// against the node's announced limits, as in reference; a node that refuses the upload is
        /// heard on the wire, and the copy is retried and then fails as reference's does.
        ///
        /// `message` is already hashed and signed, so the node cannot add a stamp ticket to it. To
        /// issue one, build the message with `State.ticketFieldToIssue(destinationHash:now:)` in its
        /// fields; a ticket from our own delivery destination found here is recorded in
        /// `State.inboundTickets` (reported `.ticketIssued` if new) and its delivery is counted.
        case sendMessage(message: LXMessage, fallbackToPropagation: Bool)
        case syncFromPropagationNode
        /// Cancel in-flight propagation stamp work. An explicit `.sendViaPropagation` still stamping is
        /// reported `.delegate(.deliveryFailed(messageHash:))` (once, never handed over), and so is
        /// one still stamping when `.setPropagationNode` names a different node. The same holds for
        /// the pending propagated copies of fallback sends, which fail through the router.
        case cancelPropagationStamps
        /// Cancel any in-flight delivery-stamp searches. Call when the app backgrounds, the user
        /// abandons a send, or the destination is no longer reachable. Mirrors `cancelPropagationStamps`
        /// for delivery-stamp searches, running or queued (`State.stampQueue`).
        ///
        /// **Every message still searching is FAILED, not sent unstamped.** One
        /// `.delegate(.deliveryFailed(messageHash:))` is emitted per entry in
        /// `State.inFlightDeliveryStamps` — the app must treat those messages as not sent — unless
        /// the message's propagated copy is still out (its outcome is the message's) or a copy
        /// already succeeded (no second terminal). Reference
        /// does the same (`process_deferred_stamps` → `failed_callback`, LXMRouter.py:2620-2625,
        /// LXMF 1.1.0). The alternative — sending unstamped — is not available: the cancellation that
        /// ends the search also suppresses every action the search's effect could still emit, so
        /// "send it unstamped instead" cannot be implemented from inside that effect at all.
        case cancelDeliveryStamps
        /// Cancel one outbound message, wherever it is: in its delivery or propagation stamp search,
        /// queued, retrying, or mid-transfer (its Resource is cancelled on the wire). Reports
        /// `.delegate(.deliveryCancelled)` once; nothing else is reported for it afterwards. That
        /// includes an explicit `.sendViaPropagation` still stamping: its stamp work is stopped.
        /// Reference `LXMRouter.cancel_outbound` (LXMRouter.py:1719-1744).
        case cancelOutbound(messageHash: Data)
        /// Internal: a path-request interval has passed for sends in `waitingForPeerCost`.
        case peerCostWaitElapsed(destinationHash: Data, requestsLeft: Int)
        /// Hold (`true`) outbound retries for any period in which nothing can carry a message, and
        /// release them (`false`) when something can. ReTiCAMsgr holds whenever no interface is
        /// connected, from launch, and releases when one connects. While held nothing is sent and no
        /// attempt is counted, so no message fails or falls back; held time counts toward every
        /// wait, and the release resumes each copy from where it stood: one that came due while held
        /// goes at once (counted when it, or a link request for it, goes on the wire), any other at
        /// its original time. So holds and releases with no time passing spend no attempt, and a
        /// suspension longer than a retry wait costs one. A Resource transfer the closure kills keeps
        /// its attempt, unless it started while held. Packing a propagated copy goes on regardless.
        /// Spec Amendment A3; see `LXMFRouter.State.held` and `LXMFRouter.Action.setHold`.
        ///
        /// Either order works: hold before or after closing the sockets, the same rule counts attempts.
        /// Closed first, the router re-requests the link at once (counting only copies already due);
        /// held first, it requests it at the release. ReTiCAMsgr holds after.
        ///
        /// While held every send stays "sending": nothing fails and nothing falls back to the
        /// propagation node, so release as soon as anything can carry a message.
        case holdOutbound(Bool)
        /// Internal: the running stamp search `serial` ended. `outcome` is nil when it returned no
        /// stamp without being cancelled (a cancelled search sends nothing: TCA drops sends from a
        /// cancelled effect). See `State.stampQueue`.
        case stampSearchEnded(serial: Int, outcome: StampSearchOutcome?)
        /// Internal: `announceProbeDelay` has passed since our delivery announce on this interface;
        /// ask the hub there for a path to ourselves. See `AnnounceProbe`.
        case announceProbeDue(InterfaceID)
        /// Internal: `announceEchoWindow` has passed since the probe on this interface went out. See
        /// `AnnounceProbe`.
        case announceEchoWindowElapsed(InterfaceID)
        /// Internal: `quietRefreshInterval` more of connection on this probed interface. See
        /// `AnnounceProbe`.
        case quietRefreshDue(InterfaceID)
        case delegate(Delegate)

        /// **Terminal outcomes of an outbound message**: `deliveryConfirmed`, `propagationAccepted`,
        /// `deliveryFailed`, `deliveryRejected`, `deliveryCancelled`.
        ///  • Every message sent gets at least one.
        ///  • It may get two: `deliveryConfirmed` AND `propagationAccepted`, in either order, when
        ///    both its copies succeed (a fallback copy already handed to the node goes on after the
        ///    delivery copy is confirmed).
        ///  • A failure (`deliveryFailed`, `deliveryRejected`) or `deliveryCancelled` never follows
        ///    a success.
        /// So consumers must handle terminals idempotently: a second success changes nothing.
        @CasePathable
        public enum Delegate: Equatable {
            /// Working-set destinations a load has just answered for: every requested hash, plus any other
            /// record applied whose hash is in the working set. Sent after the rows are in state.
            case destinationsLoaded(Set<Data>)
            /// `method` is how the message arrived: a single packet, a link, or a propagation node
            /// download. With duplicates the first arrival wins (the router's dedup is unchanged).
            case messageReceived(message: LXMessage, signatureValidated: Bool, method: LXMFRouter.DeliveryMethod)
            case deliveryFailed(messageHash: Data)
            case deliveryConfirmed(messageHash: Data)
            case propagationAccepted(messageHash: Data)
            /// Every copy is over, none succeeded, and the last one's transfer was refused by its peer.
            case deliveryRejected(messageHash: Data)
            /// The app cancelled the message (`.cancelOutbound`).
            case deliveryCancelled(messageHash: Data)
            /// The delivery copy's progress on the reference scale: 0.05 when its link is up and the
            /// transfer is about to start, 0.10 when it starts, `0.10 + 0.90 × done` during (at most
            /// 0.99 — the last part served is not yet a confirmation), 1.0 when confirmed
            /// (LXMRouter.py:2788-2790, LXMessage.py:623-624). Never decreases.
            case deliveryProgress(messageHash: Data, fraction: Double)
            /// The same for the copy sent to the propagation node; 1.0 when it is accepted.
            case propagationProgress(messageHash: Data, fraction: Double)
            /// A Resource arriving on `linkID`, 0…1, before any message can be unpacked from it.
            /// `sourceHash` is the far end of the link when WE opened it; nil when a peer linked to our
            /// own destination, because LXMF senders do not identify on delivery links.
            case inboundTransferProgress(sourceHash: Data?, linkID: Data, fraction: Double)
            /// The propagated copy was not attempted. `LXMFNode` no longer reports this for its own
            /// sends: the size check behind `.tooLargeForNode` was removed because reference has no
            /// sender-side check (LXMessage.py:433-451). Kept for hosts that switch over the reason;
            /// only a host sending `.router(.propagatedCopyRefused)` itself produces it now.
            @available(*, deprecated, message: "never sent since IS-11: LXMFNode no longer refuses a propagated copy for size (reference LXMessage.py:433-451)")
            case propagationRefused(messageHash: Data, reason: LXMFRouter.RefusalReason)
            /// A send is being prepared before the router has it, in the phase named. Reported once per
            /// transition, and only for sends that need preparing: one that goes straight to the router
            /// reports nothing. `.handedOver` follows a `.waitingForPeer`, `.queued` or `.stamping` report
            /// when the message reaches the router. A send queued behind another stamp search reports
            /// `.queued`, then `.stamping` when its own search starts. A re-stamp of a copy taken back after hand-over reports
            /// `.stamping` again, then `.handedOver` again. A message that ends or is cancelled while
            /// preparing reports its terminal outcome and no `.handedOver`.
            case deliveryPreparing(messageHash: Data, phase: PreparingPhase)
            /// A peer gave us a ticket, now in `State.outboundTickets[destinationHash]` (the peer's
            /// `lxmf.delivery` hash). Reported when the stored entry changes, so the host can persist it.
            case ticketReceived(destinationHash: Data, ticket: LXMFNode.Ticket)
            /// We minted a ticket for the peer `destinationHash` and put it in an outbound message;
            /// it is now in `State.inboundTickets[destinationHash]`. Persist it: without it, after a
            /// relaunch that peer's ticket stamps no longer validate. Not reported when a ticket
            /// already held is reused. It can repeat a ticket reported in an earlier session: a
            /// message carrying it, resent before `.rehydrateTickets` restores `inboundTickets`, is
            /// reported again. Hosts should upsert by the ticket bytes.
            case ticketIssued(destinationHash: Data, ticket: LXMFNode.Ticket)
            /// A message carrying a ticket we issued to `destinationHash` was confirmed delivered at
            /// `at`, now in `State.lastTicketDeliveries`. Persist it.
            case ticketDelivered(destinationHash: Data, at: Date)
            /// The propagation node sync changed state (`LXMFRouter.State.propagationTransferState`,
            /// reference's `PR_*` scale) or its last result. Reported once per change.
            case propagationTransferStateChanged(LXMFRouter.PropagationTransferState, lastResult: Int?)
        }
    }

    /// A sync response that is not a list, as a `SyncError`: the two PN error codes by value,
    /// anything else `.invalid`. 0xF1 here is the WIRE code `ERROR_NO_ACCESS`, not `PR_LINK_FAILED`.
    static func classifySyncError(_ value: MsgPackValue?) -> LXMFRouter.SyncError {
        switch value {
        case .uint(LXMFPropagation.errorNoIdentity)?: return .noIdentity
        case .uint(LXMFPropagation.errorNoAccess)?: return .noAccess
        default: return .invalid
        }
    }

    /// The signal in a PN's link packet on our outbound propagation link, read as reference
    /// `propagation_transfer_signalling_packet` does (LXMRouter.py:3035-3040): the first element of a
    /// msgpack list. `umsgpack.unpackb` ignores trailing bytes, and the `==` against the error code
    /// also holds for an integral float, so both count. Anything else (not a list, an empty one, a
    /// non-numeric first element, garbage) is no signal.
    static func propagationSignal(_ data: Data) -> UInt64? {
        guard case let .array(items)? = MsgPack.decodeLeadingValue(data), let first = items.first else { return nil }
        let value: Double
        switch first {
        case let .uint(u): return u
        case let .double(d): value = d
        case let .float(f): value = Double(f)
        default: return nil
        }
        guard value >= 0, value < 0x1p64, value.rounded() == value else { return nil }
        return UInt64(value)
    }

    /// An outstanding receipt of a direct message sent as one link packet (`State.directPacketReceipts`).
    struct DirectPacketReceipt: Equatable, Sendable {
        var messageHash: Data
        /// The link the latest send went out on.
        var linkID: Data
        /// The latest send (`State.directSendGeneration` when it went out).
        var generation: UInt64 = 0
        /// Every send of the message whose receipt is still out, by generation, with the link it went
        /// out on: the lost proof of any of them tears that link down (IS-32). At most one per send
        /// the router makes (`LXMFDelivery.maxAttempts`).
        var sends: [UInt64: Data] = [:]
    }

    /// Marks a link receipt token as a direct message's. The propagated copy's token is the bare
    /// 32-byte message hash, so a token with this suffix can never be taken for one.
    static let directReceiptTokenSuffix = Data("direct".utf8)

    /// `messageHash`'s key in `State.directPacketReceipts`: one per message, so a resend replaces
    /// the entry, and the first proof of any of its sends confirms it.
    static func directReceiptToken(_ messageHash: Data) -> Data { messageHash + directReceiptTokenSuffix }

    /// The token one send of `messageHash`'s direct link packet carries: the message's key and the
    /// send's generation. Each send has its own link receipt (reference: one `PacketReceipt` per
    /// `LXMessage.send`), so a resend's token differs from the send before it.
    static func directReceiptToken(_ messageHash: Data, generation: UInt64) -> Data {
        var g = generation.bigEndian
        return directReceiptToken(messageHash) + Data(bytes: &g, count: 8)
    }

    static func isDirectReceiptToken(_ token: Data) -> Bool {
        let key = 32 + directReceiptTokenSuffix.count
        return token.count == key + 8 && token.prefix(key).suffix(directReceiptTokenSuffix.count) == directReceiptTokenSuffix
    }

    /// A direct send token's message key and generation.
    static func directReceiptParts(_ token: Data) -> (key: Data, generation: UInt64) {
        let key = Data(token.prefix(32 + directReceiptTokenSuffix.count))
        let generation = token.suffix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        return (key, generation)
    }

    /// A sync answered with `error` on `linkID`: tell the router (which sets the state only if
    /// `linkID` is its current PN link), then tear down THAT link, the one the answer came on.
    static func endSync(_ error: LXMFRouter.SyncError, linkID: Data) -> Effect<Action> {
        .concatenate(.send(.router(.syncError(error, linkID: linkID))),
                     .send(.endpoint(.closeLink(linkID: linkID))))
    }

    /// Where a send stands before the router has it. See `Action.Delegate.deliveryPreparing`.
    public enum PreparingPhase: Equatable, Sendable {
        /// A first send to a peer we have no path and no stamp cost for, waiting for its announce.
        case waitingForPeer
        /// Its stamp search waits behind another message's: one LXMF stamp search runs at a time,
        /// oldest first (`State.stampQueue`).
        case queued
        /// A stamp search is running (the delivery stamp, or the work for an explicit propagated send).
        /// An explicit propagated send to a peer that gave us a ticket still reports it: the ticket
        /// replaces only the delivery stamp, and the propagation stamp is still searched.
        /// A delivery send whose peer's ticket arrives during its search goes from here (or from
        /// `.queued`) straight to `.handedOver`, stamped with the ticket.
        case stamping
        /// The message reached the router.
        case handedOver
    }

    /// The default of `State.deliveryTransferLimitKB`: reference `LXMRouter.DELIVERY_LIMIT`, 1000 KB
    /// (LXMF 1.3.0 LXMRouter.py:174, `delivery_per_transfer_limit`).
    public static let deliveryTransferLimitKB: UInt64 = 1000

    /// `kb × 1000` as a byte count, `Int.max` when the product does not fit.
    static func bytes(kilobytes kb: UInt64) -> Int {
        let (product, overflow) = kb.multipliedReportingOverflow(by: 1000)
        return overflow || product > UInt64(Int.max) ? Int.max : Int(product)
    }

    /// Highest delivery stamp cost we will do proof-of-work for when a peer advertises one in its
    /// `lxmf.delivery` announce app-data.
    ///
    /// **This is a deliberate divergence from reference — reference has no such cap.**
    /// `LXMRouter.handle_outbound` (LXMRouter.py:1752-1757, LXMF 1.1.0) copies the peer's announced
    /// cost onto the message verbatim (`outbound_stamp_costs[destination_hash][1]`, populated at
    /// LXMRouter.py:1027-1029) — it does **not** itself generate anything. The search is reached
    /// later, via `pack()` → `LXMessage.get_stamp`, whose only gate is `stamp_cost == None`
    /// (LXMessage.py:307) before it calls `LXStamper.generate_stamp` (LXMessage.py:320).
    /// Reference survives a hostile value by making that search *cancellable*
    /// (`LXStamper.cancel_work`), not by bounding it — so an uncancelled reference client burns a
    /// core just as we would. We implement cancellation *and* this cap, because an unkillable core
    /// burn triggered by an unauthenticated announce is not acceptable on a mobile client even for
    /// the seconds before a user notices and cancels.
    ///
    /// **Why 20 — and what it costs us.** Workblock sizes are `expandRounds × 256` bytes:
    /// delivery uses 3000 rounds (768 000 B), propagation 1000 (256 000 B), peering 25 (6 400 B).
    /// `LXStamper.search` re-hashes the **whole** workblock every attempt, so expected work at
    /// cost C is ~2^C × workblock.
    ///
    /// Deriving against the largest worst case reference itself sanctions — `MAX_PEERING_COST = 26`
    /// (LXMRouter.py:51), i.e. ~2^26 × 6 400 B — equal work at the delivery workblock is
    /// 26 − log₂(768000/6400) = 26 − log₂(120) ≈ **19.1**. This is the method used for
    /// `LXMFPropagation.maxPropagationStampCost`, applied with the delivery:peering ratio (120)
    /// rather than the delivery:propagation ratio.
    ///
    /// We round **up** to 20 rather than down to 19, and that is a real (small) cost, not a free
    /// choice: delivery@20 is ~1.9× reference's sanctioned peering@26 worst case, and ~3× the work
    /// of propagation@20 — the two ceilings share the number 20 but *not* the workblock, so this is
    /// equal-numbered, not equal-work. It buys a single ceiling constant across the codebase, and
    /// stays the same order of magnitude. **Measured** (arm64 Mac, this repo's `LXStamper`):
    /// 768 000-byte workblock, ~2 200 search rounds/s → cost 20 ≈ **8 minutes** expected, cost 21
    /// ≈ 16 minutes. On a phone, materially longer.
    ///
    /// **The trade this ceiling makes is real, and it is not "we only refuse absurd values".**
    /// Reference sets **no default delivery stamp cost** (`register_delivery_identity(...,
    /// stamp_cost = None)`, LXMRouter.py:348) and `set_inbound_stamp_cost` accepts **any int or float
    /// in 1..<100** (LXMF 1.3.0 LXMRouter.py:444-462; 1…254 in 1.1.0). So a perfectly conforming peer
    /// may demand anything above 20 and below 100, and we
    /// refuse to stamp for every one of them — those peers, if they `enforce_stamps()`, will drop
    /// our messages. We are choosing bounded CPU over deliverability to that (unbounded-cost) tail.
    /// An earlier version of this comment cited `PROPAGATION_COST + PROPAGATION_COST_FLEX = 19` as
    /// evidence that nothing legitimate exceeds 20; that is a propagation-side constant with no
    /// bearing on delivery costs, and it told the reader the opposite of the truth.
    ///
    /// Refusal, not clamping: a stamp generated below the peer's advertised cost is one that peer
    /// will drop — a silent failure after all that work. Refusing is clean.
    ///
    /// A Double since peer costs are fractional (LXMF 1.3.0); still 20, and a cost of 20.5 is refused.
    public static let maxDeliveryStampCost: Double = 20

    /// Age at which a `learnedPeers` entry is swept. Matches reference's
    /// `STAMP_COST_EXPIRY = 45 * 24 * 60 * 60` (LXMRouter.py:39, LXMF 1.1.0).
    ///
    /// The sweep runs when `.rehydrateLearnedPeers` restores the table at launch — reference
    /// sweeps `outbound_stamp_costs` once per startup, immediately after loading it from disk
    /// (LXMRouter.py:276-277), and runs no periodic timer. On iOS the launch is the routine path,
    /// so a launch-time sweep fires routinely; entries learned live during a session are swept at
    /// the next one.
    public static let stampCostExpiry: TimeInterval = 45 * 24 * 60 * 60

    /// Progress when a copy's link is active and its transfer is about to start (LXMRouter.py:2788-2790).
    public static let linkActiveProgress = 0.05
    /// Progress when a copy's transfer starts (reference: once the Resource exists).
    public static let transferStartProgress = 0.10

    /// A Resource's overall done fraction: finished segments plus this segment's share.
    public static func transferFraction(bytesDone: Int, bytesTotal: Int, segment: Int, segments: Int) -> Double {
        guard bytesTotal > 0, segments > 0 else { return 0 }
        let within = min(max(Double(bytesDone) / Double(bytesTotal), 0), 1)
        let index = min(max(segment, 1), segments)
        return (Double(index - 1) + within) / Double(segments)
    }

    /// An outbound copy's progress during its transfer: `0.10 + 0.90 × transfer progress`
    /// (reference `LXMessage.__update_transfer_progress`, LXMessage.py:623-624).
    /// Capped at `maxTransferProgress`: the last part served is not a confirmation, so only the
    /// confirmation itself reports 1.0 — otherwise a retry after a fully-sent transfer would sit at 100%.
    public static func outboundFraction(bytesDone: Int, bytesTotal: Int, segment: Int, segments: Int) -> Double {
        min(transferStartProgress + (1 - transferStartProgress)
                * transferFraction(bytesDone: bytesDone, bytesTotal: bytesTotal, segment: segment, segments: segments),
            maxTransferProgress)
    }
    /// The highest progress a transfer reports before its copy is confirmed.
    public static let maxTransferProgress = 0.99

    /// One LXMF stamp job in `State.stampQueue`: a message's delivery stamp, or — for a propagated
    /// copy — its delivery stamp (when one is still needed) then its propagation stamp, as one job, as
    /// reference does both for one message before anything for the next (LXMRouter.py:2979-3029).
    public struct StampJob: Equatable, Sendable {
        public enum Work: Equatable, Sendable {
            /// The delivery stamp at `cost`; the stamped message goes to the router with `method`.
            case delivery(method: LXMFRouter.DeliveryMethod, cost: Double)
            /// A propagated copy: the delivery stamp at `deliveryCost` (none when nil), then packed for
            /// the propagation node with a stamp at the node's cost as read when the job STARTS
            /// (reference reads `get_outbound_propagation_cost` in `process_deferred_stamps`,
            /// LXMRouter.py:3003). `explicit`: a `.sendViaPropagation`, which reports phases;
            /// otherwise a fallback copy, which does not.
            case propagated(explicit: Bool, deliveryCost: Double?, recipient: Identity, timestamp: Double)
        }
        public let serial: Int
        public let message: LXMessage
        public let work: Work

        var isDelivery: Bool { if case .delivery = work { return true } else { return false } }
        /// Delivery jobs and explicit propagated sends report `deliveryPreparing`; fallback copies do not.
        var reportsPhases: Bool {
            if case .propagated(explicit: false, _, _, _) = work { return false }
            return true
        }
    }

    /// What a stamp search that was not cancelled produced. See `Action.stampSearchEnded`.
    public enum StampSearchOutcome: Equatable, Sendable {
        /// The message with its delivery stamp.
        case delivery(LXMessage)
        /// The message (with its delivery stamp, if it needed one) and its packed propagated copy.
        case propagated(LXMessage, propagationPacked: Data)
    }

    /// Cancellation identities.
    ///
    /// `stampSearch(serial)` is the running stamp job's search (`State.runningStampJob`): every
    /// cancel that stops a running job cancels it by its serial, so exactly that search stops.
    /// Reference's `LXStamper.cancel_work` is keyed per message (LXStamper.py:146).
    enum CancelID: Hashable {
        case stampSearch(Int)
        case peerCostWait(Data)
        /// The one timer of an interface's `AnnounceProbe`: the wait before the probe, or the window
        /// after it.
        case announceProbe(InterfaceID)
        /// The wait of a governed announce deferred to the next second (`State.deferredAnnounces`).
        case deferredAnnounce(InterfaceID)
        /// The repeating `quietRefreshInterval` timer of a probed interface (`AnnounceProbe`).
        case quietRefresh(InterfaceID)
    }

    /// The kind of a governed announce waiting out the second (`State.deferredAnnounces`), in the
    /// order a joining request upgrades it.
    enum DeferredAnnounce: Int, Comparable, Sendable {
        /// `quietRefreshInterval`'s announce: quiet.
        case quietRefresh
        /// By the governor's rule.
        case governed
        /// Full: a probe repair or an explicit full announce.
        case full

        static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    }

    /// The announce governor: whether an UNPROMPTED delivery announce on one interface is FULL
    /// (an ordinary announce, which hubs flood network-wide) or QUIET (the same signed announce
    /// with context PATH_RESPONSE, which only the hub on that interface uses: it re-points its path
    /// at the socket it arrived on, and does not pass it on). A phone that reconnects often thus
    /// floods at most one announce per interface per `fullAnnounceMinInterval`, while its hub
    /// always knows which socket it is on.
    ///
    /// Unprompted: the registration announce, `.announceDeliveryOnInterface` (the host's reconnect
    /// announce) and the probe's repair. `.announceDelivery` (the host's explicit announce: a tap,
    /// a name change, the ten-hour ticker) is always full, on every interface, and
    /// `.announceDeliveryFullOnInterface` always full on its one. The rule, per interface:
    ///  0. FULL unless the host allowed quiet announces there (`.setQuietAnnouncesAllowed`).
    ///  1. FULL when no full announce went out there (in this process, or restored by
    ///     `.rehydrateLastFullAnnounces`), when the last one is `fullAnnounceMinInterval` or more
    ///     old (or dated in the future), when the content (`announceContentDigest`) changed since
    ///     it, or when ratchets are on and the ring is empty (a quiet announce would carry no
    ///     ratchet: it never rotates).
    ///  2. Otherwise QUIET.
    ///  3. A probe repair is always FULL (the hub does not know us), and counts as that
    ///     interface's last full announce, as every full announce does.
    /// Keyed by `InterfaceID`. A TCP slot keeps its id across reconnects, and ReTiCAMsgr names a
    /// slot `tcp:<host>:<port>` (`NodeEntry.interfaceID`), so a node re-pointed at another host is
    /// a new interface and gets a full announce.
    ///
    /// Same second: an announce's emission time has one-second resolution, and a hub drops one not
    /// newer than the one it holds (ReTiCA `Transport.shouldReplace`; RNS 1.6 likewise). A delivery
    /// announce asked for in a second in which one of ours already went out waits for the next:
    /// governed, full-on-one-interface and explicit alike.
    public static let fullAnnounceMinInterval: Duration = .seconds(30 * 60)

    /// The content of our delivery announce that peers act on: its app data (display name, stamp
    /// cost) and the ratchet public key it carries, hashed. Nil before `registerDelivery`.
    public static func announceContentDigest(_ state: State) -> Data? {
        guard let hash = state.deliveryDestinationHash else { return nil }
        let ratchet = state.endpoint.transport.ownRatchets[hash]
        var bytes = LXMFAnnounceData.pack(displayName: state.displayName, stampCost: state.deliveryStampCost,
                                          ratchet: ratchet != nil)
        if let key = ratchet?.ring.first.flatMap({ Identity.ratchetPublicKey(privateKey: $0) }) {
            bytes.append(0x01)
            bytes.append(key)
        } else {
            bytes.append(0x00)
        }
        return Crypto.fullHash(bytes)
    }

    /// Whether the governor sends an unprompted delivery announce on `id` QUIET now (rules 0-2).
    static func announcesQuietly(_ state: State, on id: InterfaceID, now: Date) -> Bool {
        guard state.quietAnnouncesAllowed.contains(id),
              let hash = state.deliveryDestinationHash,
              let last = state.lastFullAnnounce[id],
              let content = state.lastFullAnnounceContent[id] else { return false }
        if let own = state.endpoint.transport.ownRatchets[hash], own.ring.isEmpty { return false }
        let age = now.timeIntervalSince(last)
        guard age >= 0, age < Double(fullAnnounceMinInterval.components.seconds) else { return false }
        return content == announceContentDigest(state)
    }

    /// Verify, then repair: whether the hub on one outbound TCP client interface heard our delivery
    /// announce.
    ///
    /// Reference `rnsd` accepts a connection and then drops every packet until its transport identity
    /// has loaded, up to about a minute. An announce that falls in that window is lost, and the hub,
    /// not knowing us, neither routes to us nor passes on what we send to destinations it must route
    /// back. Hubs rate-limit announces, so announcing again blindly is wrong. Instead,
    /// `announceProbeDelay` after the delivery announce goes out on the interface (at registration,
    /// at connect when already registered, or a host announce there), we ask the hub for a path to
    /// our own delivery destination on that interface only. A hub that holds one answers with the
    /// announce it cached (RNS 1.6 Transport.py:3809-3871), within about 2 s (`PATH_REQUEST_GRACE`
    /// 0.4 s plus its 1 s announce-table pass, :179, :337, :908); Transport reports it as
    /// `ownAnnounceEchoed`, and the probe goes to its steady state: it asks again every
    /// `steadyProbeInterval` (30 minutes) for as long as the interface stays connected. A hub that
    /// holds none sends nothing (:3962-3963). No answer within `announceEchoWindow`: announce again on that interface
    /// (a repair) and probe once more `announceProbeDelay` later; after the second unanswered probe
    /// the probe goes on asking at a backoff (`probeBackoff`: 5, 10, 20 minutes after each unanswered
    /// one, then every 30 minutes) for as long as the interface stays connected, so a hub that is
    /// deaf for minutes after a restart (past both early repairs) is still repaired without a
    /// reconnect. Repairs: the early ones (the first `maxRepairAnnounces` (2) of a connection,
    /// budgeted to 2 per 30 minutes per interface, `State.earlyRepairsAt`); after them, by the later
    /// rule (ruling R52), one per unanswered probe on ANY hub, answered before or not, at most one
    /// per `minRepairInterval` (5 minutes), until `maxUnansweredLaterRepairs` (2) later repairs in a
    /// row have drawn no answer (`State.unansweredLaterRepairs`, per interface id, across
    /// reconnects); an answer re-arms them. A hub that never answers path requests (one that is not
    /// a transport node), or that answered once and then stopped, is thus not announced to every 30
    /// minutes, while one that restarted before it ever answered and stayed deaf past both early
    /// repairs still gets a later repair. An answer at any point returns the probe to its steady
    /// state.
    ///
    /// Why it never stops: a reference RNS 1.6 transport hub forgets a path nothing was routed
    /// along `UNUSED_PATH_LINGER` (1 h 45 min, Transport.py:228, :451-454) after it stored the
    /// announce (cull :1145; the "used" mark is set only by routing a packet, :1618, :2387, :2440,
    /// :3641, not by answering a path request, :3809-3871). A connected node nobody writes to is
    /// thus forgotten between its host's announces. The steady probe finds the hub silent and
    /// repairs: without quiet consent it is timed just after the cull of our last full announce
    /// there (`cullProbeDelay`), so the hub is without us for about 75 s. Where the host allows quiet announces on the interface
    /// (`.setQuietAnnouncesAllowed`), the cull is prevented instead: every `quietRefreshInterval`
    /// (90 minutes) of connection one QUIET announce goes out there, which the hub adopts as a
    /// fresh path (a newer emission, :2517-2521, rewrites the entry with a new timestamp, :2726;
    /// PATH_RESPONSE is exempt from the announce rate limit that could leave it alone, :2584), so
    /// the entry never reaches 1 h 45 min. Never a periodic FULL announce for this.
    ///
    /// What an echo proves: the hub holds a path to us through an interface it still considers
    /// attached, not that the path is through THIS connection. That is enough in practice because
    /// reference drops a path whose interface is gone, at load (RNS 1.6 Transport.py:555-582) and
    /// on its table cull every 5 s (:1141-1144, interval :345), and an accepted TCP socket to a
    /// vanished client is killed by keepalive in about 30 s (TCPInterface.py:84-87, set at 144-147),
    /// all well before the 75 s probe. A hub without those keepalives (Windows) or behind a TCP
    /// proxy that keeps its side open could echo from a stale path, and the repair would not happen.
    ///
    /// An echo that arrives before the probe is due (an answer to someone else's request cannot
    /// reach us; a hub answers on the asking interface only, so in practice this is a late answer to
    /// an earlier probe) is treated the same way: it is the same evidence.
    ///
    /// Bounds, per connection, without host action: ONE probe timer per probed interface (the wait
    /// before a probe or the window after it, `CancelID.announceProbe`) and one quiet-refresh timer
    /// (`CancelID.quietRefresh`), both cancelled on disconnect, stop and deregistration. Path
    /// requests: at most one per `announceProbeDelay` early on, then at least `probeBackoff[0]`
    /// (5 minutes) apart, and one per 30 minutes in the steady state (plus, without quiet consent,
    /// one timed at `cullProbeDelay` after each full announce). Repair announces: at most
    /// `maxRepairsPerWindow` (4) of any kind in any 30 minutes per interface (ruling R57); within
    /// that, early ones at most 2 per connection and 2 per 30 minutes per interface; later ones at
    /// most one per `minRepairInterval` and at most `maxUnansweredLaterRepairs` (2) per interface
    /// since its hub last answered. A hub that never answers gets, in the life of the process, 2
    /// later repairs plus the budgeted early ones. Quiet
    /// announces from the refresh: one per `quietRefreshInterval`, only where the host allows them.
    /// The next `interfaceConnected` for the interface starts a
    /// fresh probe whether or not an `interfaceDisconnected` came before it (a `.connect` on an
    /// online TCP slot redials without one). A connect sends nothing itself: it only restarts the
    /// wait. A host announce on the interface restarts the wait (the probe checks the latest
    /// announce) and never resets the counts.
    public struct AnnounceProbe: Equatable, Sendable {
        public enum Phase: Equatable, Sendable {
            /// Waiting before asking: `announceProbeDelay` after an announce, the backoff after an
            /// unanswered probe, or `steadyProbeInterval` after an answer.
            case waiting
            /// Asked; waiting `announceEchoWindow` for the answer.
            case awaitingEcho
        }
        public internal(set) var phase: Phase
        /// Repair announces sent on this connection.
        public internal(set) var repairs: Int
        /// Probes on this connection that went unanswered (since it came up, or since the hub last
        /// answered): picks the next wait (`nextProbeDelay`).
        public internal(set) var silentProbes: Int = 0
        /// Whether the hub answered a probe on this connection.
        public internal(set) var echoed: Bool = false
        /// When the last repair announce on this connection went out (`minRepairInterval`).
        public internal(set) var lastRepairAt: Date? = nil
        /// When the probe's timer fires next (`transportDate`), nil when none runs.
        public internal(set) var dueAt: Date? = nil
        /// When the last FULL delivery announce went out on this interface during this connection
        /// (`cullProbeDelay`).
        public internal(set) var lastFullAt: Date? = nil

        public init(phase: Phase, repairs: Int, silentProbes: Int = 0, echoed: Bool = false,
                    lastRepairAt: Date? = nil, dueAt: Date? = nil, lastFullAt: Date? = nil) {
            self.phase = phase
            self.repairs = repairs
            self.silentProbes = silentProbes
            self.echoed = echoed
            self.lastRepairAt = lastRepairAt
            self.dueAt = dueAt
            self.lastFullAt = lastFullAt
        }
    }

    /// How long after a delivery announce goes out on an interface the hub there is asked whether it
    /// heard it: past rnsd's deaf first minute after a connect, with room.
    static let announceProbeDelay: Duration = .seconds(75)
    /// How long the hub has to answer. Reference's own path request timeout (`PATH_REQUEST_TIMEOUT`,
    /// RNS 1.6 Transport.py:177); a hub answers in about 2 s (see `AnnounceProbe`).
    static let announceEchoWindow: Duration = .seconds(15)
    /// The repairs of an interface still inside `fullAnnounceMinInterval` (30 minutes). One dated
    /// in the future (the clock stepped back) is taken as made now: it still counts, for at most
    /// one more window, instead of blocking the budget for as long as the step (review M3).
    static func recentRepairs(_ dates: [Date]?, now: Date) -> [Date] {
        let window = seconds(fullAnnounceMinInterval)
        return (dates ?? []).map { min($0, now) }.filter { now.timeIntervalSince($0) < window }
    }
    /// Probe repairs of any phase, early or later, in any 30 minutes per interface across reconnects
    /// (ruling R57), for the delivery probe and the node probe alike. Inside it, early repairs keep
    /// their own 2. This bounds a hub that answers on some connections and not others, whose echoes
    /// re-arm the later repairs (review M2: 7 full announces in 30 minutes, sustained, before).
    static let maxRepairsPerWindow = 4

    /// Whether a link search that ended with nothing sent, after `age` seconds, keeps the
    /// establishment attempt the router counted for it: the ages of a destination's unsent searches
    /// add up (`carried`), and each full `LXMFDelivery.retryWaitSeconds` of them keeps one attempt;
    /// the rest are refunded. Returns the time carried to the next one (at most one wait).
    static func chargeUnsentLinkSearch(carried: TimeInterval, age: TimeInterval) -> (counts: Bool, carried: TimeInterval) {
        let total = max(0, carried) + max(0, age)
        let wait = TimeInterval(LXMFDelivery.retryWaitSeconds)
        return total >= wait ? (true, min(total - wait, wait)) : (false, total)
    }

    static func seconds(_ d: Duration) -> TimeInterval {
        Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }

    /// Early repair announces per connection (also at most this many per 30 minutes per interface,
    /// `State.earlyRepairsAt`); beyond them, the later rule (`maxUnansweredLaterRepairs`).
    static let maxRepairAnnounces = 2
    /// The waits after an unanswered probe, once the connection's early checks (each repair checked
    /// `announceProbeDelay` after it, the first two) are spent: the n-th later unanswered probe
    /// waits `probeBackoff[min(n, last)]`, so 5, 10, 20, then 30 minutes for as long as the
    /// interface stays connected. Counted from the end of the unanswered probe's window.
    static let probeBackoff: [Duration] = [.seconds(5 * 60), .seconds(10 * 60), .seconds(20 * 60), .seconds(30 * 60)]
    /// Repairs beyond the first `maxRepairAnnounces` of a connection are at least this far apart.
    static let minRepairInterval: TimeInterval = 5 * 60
    /// Later-phase repairs (beyond the early ones) that may go unanswered in a row on an interface,
    /// counted per interface id across reconnects; then none until the hub answers again. On any
    /// hub, answered before or not (ruling R52): a hub that restarted before it ever answered and
    /// stayed deaf past both early repairs still gets one. A hub that never answers, or answered
    /// once and then stopped while it still routes (reconfigured as non-transport; one dropping
    /// unstamped requests), would otherwise get a full, flooded announce every 30 minutes for ever:
    /// two unanswered later repairs show that silence there is no evidence the hub lost us.
    /// Shared with the propagation node's probe (`LXMFServiceNode.NodeProbe`).
    static let maxUnansweredLaterRepairs = 2
    /// Reference RNS 1.6 `UNUSED_PATH_LINGER` on a transport instance (Transport.py:228, :451-454):
    /// a hub forgets an unused path this long after the announce it adopted for it (cull :1145).
    static let hubUnusedPathLinger: TimeInterval = 60 * 60 * 1.75
    /// Where quiet announces are not allowed (so nothing refreshes the hub's entry between full
    /// announces), the probe after an answer goes no later than this long after the last full
    /// announce on the interface: just after the hub's cull can first have fired (its cull pass runs
    /// every 5 s, Transport.py:345), so a culled path is repaired about 75 s after the cull, not up
    /// to 30 minutes later.
    static let cullProbeDelay: TimeInterval = hubUnusedPathLinger + 60

    /// The probe's steady state, after the hub answered: ask again this long after the answer.
    static let steadyProbeInterval: Duration = .seconds(30 * 60)
    /// Where the host allows quiet announces on a probed interface, one quiet announce per this
    /// much connection: under reference's `UNUSED_PATH_LINGER` (1 h 45 min), so the hub's path is
    /// never culled (see `AnnounceProbe`).
    static let quietRefreshInterval: Duration = .seconds(90 * 60)

    /// The wait before the next probe after `probe`'s latest one went unanswered. Before the
    /// connection's second unanswered probe, on a connection whose hub has not answered, the repair
    /// just sent is checked like any announce (`announceProbeDelay`); otherwise the backoff, from
    /// its first step after a silence that follows an answer.
    static func nextProbeDelay(after probe: AnnounceProbe) -> Duration {
        let later = probe.silentProbes - (probe.echoed ? 1 : 2)
        guard later >= 0 else { return announceProbeDelay }
        return probeBackoff[min(later, probeBackoff.count - 1)]
    }

    /// A first send waiting for its recipient's stamp cost.
    public struct WaitingSend: Equatable {
        let message: LXMessage
        let method: LXMFRouter.DeliveryMethod
    }

    /// How many path requests a first send makes, `LXMFDelivery.pathRequestWaitSeconds` apart, before
    /// it is handed to the router unstamped: 21 s in all. Each is asked through the router's debounce
    /// (`LXMFRouter.Action.requestPathForHost`), so on TCP, BLE and the LAN all three go out, and with
    /// an interface under 2000 bit/s online only the first does (reference sends one per 60 s and has
    /// no such wait, LXMRouter.py:1986-1999, :2104-2108). A compromise. Waiting is what gets the
    /// stamp right, but the router only starts its own path budget and any propagation fallback once
    /// it has the message, so a recipient that is really offline is delayed by this long. An announce
    /// that comes after the hand-over still gets the message stamped: `restampUnsentHandOvers`.
    static let peerCostPathRequests = 3

    @Dependency(\.date) var date
    /// Transport's clock: a peer ratchet's receive time is stamped with it, so its freshness is read
    /// with it too (`recallRatchet`).
    @Dependency(\.transportDate) var transportDate
    @Dependency(\.continuousClock) var clock
    /// A minted ticket's bytes. Live: `SecRandomCopyBytes`. Test: the ramp `00 01 02 …`.
    @Dependency(\.randomBytes) var randomBytes
    /// The stamp searches the stamp queue runs. Live: `LXStamper` / `LXMFPropagation.pack`.
    @Dependency(\.lxmfStampGenerator) var stampGenerator
    @Dependency(\.destinationStore) var destinationStore
    public init() {}

    /// Inbound messages `LoadGate` holds at most, across every destination. A message arriving when
    /// this many are held goes to the router at once, as it would without the gate (unvalidated when
    /// its sender is unknown): none is dropped.
    static let heldInboundLimit = 64

    /// The destinations whose rows `action`'s decision reads, when `LoadGate` must wait for them to
    /// load before running it: the recipient of a send, the node of a propagation-node change or
    /// sync, the far end of a link or path request, the sender of an inbound message. A propagated
    /// send (`.sendViaPropagation`, `.sendMessage` with the fallback) reads two: its recipient's key
    /// and the propagation node's stamp cost and transfer limit. Empty for every other action; our
    /// own destinations are never listed.
    ///
    /// "The propagation node" is `pendingPropagationNode`: a node change the gate holds counts as
    /// made, so a sync or a propagated copy sent after it waits for that node's rows and runs after
    /// the change (it is queued behind the held change), not against the node being replaced.
    static func loadDependencies(of action: Action, in state: State) -> [Data] {
        let hashes: [Data?]
        switch action {
        case let .send(destinationHash, _, _, _): hashes = [destinationHash]
        case let .sendMessage(message, fallbackToPropagation):
            hashes = fallbackToPropagation ? [message.destinationHash, pendingPropagationNode(state)]
                                           : [message.destinationHash]
        case let .sendViaPropagation(destinationHash, _, _):
            hashes = [destinationHash, pendingPropagationNode(state)]
        case let .setPropagationNode(destinationHash): hashes = [destinationHash]
        case .syncFromPropagationNode: hashes = [pendingPropagationNode(state)]
        case let .endpoint(.send(destinationHash, _, _)): hashes = [destinationHash]
        case let .endpoint(.openLink(destinationHash)): hashes = [destinationHash]
        case let .endpoint(.openOwnedLink(destinationHash, _)): hashes = [destinationHash]
        case let .endpoint(.requestPath(destinationHash)): hashes = [destinationHash]
        case let .endpoint(.requestPathOn(_, destinationHash)): hashes = [destinationHash]
        case let .endpoint(.transport(.send(destinationHash, _, _))): hashes = [destinationHash]
        case let .endpoint(.transport(.requestPath(destinationHash))): hashes = [destinationHash]
        case let .endpoint(.transport(.requestPathOn(_, destinationHash))): hashes = [destinationHash]
        case let .router(.send(message, _)): hashes = [message.destinationHash]
        case let .router(routerAction): hashes = [LXMFRouter.sender(of: routerAction)]
        default: hashes = []
        }
        return hashes.compactMap { hash in
            guard let hash, state.endpoint.transport.localDestinations[hash] == nil else { return nil }
            return hash
        }
    }

    /// The propagation node work sent now is for: the node of a `.setPropagationNode` that
    /// `LoadGate` holds, else the router's. With more than one change held (each for a node not yet
    /// loaded), the one released last (highest hash, `LoadGate.release`'s order) is taken.
    static func pendingPropagationNode(_ state: State) -> Data? {
        var held: Data?
        for (destination, queue) in state.heldForLoad {
            guard queue.contains(where: { if case .setPropagationNode = $0 { return true }; return false }) else { continue }
            if held.map({ $0.lexicographicallyPrecedes(destination) }) ?? true { held = destination }
        }
        return held ?? state.router.outboundPropagationNode
    }

    /// `.cancelOutbound`'s test for a message still in its stamp search (or waiting for its
    /// recipient's cost), queued or running: a delivery copy not yet handed to the router.
    static func isPreparing(_ state: State, messageHash hash: Data) -> Bool {
        state.inFlightDeliveryStamps.contains(hash)
            || state.preparingPhases[hash] == .stamping || state.preparingPhases[hash] == .queued
    }

    /// Whether `.cancelOutbound(messageHash)` run now is accounted for below `LoadGate`: this node
    /// reports `.deliveryCancelled` for a message still preparing, the router for one it holds work
    /// for, and nobody for one whose outcome is already in. False when neither knows the message.
    static func cancelIsReported(_ state: State, messageHash hash: Data) -> Bool {
        isPreparing(state, messageHash: hash) || state.router.hasOutboundState(for: hash)
            || state.router.succeededMessages.contains(hash)
    }

    /// Decide after the load: every send, link, path request and inbound message whose destination's
    /// rows have not loaded waits for them (`LoadGate`). Parents see each action once, when it is sent.
    public var body: some ReducerOf<Self> {
        LoadGate { core }
    }

    /// The node itself, without the load gate.
    @ReducerBuilder<State, Action>
    var core: some ReducerOf<Self> {
        Scope(state: \.endpoint, action: \.endpoint) { TransportEndpoint() }
        // The router's path request wait and debounce follow the slowest interface online, as
        // reference's follow `Transport.lowest_interface_bitrate` (RNS Transport.py:708; LXMF
        // LXMRouter.py:1978-1988): read from Transport's interfaces (those connected) before the
        // router runs any action, so every decision it makes sees the interfaces up at that moment.
        Reduce { state, action in
            guard case .router = action else { return .none }
            let lowest = LXMFDelivery.pathTimingBitrate(state.endpoint.transport.interfaces.values.map(\.bitrate).min())
            if state.router.lowestInterfaceBitrate != lowest { state.router.lowestInterfaceBitrate = lowest }
            return .none
        }
        Scope(state: \.router, action: \.router) { LXMFRouter() }
        // The unsent-search carry belongs to one establishment saga (review M3): once the router has
        // neither a link under way nor an attempt counted for a destination (given up, or its work
        // ended by the other leg or a cancel), the carry goes with the saga, so it is not charged
        // against the first unsent search of a later, unrelated saga. A refund does not end a saga:
        // the destination is still `.establishing` or parked for its path.
        Reduce { state, _ in
            guard !state.unsentLinkSearchTime.isEmpty else { return .none }
            state.unsentLinkSearchTime = state.unsentLinkSearchTime.filter {
                state.router.directLinks[$0.key] != nil || state.router.establishAttempts[$0.key] != nil
            }
            return .none
        }
        Reduce { [date] state, action in
            func isServedPropagationLink(_ state: LXMFNode.State, _ linkID: Data) -> Bool {
                guard let served = state.propagationDestinationHash else { return false }
                return state.linkDestinations[linkID] == served
            }
            /// `linkID` is a link we upload propagated copies on: it carries a propagated packet copy
            /// (which covers an OLD propagation node's link after a switch, while a copy is still in
            /// flight there), or it is our link to the current outbound propagation node, by the
            /// router's active link or by where the link goes. A link a peer opened to us is none.
            func isOutboundPropagationLink(_ state: LXMFNode.State, _ linkID: Data) -> Bool {
                if state.router.propagationPacketsOnLink[linkID] != nil { return true }
                guard let pn = state.router.outboundPropagationNode else { return false }
                return state.router.directLinks[pn] == .active(linkID: linkID) || state.linkDestinations[linkID] == pn
            }
            /// Report `fraction` for this copy unless it would not move its progress forward.
            func reportProgress(_ state: inout LXMFNode.State, _ key: LXMFRouter.DeliveryKey,
                                _ fraction: Double) -> Effect<Action> {
                let clamped = min(max(fraction, 0), 1)
                if let last = state.transferProgress[key], clamped <= last { return .none }
                state.transferProgress[key] = clamped
                let event: Action.Delegate = key.leg == .delivery
                    ? .deliveryProgress(messageHash: key.messageHash, fraction: clamped)
                    : .propagationProgress(messageHash: key.messageHash, fraction: clamped)
                return .send(.delegate(event))
            }
            /// The message is over: forget both copies' progress.
            func clearProgress(_ state: inout LXMFNode.State, _ hash: Data) {
                state.transferProgress[.delivery(hash)] = nil
                state.transferProgress[.propagated(hash)] = nil
            }
            /// The copy succeeded: report 1.0 (unless its transfer already did) and forget it — and,
            /// when that was the message's last copy, the other copy's progress too. A copy that
            /// failed while this one was outstanding got no delegate (the router's `fail` stays
            /// silent then), so its entry would otherwise outlive the message. The other copy's
            /// entry is kept while that copy is still outstanding, so its progress stays monotonic.
            func finishProgress(_ state: inout LXMFNode.State, _ key: LXMFRouter.DeliveryKey) -> Effect<Action> {
                let finished = state.transferProgress.removeValue(forKey: key)
                if !state.router.hasOutboundState(for: key.messageHash) { clearProgress(&state, key.messageHash) }
                guard let last = finished, last < 1 else { return .none }
                let event: Action.Delegate = key.leg == .delivery
                    ? .deliveryProgress(messageHash: key.messageHash, fraction: 1)
                    : .propagationProgress(messageHash: key.messageHash, fraction: 1)
                return .send(.delegate(event))
            }
            /// A new Resource transfer starts on `linkID`: clear any stale hash recorded for it (a
            /// fresh copy names its own hash in the `resourceStarted` that follows) and report the
            /// reference scale's 0.05 if the router started a copy there. Shared by `.sendDirect`'s and
            /// `.sendPropagated`'s handlers (Ruling P10) — both start a Resource copy on a link the same way.
            func startResourceTransfer(_ state: inout LXMFNode.State, _ linkID: Data) -> Effect<Action> {
                state.outboundTransfers[linkID] = nil
                guard let key = state.router.linkResourceInFlight[linkID] else { return .none }
                return reportProgress(&state, key, LXMFNode.linkActiveProgress)
            }
            switch action {
            case let .rehydrateLearnedPeers(peers):
                // Restore + sweep in one pass, matching reference's startup sequence: load the
                // table from disk, then clean_outbound_stamp_costs (LXMRouter.py:276-277,
                // 1272-1285). Reference runs no periodic sweep; on iOS the launch (hence this
                // action) is the routine path, so a launch-time sweep fires routinely. The keep
                // condition `now <= learnedAt + expiry` is reference's strict inequality inverted:
                // an entry exactly one expiry old survives.
                //
                // A restored entry NEVER replaces a fresher live one. Rehydration is not guaranteed
                // to land before the network does: the app pattern this action is built for merges
                // `.endpoint(.start)` with an async database read (`AppFeature.onLaunch`), so an
                // announce can reach `learnedPeers` first. An unconditional write would then move
                // `learnedAt` BACKWARDS and restore a superseded stamp cost — which is precisely the
                // failure this slice exists to prevent, since under-paying gets us dropped by an
                // enforcing peer. Reference is not exposed to this: it loads `outbound_stamp_costs`
                // synchronously in `__init__`, before any network exists.
                //
                // A row whose `learnedAt` is non-finite or in the FUTURE is dropped, not restored.
                // `Date + TimeInterval` is Double arithmetic, so it saturates rather than traps —
                // there is no crash here, which is why this needs a test rather than a guard. Two
                // ways an unclamped sweep keeps such a row forever: NaN fails OPEN, because
                // `now <= nan` is `!(nan < now)` = true; and a future date is trivially unexpired.
                //
                // Clamping to `now` instead of dropping does NOT work, and a test caught that here:
                // clamping makes a future row look maximally FRESH, so it is kept — and re-clamped
                // against each later `now`, so it is immortal, which is the defect being fixed.
                // Dropping is cheap: the next announce from that peer repopulates the entry.
                // Into a local table, written back once: a per-element `state.learnedPeers[hash] =`
                // copies the whole table each time (see `Transport.rehydrateLearnedDestinations`).
                var learnedPeers = state.learnedPeers
                Self.restoreLearnedPeers(peers, into: &learnedPeers, now: date.now)
                state.learnedPeers = learnedPeers
                return .none

            case let .ignoreDestination(hash):
                state.ignoredDestinations.insert(hash)
                return .none

            case let .unignoreDestination(hash):
                state.ignoredDestinations.remove(hash)
                return .none

            case let .rehydrateIgnoredDestinations(hashes):
                state.ignoredDestinations = hashes
                return .none

            case let .setIssueTickets(on):
                state.issueTickets = on
                return .none

            case let .rehydrateTickets(outbound, inbound, lastDeliveries):
                // Reference culls `expires < cutoff` (Storage.py:132-137, LXMRouter.py:1504-1505), so a
                // row exactly at its cutoff survives. Non-finite expiries are dropped: NaN compares
                // false both ways, so a plain `<` cutoff test would keep it forever.
                let now = date.now
                func wellFormed(_ t: Ticket) -> Bool {
                    t.ticket.count == LXMessage.ticketLength && t.expires.timeIntervalSinceReferenceDate.isFinite
                }
                var restoredOutbound: [Data] = []
                for (hash, ticket) in outbound where state.outboundTickets[hash] == nil {
                    guard wellFormed(ticket), ticket.expires >= now else { continue }
                    state.outboundTickets[hash] = ticket
                    if ticket.expires > now { restoredOutbound.append(hash) }
                }
                let inboundCutoff = now - LXMessage.ticketGrace
                for (hash, tickets) in inbound {
                    for ticket in tickets {
                        guard wellFormed(ticket), ticket.expires >= inboundCutoff,
                              state.inboundTickets[hash]?.contains(where: { $0.ticket == ticket.ticket }) != true
                        else { continue }
                        state.inboundTickets[hash, default: []].append(ticket)
                    }
                }
                for (hash, at) in lastDeliveries {
                    guard at.timeIntervalSinceReferenceDate.isFinite, at <= now else { continue }
                    if let live = state.lastTicketDeliveries[hash], live >= at { continue }
                    state.lastTicketDeliveries[hash] = at
                }
                // A send parked in the first-send cost wait for a peer whose ticket was just restored
                // gets the ticket stamp at once, and so does every delivery-stamp job for that peer,
                // queued or running (its search is cancelled).
                return .merge(restoredOutbound.map { dest in
                    .merge(handOverWaitingSends(&state, destinationHash: dest),
                           finishDeliveryStampJobsWithTicket(&state, destinationHash: dest))
                })

            case .registerDelivery:
                guard let d = Destination(kind: .single, direction: .in, appName: LXMessage.appName,
                                          aspects: LXMessage.deliveryAspects, identity: state.identity)
                else { return .none }
                state.deliveryDestinationHash = d.hash
                // Always pack app-data — reference `get_announce_app_data` (LXMRouter.py:1034-1050)
                // returns `msgpack.packb(peer_data)` for every registered delivery destination, even
                // when display_name and stamp_cost are both None. The nil-checks on those fields
                // control only the *contents* of the packed list, never whether to emit one.
                // LXMF 1.3.0 announces a link cost of 3.25 on its delivery destination
                // (LXMRouter.py:422); it is on the wire only when the host stamps announces.
                // The announce is governed per connected interface (`fullAnnounceMinInterval`): a
                // relaunch inside the interval, with the governor's memory restored, is quiet.
                return .concatenate(.send(.endpoint(.registerLocalDestination(d, linkCost: LXMFDelivery.deliveryLinkCost))),
                                    governedRegistrationAnnounce(&state))

            case let .setDisplayName(name, stampCost):
                // Setter only — see the action's declaration for why the broadcast is a separate
                // action. Emitting an announce from here made an unthrottled network broadcast the
                // side effect of a state write, which a per-keystroke binding turns into a flood.
                state.displayName = name
                // Range-sanitise the cost HERE, because this is the only write to the field that the
                // whole inbound half keys on. Reference does it in the same place —
                // `set_inbound_stamp_cost` (LXMF 1.3.0 LXMRouter.py:444-462), the same rule for an int
                // and a float:
                //
                //     if stamp_cost == None:  stamp_cost = None; return True
                //     elif type(stamp_cost) == int (or float):
                //         if   stamp_cost < 1:   stamp_cost = None
                //         elif stamp_cost < cap: stamp_cost = stamp_cost      # cap = 100
                //         else:                  return False      # rejected, previous value KEPT
                //
                // So a fractional cost is kept exactly (99.5 is accepted), anything below 1 —
                // including 0.5, 0, negatives and -infinity — clears the cost, and 100, +infinity and
                // NaN are rejected with the previous cost kept. NaN takes the `default` arm because
                // both comparisons are false for it, as both are false in reference.
                //
                // Storing the raw value made the announce and the enforcement disagree, because
                // `LXMFAnnounceData.pack` already applies reference's emit gate (`> 0` and below the
                // cap). Measured, on this reducer, before this sanitising existed:
                //   • cost 0  — announced as "no cost required", yet `validateStamp(targetCost: 0)`
                //     was reached for every inbound message and returned false for an ABSENT stamp
                //     (`guard let stamp else { return false }` in `LXMessage.validateStamp`), so with
                //     enforcement on we dropped every message from every conforming peer.
                //   • cost -1 — at a negative cost every stamp is valid (the fixed-point target
                //     clamps to cost 0, as reference's `cost_to_fp` does), so an all-0xFF stamp
                //     validated. We reported `stampValid == true` to the app: a false trust signal,
                //     the worst outcome here.
                //
                // The upper bound is RNS 1.6.0's `Transport.STAMP_COST_CAP` (100), compared STRICTLY,
                // so 100 itself is rejected (LXMF 1.1.0's bound was 255). A host advertising more
                // than 100 made every reference sender fail: `generate_stamp` raises ValueError above
                // the cap (RNS/Stamps.py:255).
                //
                // A rejected cost keeps the previous cost rather than clearing it, exactly as
                // reference's `return False` leaves `delivery_destination.stamp_cost` untouched.
                // Silently disabling a configured cost because a later call was out of range would
                // be a downgrade an attacker-influenced settings value could trigger.
                switch stampCost {
                case .none:                                                       state.deliveryStampCost = nil
                case let .some(c) where c < 1:                                    state.deliveryStampCost = nil
                case let .some(c) where c < Double(NetworkStamp.stampCostCap):    state.deliveryStampCost = c
                default:                                                          break    // rejected; previous value kept
                }
                return .none

            case .announceDelivery:
                // No-op when registerDelivery was never called (deliveryDestinationHash nil).
                guard let hash = state.deliveryDestinationHash else { return .none }
                let ids = state.endpoint.transport.interfaces.keys.sorted { $0.rawValue < $1.rawValue }
                // The probe checks the latest announce: its wait restarts, its repair count does not.
                let probes = armAnnounceProbes(&state, ids)
                // Explicit: always full, on every interface (not governed). In the same wall-clock
                // second as one of ours, a hub would drop it while `recordTransmittedAnnounce` noted
                // it as that hub's last full announce, so every governed announce for 30 min would
                // be quiet and the new content never flooded. Then it waits for the next second on
                // each interface, as a repair does (full, joined with any announce waiting there),
                // except where a full announce of this same content already went out in this
                // second: there it is a duplicate, and a hub dropping it loses nothing (a peer
                // hearing it first still takes it), so it goes out at once as it always did.
                let second = nowSecond()
                if let last = state.lastDeliveryAnnounceSecond, second <= last, !ids.isEmpty {
                    let digest = LXMFNode.announceContentDigest(state)
                    let flooded = Set(ids.filter { id in
                        guard let at = state.lastFullAnnounce[id], let digest,
                              state.lastFullAnnounceContent[id] == digest else { return false }
                        return UInt64(max(0, at.timeIntervalSince1970)) == second
                    })
                    if flooded.count < ids.count {
                        return .merge(ids.map {
                            flooded.contains($0) ? emitGovernedAnnounce(&state, on: $0, repair: true)
                                                 : governedAnnounce(&state, on: $0, repair: true)
                        } + [probes])
                    }
                }
                noteDeliveryAnnounceSecond(&state, second)
                return .merge(.send(.endpoint(.announce(destinationHash: hash,
                                                        appData: deliveryAnnounceAppData(state)))),
                              probes)

            case let .announceDeliveryOnInterface(interfaceID):
                guard state.deliveryDestinationHash != nil else { return .none }
                return .merge(governedAnnounce(&state, on: interfaceID, repair: false),
                              armAnnounceProbes(&state, [interfaceID]))

            case let .announceDeliveryFullOnInterface(interfaceID):
                guard state.deliveryDestinationHash != nil else { return .none }
                return .merge(governedAnnounce(&state, on: interfaceID, repair: true),
                              armAnnounceProbes(&state, [interfaceID]))

            case let .setQuietAnnouncesAllowed(id, allowed):
                if allowed { state.quietAnnouncesAllowed.insert(id) } else { state.quietAnnouncesAllowed.remove(id) }
                return .none

            case let .rehydrateLastFullAnnounces(at, content):
                let now = transportDate.now
                let interval = Double(LXMFNode.fullAnnounceMinInterval.components.seconds)
                for (id, when) in at {
                    guard let digest = content[id], when.timeIntervalSinceReferenceDate.isFinite,
                          when <= now, now.timeIntervalSince(when) < interval else { continue }
                    if let live = state.lastFullAnnounce[id], live >= when { continue }
                    state.lastFullAnnounce[id] = when
                    state.lastFullAnnounceContent[id] = digest
                }
                return .none

            case let .deferredAnnounceDue(id):
                // The next second has come: send without checking the second again (a clock that
                // does not advance would otherwise defer it for ever).
                guard let kind = state.deferredAnnounces.removeValue(forKey: id),
                      state.deliveryDestinationHash != nil else { return .none }
                return emitGovernedAnnounce(&state, on: id, kind: kind)

            case let .quietRefreshDue(id):
                // Every `quietRefreshInterval` of connection, where the host allows quiet announces
                // there: one quiet announce, so the hub's path never ages to reference's unused-path
                // linger. Never full (rule 3 of the governor does not apply: this is no repair).
                // Not when ratchets are on with an empty ring: a quiet announce would carry none.
                // A tick with no probe entry is an orphan: a connect and its disconnect handled
                // before the connect's timer had started, so the disconnect's cancel found nothing
                // to cancel. It stops itself here (bound: one inert tick, at most
                // `quietRefreshInterval` after that connect).
                guard state.announceProbes[id] != nil else { return .cancel(id: CancelID.quietRefresh(id)) }
                guard state.quietAnnouncesAllowed.contains(id),
                      let hash = state.deliveryDestinationHash,
                      state.endpoint.transport.interfaces[id] != nil else { return .none }
                if let own = state.endpoint.transport.ownRatchets[hash], own.ring.isEmpty { return .none }
                return governedAnnounce(&state, on: id, kind: .quietRefresh)

            case let .send(destinationHash, title, content, method):
                // The ticket field is part of the hashed, signed payload, so it is chosen before the
                // message exists (reference `handle_outbound` sets it before `pack`, LXMRouter.py:2098-2102).
                let msg = LXMessage.create(source: state.identity, destinationHash: destinationHash,
                                           timestamp: date.now.timeIntervalSince1970, title: title, content: content,
                                           fields: ticketFields(state, destinationHash))
                state.router.uncancel(msg.hash)   // an app send is a fresh send (see `.sendMessage`)
                let issued = recordIssuedTicket(&state, msg)
                return .merge(issued, deliverySend(&state, message: msg, method: method))

            case let .setPropagationNode(destinationHash):
                // The node already set is NOT a change: the app re-applies it on every
                // `interfaceConnected` (a listener client, a loopback slot, a TCP redial), and
                // treating that as a change cancelled a fallback copy's stamp search mid-way and
                // abandoned the copy — the message then failed when its delivery copy ran out,
                // having never reached the node (the photo of 2026-10-21). Every stamp in flight
                // was sized to THIS node's cost, so there is nothing to stop or redo.
                guard destinationHash != state.router.outboundPropagationNode else { return .none }
                let strandedSends = forgetPropagationStamping(&state)
                // Every in-flight stamp was sized to the PREVIOUS node's advertised cost, and a stamp
                // below a node's enforced minimum is dropped by its ingest — so finishing that search
                // could only burn a core for a message the new node would reject. Queued propagated
                // jobs are dropped; the running one is cancelled inside `dropStampJobs`, on this branch
                // only (`Effect.cancel(id:)` cancels when BUILT, 86ee622), and the next job starts.
                // The copies whose searches this abandons have failed (through the router's `fail`,
                // so a message whose delivery copy is still pending is not reported failed).
                let abandoned = abandonPendingPropagatedCopies(state)
                let dropped = dropStampJobs(&state) { !$0.isDelivery }
                return .merge(dropped, abandoned, strandedSends,
                              .send(.router(.setOutboundPropagationNode(destinationHash))))

            case let .sendViaPropagation(destinationHash, title, content):
                // `recall`, not the path table: a propagated copy needs only the recipient's key,
                // which a host may know without a path (an lxma:// contact, a persisted announce).
                // The cost is checked here so a refused node refuses the send at once; the job reads it
                // again when it starts (`startStampJob`).
                guard let recipient = state.endpoint.recall(destinationHash: destinationHash),
                      propagationStampCost(state) != nil
                else { return .none }
                let created = LXMessage.create(source: state.identity, destinationHash: destinationHash,
                                               timestamp: date.now.timeIntervalSince1970, title: title, content: content,
                                               fields: ticketFields(state, destinationHash))
                state.router.uncancel(created.hash)   // an app send is a fresh send (see `.sendMessage`)
                let issued = recordIssuedTicket(&state, created)
                refreshOutboundPropagationNodeRetryWait(&state)
                let ts = date.now.timeIntervalSince1970
                // The recipient's ticket, if we hold one, is the delivery stamp: no delivery search.
                // The propagation stamp is still searched, so the send is still queued and reports
                // `.queued` / `.stamping` (reference defers every PROPAGATED message, LXMRouter.py:2117-2123).
                let msg = ticketStamped(state, created) ?? created
                let deliveryCost = msg.stamp == nil ? deliveryStampCost(state, destinationHash: destinationHash) : nil
                let work = enqueueStampJob(&state, message: msg,
                                           work: .propagated(explicit: true, deliveryCost: deliveryCost,
                                                             recipient: recipient, timestamp: ts))
                return .merge(issued, work)

            case let .sendMessage(message, fallbackToPropagation):
                // The delivery copy is stamped on exactly the same terms as `.send` — this is the
                // path ReTiCaMsgr actually calls, so leaving it unstamped would have defeated the
                // whole point of bounding the cost elsewhere. The propagated copy keeps its OWN,
                // separate stamp (`startPropagatedCopy`): different workblock (1000 rounds vs 3000),
                // different material (transient_id vs message hash), its own job in `stampQueue`. See
                // `deliverySend` for why a caller-supplied stamp is never overwritten.
                //
                // A re-send of a message the app cancelled earlier is a FRESH send: forget the
                // cancel first, synchronously, before anything below consults it. The router's
                // `cancelledMessages` guards are for late hand-overs from the cancelled attempt
                // (whose per-message stamp effects were cancelled with it), and would otherwise
                // swallow this deliberate re-send and leave its row on "sending" for good.
                state.router.uncancel(message.hash)
                // A ticket the host put in from `ticketFieldToIssue` is recorded here, where the
                // message (and so its hash) first reaches the node.
                let issued = recordIssuedTicket(&state, message)
                // Direct first (spec Amendment A2): the propagated copy is only remembered here, and
                // packed when the router reports `propagationFallbackDue`. The router must know the
                // message is eligible BEFORE the delivery copy reaches it — a destination whose link
                // budget is already spent gives up inside `.send`, and that is a hand-off too — so
                // the two effects are concatenated, not merged.
                //
                // No size check: reference has none on a propagated copy (LXMF 1.3.0
                // LXMessage.py:433-451, LXMRouter.py:3242-3284). The node's announced per-transfer
                // limit applies only when a node offers to a peer node (LXMPeer.py:375); a node
                // refuses an upload only over its per-SYNC limit (LXMRouter.py:2555-2559), and the
                // sender hears that refusal on the wire (`resourceFailedOnLink`).
                var fallback: Effect<Action> = .none
                if fallbackToPropagation,
                   state.endpoint.recall(destinationHash: message.destinationHash) != nil,
                   propagationStampCost(state) != nil {
                    state.pendingFallbacks[message.hash] = message
                    fallback = .send(.router(.markFallbackEligible(messageHash: message.hash)))
                }
                return .merge(issued, .concatenate(fallback, deliverySend(&state, message: message, method: .opportunistic)))

            case .syncFromPropagationNode:
                // During the purge the router already reads the sync as `complete`, so it would start a
                // new one on the same link, and the purge's answer could be read as the new list's.
                // The request is remembered as the router remembers one during a running sync
                // (`LXMFRouter.State.syncWanted`) and runs when the purge is answered (`.syncFinished`)
                // or after its link closes: messages the node received meanwhile are fetched. The same
                // holds once a failed sync request has torn the link down and its close is not yet
                // reported (`syncLinksClosing`): sent there, the list request would fail with the link
                // and the sync end `transferFailed` with nothing to run again; remembered, it runs on
                // a new link a retry wait after the close.
                if let pn = state.router.outboundPropagationNode,
                   case let .active(link) = state.router.directLinks[pn],
                   state.syncPhase[link] == .awaitingPurge || state.syncLinksClosing.contains(link) {
                    state.router.syncWanted = true
                    return .none
                }
                return .send(.router(.syncFromPropagationNode))

            case let .holdOutbound(held):
                return .send(.router(.setHold(held)))

            case let .stampSearchEnded(serial, outcome):
                // A job stopped by a cancel is no longer running; its result (if a send got through
                // before the cancel) is not this job's.
                guard let job = state.runningStampJob, job.serial == serial else { return .none }
                state.runningStampJob = nil
                let result: Effect<Action>
                switch (job.work, outcome) {
                case let (.delivery(method, _), .delivery(stamped)?):
                    result = .send(.router(.send(message: stamped, desiredMethod: method)))
                case let (.propagated, .propagated(stamped, packed)?):
                    result = .send(.router(.sendViaPropagation(message: stamped, propagationPacked: packed)))
                default:
                    result = failStampJob(&state, job)
                }
                // Orders only the hand-over ACTION before the next job's effects. That action's own
                // `.handedOver` report is an effect it returns, so it is delivered AFTER the next
                // message's `.stamping`. Hosts key phases by message hash, so the interleaving is harmless.
                return .concatenate(result, startNextStampJob(&state))

            case .cancelPropagationStamps:
                // The app's explicit reclaim: backgrounding, sign-out, or abandoning a send. Even an
                // accepted cost is minutes of hashing, so this must exist — `LXStamper.search` reads
                // `Task.isCancelled` each round, which is what makes the cancel stop the CPU and not
                // merely discard its result. Reference exposes the same lever as
                // `LXMRouter.cancel_outbound` → `LXStamper.cancel_work` (LXStamper.py:146-175).
                // ...and the copies those searches were for have failed, through the router's `fail`.
                // An explicit `.sendViaPropagation` still stamping is reported `deliveryFailed` here.
                // Queued propagated jobs are dropped with the running one, which starts the next job.
                let strandedSends = forgetPropagationStamping(&state)
                let abandoned = abandonPendingPropagatedCopies(state)
                let dropped = dropStampJobs(&state) { !$0.isDelivery }
                return .merge(dropped, abandoned, strandedSends)

            case .cancelDeliveryStamps:
                // The app's explicit reclaim for in-flight delivery-stamp searches. Even an accepted
                // cost at `maxDeliveryStampCost` is minutes of CPU. `LXStamper.search` reads
                // `Task.isCancelled` each round, so cancellation stops the CPU burn — it does not
                // merely discard the result. Mirrors `cancelPropagationStamps` for the delivery path.
                //
                // ...and then FAILS every message that was still searching. This branch is the only
                // place that can: the cancelled effect's own `await send` is swallowed by
                // `Send.callAsFunction`'s `guard !Task.isCancelled` (Effect.swift:191-194), so a
                // message abandoned here would otherwise vanish with no delegate at all — leaving the
                // app showing "sending" forever for a message that will never be sent. Reference
                // reports it from the equally-uncancelled router loop (`process_deferred_stamps` →
                // `failed_callback`, LXMRouter.py:2620-2625, LXMF 1.1.0).
                //
                // No race with a search that just finished: the effect can only deliver
                // `.router(.send)` by hopping to the MainActor, and both that hop's cancellation
                // check and this reduction run there — so the completed case has already emptied
                // `inFlightDeliveryStamps` via the `.router(.send)` branch, and the not-yet-delivered
                // case is dropped by the same guard that necessitates this code.
                //
                // `.cancel(id:)` cancels when it is CONSTRUCTED, so it stays on this branch (86ee622).
                //
                // The failure goes through the router's `fail` (`.deliveryCopyAbandoned`), so a message
                // ends once: nothing is reported while its propagated copy is still out, or after a copy
                // succeeded. The router drops a fallback the message was waiting on (a later hand-off
                // would revive a failed message), and refuses a stamped copy that a search missed by
                // this cancel hands over late.
                //
                // Queued delivery jobs are in `inFlightDeliveryStamps` too, so they are failed the same
                // way; they leave the queue, the running delivery job is cancelled, and the next job (a
                // propagated one, if any) starts.
                let abandoned = state.inFlightDeliveryStamps
                state.inFlightDeliveryStamps = []
                for hash in abandoned { state.preparingPhases[hash] = nil }
                var effects: [Effect<Action>] = [dropStampJobs(&state) { $0.isDelivery }]
                for dest in state.waitingForPeerCost.keys {
                    effects.append(.cancel(id: CancelID.peerCostWait(dest)))
                }
                state.waitingForPeerCost = [:]
                for hash in abandoned {
                    state.pendingFallbacks[hash] = nil
                    effects.append(.send(.router(.deliveryCopyAbandoned(messageHash: hash))))
                }
                return .merge(effects)

            case let .cancelOutbound(hash):
                // Stop the stamp work for this message (reference `LXStamper.cancel_work`, keyed per
                // message) and hand the rest to the router, which owns every copy it was given. A
                // delivery copy still in its stamp search was never handed over, so if the router holds
                // nothing else for the message the cancel is reported here — once either way.
                // An explicit `.sendViaPropagation` still queued or stamping has a phase but is in neither
                // the delivery list nor the router; `dropStampJobs` below removes its job from the queue,
                // or cancels its running search by job serial (`CancelID.stampSearch`).
                // A queued job counts as searching: it leaves the queue without its search starting.
                let wasSearching = Self.isPreparing(state, messageHash: hash)
                state.inFlightDeliveryStamps.removeAll { $0 == hash }
                state.preparingPhases[hash] = nil
                state.directPacketReceipts[LXMFNode.directReceiptToken(hash)] = nil
                state.pendingFallbacks[hash] = nil      // the router drops its eligibility below
                forgetUnstampedHandOver(&state, hash)
                let routerReports = state.router.hasOutboundState(for: hash)
                var effects: [Effect<Action>] = [
                    dropStampJobs(&state) { $0.message.hash == hash },
                    .send(.router(.cancelOutbound(messageHash: hash))),
                ]
                for (dest, waiting) in state.waitingForPeerCost where waiting.contains(where: { $0.message.hash == hash }) {
                    let remaining = waiting.filter { $0.message.hash != hash }
                    state.waitingForPeerCost[dest] = remaining.isEmpty ? nil : remaining
                    if remaining.isEmpty { effects.append(.cancel(id: CancelID.peerCostWait(dest))) }
                }
                // A message one of whose copies already succeeded has had its terminal outcome: the
                // stamp search is still stopped above, but silently (the router is silent too, F1).
                if wasSearching && !routerReports && !state.router.succeededMessages.contains(hash) {
                    effects.append(.send(.delegate(.deliveryCancelled(messageHash: hash))))
                }
                return .merge(effects)

            case let .peerCostWaitElapsed(dest, requestsLeft):
                guard state.waitingForPeerCost[dest] != nil else { return .none }
                // Held, nothing can answer a request. As in the router, no attempt is counted.
                if state.router.held { return peerCostWaitTimer(dest, requestsLeft: requestsLeft) }
                guard requestsLeft > 0 else {
                    return handOverWaitingSends(&state, destinationHash: dest, costMayArriveLater: true)
                }
                // Through the router's debounce (`requestPathForHost`), so on a slow interface the
                // repeats inside its 60 s window are not sent (Task 11c fix round 1, ruling S23).
                return .merge(.send(.router(.requestPathForHost(destinationHash: dest))),
                              peerCostWaitTimer(dest, requestsLeft: requestsLeft - 1))

            // --- Propagation sync: phase-1 (IDENTIFY + list request) ---
            case let .router(.delegate(.requestMessageList(linkID))):
                state.syncPhase[linkID] = .awaitingList
                let identity = state.identity
                return .run { send in
                    await send(.endpoint(.identifyOverLink(linkID: linkID, identity: identity)))
                    await send(.endpoint(.sendRequestOverLink(linkID: linkID, path: "/get",
                                                              data: MsgPack.encode(.array([.null, .null])))))
                }

            // --- Propagation sync: phase-2 (wanted messages request) ---
            case let .router(.delegate(.requestMessages(linkID, wants, haves))):
                state.syncPhase[linkID] = .awaitingMessages
                let payload = MsgPack.encode(.array([.array(wants.map { .bin($0) }),
                                                     .array(haves.map { .bin($0) }),
                                                     .uint(state.deliveryTransferLimitKB)]))
                // No `maxResponseSize`: reference's client sets no `max_response_size` on any of its
                // `/get` requests (LXMRouter.py:591, :1808-1813, :1850-1856), so it accepts an answer
                // of any size, a node that ignores the stated limit included (ruling S40). What a
                // split answer may hold is bounded by `LinkSession.splitIsSound` (F-5).
                return .send(.endpoint(.sendRequestOverLink(linkID: linkID, path: "/get", data: payload)))

            // --- Propagation sync: dispatch on responseReceived based on phase ---
            case let .endpoint(.delegate(.requestSent(linkID, requestID, path))):
                guard path == "/get", state.syncPhase[linkID] != nil else { return .none }
                state.syncRequestIDs[linkID] = requestID
                // Sync traffic is data on the link, as reference's `no_data_for` counts it
                // (RNS Link.py:720-724): it re-arms the link's idle timer, so a sync on a link that
                // has been open for a while cannot race its idle close.
                return .send(.router(.linkActivity(linkID: linkID)))

            case let .endpoint(.delegate(.responseReceived(linkID, requestID, data))):
                // Only the answer to the sync's own `/get` (when its id is known).
                if let expected = state.syncRequestIDs[linkID], expected != requestID { return .none }
                guard let phase = state.syncPhase[linkID] else { return .none }
                // The answer is data on the link too (see `requestSent`). Sent before the answer is
                // acted on, so a close the answer leads to comes after it.
                let activity = Effect<Action>.send(.router(.linkActivity(linkID: linkID)))
                // The sync has nothing more to ask on this link: the router runs a sync wanted meanwhile
                // on it, or else may close it. It is told whether a propagated copy is in its stamp
                // search here: an explicit `.sendViaPropagation` is not in the router's
                // `pendingPropagatedCopies` until it is handed over, and closing would only cost it a
                // new link.
                let stampingForNode = (state.stampQueue + [state.runningStampJob].compactMap { $0 })
                    .contains { !$0.isDelivery }
                let finished = Effect<Action>.send(.router(.syncFinished(linkID: linkID, stampingForNode: stampingForNode)))
                // Whether this is the current node's active link. After a node switch the old node's
                // link keeps its phase, and its late answer must not drive the sync with the new node:
                // the router's `.offeredMessageList` and `.messagesDownloaded` act on the current node
                // and its link. Guarded here, by link, rather than by dropping the old link's phase at
                // the switch, so the old answer is still read: an error still tears that link down, and
                // messages it brings are still ours.
                let current: Bool = {
                    guard let pn = state.router.outboundPropagationNode,
                          case let .active(link) = state.router.directLinks[pn] else { return false }
                    return link == linkID
                }()
                switch phase {
                case .awaitingList:
                    // An error code or a non-list answer ends the sync: the link it arrived on is torn
                    // down, and the router sets the state if that is its PN link (LXMRouter.py:1780-1823).
                    // `ERROR_NO_ACCESS` is what an auth-required node answers an identity outside its
                    // allowed list.
                    let value = MsgPack.decodeValue(data)
                    guard case let .array(items)? = value else {
                        state.syncPhase[linkID] = nil
                        return .concatenate(activity, LXMFNode.endSync(LXMFNode.classifySyncError(value), linkID: linkID))
                    }
                    let ids = items.compactMap { item -> Data? in
                        if case let .bin(d) = item { return d } else { return nil }
                    }
                    // An old node's offer: nothing is fetched from it, and the new node's sync is untouched.
                    guard current else {
                        state.syncPhase[linkID] = nil
                        state.syncRequestIDs[linkID] = nil
                        return activity
                    }
                    let offered = Effect<Action>.send(.router(.offeredMessageList(transientIds: ids)))
                    // An empty offer completes the sync with nothing to fetch (LXMRouter.py:1815-1818).
                    guard ids.isEmpty else { return .concatenate(activity, offered) }
                    state.syncPhase[linkID] = nil
                    state.syncRequestIDs[linkID] = nil
                    return .concatenate(activity, offered, finished)
                case .awaitingMessages:
                    state.syncPhase[linkID] = nil
                    // As for the list (LXMRouter.py:1825-1836). A non-list, non-error answer is
                    // `.invalid` here (plan ruling 1b). Reference cannot be compared on it: for nil it
                    // sets PR_COMPLETE (LXMRouter.py:1858) and then raises on `len(None)` (:1861), and
                    // a reference PN never sends nil anyway (RNS sends no response for a None handler
                    // result, Link.py:931).
                    let value = MsgPack.decodeValue(data)
                    guard case let .array(items)? = value else {
                        return .concatenate(activity, LXMFNode.endSync(LXMFNode.classifySyncError(value), linkID: linkID))
                    }
                    let blobs = items.compactMap { item -> Data? in
                        if case let .bin(d) = item { return d } else { return nil }
                    }
                    var effects: [Effect<Action>] = []
                    var tids: [Data] = []
                    for blob in blobs {
                        // The propagation node serves stampless entries (reference LXMRouter strips the
                        // trailing stamp before serving, LXMRouter.py:1551), so the canonical transient_id
                        // is full_hash of the served bytes AS-IS — which equals the node's stored key. Do
                        // NOT strip again here (that double-strip hashed served[:-32] → purge never matched).
                        tids.append(LXMFPropagation.transientId(lxmfData: blob))
                        // Only an entry addressed to our delivery destination is decrypted (reference
                        // `if destination_hash in self.delivery_destinations`, LXMRouter.py:2855); any other
                        // is still marked downloaded above. A decrypt can scan the whole ring, so this
                        // keeps foreign entries from costing one.
                        if let delivered = LXMFNode.propagatedDelivery(state, lxmfData: blob) {
                            // Our delivery hash: the router drops a message whose own destination is
                            // anyone else. Its transient id is still marked downloaded below (spec settled
                            // detail 5).
                            effects.append(.send(.router(delivered)))
                        }
                    }
                    // An old node's download: the messages are ours and are delivered, and their ids
                    // recorded as held (`propagatedMessagesDeliveredLocally`, which leaves the sync state
                    // alone), so the old node's next offer purges them. No purge here, no completion.
                    guard current else {
                        state.syncRequestIDs[linkID] = nil
                        effects.append(.send(.router(.propagatedMessagesDeliveredLocally(transientIds: tids))))
                        return .concatenate(activity, .merge(effects))
                    }
                    effects.append(.send(.router(.messagesDownloaded(transientIds: tids))))
                    guard !tids.isEmpty else {
                        state.syncRequestIDs[linkID] = nil
                        return .concatenate(activity, .merge(effects), finished)
                    }
                    // The purge (`[None, haves]`, LXMRouter.py:1850-1856). The link stays until the node
                    // answers it: a purge of more than about a dozen ids does not fit one packet
                    // (`LinkSession.requestMDU`) and goes as a request Resource, which a
                    // close would cut off. Reference sends it with `message_get_failed` as its failure
                    // callback, which tears the link down; `.requestFailed` below does the same.
                    state.syncPhase[linkID] = .awaitingPurge
                    effects.append(.send(.endpoint(.sendRequestOverLink(linkID: linkID, path: "/get",
                        data: MsgPack.encode(.array([.null, .array(tids.map { .bin($0) })]))))))
                    return .concatenate(activity, .merge(effects))
                case .awaitingPurge:
                    // Whatever it says (a reference node answers `[]`), the sync asked its last question.
                    state.syncPhase[linkID] = nil
                    state.syncRequestIDs[linkID] = nil
                    // A sync wanted meanwhile runs from here, on this link (`.syncFinished`).
                    return .concatenate(activity, finished)
                }

            // A sync request that failed (timed out) tears its link down, as reference
            // `message_get_failed` does (LXMRouter.py:1869-1872); the close then reports the state.
            case let .endpoint(.delegate(.requestFailed(linkID, requestID))):
                guard state.syncPhase[linkID] != nil else { return .none }
                if let expected = state.syncRequestIDs[linkID], expected != requestID { return .none }
                state.syncPhase[linkID] = nil
                state.syncRequestIDs[linkID] = nil
                state.syncLinksClosing.insert(linkID)
                return .send(.endpoint(.closeLink(linkID: linkID)))

            case let .router(.delegate(.propagationTransferStateChanged(transferState, lastResult))):
                return .send(.delegate(.propagationTransferStateChanged(transferState, lastResult: lastResult)))

            case let .router(.delegate(.sendOpportunistic(dest, payload, messageHash))):
                // The message hash is the receipt token: every resend is a new packet with its own
                // receipt under the same token, so a proof for any attempt confirms the message.
                return .send(.endpoint(.send(destinationHash: dest, plaintext: payload, receiptToken: messageHash)))

            case let .endpoint(.delegate(.messageReceived(destHash, plaintext, packetHash, interfaceID))):
                // Reference `LXMRouter.delivery_packet` (LXMRouter.py:1926-1927) calls `packet.prove()`
                // as its FIRST statement, for opportunistic (non-link) packets too. The proof therefore
                // goes out BEFORE the router's `seen` dedup, so a resend of an already-delivered message
                // is proved again, and before unpacking, so LXMF-level malformation is proved too.
                // Only packets for OUR delivery destination are proved: `Transport` surfaces a packet
                // here only after decrypting it for a local destination, and link traffic and
                // propagated downloads never arrive on this path.
                let deliver = Effect<Action>.send(.router(.received(method: .opportunistic,
                                                                    destinationHash: destHash, data: plaintext)))
                guard let ours = state.deliveryDestinationHash, destHash == ours else { return deliver }
                return .merge(.send(.endpoint(.proveSinglePacket(packetHash: packetHash, interfaceID: interfaceID,
                                                                 identity: state.identity))),
                              deliver)

            case let .endpoint(.transport(.rehydrateLearnedDestinations(destinations))):
                // The router's `knownPaths` is otherwise fed only by a live `.pathLearned`, which a
                // restore does not emit. Without this, the first send to every contact after a
                // relaunch parks in `.awaitingPath` though Transport holds a valid route, and the
                // usual answer to its path request (a hub's cached copy of the same announce) does
                // not beat that route, so only the peer's next announce would release it.
                //
                // Transport's Scope has run: read what it actually kept (it sweeps expired and
                // future-dated rows), not the payload. Every aspect, as live `.pathLearned` does.
                // One pass of plain inserts, not a send per row (a 24,603-row table once overflowed
                // the stack through chained sends at launch). Into local tables, written back once:
                // a per-element insert into the state's set or table copies it whole each time (see
                // `Transport.rehydrateLearnedDestinations`).
                var knownPaths = state.router.knownPaths
                var knownIdentities = state.router.knownIdentities
                for hash in destinations.keys {
                    guard let kept = state.endpoint.transport.learned[hash] else { continue }
                    knownPaths.insert(hash)
                    Self.restoreSenderIdentity(into: &knownIdentities, hash, kept.identity)
                }
                state.router.knownPaths = knownPaths
                state.router.knownIdentities = knownIdentities
                return .none

            case let .endpoint(.transport(.rehydrateKnownDestinations(destinations))):
                // A known destination outlives its path, so a contact can come back from storage
                // with no route. Its messages still have to verify: the router checks a signature
                // against `knownIdentities`, which is otherwise fed only by a live announce.
                // As above, read what Transport kept, in one pass of plain inserts into a local table.
                var knownIdentities = state.router.knownIdentities
                for hash in destinations.keys {
                    guard let kept = state.endpoint.transport.knownDestinations[hash] else { continue }
                    Self.restoreSenderIdentity(into: &knownIdentities, hash, kept.identity)
                }
                state.router.knownIdentities = knownIdentities
                return .none

            case let .endpoint(.transport(.destinationsLoaded(requested, records))):
                // The LXMF half of a load, in the same reduce as Transport's half, so nothing parked
                // can be released between the two. Transport's Scope has run: `requested` is in the
                // working set and its rows are in state as the restore rules left them.
                //
                // Applied records: the ones Transport took, by its own filter (every record in
                // full-table mode, the working set's in normal mode). Whether a learned or known row
                // was kept is read from Transport's tables after its Scope, as the restore arms above
                // do: a row it dropped (expired, future-dated) is absent unless a live one is there,
                // and a live row it kept instead is just as good a path and the same identity. Every
                // read is by a record's hash, so the cost is the chunk's, not the table's.
                let transport = state.endpoint.transport
                let workingSet = transport.workingSet
                let applied = transport.tableMode == .workingSet
                    ? records.filter { workingSet.contains($0.hash) } : records
                var peers: [Data: LearnedPeer] = [:]
                for record in applied {
                    if let peer = record.peer { peers[record.hash] = LearnedPeer(peer) }
                }
                if !peers.isEmpty {
                    var learnedPeers = state.learnedPeers
                    Self.restoreLearnedPeers(peers, into: &learnedPeers, now: date.now)
                    state.learnedPeers = learnedPeers
                }
                var knownPaths = state.router.knownPaths
                var knownIdentities = state.router.knownIdentities
                var routerChanged = false
                for record in applied {
                    if record.learned != nil, let kept = transport.learned[record.hash] {
                        knownPaths.insert(record.hash)
                        Self.restoreSenderIdentity(into: &knownIdentities, record.hash, kept.identity)
                        routerChanged = true
                    }
                    if record.known != nil, let kept = transport.knownDestinations[record.hash] {
                        Self.restoreSenderIdentity(into: &knownIdentities, record.hash, kept.identity)
                        routerChanged = true
                    }
                }
                if routerChanged {
                    state.router.knownPaths = knownPaths
                    state.router.knownIdentities = knownIdentities
                }
                // What the load answered: every requested hash, found or not, and any other applied
                // record in the working set (the full-table load requests nothing). A record outside
                // the set is applied in full-table mode but is nobody's answer.
                var answered = requested
                for record in applied where workingSet.contains(record.hash) { answered.insert(record.hash) }
                guard !answered.isEmpty else { return .none }
                // Work parked on a path is released only for a destination the load brought a path
                // for, as a live `.pathLearned` would. A destination still without one keeps waiting
                // for its announce (or its wait running out), exactly as before the load.
                var released: [Effect<Action>] = []
                for hash in answered.sorted(by: { $0.lexicographicallyPrecedes($1) })
                where state.endpoint.transport.learned[hash] != nil {
                    released.append(handOverOnPath(&state, destinationHash: hash,
                                                   pathEffects: .send(.router(.learnedPath(destinationHash: hash)))))
                }
                return .concatenate(released + [.send(.delegate(.destinationsLoaded(answered)))])

            case .endpoint(.transport(.setTableMode(.workingSet))):
                // Transport rebuilt its tables from the working set; the LXMF tables follow, rebuilt
                // from the set's members so the cost is the set's, not the table's.
                let members = state.endpoint.transport.workingSet
                var learnedPeers = SplitDictionary<Data, LearnedPeer>()
                var knownPaths = SplitSet<Data>()
                var knownIdentities = SplitDictionary<Data, Identity>()
                for hash in members {
                    if let row = state.learnedPeers[hash] { learnedPeers[hash] = row }
                    if state.router.knownPaths.contains(hash) { knownPaths.insert(hash) }
                    if let row = state.router.knownIdentities[hash] { knownIdentities[hash] = row }
                }
                state.learnedPeers = learnedPeers
                state.router.knownPaths = knownPaths
                state.router.knownIdentities = knownIdentities
                return .none

            case let .endpoint(.transport(.removeFromWorkingSet(hash))):
                // Full tables keep every destination's rows, in the set or not (as Transport does).
                guard state.endpoint.transport.tableMode == .workingSet else { return .none }
                if state.learnedPeers[hash] != nil {
                    var learnedPeers = state.learnedPeers
                    learnedPeers[hash] = nil
                    state.learnedPeers = learnedPeers
                }
                if state.router.knownPaths.contains(hash) {
                    var knownPaths = state.router.knownPaths
                    knownPaths.remove(hash)
                    state.router.knownPaths = knownPaths
                }
                if state.router.knownIdentities[hash] != nil {
                    var knownIdentities = state.router.knownIdentities
                    knownIdentities[hash] = nil
                    state.router.knownIdentities = knownIdentities
                }
                return .none

            case let .endpoint(.delegate(.pathLearned(h, _))):
                // Synchronous, before the router sees anything for `h` (Transport already holds the
                // new path: its Scope ran first).
                //
                // Only for hashes the router can retry to: an `lxmf.delivery` destination (same
                // destination check as the app-data gate below) or our outbound propagation node.
                // `.pathLearned` fires for every announce from every app, and nothing prunes
                // `nextHopRetryWaits`, so refreshing unconditionally grew it with every slow-link
                // destination ever heard. Send-time refreshes remain the backstop.
                let isDeliveryDestination = state.endpoint.learned[h].map {
                    h == LXMessage.deliveryHash(identityHash: $0.identity.hash)
                } ?? false
                if isDeliveryDestination || h == state.router.outboundPropagationNode {
                    refreshNextHopRetryWait(&state, h)
                }
                var effects: [Effect<Action>] = [.send(.router(.learnedPath(destinationHash: h)))]
                if let learned = state.endpoint.learned[h] {
                    effects.append(.send(.router(.learnedIdentity(destinationHash: h, identity: learned.identity))))
                    // Mirror `LXMFDeliveryAnnounceHandler.received_announce` (Handlers.py:15-18,
                    // LXMF 1.1.0): for a delivery-destination announce, extract the app-data and
                    // store the peer's display name and stamp cost.
                    //
                    // The aspect gate is a DESTINATION check, exactly as reference does it.
                    // `Transport.py:2077-2086` (RNS 1.4.2) recomputes
                    // `hash_from_name_and_identity(handler.aspect_filter, announce_identity)` and runs
                    // the handler only when it equals the announced destination hash;
                    // `LXMFDeliveryAnnounceHandler.aspect_filter` is `"lxmf.delivery"` (Handlers.py:11).
                    // `LXMessage.deliveryHash(identityHash:)` is that same computation, and both
                    // inputs are in hand here.
                    //
                    // This gate is load-bearing in BOTH directions, and a payload-shape heuristic
                    // cannot replace it:
                    //   • `.pathLearned` fires for EVERY announce on the network, from every
                    //     application and aspect (Transport.swift, the `shouldReplace` branch), and
                    //     `LXMFAnnounceData.parse` returns non-nil for every non-empty blob — its
                    //     legacy path treats arbitrary bytes as a UTF-8 display name. Without this
                    //     check, `learnedPeers` becomes a table of every destination ever heard,
                    //     with foreign app-data misread as display names.
                    //   • Excluding propagation announces by SHAPE leaks: a 6-element PN announce
                    //     (reference's own "Insufficient peer data, likely from deprecated LXMF
                    //     version", LXMF.py:228) fails `PNAnnounce.parse` and would be stored with
                    //     its timebase uint misread as a stamp cost. Same for a PN announce whose
                    //     metadata element is an array rather than a map. The destination check has
                    //     no such family of near-misses.
                    if h == LXMessage.deliveryHash(identityHash: learned.identity.hash),
                       let appData = learned.appData,
                       let ann = LXMFAnnounceData.parse(appData) {
                        let peer = LXMFNode.LearnedPeer(
                            displayName: ann.displayName,
                            stampCost: ann.stampCost,
                            supportsCompression: ann.supportsCompression,
                            learnedAt: date.now)
                        state.learnedPeers[h] = peer
                        // The peer row goes to the store on its own; Transport saved the other two.
                        let record = DestinationStore.Record(hash: h, peer: DestinationStore.Peer(peer))
                        effects.append(.run { [destinationStore] _ in await destinationStore.save([record]) })
                    }
                }
                return handOverOnPath(&state, destinationHash: h, pathEffects: .merge(effects))

            case let .endpoint(.delegate(.pathConfirmed(h, _))):
                // An announce already taken arrived again: a hub replaying the announce of the route
                // Transport holds, or a copy that moved a route off a gone interface onto the live
                // one it came in on. For the router that is an answer: a park on `h` ends and the
                // link is tried again, counted against the establishment budget like any attempt
                // (`establishAttempts`, `LXMFDelivery.maxAttempts`), so a route that stays dead
                // still ends in `.failed`. Deliberately not `.requestPath`'s `failedRoutes` check:
                // that stops US handing back a route a link just failed on, while this is the
                // network standing by it.
                //
                // The route may now be on another interface, so the retry wait follows its next
                // hop's bitrate, as on `.pathLearned` and with the same gate. For an unmoved route
                // it is recomputed to what it was.
                let isDeliveryDestination = state.endpoint.learned[h].map {
                    h == LXMessage.deliveryHash(identityHash: $0.identity.hash)
                } ?? false
                if isDeliveryDestination || h == state.router.outboundPropagationNode {
                    refreshNextHopRetryWait(&state, h)
                }
                // Nothing else `.pathLearned` does: no announce arrived. `learnedPeers` (last heard,
                // name, stamp cost) keeps what the last fresh announce wrote, as reference's
                // delivery announce handler is not called for a replay (RNS 1.6 Transport.py:2579,
                // 2756-2801). The identity is the one the route already carried (the router got it
                // with the announce, or `rehydrateLearnedDestinations` restored it). Unsent
                // hand-overs are re-stamped only by an announce bringing a cost, and this brings
                // none new.
                let learnedPath = Effect<Action>.send(.router(.learnedPath(destinationHash: h)))
                // A send in the first-contact cost wait (`waitingForPeerCost`) goes now. It waited
                // because no route was held, so no cost could be known; a route is held now, and its
                // announce's app data carries the cost. Reference runs its delivery announce handler
                // on such a copy (it forgot the path's blobs with the path) and makes a message
                // waiting for its path due at once (LXMF 1.3.0 Handlers.py:15-32). The cost is read
                // from the route's app data (`deliveryStampCost`, as reference's `update_stamp_cost`,
                // Handlers.py:17-18), and `learnedPeers` is not written: no announce arrived, so the
                // peer is not "heard" now.
                guard state.waitingForPeerCost[h] != nil, state.endpoint.learned[h] != nil else { return learnedPath }
                return .concatenate(learnedPath, handOverWaitingSends(&state, destinationHash: h))

            case let .endpoint(.transport(.delegate(.pathsRemoved(hashes)))):
                // Transport removed these routes (a culled spawned interface, an expiry, a drop): the
                // router forgets them, so its next attempt asks for a path, as reference asks
                // `Transport.has_path` at every attempt (LXMRouter.py:3111).
                return .send(.router(.pathsRemoved(destinationHashes: hashes)))

            case let .router(.delegate(.messageDelivered(message, validated, method))):
                // Remember a ticket the sender gave us, first, as reference `lxmf_delivery` does
                // (LXMRouter.py:2176-2188, LXMF 1.3.0): before stamp validation and the ignore
                // check, so a ticket is kept even from a message that is then dropped. Only when the
                // signature validated: otherwise `sourceHash` is unauthenticated and anyone could
                // plant a ticket for any peer. `ticketField` has refused malformed entries.
                var ticketEffect: Effect<Action> = .none
                if validated, let entry = message.ticketField, date.now.timeIntervalSince1970 < entry.expires {
                    let ticket = Ticket(ticket: entry.ticket, expires: Date(timeIntervalSince1970: entry.expires))
                    if state.outboundTickets[message.sourceHash] != ticket {
                        state.outboundTickets[message.sourceHash] = ticket
                        // A send parked in the first-send cost wait for this peer now gets the
                        // ticket stamp at once instead of waiting out the timer, and so does every
                        // delivery-stamp job for the peer, queued or running (its search is cancelled).
                        ticketEffect = .merge(
                            .send(.delegate(.ticketReceived(destinationHash: message.sourceHash,
                                                            ticket: ticket))),
                            handOverWaitingSends(&state, destinationHash: message.sourceHash),
                            finishDeliveryStampJobsWithTicket(&state, destinationHash: message.sourceHash))
                    }
                }

                // Ignore list, reference `LXMRouter.lxmf_delivery`'s `ignored_list` check: the
                // sender's lxmf.delivery hash is on the host's list, so the message goes nowhere.
                // Sits BEFORE stamp validation so a blocked sender never costs the ~60 ms
                // workblock, and after the router's `seen` dedup, so a resend of this message is
                // reported as a duplicate rather than reaching here again. The proof already went
                // out when the packet arrived; a propagated copy is already marked downloaded.
                // `sourceHash` is unauthenticated when `validated == false`; a forged hash only
                // loses the forger's own message. Spec 2026-10-15 §1.
                if state.ignoredDestinations.contains(message.sourceHash) {
                    return ticketEffect
                }

                // Stamp validation mirrors `LXMRouter.lxmf_delivery` (LXMRouter.py:1861-1880, LXMF 1.1.0).
                //
                // Only validates when WE have configured a stamp cost (`State.deliveryStampCost != nil`).
                // The cost is OURS — `delivery_destinations[message.destination_hash].stamp_cost`, which
                // maps to `State.deliveryStampCost` we set via `setDisplayName(_, stampCost:)` — so it is
                // trusted configuration, not a wire value. No ceiling applies here (the ceiling in
                // `deliveryStampCost(_:destinationHash:)` is OUTBOUND-only, protecting against a hostile
                // peer's unauthenticated announce driving an exponential search).
                //
                // COST: O(1) in the cost parameter, but NOT free — ~3000 HKDF rounds deriving a 768 KB
                // workblock per inbound message (order 60 ms; see `LXMessage.validateStamp`), incurred
                // regardless of `signatureValidated`. Reference has the identical property
                // (LXMessage.py:288-289). This sits downstream of the router's `seen` dedup, so a
                // replayed message does not repeat the work, but a flood of distinct messages pays it
                // per message.
                //
                // Tickets first: a stamp equal to `truncated_hash(ticket + message_id)` for an unexpired
                // ticket we issued TO THIS SENDER is valid, with no workblock (reference
                // `get_inbound_tickets` + `validate_stamp`, LXMRouter.py:2192-2193, Storage.py:290-301,
                // LXMessage.py:280-301). Tickets issued to other peers are not consulted.
                //
                // The RESULT is carried on the message (`stampValid`/`stampChecked`), mirroring
                // reference's assignment pair at LXMRouter.py:1865-1869 — not added as a delegate
                // parameter, because reference keeps it on the object too (LXMessage.py:157-158) and the
                // message already reaches the app via `.messageReceived`. A message arriving with
                // `stampChecked == false` was never validated (no cost configured), which is a different
                // statement from "validated and failed"; the app can tell those apart.
                var delivered = message
                if let cost = state.deliveryStampCost {
                    let now = date.now
                    let tickets = (state.inboundTickets[message.sourceHash] ?? [])
                        .filter { $0.expires > now }.map(\.ticket)
                    let stampValid = message.validateStamp(targetCost: cost, tickets: tickets)
                    delivered = message.withStampValidation(valid: stampValid)
                    if !stampValid {
                        // Enforcement off (default): deliver anyway, matching reference's
                        // "allow anyway, since stamp enforcement is disabled" branch (LXMRouter.py:1878-1879).
                        // Enforcement on: drop, matching `return False` (LXMRouter.py:1877).
                        if state.enforceDeliveryStamps {
                            return ticketEffect    // drop — app receives nothing
                        }
                        // fall through to deliver, flagged checked-and-invalid
                    }
                }
                return .concatenate(ticketEffect,
                                    .send(.delegate(.messageReceived(message: delivered, signatureValidated: validated,
                                                                     method: method))))

            case let .router(.delegate(.messageRejected(hash, reason))):
                // A forgery-check drop is the router's business: the app is told nothing, as for a
                // duplicate. A propagated copy is already marked downloaded. It is logged, so a
                // rejection is not invisible when debugging delivery. `Data.hexString` is internal
                // to ReTiCA, so the 8-byte prefix is formatted inline.
                let prefix = hash.prefix(8).map { String(format: "%02x", $0) }.joined()
                Self.log.notice("rejected inbound message \(prefix, privacy: .public): \(String(describing: reason), privacy: .public)")
                return .none

            case let .router(.send(handedOn, _)):
                // The search for this message is over — it is the router's problem now, so it can no
                // longer be failed by `.cancelDeliveryStamps`. Reached on BOTH `deliverySend` paths:
                // the unstamped fast path (which never appended) and the completed search. Removing an
                // absent hash is a no-op, which is why no branch is needed here.
                state.inFlightDeliveryStamps.removeAll { $0 == handedOn.hash }
                state.ticketHandOversQueued.remove(handedOn.hash)
                // A fallback packs this copy, so it reuses the stamp rather than searching again.
                if handedOn.stamp != nil, state.pendingFallbacks[handedOn.hash] != nil {
                    state.pendingFallbacks[handedOn.hash] = handedOn
                }
                return reportHandedOver(&state, handedOn.hash)

            // The hand-over point of an explicit propagated send (`.sendViaPropagation`) and of a
            // fallback copy. Only a message that reported a phase earlier reports `.handedOver`.
            case let .router(.sendViaPropagation(handedOn, _)):
                return reportHandedOver(&state, handedOn.hash)

            // The message is over, so a fallback it was waiting on is not needed (a rejected
            // delivery copy ends the message without a hand-off).
            case let .router(.delegate(.deliveryFailed(hash))):
                state.directPacketReceipts[LXMFNode.directReceiptToken(hash)] = nil
                clearProgress(&state, hash)
                state.pendingFallbacks[hash] = nil
                state.preparingPhases[hash] = nil
                forgetUnstampedHandOver(&state, hash)
                return .send(.delegate(.deliveryFailed(messageHash: hash)))

            case let .router(.delegate(.deliveryRejected(hash))):
                state.directPacketReceipts[LXMFNode.directReceiptToken(hash)] = nil
                clearProgress(&state, hash)
                state.pendingFallbacks[hash] = nil
                state.preparingPhases[hash] = nil
                forgetUnstampedHandOver(&state, hash)
                return .send(.delegate(.deliveryRejected(messageHash: hash)))

            case let .router(.delegate(.deliveryCancelled(hash))):
                state.directPacketReceipts[LXMFNode.directReceiptToken(hash)] = nil
                clearProgress(&state, hash)
                state.pendingFallbacks[hash] = nil
                state.preparingPhases[hash] = nil
                forgetUnstampedHandOver(&state, hash)
                return .send(.delegate(.deliveryCancelled(messageHash: hash)))

            case let .router(.delegate(.deliveryConfirmed(hash))):
                // The propagated copy is not needed: drop one not yet started, and stop one still in
                // its stamp search (the router has already dropped its pending marker).
                state.directPacketReceipts[LXMFNode.directReceiptToken(hash)] = nil
                state.pendingFallbacks[hash] = nil
                state.preparingPhases[hash] = nil
                forgetUnstampedHandOver(&state, hash)
                let done = finishProgress(&state, .delivery(hash))
                // A delivered ticket starts the interval in which no new one is sent to that peer
                // (reference `process_outbound`, LXMRouter.py:3060-3067).
                var ticketDelivered: Effect<Action> = .none
                state.ticketMessagesAccepted.remove(hash)
                if let dest = state.ticketCarryingMessages.removeValue(forKey: hash) {
                    let at = date.now
                    state.lastTicketDeliveries[dest] = at
                    ticketDelivered = .send(.delegate(.ticketDelivered(destinationHash: dest, at: at)))
                }
                let dropped = dropStampJobs(&state) { !$0.isDelivery && $0.message.hash == hash }
                return .merge(dropped, done, ticketDelivered,
                              .send(.delegate(.deliveryConfirmed(messageHash: hash))))

            case let .router(.delegate(.propagationFallbackDue(hash))):
                // The delivery copy stalled: the router already counts the propagated copy as
                // pending (spec A2). With no message left to pack, that copy fails there instead.
                guard let message = state.pendingFallbacks.removeValue(forKey: hash) else {
                    return .send(.router(.propagatedCopyFailed(messageHash: hash)))
                }
                return startPropagatedCopy(&state, message: message)

            case let .router(.delegate(.propagationAccepted(hash))):
                if state.ticketCarryingMessages[hash] != nil { state.ticketMessagesAccepted.insert(hash) }
                let done = finishProgress(&state, .propagated(hash))
                return .merge(done, .send(.delegate(.propagationAccepted(messageHash: hash))))

            case let .router(.delegate(.propagationRefused(hash, reason))):
                state.transferProgress[.propagated(hash)] = nil
                return .send(.delegate(.propagationRefused(messageHash: hash, reason: reason)))

            case let .router(.delegate(.cancelResource(linkID))):
                // Our transfer's hash on that link names it to the session. Unknown (the router
                // started the copy but its transfer never reported): nothing on the wire to cancel.
                guard let hash = state.outboundTransfers.removeValue(forKey: linkID) else { return .none }
                return .send(.endpoint(.cancelResource(linkID: linkID, hash: hash)))

            // --- Direct-over-link: router delegates → endpoint actions ---
            case let .router(.delegate(.requestLink(dest))):
                state.linkRequestedAt[dest] = date.now
                state.linkRequestRoutes[dest] = state.endpoint.transport.learned[dest]
                // A direct link to an `lxmf.delivery` destination is a delivery link in reference once
                // it has delivered (backchannel, LXMRouter.py:3069-3081 → `delivery_link_established`):
                // a plain Resource back over it is held to our delivery limit. Any other link we open
                // (the propagation node's, an app's own) stays unlimited.
                if let identity = state.endpoint.recall(destinationHash: dest),
                   LXMessage.deliveryHash(identityHash: identity.hash) == dest {
                    state.endpoint.linkPlane.initiatorResourceLimits[dest] =
                        LXMFNode.bytes(kilobytes: state.deliveryTransferLimitKB)
                }
                return .send(.endpoint(.openLink(destinationHash: dest)))

            case let .router(.delegate(.rediscoverPath(dest))):
                // Reference `drop_path`, then `request_path` (LXMF 1.3.0 LXMRouter.py:3129-3134). The
                // drop is reduced before the request (one `.concatenate`), so the request finds no
                // route, and the answer, even a copy of the announce the dropped route came from, is
                // taken as the route and reported (`.pathConfirmed`). Not through `.requestPath`
                // below: that would hand the router back the route it is rediscovering.
                return .concatenate(.send(.endpoint(.transport(.dropPath(destinationHash: dest)))),
                                    .send(.endpoint(.requestPath(destinationHash: dest))))

            case let .router(.delegate(.requestPath(dest))):
                let request = Effect<Action>.send(.endpoint(.requestPath(destinationHash: dest)))
                // The router learns paths only from `.pathLearned`, but Transport may already hold a
                // usable route it never reported to the router: restored at launch, or kept after the
                // router gave up on a park. The answers to this request then cannot help: a hub replays
                // its cached copy of the announce that route came from, which never beats it, so no
                // `.pathLearned` follows and the park runs out with a good route in hand (seen on a
                // device with the propagation node, 2026-11-11). Reference has no such gap: LXMF asks
                // `RNS.Transport.has_path` directly. So report the route now, and still ask, in case
                // there is a better one. `learnedPath` opens the link from the park and is counted
                // against the establishment budget like any attempt.
                //
                // Not a route a link has just failed on: that is the router's evidence the route is
                // wrong (`.pathLostAndClosed`), and handing it straight back would retry it at once.
                // Not `.pathLearned` either: that would also refresh `learnedPeers`, telling the app
                // the peer had just announced.
                //
                // Deviation from reference, accepted (Task 2 fix round, M5): after a PATH-shaped link
                // failure (`.pathLostAndClosed`) the router forgets the route while Transport keeps
                // it, and that route is `failedRoutes[dest]`, so it is not handed back here. An
                // opportunistic send to that destination then waits for the path's answer, or the
                // path request wait, where reference (`has_path` true) sends at once on the route the
                // link failed on. Handing the route back would also reopen the link on it (the
                // router's `learnedPath` re-establishes a parked link), which is what `failedRoutes`
                // prevents. A request the router debounced does not come here either, so it gets no
                // shortcut; the answer to the earlier request serves it.
                //
                // The cost WIDENED in Task 11c: the wait and the debounce now follow the slowest
                // interface online, as reference's do (`LXMFDelivery.pathRequestWait` and
                // `.pathRequestDebounce`; LXMRouter.py:1978-1988). On TCP, BLE and the LAN both are
                // still 7 s. With a radio up, a send held back here waits up to 45.6 s (LongFast) or
                // 22.9 s (MeshCore) per pathless try, and a request debounced within 60 s gets no
                // shortcut at all, where it used to be 7 s. A route Transport learned AFTER the
                // failed link was asked is not barred (`linkRequestRoutes`, `.linkFailed`).
                guard let held = state.endpoint.transport.reachableLearned(dest), state.failedRoutes[dest] != held
                else { return request }
                return .concatenate(request, .send(.router(.learnedPath(destinationHash: dest))))

            case let .router(.delegate(.sendDirect(linkID, data, asResource))):
                // One link packet asks for a receipt, and its proof marks the message delivered:
                // reference `LXMessage.send`, DIRECT in PACKET representation (LXMessage.py:489-497,
                // `receipt.set_delivery_callback(self.__mark_delivered)`). The recipient proves every
                // delivery-link packet (LXMRouter.py:2263). `data` is our own packed message, so it
                // always unpacks; the receipt is keyed by its hash.
                guard asResource else {
                    guard let hash = LXMessage.unpack(data)?.hash else {
                        return .send(.endpoint(.sendOverLink(linkID: linkID, data: data)))
                    }
                    let pending = state.router.pendingDeliveries
                    state.directPacketReceipts = state.directPacketReceipts.filter {
                        pending[.delivery($0.value.messageHash)] != nil
                    }
                    state.directSendGeneration &+= 1
                    let generation = state.directSendGeneration
                    let key = LXMFNode.directReceiptToken(hash)
                    var receipt = state.directPacketReceipts[key]
                        ?? DirectPacketReceipt(messageHash: hash, linkID: linkID)
                    receipt.linkID = linkID
                    receipt.generation = generation
                    receipt.sends[generation] = linkID
                    state.directPacketReceipts[key] = receipt
                    let token = LXMFNode.directReceiptToken(hash, generation: generation)
                    return .send(.endpoint(.sendWithReceiptOverLink(linkID: linkID, data: data, token: token)))
                }
                // A new transfer starts on this link; its first sender progress names its hash.
                let started = startResourceTransfer(&state, linkID)
                return .merge(started, .send(.endpoint(.sendResourceOverLink(linkID: linkID, data: data))))

            case let .router(.delegate(.sendPropagated(linkID, propagationPacked))):
                let started = startResourceTransfer(&state, linkID)
                return .merge(started, .send(.endpoint(.sendResourceOverLink(linkID: linkID, data: propagationPacked))))

            case let .router(.delegate(.sendPropagatedPacket(linkID, propagationPacked, messageHash))):
                return .send(.endpoint(.sendWithReceiptOverLink(linkID: linkID, data: propagationPacked, token: messageHash)))

            case let .endpoint(.delegate(.packetDelivered(token))):
                // `LinkSession` reports a receipt only after validating the proof's signature, so this
                // is the recipient's own proof. A direct link packet's token confirms the DELIVERY
                // copy; once confirmed (or with its link gone) the token is no longer held, and a
                // later proof of a resend confirms nothing more.
                if LXMFNode.isDirectReceiptToken(token) {
                    // The proof of any send of the message confirms it, an earlier one included.
                    let key = LXMFNode.directReceiptParts(token).key
                    guard let receipt = state.directPacketReceipts.removeValue(forKey: key) else { return .none }
                    return .send(.router(.delivered(messageHash: receipt.messageHash, leg: .delivery)))
                }
                // Any other token is the message hash `sendPropagatedPacket` sent with: the PROPAGATED copy.
                return .send(.router(.delivered(messageHash: token, leg: .propagated)))

            case let .endpoint(.delegate(.packetDeliveryFailed(token))):
                // A direct link packet's receipt timing out counts nothing: the router's retry timer,
                // armed with the send, already resends it and counts the attempt, and turning this
                // into a `retryDue` too would spend two attempts per loss.
                //
                // It does tear the link down, as reference does (`__link_packet_timed_out`,
                // LXMessage.py:638-643: `packet_receipt.destination.teardown()`); the router then
                // opens a new one for the work still queued (`closed`, as reference's next pass does,
                // LXMRouter.py:3190-3207). A lost proof is the sender's only sign that the peer has
                // dropped the link: on a paced radio the link's stale time is reference's 720 s
                // (`LinkSession.State.timingRTT`), and every resend into such a half-open link was
                // lost until then.
                //
                // ANY send's loss does, while the message is unconfirmed (IS-32). Reference never has
                // two sends of one message outstanding: the router resends only after the receipt's
                // timeout, max(rtt·6, 5 ms) (Packet.py:430), set the message back to OUTBOUND
                // (LXMessage.py:643), so its teardown always follows the first lost proof. ReTiCA's
                // receipt waits 6·rtt + 11.25 s and its router resends on its own timer, max(10,
                // 16000/bitrate) s, so on a fast link (10 s against 11.25 s at rtt ≈ 0) the resend
                // always comes first. Tearing down only on the LATEST send's loss therefore never
                // happened there: every resend went into a half-open link and the message failed.
                // Closing the link the lost send went out on, with the resend in flight on it, is
                // what reference has done by then; a proof of the resend arriving after the close is
                // lost and the copy goes again on the new link, which the recipient deduplicates.
                if LXMFNode.isDirectReceiptToken(token) {
                    let (key, generation) = LXMFNode.directReceiptParts(token)
                    guard var receipt = state.directPacketReceipts[key],
                          let link = receipt.sends.removeValue(forKey: generation)
                    else { return .none }
                    if link == receipt.linkID {
                        state.directPacketReceipts[key] = nil
                    } else {
                        // A send on a link the message has since left: close that link only.
                        state.directPacketReceipts[key] = receipt
                    }
                    return .send(.endpoint(.closeLink(linkID: link)))
                }
                // A propagated packet's lost proof is not charged either (it was, as a `retryDue`,
                // so a short message failed within half a minute of silence): the router closes the
                // node link, as reference does, and the copy goes again, charged once, when the link
                // is reopened (`LXMFRouter.Action.propagatedPacketTimedOut`).
                return .send(.router(.propagatedPacketTimedOut(messageHash: token)))

            case let .endpoint(.delegate(.singlePacketDelivered(token))):
                return .send(.router(.opportunisticDelivered(messageHash: token)))

            case let .router(.delegate(.closeLink(dest))):
                guard let linkID = state.directLinks[dest] else { return .none }
                return .send(.endpoint(.closeLink(linkID: linkID)))

            case let .router(.delegate(.abandonLink(dest))):
                // Only a link still waiting for its link-request key is stopped: nothing has left this
                // node for it, so dropping it is silent. Its search is cancelled and the router told the
                // link is gone (it re-establishes if work arrived meanwhile). A link already minted is
                // left to finish; the router, still `.establishing`, takes its outcome as usual.
                // Only the router's OWN (unowned) searches count: `abandonStampSearches` leaves an
                // owned one (a propagation peer-sync link to the same node) running, so counting it
                // would tell the router its link is gone while its minted link is still establishing.
                let plane = state.endpoint.linkPlane
                guard plane.stampingLinks.contains(where: { $0.destinationHash == dest && plane.linkOwners[$0.id] == nil })
                else { return .none }
                return .concatenate(.send(.endpoint(.linkPlane(.abandonStampSearches(destinationHash: dest)))),
                                    .send(.router(.linkClosed(destinationHash: dest))))

            // The LINKREQUEST of a link the router asked for has just been transmitted (LinkSession
            // assigns the link id and transmits in one reduction, LinkSession.swift:525-527; LinkPlane
            // reports it as `localLinkOpened`). From here it can no longer be refunded, so the router
            // arms the hand-offs its count reaches now (ruling R58). Only the router's own initiator
            // links count: an owned link (a propagation peer sync) and an accepted one are not its.
            case let .endpoint(.linkPlane(.delegate(.localLinkOpened(linkID)))):
                let plane = state.endpoint.linkPlane
                guard let link = plane.links.first(where: { $0.linkID == linkID && $0.role == .initiator }),
                      plane.linkOwners[link.id] == nil,
                      state.router.directLinks[link.destinationHash] == .establishing
                else { return .none }
                return .send(.router(.linkRequestSent(destinationHash: link.destinationHash)))

            // --- Direct-over-link: endpoint delegates → router actions ---
            case let .endpoint(.delegate(.linkEstablished(linkID, dest))):
                state.failedRoutes[dest] = nil
                state.linkRequestedAt[dest] = nil
                state.linkRequestRoutes[dest] = nil
                state.unsentLinkSearchTime[dest] = nil
                state.directLinks[dest] = linkID
                state.linkDestinations[linkID] = dest
                return .send(.router(.linkEstablished(destinationHash: dest, linkID: linkID)))

            case let .endpoint(.delegate(.linkClosed(linkID, _))):
                // The closed session took its pending receipts with it, so no proof can follow for a
                // packet sent on this link; its messages are the router's retry path's again.
                state.directPacketReceipts = state.directPacketReceipts.filter { $0.value.linkID != linkID }
                state.linkDestinations[linkID] = nil
                state.outboundTransfers[linkID] = nil
                state.inboundProgress[linkID] = nil
                state.syncPhase[linkID] = nil   // Minor-2: clear leak from a mid-phase sync death
                state.syncRequestIDs[linkID] = nil
                state.syncLinksClosing.remove(linkID)
                guard let dest = state.directLinks.first(where: { $0.value == linkID })?.key else { return .none }
                state.directLinks[dest] = nil
                return .send(.router(.linkClosed(destinationHash: dest)))

            case let .endpoint(.delegate(.linkFailed(dest, reason))):
                state.directLinks[dest] = nil
                let asked = state.linkRequestedAt.removeValue(forKey: dest)
                let tried = state.linkRequestRoutes.removeValue(forKey: dest)
                switch reason {
                case .noPath, .pathStale, .establishmentTimedOut:
                    // `.pathStale` means no LINKREQUEST left this node (a key search the interface's
                    // disconnect ended, or no reachable route at the open). The router counted an
                    // establishment attempt when it asked for the link; that attempt is refunded
                    // unless the clock has run: the unsent searches' ages add up per destination,
                    // and each full `LXMFDelivery.retryWaitSeconds` of them keeps one attempt.
                    // So disconnects with no time between them (a flapping interface, a hold and
                    // release) spend nothing (review N3), and a search the network keeps killing
                    // still costs one attempt per retry wait of clock, as it would without them.
                    var refund: Effect<Action> = .none
                    if reason == .pathStale, let asked {
                        let charge = LXMFNode.chargeUnsentLinkSearch(
                            carried: state.unsentLinkSearchTime[dest] ?? 0,
                            age: date.now.timeIntervalSince(asked))
                        state.unsentLinkSearchTime[dest] = charge.carried
                        if !charge.counts { refund = .send(.router(.refundEstablishment(destinationHash: dest))) }
                    }
                    // A route Transport learned AFTER the link was asked for (the one the link used
                    // was culled or replaced since) is not what this failure argues against: keep
                    // it, and let the router retry the link on it. Reference does the same: its next
                    // attempt asks `RNS.Transport.has_path` and opens the link on whatever path
                    // Transport holds then (LXMF 1.3.0 LXMRouter.py:3190-3207, :3215-3226). Without
                    // this the router forgot the new route and parked for it, and with reference's
                    // 60 s debounce on a slow interface (Task 11c) its path requests were not
                    // repeated, so the link copy failed with a working route in hand
                    // (`ble→meshCore silentRecently online 431+tiny`). The failed route is the one
                    // the link was asked on.
                    //
                    // "Another route" is another way out: a different interface or next hop
                    // (`LXMFNode.sameRoute`). A re-announce over the same interface and next hop only
                    // refreshes the entry the link failed on, so it is the same route and takes the
                    // park below (its own `.pathLearned` reaches the router anyway).
                    if let held = state.endpoint.transport.reachableLearned(dest),
                       !LXMFNode.sameRoute(held, tried) {
                        state.failedRoutes[dest] = tried
                        return .concatenate(refund, .send(.router(.linkClosed(destinationHash: dest))))
                    }
                    // Remember the route this failure argues against, so `.requestPath` does not hand
                    // it straight back to the router. Nil when Transport holds none: nothing to avoid.
                    state.failedRoutes[dest] = state.endpoint.transport.learned[dest]
                    // PATH-shaped failure: our route to `dest` is wrong, not the peer. Clear the
                    // router's belief that a usable path exists so `establish` parks in
                    // `.awaitingPath` (requesting a fresh path) rather than emitting `requestLink`
                    // against a route already proven dead.
                    //
                    // The park is bounded: `pathRequestTimer` plus the shared `establishAttempts`
                    // budget cap the total saga, so this is a bounded terminus — which is why an
                    // earlier un-bounded attempt (f0c4670, reverted e01f0ce) was unsafe and this
                    // is not.
                    //
                    // ONE action, deliberately. Clearing the route and closing the link must not be
                    // separable: any gap between them is a window in which an inbound `learnedPath`
                    // (a routine peer announce — see the `pathLearned` case above) re-inserts the
                    // entry just removed, so the close re-establishes against the stale route after
                    // all. A `.run` with two `await send`s opens exactly that window at its
                    // MainActor suspension point. `.pathLostAndClosed` does both in one reduction.
                    return .concatenate(refund, .send(.router(.pathLostAndClosed(destinationHash: dest))))
                case .handshakeRejected:
                    // PEER-shaped failure: the path demonstrably works (the peer replied), but
                    // the handshake proof failed to validate. Requesting a fresh path would not
                    // help — retry the link instead, on the bounded `establishAttempts` budget.
                    return .send(.router(.linkClosed(destinationHash: dest)))
                case .stampFailure:
                    // No LINKREQUEST left this node: the destination announced a link cost we could
                    // not meet (above `LinkPlane.maxLinkStampCost`, or the search timed out). The path
                    // is not in question, so do not request one. Retry the link like `.handshakeRejected`:
                    // each search is an independent random trial, so a fresh one may succeed where the
                    // last timed out, and `establishAttempts` bounds the retries, each costing at most
                    // `NetworkStamp.linkStampTimeout` of search. Reference also searches afresh: LXMF 1.3.0
                    // opens a new link per delivery attempt (LXMRouter.py:3190-3225), though it waits
                    // `DELIVERY_RETRY_WAIT` between attempts where this retries at once.
                    return .send(.router(.linkClosed(destinationHash: dest)))
                }

            case let .endpoint(.delegate(.linkDataReceived(linkID, data, packetHash))):
                // On our served lxmf.propagation link this is an offer for the node, not a message for us.
                // `LXMFServiceNode` handles proving for propagation-link packets; return early here so
                // that proving is never double-counted and delivery is not attempted for propagation data.
                guard !isServedPropagationLink(state, linkID) else { return .none }
                // On our outbound link to a propagation node a link packet is the PN's upload signal,
                // never a message: reference sets `propagation_transfer_signalling_packet` as that
                // link's packet callback (LXMRouter.py:3292). Sync answers come as link RESPONSES
                // (`.responseReceived`), so they never reach here.
                if isOutboundPropagationLink(state, linkID) {
                    guard let signal = LXMFNode.propagationSignal(data) else { return .none }
                    return .send(.router(.propagationLinkSignal(linkID: linkID, signal: signal)))
                }
                // Reference `LXMRouter.delivery_packet` (LXMRouter.py:1925-1927) calls `packet.prove()`
                // as its FIRST statement for every inbound delivery-link packet. Without this proof,
                // a reference client's `LXMessage.__link_packet_timed_out` (LXMessage.py:616-619)
                // tears the link down and retries forever, never marking the message sent.
                //
                // Scope: prove ONLY when the link terminates on OUR delivery destination. This excludes:
                //   • the served lxmf.propagation link (handled above),
                //   • our client's outbound sync link to a remote PN (linkDestinations holds the REMOTE
                //     hash there, which cannot match deliveryDestinationHash),
                //   • any link when registerDelivery was never called (deliveryDestinationHash == nil).
                //
                // Resource-framed direct messages are proved by the resource transfer protocol, so no
                // prove is needed for the `.resourceReceived` path.
                let isDeliveryLink = state.deliveryDestinationHash != nil
                    && state.linkDestinations[linkID] == state.deliveryDestinationHash
                // Our delivery hash, whichever link it came on: the router drops a message
                // addressed to anyone else.
                let ours = state.deliveryDestinationHash ?? Data()
                if isDeliveryLink {
                    return .merge(
                        .send(.endpoint(.provePacketOverLink(linkID: linkID, packetHash: packetHash))),
                        .send(.router(.received(method: .direct, destinationHash: ours, data: data))))
                }
                return .send(.router(.received(method: .direct, destinationHash: ours, data: data)))

            case let .endpoint(.delegate(.resourceReceived(linkID, data))):
                state.inboundProgress[linkID] = nil
                guard !isServedPropagationLink(state, linkID) else { return .none }
                return .send(.router(.received(method: .direct, destinationHash: state.deliveryDestinationHash ?? Data(),
                                               data: data)))

            case let .endpoint(.delegate(.resourceStarted(linkID, hash))):
                // The copy the router just started on that link is this Resource, known from the
                // moment the link takes it on: it is prepared away from the reducer and advertised
                // only afterwards, and a cancel or a failure in between has to find it.
                guard state.router.linkResourceInFlight[linkID] != nil,
                      state.outboundTransfers[linkID] == nil else { return .none }
                state.outboundTransfers[linkID] = hash
                return .none

            case let .endpoint(.delegate(.resourceConcluded(linkID, hash))):
                // Only OUR transfer on that link resolves the copy (Review Focus 1).
                guard state.outboundTransfers[linkID] == hash else { return .none }
                state.outboundTransfers[linkID] = nil
                return .send(.router(.resourceDeliveredOnLink(linkID: linkID)))

            case let .endpoint(.delegate(.resourceFailed(linkID, hash, rejected))):
                guard state.outboundTransfers[linkID] == hash else {
                    state.inboundProgress[linkID] = nil          // an inbound transfer failed
                    return .none
                }
                state.outboundTransfers[linkID] = nil
                return .send(.router(.resourceFailedOnLink(linkID: linkID, rejected: rejected)))

            case let .endpoint(.delegate(.resourceProgress(linkID, hash, role, done, total, segment, segments))):
                let activity = Effect<Action>.send(.router(.linkActivity(linkID: linkID)))
                switch role {
                case .sender:
                    guard let key = state.router.linkResourceInFlight[linkID] else { return .none }
                    if state.outboundTransfers[linkID] == nil { state.outboundTransfers[linkID] = hash }
                    guard state.outboundTransfers[linkID] == hash else { return .none }
                    let fraction = LXMFNode.outboundFraction(bytesDone: done, bytesTotal: total,
                                                             segment: segment, segments: segments)
                    return .merge(reportProgress(&state, key, fraction), activity)
                case .receiver:
                    guard !isServedPropagationLink(state, linkID) else { return activity }
                    let fraction = LXMFNode.transferFraction(bytesDone: done, bytesTotal: total,
                                                             segment: segment, segments: segments)
                    if let last = state.inboundProgress[linkID], fraction <= last { return activity }
                    state.inboundProgress[linkID] = fraction
                    let terminus = state.linkDestinations[linkID]
                    let source = terminus == state.deliveryDestinationHash
                        || terminus == state.propagationDestinationHash ? nil : terminus
                    return .merge(.send(.delegate(.inboundTransferProgress(sourceHash: source, linkID: linkID,
                                                                           fraction: fraction))),
                                  activity)
                }

            // Every terminal outcome reaches the host as one of these, from whichever branch decided
            // it. Each one sweeps every ticket-carrying message that can no longer be confirmed,
            // not only its own: a delivery copy that ends after its propagated copy was accepted
            // ends silently (the router reports no second outcome), so its message is collected
            // by the next sweep.
            case .delegate(.deliveryFailed), .delegate(.deliveryRejected), .delegate(.deliveryCancelled),
                 .delegate(.deliveryConfirmed), .delegate(.propagationAccepted):
                sweepTicketCarryingMessages(&state)
                return .none

            // --- Did the hub hear our delivery announce? (`AnnounceProbe`) ---
            // Armed at the delivery announce on an interface: registration (here, once Transport
            // holds the destination, so the announce that follows can go out), a connect while
            // registered, and a host announce. Ended at disconnect, stop and deregistration.
            case let .endpoint(.transport(.registerLocalDestination(destination, _))):
                guard destination.hash == state.deliveryDestinationHash else { return .none }
                return armAnnounceProbes(&state, Array(state.endpoint.transport.interfaces.keys))

            case let .endpoint(.transport(.interfaceConnected(id, _))):
                // Every connect is a new connection to the hub, with its own probe and budget, even
                // without an `interfaceDisconnected` before it: a `.connect` on a TCP slot that is
                // already online redials, and `TransportEndpoint` reports no disconnect for that.
                // Bound: only `wantsTunnel` (TCP client) interfaces are probed, and they report one
                // `interfaceConnected` per `.connected` event, i.e. per new socket; a connect sends
                // nothing itself, it only (re)starts the 75 s wait.
                return .concatenate(endAnnounceProbes(&state, [id]), armAnnounceProbe(&state, id))

            case let .endpoint(.transport(.interfaceDisconnected(id))):
                return endAnnounceProbes(&state, [id])

            case .endpoint(.stop):
                return .merge(endAnnounceProbes(&state, Array(state.announceProbes.keys)),
                              endDeferredAnnounces(&state))

            case let .endpoint(.transport(.deregisterLocalDestination(hash))):
                guard hash == state.deliveryDestinationHash else { return .none }
                return .merge(endAnnounceProbes(&state, Array(state.announceProbes.keys)),
                              endDeferredAnnounces(&state))

            // --- The governor's memory: what actually went on the air ---
            case let .endpoint(.transport(.delegate(.transmit(id, raw)))):
                recordTransmittedAnnounce(&state, on: id, raw)
                return .none

            case let .announceProbeDue(id):
                guard var probe = state.announceProbes[id], probe.phase == .waiting,
                      let delivery = state.deliveryDestinationHash,
                      state.endpoint.transport.interfaces[id] != nil else { return .none }
                probe.phase = .awaitingEcho
                probe.dueAt = transportDate.now.addingTimeInterval(LXMFNode.seconds(LXMFNode.announceEchoWindow))
                state.announceProbes[id] = probe
                return .merge(
                    .send(.endpoint(.requestPathOn(interface: id, destinationHash: delivery))),
                    .run { [clock] send in
                        try await clock.sleep(for: LXMFNode.announceEchoWindow)
                        await send(.announceEchoWindowElapsed(id))
                    }
                    .cancellable(id: CancelID.announceProbe(id), cancelInFlight: true))

            case let .endpoint(.transport(.delegate(.ownAnnounceEchoed(hash, id)))):
                // The hub on `id` holds a path to us: the steady state, the next probe
                // `steadyProbeInterval` from now, or sooner, just after the hub's cull of our last
                // full announce there (`cullProbeDelay`) where nothing quiet refreshes it. Later
                // repairs on this interface are re-armed (`State.unansweredLaterRepairs`).
                guard hash == state.deliveryDestinationHash, var probe = state.announceProbes[id] else { return .none }
                state.unansweredLaterRepairs[id] = nil
                probe.silentProbes = 0
                probe.echoed = true
                state.announceProbes[id] = probe
                var wait = LXMFNode.seconds(LXMFNode.steadyProbeInterval)
                if !state.quietAnnouncesAllowed.contains(id), let full = probe.lastFullAt {
                    let untilCull = full.addingTimeInterval(LXMFNode.cullProbeDelay).timeIntervalSince(transportDate.now)
                    if untilCull > 0 { wait = min(wait, untilCull) }
                }
                return scheduleProbe(&state, id, after: .milliseconds(Int((wait * 1000).rounded(.up))))

            case let .announceEchoWindowElapsed(id):
                // No answer: the hub does not know us. Repair (announce again there) when the
                // connection's early repairs are not spent AND the interface has had fewer than
                // `maxRepairAnnounces` early repairs in the last 30 minutes (`earlyRepairsAt`,
                // across reconnects: a flapping uplink gets two per 30 minutes, not two per
                // connection); or, by the later rule (ruling R52, any hub, answered before or not),
                // when the last repair is `minRepairInterval` old and fewer than
                // `maxUnansweredLaterRepairs` later repairs on this interface went unanswered
                // (`State.unansweredLaterRepairs`, across reconnects). Either kind only within the
                // combined budget of `maxRepairsPerWindow` (4) in any 30 minutes per interface (R57,
                // `State.repairsAt`). Then ask again after `nextProbeDelay`. The probe never stops
                // while the interface is connected.
                guard var probe = state.announceProbes[id], probe.phase == .awaitingEcho,
                      state.deliveryDestinationHash != nil else { return .none }
                let now = transportDate.now
                probe.silentProbes += 1
                let spaced = probe.lastRepairAt.map { abs(now.timeIntervalSince($0)) >= LXMFNode.minRepairInterval } ?? true
                let recent = LXMFNode.recentRepairs(state.earlyRepairsAt[id], now: now)
                let all = LXMFNode.recentRepairs(state.repairsAt[id], now: now)
                let underCap = all.count < LXMFNode.maxRepairsPerWindow
                let early = underCap && probe.repairs < LXMFNode.maxRepairAnnounces
                    && recent.count < LXMFNode.maxRepairAnnounces
                let unanswered = state.unansweredLaterRepairs[id] ?? 0
                let later = underCap && !early && spaced && unanswered < LXMFNode.maxUnansweredLaterRepairs
                let repairs = early || later
                state.earlyRepairsAt[id] = early ? recent + [now] : recent
                state.repairsAt[id] = repairs ? all + [now] : all
                if later { state.unansweredLaterRepairs[id] = unanswered + 1 }
                if repairs {
                    probe.repairs += 1
                    probe.lastRepairAt = now
                }
                state.announceProbes[id] = probe
                let next = scheduleProbe(&state, id, after: LXMFNode.nextProbeDelay(after: probe))
                guard repairs else { return next }
                // Always full (governor rule 3): the hub does not know us. Never in a second one of
                // ours already went out in.
                return .merge(governedAnnounce(&state, on: id, repair: true), next)

            case .endpoint, .router, .delegate:
                return .none
            }
        }
    }

    /// The delivery destination's announce app data. Its display name is cut to the smaller budget
    /// when the destination announces its own ratchet (`Transport.State.ownRatchets`, read when the
    /// action is handled), so the announce still fits.
    /// Reference `lxmf_propagation`'s local-delivery branch (LXMRouter.py:2852-2861): a propagated
    /// entry (`lxmf_data`, stampless) addressed to OUR delivery destination, decrypted and handed to
    /// the router as a PROPAGATED delivery. nil for an entry addressed to anyone else (no decrypt is
    /// attempted: one can scan the whole ratchet ring) and for one that does not decrypt. With our
    /// delivery destination's own ratchets enabled they are tried first and enforcement applies, as
    /// reference decrypts through `delivery_destination.decrypt`.
    ///
    /// The one path for both routes a propagated message reaches us by: a `/get` download from our
    /// propagation node, and (in `LXMFServiceNode`) a container a client or peer hands our own
    /// propagation node.
    static func propagatedDelivery(_ state: State, lxmfData: Data) -> LXMFRouter.Action? {
        guard let delivery = state.deliveryDestinationHash,
              LXMFPropagation.destinationHash(lxmfData: lxmfData) == delivery else { return nil }
        let own = state.endpoint.transport.ownRatchets[delivery]
        guard let packed = LXMFPropagation.recoverPacked(lxmfData: lxmfData, recipientIdentity: state.identity,
                                                         ratchets: own?.ring,
                                                         enforceRatchets: own?.enforce ?? false) else { return nil }
        return .received(method: .propagated, destinationHash: delivery, data: packed)
    }

    private func deliveryAnnounceAppData(_ state: State) -> Data {
        let ratchet = state.deliveryDestinationHash.map { state.endpoint.transport.ownRatchets[$0] != nil } ?? false
        return LXMFAnnounceData.pack(displayName: state.displayName, stampCost: state.deliveryStampCost,
                                     ratchet: ratchet)
    }

    // MARK: The announce governor (`fullAnnounceMinInterval`)

    private func nowSecond() -> UInt64 { UInt64(max(0, transportDate.now.timeIntervalSince1970)) }

    private func noteDeliveryAnnounceSecond(_ state: inout State, _ second: UInt64) {
        state.lastDeliveryAnnounceSecond = max(state.lastDeliveryAnnounceSecond ?? 0, second)
    }

    /// One unprompted delivery announce on `id`: at once, or, when one of ours already went out in
    /// this wall-clock second, at the start of the next (a hub would drop it otherwise). A second
    /// request while one waits joins it (the fuller kind wins: a repair makes it full, and a quiet
    /// refresh never makes a governed announce quiet).
    private func governedAnnounce(_ state: inout State, on id: InterfaceID, repair: Bool) -> Effect<Action> {
        governedAnnounce(&state, on: id, kind: repair ? .full : .governed)
    }

    private func governedAnnounce(_ state: inout State, on id: InterfaceID, kind: DeferredAnnounce) -> Effect<Action> {
        let now = transportDate.now
        if let pending = state.deferredAnnounces[id] {
            state.deferredAnnounces[id] = max(pending, kind)
            return .none
        }
        guard let last = state.lastDeliveryAnnounceSecond, nowSecond() <= last else {
            return emitGovernedAnnounce(&state, on: id, kind: kind)
        }
        // Until the next second begins; at most 1 s (a clock that went backwards cannot be waited out).
        let wait = min(1, max(0.001, Double(last) + 1 - now.timeIntervalSince1970))
        state.deferredAnnounces[id] = kind
        return .run { [clock] send in
            try await clock.sleep(for: .milliseconds(Int((wait * 1000).rounded(.up))))
            await send(.deferredAnnounceDue(id))
        }
        .cancellable(id: CancelID.deferredAnnounce(id))
    }

    /// Send the governed announce on `id` now: full or quiet by the rule (`fullAnnounceMinInterval`).
    private func emitGovernedAnnounce(_ state: inout State, on id: InterfaceID, repair: Bool) -> Effect<Action> {
        emitGovernedAnnounce(&state, on: id, kind: repair ? .full : .governed)
    }

    /// `.full`: full. `.governed`: by the governor's rule. `.quietRefresh`: quiet, and nothing at all
    /// when the host no longer allows quiet announces there (it may have revoked that while it
    /// waited out the second).
    private func emitGovernedAnnounce(_ state: inout State, on id: InterfaceID, kind: DeferredAnnounce) -> Effect<Action> {
        guard let hash = state.deliveryDestinationHash else { return .none }
        let quiet: Bool
        switch kind {
        case .full: quiet = false
        case .governed: quiet = LXMFNode.announcesQuietly(state, on: id, now: transportDate.now)
        case .quietRefresh:
            guard state.quietAnnouncesAllowed.contains(id) else { return .none }
            quiet = true
        }
        noteDeliveryAnnounceSecond(&state, nowSecond())
        return .send(.endpoint(.announceOn(interface: id, destinationHash: hash,
                                           appData: deliveryAnnounceAppData(state), quiet: quiet)))
    }

    /// The registration announce, governed on each connected interface. When every one of them gets
    /// a full announce now, it is the one broadcast it always was; with no interface connected, too
    /// (it sends nothing, but Transport records the app data and rotates the ratchet as before).
    private func governedRegistrationAnnounce(_ state: inout State) -> Effect<Action> {
        guard let hash = state.deliveryDestinationHash else { return .none }
        let ids = state.endpoint.transport.interfaces.keys.sorted { $0.rawValue < $1.rawValue }
        let now = transportDate.now
        let sameSecond = state.lastDeliveryAnnounceSecond.map { nowSecond() <= $0 } ?? false
        let allFull = !sameSecond && !ids.contains { LXMFNode.announcesQuietly(state, on: $0, now: now) }
        guard !allFull, !ids.isEmpty else {
            noteDeliveryAnnounceSecond(&state, nowSecond())
            return .send(.endpoint(.announce(destinationHash: hash, appData: deliveryAnnounceAppData(state))))
        }
        // One batch: the same-second rule is about announces before it, not between its interfaces
        // (the broadcast above puts one emission second on all of them too).
        if sameSecond { return .merge(ids.map { governedAnnounce(&state, on: $0, repair: false) }) }
        return .merge(ids.map { emitGovernedAnnounce(&state, on: $0, repair: false) })
    }

    private func endDeferredAnnounces(_ state: inout State) -> Effect<Action> {
        let ids = Array(state.deferredAnnounces.keys)
        state.deferredAnnounces = [:]
        return .merge(ids.map { .cancel(id: CancelID.deferredAnnounce($0)) })
    }

    /// Note a delivery announce of ours that Transport hands an interface: its emission second, and,
    /// for a full one (context NONE), that interface's `lastFullAnnounce` and content. Read from the
    /// frame, so every source counts (registration, explicit, governed, repair, a stamped announce
    /// released later); a local path response counts for the second only.
    private func recordTransmittedAnnounce(_ state: inout State, on id: InterfaceID, _ raw: Data) {
        guard let delivery = state.deliveryDestinationHash, let flags = raw.first,
              flags & 0b11 == PacketType.announce.rawValue,
              let packet = Packet(raw: raw), packet.packetType == .announce, packet.destinationHash == delivery,
              packet.payload.count >= 84 else { return }
        // Payload: public key (64), name hash (10), random hash (10: 5 random, then the emission
        // time, big-endian seconds).
        let emitted = packet.payload.dropFirst(79).prefix(5).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        noteDeliveryAnnounceSecond(&state, emitted)
        guard packet.context != .pathResponse, let content = LXMFNode.announceContentDigest(state) else { return }
        let now = transportDate.now
        let interval = Double(LXMFNode.fullAnnounceMinInterval.components.seconds)
        var at = state.lastFullAnnounce.filter { now.timeIntervalSince($0.value) < interval }
        at[id] = now
        state.lastFullAnnounceContent = state.lastFullAnnounceContent.filter { at[$0.key] != nil }
        state.lastFullAnnounceContent[id] = content
        state.lastFullAnnounce = at
        state.announceProbes[id]?.lastFullAt = now
    }

    /// Start, or restart, the wait before asking the hub on `id` whether it heard our delivery
    /// announce (`AnnounceProbe`). Only for an outbound TCP client interface (`wantsTunnel`: the
    /// uplink to a hub, as reference marks connecting TCP clients, TCPInterface.py:179, 299), while
    /// Transport holds our delivery destination. A LAN, BLE, radio or accepted-server peer link has no
    /// transport node to ask, and a request over a slow radio costs airtime. Keeps the counts (a new
    /// connection's `interfaceConnected` discards the entry first, so it starts from none). A new
    /// entry also starts the interface's quiet-refresh timer (`quietRefreshInterval`), which runs
    /// for as long as the entry lives.
    private func armAnnounceProbe(_ state: inout State, _ id: InterfaceID) -> Effect<Action> {
        guard let delivery = state.deliveryDestinationHash,
              state.endpoint.transport.localDestinations[delivery] != nil,
              state.endpoint.transport.interfaces[id]?.wantsTunnel == true
        else { return .none }
        let isNew = state.announceProbes[id] == nil
        if isNew { state.announceProbes[id] = AnnounceProbe(phase: .waiting, repairs: 0) }
        let probe = scheduleProbe(&state, id, after: LXMFNode.announceProbeDelay)
        guard isNew else { return probe }
        return .merge(probe, .run { [clock] send in
            for await _ in clock.timer(interval: LXMFNode.quietRefreshInterval) {
                await send(.quietRefreshDue(id))
            }
        }
        .cancellable(id: CancelID.quietRefresh(id), cancelInFlight: true))
    }

    /// (Re)start the probe's one timer on `id`: ask after `delay`.
    private func scheduleProbe(_ state: inout State, _ id: InterfaceID, after delay: Duration) -> Effect<Action> {
        state.announceProbes[id]?.phase = .waiting
        state.announceProbes[id]?.dueAt = transportDate.now.addingTimeInterval(LXMFNode.seconds(delay))
        return .run { [clock] send in
            try await clock.sleep(for: delay)
            await send(.announceProbeDue(id))
        }
        .cancellable(id: CancelID.announceProbe(id), cancelInFlight: true)
    }

    private func armAnnounceProbes(_ state: inout State, _ ids: [InterfaceID]) -> Effect<Action> {
        .merge(ids.map { armAnnounceProbe(&state, $0) })
    }

    /// Forget the probes on `ids` and stop their timers (the probe's and the quiet refresh's).
    private func endAnnounceProbes(_ state: inout State, _ ids: [InterfaceID]) -> Effect<Action> {
        let ended = ids.filter { state.announceProbes.removeValue(forKey: $0) != nil }
        return .merge(ended.flatMap { [.cancel(id: CancelID.announceProbe($0)), .cancel(id: CancelID.quietRefresh($0))] })
    }

    /// The `FIELD_TICKET` entry for a message this node builds to `destinationHash`, or none when
    /// issuing is off or the rule says not to include one. See `State.ticketFieldToIssue`.
    private func ticketFields(_ state: State, _ destinationHash: Data) -> [MsgPackValue.IntPair] {
        guard state.issueTickets else { return [] }
        return state.ticketFieldToIssue(destinationHash: destinationHash, now: date.now,
                                        newTicket: randomBytes(LXMessage.ticketLength))
            .map { [$0] } ?? []
    }

    /// Forget every ticket-carrying message that can no longer be confirmed delivered: the router
    /// holds no copy of it, the node is not preparing, stamping or holding it, its hand-over is not
    /// queued (`ticketHandOversQueued`), and no success for it is still on its way to this reducer.
    /// A success is unhandled while the router counts it and the node has not handled it: the
    /// confirmation removes the entry, so a router-confirmed delivery copy whose entry is still here
    /// is unhandled; a propagated copy's acceptance is handled once it is in `ticketMessagesAccepted`.
    /// So a `deliveryConfirmed` queued behind this sweep still finds its entry, even after the
    /// propagated copy was accepted.
    ///
    /// The router's outbound work and the node's waiting sends are indexed by message hash once per
    /// sweep, so a sweep is O(entries + outbound work), not their product.
    private func sweepTicketCarryingMessages(_ state: inout State) {
        guard !state.ticketCarryingMessages.isEmpty else { return }
        var held = state.router.outboundMessageHashes()
        held.formUnion(state.preparingPhases.keys)
        held.formUnion(state.inFlightDeliveryStamps)
        held.formUnion(state.pendingFallbacks.keys)
        held.formUnion(state.ticketHandOversQueued)
        for waiting in state.waitingForPeerCost.values { held.formUnion(waiting.map(\.message.hash)) }
        for hash in Array(state.ticketCarryingMessages.keys) where !held.contains(hash) {
            let successUnhandled = state.router.confirmedDeliveryCopies.contains(hash)
                || (state.router.succeededMessages.contains(hash) && !state.ticketMessagesAccepted.contains(hash))
            guard !successUnhandled else { continue }
            state.ticketCarryingMessages[hash] = nil
            state.ticketMessagesAccepted.remove(hash)
        }
    }

    /// Record the ticket `message` carries to its recipient as one we issued: remember the message
    /// so its delivery confirmation can be counted, and add a ticket not yet held to
    /// `inboundTickets`, reported as `.ticketIssued`. Only for a message from our own delivery
    /// destination with a well-formed, unexpired `FIELD_TICKET`; anything else is left alone.
    private func recordIssuedTicket(_ state: inout State, _ message: LXMessage) -> Effect<Action> {
        guard message.sourceHash == LXMessage.deliveryHash(identityHash: state.identity.hash),
              let entry = message.ticketField,
              entry.expires > date.now.timeIntervalSince1970
        else { return .none }
        let dest = message.destinationHash
        sweepTicketCarryingMessages(&state)
        state.ticketCarryingMessages[message.hash] = dest
        if state.inboundTickets[dest]?.contains(where: { $0.ticket == entry.ticket }) == true { return .none }
        let ticket = Ticket(ticket: entry.ticket, expires: Date(timeIntervalSince1970: entry.expires))
        state.inboundTickets[dest, default: []].append(ticket)
        return .send(.delegate(.ticketIssued(destinationHash: dest, ticket: ticket)))
    }

    /// The propagation stamp cost to work at, or **nil meaning "do not send via this node"**.
    ///
    /// `ann.targetStampCost` comes from the propagation node's announce app-data — element [7][0]
    /// when present, else [5][0], fractional — which is unauthenticated: any peer can advertise 64,
    /// and the search is exponential in the cost, so 64 is ~2^64 hash rounds over a 256 KB workblock.
    ///
    /// Reference (`get_outbound_propagation_cost`, LXMF 1.3.0 LXMRouter.py:494-519) clamps the value
    /// to `max(0, min(cost, STAMP_COST_CAP))`, and by Python's `min`/`max` argument order a NaN comes
    /// out of that as 0; so do negatives and -infinity. We clamp the same way, then refuse anything
    /// above `LXMFPropagation.maxPropagationStampCost` (a deliberate divergence: reference has no
    /// ceiling; see that constant for why refusing beats clamping). So a NaN, negative or -infinite
    /// cost gives 0 (a stamp at cost 0, which every stamp meets), as reference's does, and +infinity
    /// gives 100, which we refuse.
    private func propagationStampCost(_ state: State) -> Double? {
        guard let pn = state.router.outboundPropagationNode,
              let appData = state.endpoint.learned[pn]?.appData,
              let ann = PNAnnounce.parse(appData)
        else { return LXMFPropagation.defaultPropagationStampCost }
        let raw = ann.targetStampCost
        let cost = raw.isNaN ? 0 : min(max(raw, 0), Double(NetworkStamp.stampCostCap))
        guard cost <= LXMFPropagation.maxPropagationStampCost else { return nil }
        return cost
    }

    /// The copies whose propagation stamp searches `.cancelPropagationStamps` or
    /// `.setPropagationNode` abandon have failed and must be reported so — through the router's
    /// `fail`, so a message whose delivery copy is still pending is not reported failed yet.
    /// (Ruling P10: this effect is built once and shared by both call sites, not duplicated.)
    /// Messages whose delivery copy is still in its delivery-stamp search are passed along: the
    /// router cannot see that copy, and must not fail the message while it can still succeed.
    private func abandonPendingPropagatedCopies(_ state: State) -> Effect<Action> {
        guard !state.router.pendingPropagatedCopies.isEmpty else { return .none }
        return .send(.router(.abandonPendingPropagatedCopies(stillSearching: Set(state.inFlightDeliveryStamps))))
    }

    /// Start the propagated copy the router handed off with `propagationFallbackDue`: search its
    /// propagation stamp, pack it, and give it to the router. The router already counts it as
    /// pending, so a copy that can no longer be packed (the recipient's identity is unknown, or the node
    /// now advertises a cost we refuse) is failed through the router's `fail` — the message still
    /// gets its terminal outcome.
    ///
    /// **The copy carries the recipient's delivery stamp**, because a recipient enforcing stamps checks
    /// them on propagated messages too (`lxmf_propagation`, LXMRouter.py:2826-2861, LXMF 1.3.0). The
    /// delivery copy normally has one by now: a fallback only comes due after that copy reached the
    /// router, and `.router(.send)` swapped the stamped message into `pendingFallbacks`. The search here
    /// is for a cost learned since then. Retries stay stable because `ResendInfo.propagated` re-sends
    /// the packed bytes and never packs again.
    private func startPropagatedCopy(_ state: inout State, message: LXMessage) -> Effect<Action> {
        guard let recipient = state.endpoint.recall(destinationHash: message.destinationHash),
              propagationStampCost(state) != nil      // read again when the job starts
        else { return .send(.router(.propagatedCopyFailed(messageHash: message.hash))) }
        refreshOutboundPropagationNodeRetryWait(&state)
        let ts = date.now.timeIntervalSince1970
        // A ticket learned since the delivery copy left stamps the copy without a search.
        let message = ticketStamped(state, message) ?? message
        let deliveryCost = message.stamp == nil ? deliveryStampCost(state, destinationHash: message.destinationHash) : nil
        // A later job than any already queued: it waits behind them (`stampQueue`).
        return enqueueStampJob(&state, message: message,
                               work: .propagated(explicit: false, deliveryCost: deliveryCost, recipient: recipient,
                                                 timestamp: ts))
    }

    /// Give the router the identity to check a restored contact's signatures against. Only for an
    /// `lxmf.delivery` destination, the only kind a message can come from: stored tables hold every
    /// aspect ever heard, and the check also refuses a stored row whose identity does not belong
    /// to its hash. Writes into a caller-held copy of `router.knownIdentities`, so a restore of
    /// thousands of rows copies that table once, not once per row.
    private static func restoreSenderIdentity(into knownIdentities: inout SplitDictionary<Data, Identity>,
                                              _ destinationHash: Data, _ identity: Identity) {
        guard destinationHash == LXMessage.deliveryHash(identityHash: identity.hash) else { return }
        knownIdentities[destinationHash] = identity
    }

    /// Restore learned peer rows into `learnedPeers`, the rules of `.rehydrateLearnedPeers` (see the
    /// arm): a row whose `learnedAt` is non-finite, in the future or older than `stampCostExpiry` is
    /// dropped, and a restored row never replaces a live one learned at least as recently. The caller
    /// passes a local copy of the table and assigns it back once.
    static func restoreLearnedPeers(_ peers: [Data: LearnedPeer],
                                    into learnedPeers: inout SplitDictionary<Data, LearnedPeer>, now: Date) {
        for (hash, peer) in peers {
            guard peer.learnedAt.timeIntervalSinceReferenceDate.isFinite,
                  peer.learnedAt <= now,
                  now <= peer.learnedAt + LXMFNode.stampCostExpiry
            else { continue }
            if let live = learnedPeers[hash], live.learnedAt >= peer.learnedAt { continue }
            learnedPeers[hash] = peer
        }
    }

    /// Copy Transport's CURRENT next hop for `destinationHash` into the router's retry-wait table
    /// (Contract 4: LXMF retry wait = max(10, 4·MTU·8/b)). A wait equal to the default is REMOVED
    /// rather than stored, so on TCP/BLE the router's state never changes.
    ///
    /// Called where a path can appear or change (`.pathLearned`) and when a send is ACCEPTED
    /// (`deliverySend`, and the two propagated hand-overs via
    /// `refreshOutboundPropagationNodeRetryWait`), i.e. before any stamp search. The second call
    /// covers what the first cannot see: a path restored by `rehydrateLearnedDestinations` (no
    /// `pathLearned`), an interface re-registered under the same id with a new bitrate, and a next
    /// hop that has disconnected (falls back to the default). Accepted gap (spec), same class: a
    /// change DURING a retry run, or during an async stamp search (the router receives the copy
    /// only after it), is seen only at the next announce or send.
    private func refreshNextHopRetryWait(_ state: inout State, _ destinationHash: Data) {
        let bitrate = state.endpoint.transport.nextHopInterfaceProfile(destinationHash)?.bitrate
        let wait = LXMFDelivery.retryWait(nextHopBitrate: bitrate)
        let stored: Int? = wait == LXMFDelivery.retryWaitSeconds ? nil : wait
        if state.router.nextHopRetryWaits[destinationHash] != stored {
            state.router.nextHopRetryWaits[destinationHash] = stored
        }
    }

    /// Propagated retries are keyed on the PROPAGATION NODE's hash (`ResendInfo.propagated`), so a
    /// propagated send refreshes the wait for that hash, not the recipient's. No node, no-op.
    private func refreshOutboundPropagationNodeRetryWait(_ state: inout State) {
        guard let pn = state.router.outboundPropagationNode else { return }
        refreshNextHopRetryWait(&state, pn)
    }

    /// The delivery stamp cost to apply when sending to `destinationHash`, or **nil meaning
    /// "no stamp"** (no cost is known, the cost is outside reference's gate, or it exceeds the
    /// ceiling). Fractional: a peer's 8.5 is searched at 8.5.
    ///
    /// `peer.stampCost` comes from the `lxmf.delivery` announce app-data, which is unauthenticated:
    /// any reachable peer can advertise any value. The search is exponential — 64 is ~2^64 rounds
    /// over a 768 KB (3000-round) workblock — so the ceiling is mandatory. See
    /// `LXMFNode.maxDeliveryStampCost` for the ceiling and why refusing beats clamping.
    ///
    /// The cost must also pass `LXStamper.costInRange` (`0 < cost < 100`; false for NaN and
    /// infinities). `LXMFAnnounceData.parse` already applies it, but `learnedPeers` is also written
    /// by `.rehydrateLearnedPeers` from host storage, so it is checked again here, where the search
    /// starts. A cost of 0 means "no stamp required", matching reference's emit gate at
    /// `get_announce_app_data` (LXMRouter.py:1172-1174, LXMF 1.3.0): a conforming peer never emits 0.
    /// A negative cost gets no stamp, where reference's `generate_stamp` raises (RNS/Stamps.py:255).
    ///
    /// With no peer row, the cost the held route's announce carries (its app data, for a delivery
    /// destination only): reference keeps the cost of every delivery announce its handler saw
    /// (`update_stamp_cost`, LXMF 1.3.0 Handlers.py:17-18), including one taken again after its
    /// path was culled, which here is reported as `.pathConfirmed` and writes no peer row.
    private func deliveryStampCost(_ state: State, destinationHash: Data) -> Double? {
        if let peer = state.learnedPeers[destinationHash] {
            return peer.stampCost.flatMap(LXMFNode.payableDeliveryStampCost)
        }
        guard let route = state.endpoint.learned[destinationHash],
              destinationHash == LXMessage.deliveryHash(identityHash: route.identity.hash),
              let cost = route.appData.flatMap(LXMFAnnounceData.parse)?.stampCost
        else { return nil }
        return LXMFNode.payableDeliveryStampCost(cost)
    }

    /// `cost`, if it is one we stamp for: in range and within `maxDeliveryStampCost`.
    static func payableDeliveryStampCost(_ cost: Double) -> Double? {
        guard LXStamper.costInRange(cost), cost <= LXMFNode.maxDeliveryStampCost else { return nil }
        return cost
    }

    /// Hand `message` to the router, generating a delivery stamp first when the recipient has
    /// advertised a cost we are willing to pay. Shared by `.send` (which builds its own message)
    /// and `.sendMessage` (which takes the caller's) so the two cannot drift — they did drift once:
    /// stamping landed on `.send` only, while the app's sole send path is `.sendMessage`.
    ///
    /// **An existing stamp is never overwritten.** `.sendMessage` takes a caller-supplied
    /// `LXMessage` that may already carry one, and re-stamping would discard work already done and
    /// change the bytes the caller expects to send. Reference behaves identically: `get_stamp`
    /// returns the existing stamp untouched (`elif self.stamp != None: return self.stamp`,
    /// LXMessage.py:313, LXMF 1.1.0). Messages from `LXMessage.create` always have `stamp == nil`,
    /// so this check is a no-op on the `.send` path.
    ///
    /// Refusing to stamp never refuses to send: a cost of 0, or one above `maxDeliveryStampCost`,
    /// takes the guard below and hands the message on **unstamped**. The recipient may drop it if it
    /// enforces stamps; that is its choice, and it beats losing the message on our side.
    ///
    /// **A CANCELLED search is different, and it does drop the message.** `LXStamper.search` returns
    /// nil only when `Task.isCancelled`, and TCA suppresses every action sent from a cancelled effect
    /// (`Send.callAsFunction`, Effect.swift:191-194), so "send it unstamped instead" is not
    /// implementable from in here — the substitute send would be swallowed exactly like the real one.
    /// This docstring previously claimed the opposite ("an unstamped send, not a dropped message"),
    /// and the `else { stamped = message }` branch that appeared to implement it was dead code.
    /// The cancellation is reported instead by `.cancelDeliveryStamps`, which fails every hash in
    /// `State.inFlightDeliveryStamps` (appended here) through the router's `fail`.
    ///
    /// **A send with no path and no learned cost waits.** The cost arrives in the announce that
    /// brings the path, so at this point "no cost" means "not known yet", not "none required".
    /// Sending now would be unstamped, and a peer enforcing stamps proves the packet and then drops
    /// it (LXMRouter.py:2263 and 2204, LXMF 1.3.0), so we would also report it delivered. MeshChatX
    /// enforces by default. Deliberate divergence: reference reads the cost once in `handle_outbound`
    /// (LXMRouter.py:2080-2084) and has this gap. A path we already hold means we did hear the
    /// announce, so an absent cost really is absent and nothing waits.
    private func deliverySend(_ state: inout State, message: LXMessage, method: LXMFRouter.DeliveryMethod,
                              waitForUnknownCost: Bool = true) -> Effect<Action> {
        refreshNextHopRetryWait(&state, message.destinationHash)
        let dest = message.destinationHash
        // A ticket from the peer replaces the stamp: no cost wait and no search, so nothing to report
        // as preparing. Before the wait, because the wait exists only to learn a cost (reference
        // `handle_outbound` applies the ticket and un-defers the stamp, LXMRouter.py:2089-2094).
        if let ticketed = ticketStamped(state, message) {
            return handOverNow(&state, ticketed, method)
        }
        if waitForUnknownCost, message.stamp == nil, state.learnedPeers[dest] == nil, state.endpoint.learned[dest] == nil {
            return waitForPeerCost(&state, message: message, method: method)
        }
        guard message.stamp == nil,
              let cost = deliveryStampCost(state, destinationHash: dest)
        else { return handOverNow(&state, message, method) }
        if !state.inFlightDeliveryStamps.contains(message.hash) {
            state.inFlightDeliveryStamps.append(message.hash)
        }
        // One search at a time, oldest first: it waits in `stampQueue` behind any running search.
        return enqueueStampJob(&state, message: message, work: .delivery(method: method, cost: cost))
    }

    /// Hand `message` to the router with no preparing. Until that `.router(.send)` is reduced nothing
    /// holds the message, so a ticket-carrying one is marked as on its way (`ticketHandOversQueued`).
    private func handOverNow(_ state: inout State, _ message: LXMessage,
                             _ method: LXMFRouter.DeliveryMethod) -> Effect<Action> {
        if state.ticketCarryingMessages[message.hash] != nil { state.ticketHandOversQueued.insert(message.hash) }
        return .send(.router(.send(message: message, desiredMethod: method)))
    }

    /// Put a stamp job at the back of `stampQueue`: it starts now if no search is running (reporting
    /// `.stamping`), else it waits (reporting `.queued`). Fallback copies report neither.
    ///
    /// A message that already has a job of the same kind (delivery, or propagated) running or queued
    /// is not queued again: the existing job keeps its place, as reference's
    /// `pending_deferred_stamps[message_id] = lxm` does (LXMRouter.py:2123). A delivery job and a
    /// propagated job for one message are different work (a re-stamp and a fallback copy) and both stay.
    private func enqueueStampJob(_ state: inout State, message: LXMessage, work: StampJob.Work) -> Effect<Action> {
        let job = StampJob(serial: state.nextStampJobSerial, message: message, work: work)
        let sameWork = { (other: StampJob) in other.message.hash == message.hash && other.isDelivery == job.isDelivery }
        if state.runningStampJob.map(sameWork) == true || state.stampQueue.contains(where: sameWork) { return .none }
        state.nextStampJobSerial += 1
        guard state.runningStampJob != nil else { return startStampJob(&state, job) }
        state.stampQueue.append(job)
        return job.reportsPhases ? reportPhase(&state, message.hash, .queued) : .none
    }

    /// Start the oldest queued job, if none is running.
    private func startNextStampJob(_ state: inout State) -> Effect<Action> {
        guard state.runningStampJob == nil, !state.stampQueue.isEmpty else { return .none }
        return startStampJob(&state, state.stampQueue.removeFirst())
    }

    /// Run `job`'s search. Its result comes back as `.stampSearchEnded`; a cancelled search sends
    /// nothing (TCA drops sends from a cancelled effect), so whoever cancels it starts the next job.
    ///
    /// A propagated job reads the node's propagation stamp cost here, when it starts, as reference
    /// does (`get_outbound_propagation_cost` in `process_deferred_stamps`, LXMRouter.py:3003-3008).
    /// When the node now advertises a cost we refuse (or above our ceiling), the job fails without
    /// searching (reference fails the message when the cost is unknown) and the next job starts.
    private func startStampJob(_ state: inout State, _ job: StampJob) -> Effect<Action> {
        let propagationCost: Double
        if case .propagated = job.work {
            guard let cost = propagationStampCost(state) else {
                return .merge(failStampJob(&state, job), startNextStampJob(&state))
            }
            propagationCost = cost
        } else {
            propagationCost = 0     // unused by a delivery job
        }
        state.runningStampJob = job
        let preparing = job.reportsPhases ? reportPhase(&state, job.message.hash, .stamping) : .none
        let message = job.message, serial = job.serial
        let search: Effect<Action>
        switch job.work {
        case let .delivery(_, cost):
            search = .run { [stampGenerator] send in
                let stamp = await stampGenerator.deliveryStamp(message.hash, cost)
                await send(.stampSearchEnded(serial: serial, outcome: stamp.map { .delivery(message.withStamp($0)) }))
            }
        case let .propagated(_, deliveryCost, recipient, timestamp):
            // The recipient's ratchet as of now, as reference reads it when it packs after the stamp.
            let ratchet = state.endpoint.transport.recallRatchet(destinationHash: message.destinationHash,
                                                                 now: transportDate.now)
            search = .run { [stampGenerator] send in
                var stamped = message
                if let deliveryCost {
                    guard let stamp = await stampGenerator.deliveryStamp(message.hash, deliveryCost) else {
                        await send(.stampSearchEnded(serial: serial, outcome: nil))
                        return
                    }
                    stamped = message.withStamp(stamp)
                }
                let packed = await stampGenerator.propagationPack(stamped, recipient, ratchet, timestamp, propagationCost)
                await send(.stampSearchEnded(serial: serial,
                                             outcome: packed.map { .propagated(stamped, propagationPacked: $0) }))
            }
        }
        return .merge(preparing, search.cancellable(id: CancelID.stampSearch(serial)))
    }

    /// Remove the jobs `matching` from `stampQueue`, and stop the running job if it matches and start
    /// the next. Reports nothing: each caller reports the messages it stops as it did before the queue.
    /// Call it from the reducer branch that stops the jobs: the `.cancel(id:)` it builds cancels when
    /// it is constructed (86ee622).
    private func dropStampJobs(_ state: inout State, where matching: (StampJob) -> Bool) -> Effect<Action> {
        state.stampQueue.removeAll(where: matching)
        guard let running = state.runningStampJob, matching(running) else { return .none }
        state.runningStampJob = nil
        return .merge(.cancel(id: CancelID.stampSearch(running.serial)), startNextStampJob(&state))
    }

    /// A ticket for `dest` has just become usable (remembered from a peer's message, or restored by
    /// `.rehydrateTickets`): every delivery-stamp job for `dest`, queued or running, is finished with
    /// the ticket stamp now, and a running search is cancelled (the next job starts).
    ///
    /// Ruling (parity follow-ups Task 3), beyond reference: reference picks the ticket only in
    /// `handle_outbound` (LXMRouter.py:2089-2094, LXMF 1.3.0), so a message already deferred keeps its
    /// proof-of-work search. Only delivery jobs: a propagated job still needs its propagation stamp, so
    /// it is untouched, delivery stamp included. A copy already handed to the router is not re-stamped
    /// (nor in reference). A ticket stamp is as valid to the receiver as the search's stamp; only the
    /// work is saved.
    ///
    /// Exactly once: the job leaves the queue, or stops running, here, so it can neither start later
    /// nor hand over its search's result (`.stampSearchEnded` checks the running serial). The hand-over
    /// is the ordinary `.router(.send)`, which takes the message off `inFlightDeliveryStamps` and
    /// reports `.handedOver` after the `.queued` or `.stamping` it reported. Call it from the reducer
    /// branch: the `.cancel(id:)` inside `dropStampJobs` cancels when built (86ee622).
    private func finishDeliveryStampJobsWithTicket(_ state: inout State, destinationHash dest: Data) -> Effect<Action> {
        var finished: Set<Int> = []
        var handOvers: [Effect<Action>] = []
        for job in [state.runningStampJob].compactMap({ $0 }) + state.stampQueue
        where job.message.destinationHash == dest {
            guard case let .delivery(method, _) = job.work, let ticketed = ticketStamped(state, job.message)
            else { continue }
            finished.insert(job.serial)
            handOvers.append(.send(.router(.send(message: ticketed, desiredMethod: method))))
        }
        guard !finished.isEmpty else { return .none }
        let dropped = dropStampJobs(&state) { finished.contains($0.serial) }
        return .merge(.concatenate(handOvers), dropped)
    }

    /// A search ended without a stamp and was not cancelled, or a propagated job found no acceptable
    /// propagation cost when it started: the copy it was for has failed, reported
    /// as reference's `fail_message` would (LXMRouter.py:2996-2999, 3004-3008) for this job's message — not, as
    /// reference's cancel branches do, for whichever message is last in its queue (LXMRouter.py:2965).
    /// A delivery copy fails as a cancelled one does (through the router's `fail`), an explicit
    /// propagated send is reported `deliveryFailed`, and a fallback copy fails in the router.
    private func failStampJob(_ state: inout State, _ job: StampJob) -> Effect<Action> {
        let hash = job.message.hash
        switch job.work {
        case .delivery:
            state.inFlightDeliveryStamps.removeAll { $0 == hash }
            state.preparingPhases[hash] = nil
            state.pendingFallbacks[hash] = nil
            return .send(.router(.deliveryCopyAbandoned(messageHash: hash)))
        case .propagated(explicit: true, _, _, _):
            state.preparingPhases[hash] = nil
            return .send(.delegate(.deliveryFailed(messageHash: hash)))
        case .propagated(explicit: false, _, _, _):
            return .send(.router(.propagatedCopyFailed(messageHash: hash)))
        }
    }

    /// `message` stamped with the ticket its recipient gave us, or nil when it already has a stamp or
    /// we hold no unexpired ticket for that recipient. Reference uses a ticket while `expires > now`
    /// (`Storage.py:240-251`) and only when it is `TICKET_LENGTH` bytes (`LXMessage.py:306`). An
    /// existing stamp is kept, as everywhere on the send path (see `deliverySend`).
    private func ticketStamped(_ state: State, _ message: LXMessage) -> LXMessage? {
        guard message.stamp == nil,
              let ticket = state.outboundTickets[message.destinationHash],
              ticket.expires > date.now,
              ticket.ticket.count == LXMessage.ticketLength
        else { return nil }
        return message.withStamp(LXMessage.ticketStamp(ticket: ticket.ticket, messageHash: message.hash))
    }

    /// `deliveryPreparing` for `phase`, unless the message already reported it (once per transition).
    private func reportPhase(_ state: inout State, _ hash: Data, _ phase: PreparingPhase) -> Effect<Action> {
        guard state.preparingPhases[hash] != phase else { return .none }
        state.preparingPhases[hash] = phase
        return .send(.delegate(.deliveryPreparing(messageHash: hash, phase: phase)))
    }

    /// `.handedOver`, only for a message that reported `.waitingForPeer`, `.queued` or `.stamping`.
    private func reportHandedOver(_ state: inout State, _ hash: Data) -> Effect<Action> {
        guard state.preparingPhases.removeValue(forKey: hash) != nil else { return .none }
        return .send(.delegate(.deliveryPreparing(messageHash: hash, phase: .handedOver)))
    }

    /// The propagation stamp work was cancelled or its node changed: a message that reported
    /// `.queued` or `.stamping` for an explicit propagated send, and so is not in `inFlightDeliveryStamps`, will
    /// not reach the router, so its phase is forgotten and it is reported `deliveryFailed`, once.
    /// The router has no record of such a message before its hand-over (it is in neither
    /// `pendingPropagatedCopies` nor `inFlightDeliveryStamps`), so nothing else can report it.
    private func forgetPropagationStamping(_ state: inout State) -> Effect<Action> {
        let searching = Set(state.inFlightDeliveryStamps)
        let stranded = state.preparingPhases.keys.filter { !searching.contains($0) }
            .sorted { $0.lexicographicallyPrecedes($1) }
        for hash in stranded { state.preparingPhases[hash] = nil }
        return .merge(stranded.map { .send(.delegate(.deliveryFailed(messageHash: $0))) })
    }

    /// Whether `route` leaves the same way as `other`: the same interface and next hop. A route that
    /// is the same apart from when it was learned (a re-announce over it) is the same route.
    static func sameRoute(_ route: LearnedDestination, _ other: LearnedDestination?) -> Bool {
        guard let other else { return false }
        return route.interfaceID == other.interfaceID && route.nextHop == other.nextHop
    }

    /// Park a first send and, for the first one to this destination, start asking for a path.
    private func waitForPeerCost(_ state: inout State, message: LXMessage,
                                 method: LXMFRouter.DeliveryMethod) -> Effect<Action> {
        let dest = message.destinationHash
        if !state.inFlightDeliveryStamps.contains(message.hash) {
            state.inFlightDeliveryStamps.append(message.hash)
        }
        let alreadyAsking = state.waitingForPeerCost[dest] != nil
        if !(state.waitingForPeerCost[dest]?.contains { $0.message.hash == message.hash } ?? false) {
            state.waitingForPeerCost[dest, default: []].append(WaitingSend(message: message, method: method))
        }
        let preparing = reportPhase(&state, message.hash, .waitingForPeer)
        guard !alreadyAsking else { return preparing }
        return .merge(preparing, .send(.router(.requestPathForHost(destinationHash: dest))),
                      peerCostWaitTimer(dest, requestsLeft: LXMFNode.peerCostPathRequests - 1))
    }

    private func peerCostWaitTimer(_ dest: Data, requestsLeft: Int) -> Effect<Action> {
        .run { [clock] send in
            try await clock.sleep(for: .seconds(LXMFDelivery.pathRequestWaitSeconds))
            await send(.peerCostWaitElapsed(destinationHash: dest, requestsLeft: requestsLeft))
        }
        .cancellable(id: CancelID.peerCostWait(dest), cancelInFlight: true)
    }

    /// `dest` has a path now (an announce, or a load that brought a learned row), and `pathEffects`
    /// tell the router so. Run after any cost for `dest` is in `learnedPeers`.
    ///
    /// Copies handed over unstamped are taken back, synchronously, before the router hears about the
    /// path. Once it has one, its next retry, or a link opened for its queue, would send them as they
    /// are. The re-stamps and the waiting sends follow the router hearing about the path; their
    /// searches enter `stampQueue` in the order of these calls (re-stamps first) and run one at a time.
    private func handOverOnPath(_ state: inout State, destinationHash dest: Data,
                                pathEffects: Effect<Action>) -> Effect<Action> {
        let (withdraw, restamp) = restampUnsentHandOvers(&state, destinationHash: dest)
        return .concatenate(withdraw, pathEffects,
                            .merge(restamp, handOverWaitingSends(&state, destinationHash: dest)))
    }

    /// Send everything waiting on `dest`, stamped if a cost is now known. It does not wait again.
    ///
    /// `costMayArriveLater`: the wait ran out with no announce, so a send that goes over unstamped
    /// is remembered in `unstampedHandOvers`, to be re-stamped if the announce comes after all.
    private func handOverWaitingSends(_ state: inout State, destinationHash dest: Data,
                                      costMayArriveLater: Bool = false) -> Effect<Action> {
        guard let waiting = state.waitingForPeerCost.removeValue(forKey: dest) else { return .none }
        // `.cancel(id:)` cancels when constructed (86ee622); the guard above keeps this to a real hand-over.
        var effects: [Effect<Action>] = [.cancel(id: CancelID.peerCostWait(dest))]
        for send in waiting {
            if costMayArriveLater, send.message.stamp == nil, state.learnedPeers[dest] == nil,
               ticketStamped(state, send.message) == nil {     // a ticketed copy is stamped already
                state.unstampedHandOvers[dest, default: []].append(send)
            }
            effects.append(deliverySend(&state, message: send.message, method: send.method, waitForUnknownCost: false))
        }
        return .merge(effects)
    }

    /// At the first announce from `dest` since its sends were handed over unstamped
    /// (`unstampedHandOvers`): if it brought a cost, take back each copy the router has not sent and
    /// stamp it. Returns the take-backs, which must reach the router before it learns the path, and the
    /// stamp searches, whose results reach it as ordinary `.router(.send)`s.
    ///
    /// Why taking back is safe:
    ///  • Nothing has gone out. The sends were handed over while Transport had not learned `dest`,
    ///    which drops every send to it, and this is the first announce since (the entry is removed
    ///    here whatever the announce says). The router confirms each copy is still unsent
    ///    (`holdsUnsentDeliveryCopy`) and gives it back silently.
    ///  • One outcome. The copy is now a stamp search here, in `inFlightDeliveryStamps`, so
    ///    `.cancelOutbound` and `.cancelDeliveryStamps` reach it as they reach any search, and the
    ///    router counts it as outstanding (`withdrawnDeliveryCopies`) so a propagated copy failing
    ///    meanwhile does not end the message. Its retry budget restarts when it comes back.
    ///  • A fallback is untouched: the router keeps the message's eligibility, and `.router(.send)`
    ///    swaps the stamped copy into `pendingFallbacks`.
    private func restampUnsentHandOvers(_ state: inout State,
                                        destinationHash dest: Data) -> (withdraw: Effect<Action>, restamp: Effect<Action>) {
        guard let handed = state.unstampedHandOvers.removeValue(forKey: dest),
              deliveryStampCost(state, destinationHash: dest) != nil
        else { return (.none, .none) }
        var withdraw: [Effect<Action>] = []
        var restamp: [Effect<Action>] = []
        for send in handed where state.router.holdsUnsentDeliveryCopy(send.message.hash) {
            withdraw.append(.send(.router(.withdrawUnsentDeliveryCopy(messageHash: send.message.hash))))
            restamp.append(deliverySend(&state, message: send.message, method: send.method, waitForUnknownCost: false))
        }
        return (.concatenate(withdraw), .merge(restamp))
    }

    /// The message has ended (or been cancelled): it will not need re-stamping.
    private func forgetUnstampedHandOver(_ state: inout State, _ hash: Data) {
        for (dest, sends) in state.unstampedHandOvers where sends.contains(where: { $0.message.hash == hash }) {
            let rest = sends.filter { $0.message.hash != hash }
            state.unstampedHandOvers[dest] = rest.isEmpty ? nil : rest
        }
    }
}

// MARK: - Issuing tickets

extension LXMFNode.State {
    /// The `FIELD_TICKET` entry to put in a message YOU build to `destinationHash` before sending it
    /// with `.sendMessage`, or nil when `issueTickets` is off or no ticket should be included.
    /// Messages the node builds itself (`.send`, `.sendViaPropagation`) get theirs automatically.
    ///
    /// The ticket is part of the message's hashed, signed payload, so ask before creating it:
    ///
    /// ```swift
    /// let now = Date()
    /// let field = store.state.ticketFieldToIssue(destinationHash: peer, now: now)
    /// let message = LXMessage.create(source: identity, destinationHash: peer,
    ///                                timestamp: now.timeIntervalSince1970,
    ///                                title: title, content: content,
    ///                                fields: otherFields + (field.map { [$0] } ?? []))
    /// store.send(.sendMessage(message: message, fallbackToPropagation: true))
    /// ```
    ///
    /// This only reads state. The node records a minted ticket in `inboundTickets` (and reports
    /// `.ticketIssued`) when the message carrying it reaches `.sendMessage`, which is also where it
    /// starts watching for that message's delivery confirmation. A field asked for but never sent is
    /// never recorded, and no separate "I minted one" action exists to forget. Two messages built
    /// before either is sent can each mint a ticket; both are recorded and both stay valid.
    ///
    /// The rule is reference `generate_ticket` (`LXMRouter.py:1205-1228`, LXMF 1.3.0):
    ///  1. none if a ticket was delivered to this peer less than `LXMessage.ticketInterval` (1 day) ago;
    ///  2. else the ticket already issued to this peer with the latest expiry, if that is more than
    ///     `LXMessage.ticketRenew` (14 days) away;
    ///  3. else a new random 16-byte ticket expiring `LXMessage.ticketExpiry` (21 days) from `now`.
    ///
    /// The value is `[expires, ticket]` with `expires` a float unix time, as reference sends it.
    /// A new ticket's bytes come from `SecureRandom.bytes` (`SecRandomCopyBytes`).
    public func ticketFieldToIssue(destinationHash: Data, now: Date) -> MsgPackValue.IntPair? {
        ticketFieldToIssue(destinationHash: destinationHash, now: now,
                           newTicket: SecureRandom.bytes(LXMessage.ticketLength))
    }

    /// `ticketFieldToIssue(destinationHash:now:)` with `newTicket` as the bytes of a ticket minted now
    /// (unused when the rule reuses one or includes none). Bytes that are not `LXMessage.ticketLength`
    /// long are never minted: the result is nil where a mint would have happened.
    public func ticketFieldToIssue(destinationHash: Data, now: Date, newTicket: Data) -> MsgPackValue.IntPair? {
        guard issueTickets else { return nil }
        if let last = lastTicketDeliveries[destinationHash], now.timeIntervalSince(last) < LXMessage.ticketInterval {
            return nil
        }
        let ticket: LXMFNode.Ticket
        if let reusable = (inboundTickets[destinationHash] ?? [])
            .filter({ $0.expires > now + LXMessage.ticketRenew })
            .max(by: { $0.expires < $1.expires }) {
            ticket = reusable
        } else {
            guard newTicket.count == LXMessage.ticketLength else { return nil }
            ticket = LXMFNode.Ticket(ticket: newTicket, expires: now + LXMessage.ticketExpiry)
        }
        return .init(LXMessage.fieldTicket, .array([.double(ticket.expires.timeIntervalSince1970), .bin(ticket.ticket)]))
    }
}

extension DestinationStore.Peer {
    /// The store's copy of a learned peer row.
    public init(_ peer: LXMFNode.LearnedPeer) {
        self.init(displayName: peer.displayName, stampCost: peer.stampCost,
                  supportsCompression: peer.supportsCompression, learnedAt: peer.learnedAt)
    }
}

extension LXMFNode.LearnedPeer {
    /// A learned peer row from the store's copy.
    public init(_ peer: DestinationStore.Peer) {
        self.init(displayName: peer.displayName, stampCost: peer.stampCost,
                  supportsCompression: peer.supportsCompression, learnedAt: peer.learnedAt)
    }
}

extension LXMFNode.State {
    /// The destination's three rows as state holds them now; a part state does not hold is nil.
    public func destinationRecord(for hash: Data) -> DestinationStore.Record {
        DestinationStore.Record(hash: hash,
                                known: endpoint.transport.knownDestinations[hash],
                                learned: endpoint.transport.learned[hash],
                                peer: learnedPeers[hash].map(DestinationStore.Peer.init))
    }
}
