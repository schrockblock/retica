import Foundation
import ComposableArchitecture
import ReTiCA
import ReTiCATransport

/// LXMF inbound router (LXMF-4a): ingests inbound LXMF deliveries from any arrival method, validates
/// and de-duplicates them by `message.hash`, and surfaces each unique message once. Decoupled from
/// `TCPEndpoint` — the app forwards TCPEndpoint's delivery/announce events in as `.received`/`.learnedIdentity`.
/// Mirrors reference LXMRouter.lxmf_delivery (LXMRouter.py:1837-1919): always deliver a well-formed,
/// non-duplicate message (flagging signature validity), never drop on a bad/unknown signature.
@Reducer
public struct LXMFRouter {
    @Dependency(\.continuousClock) var clock
    private enum CancelID: Hashable {
        case retry(DeliveryKey); case idle(Data); case pathRequest(Data); case linkRetryWait(Data)
        /// An opportunistic copy's wait for its path. Apart from `retry` so that a wait the path's
        /// arrival ended, whose task had not started when it was cancelled, cannot cancel the retry
        /// timer armed by the attempt that followed (TCA registers a `.run`'s id when its task starts).
        case pathWait(DeliveryKey)
    }

    @ObservableState
    public struct State: Equatable {
        /// Dedup of already-delivered LXMF message IDs (`message.hash`). Bounded (RNS uses age-based
        /// expiry; a bounded ring is the LXMF-4a approximation).
        var seen = RingSet(capacity: 10_000)
        /// Message hashes one of whose copies has succeeded. A copy that fails LATER — even one armed
        /// after the success, as a propagated copy is once its stamp search finishes — is then not
        /// reported as `deliveryFailed`. Bounded like `seen`; see `succeededMessageMemory`.
        var succeededMessages = RingSet(capacity: LXMFRouter.succeededMessageMemory)
        /// Message hashes whose DELIVERY copy succeeded, inserted alongside `succeededMessages` (in
        /// either order relative to a propagated copy). It records only that success, not whether
        /// `LXMFNode` has handled the `deliveryConfirmed` it produced: `LXMFNode`'s ticket sweep pairs
        /// it with its own entry, which the confirmation removes. Bounded to the same capacity as
        /// `succeededMessages`, but evicts on its own, as only delivery copies are inserted. Removed by
        /// `uncancel` (a fresh send), which leaves `succeededMessages` alone.
        var confirmedDeliveryCopies = RingSet(capacity: LXMFRouter.succeededMessageMemory)
        /// Message hashes the app cancelled. A copy of one handed over later (a stamp search that
        /// finished after the cancel) is never armed. Bounded like `succeededMessages`.
        var cancelledMessages = RingSet(capacity: LXMFRouter.succeededMessageMemory)
        /// Message hashes whose delivery copy `LXMFNode` abandoned in its stamp search
        /// (`.deliveryCopyAbandoned`). A delivery copy of one handed over later is never armed; unlike
        /// `cancelledMessages`, the message's propagated copy is untouched, since it may still decide
        /// the outcome. Cleared by `uncancel` (a fresh send). Bounded like `succeededMessages`.
        var abandonedDeliveryCopies = RingSet(capacity: LXMFRouter.succeededMessageMemory)
        /// Message hashes whose propagated copy is still in `LXMFNode`'s stamp search, so not yet
        /// handed over. `isOutstanding` counts them: without this, the delivery copy running out first
        /// reported `deliveryFailed` for a message whose propagated copy was about to go out
        /// (2026-09-26 single-packet proofs spec, Amendment 3).
        public var pendingPropagatedCopies: Set<Data> = []
        /// Message hashes whose propagated copy starts only if the delivery copy stalls: at
        /// `LXMFDelivery.propagationFallbackAfterAttempts`, or at its terminal failure, the hash moves
        /// to `pendingPropagatedCopies` and `propagationFallbackDue` asks `LXMFNode` for the copy
        /// (spec Amendment A2). `isOutstanding` counts them as a propagated copy to come.
        public var fallbackEligible: Set<Data> = []
        /// sourceHash (sender's lxmf.delivery destination hash) → identity, for signature validation.
        public var knownIdentities: SplitDictionary<Data, Identity> = [:]
        /// destinationHash → direct-link state (reuse an active link, or one being established).
        public var directLinks: [Data: LinkStatus] = [:]
        /// destinationHash → we have a learned path to it. Gates direct-link establishment: with no
        /// path, request one first (RNS process_outbound, LXMRouter.py:2829-2838). Read at every
        /// opportunistic attempt too, as reference reads `Transport.has_path` (LXMRouter.py:3111), so
        /// it follows Transport: in on `.learnedPath`, out on `.pathsRemoved` (and a rediscovery).
        public var knownPaths: SplitSet<Data> = []
        /// destinationHash → messages queued until a direct link to it becomes active.
        var outboundQueue: [Data: [LXMessage]] = [:]
        /// Message hashes whose delivery copy `LXMFNode` took back (`.withdrawUnsentDeliveryCopy`) to
        /// stamp it, and has not handed over again yet. Counted as an outstanding delivery copy, so the
        /// other copy failing meanwhile does not end the message. Cleared when the copy comes back
        /// (`.send`), on `.cancelOutbound`, and on `.deliveryCopyAbandoned`.
        var withdrawnDeliveryCopies: Set<Data> = []
        /// The withdrawn copies that were queued behind a direct link: message hash → destination.
        /// Such a copy still needs that link when it comes back, so it counts as link work
        /// (`hasLinkWork`), and losing it (cancel, abandon) can leave the link with none. Cleared with
        /// `withdrawnDeliveryCopies`.
        var withdrawnLinkCopies: [Data: Data] = [:]
        /// (message.hash, copy) → in-flight send awaiting a delivery outcome (with its resend info +
        /// attempts). Keyed per COPY because `LXMFNode.sendMessage(fallbackToPropagation:)` can arm a
        /// delivery copy and a propagated copy of one message; under one key the second overwrote
        /// the first and its outcome was reported as the other's.
        public var pendingDeliveries: [DeliveryKey: PendingDelivery] = [:]
        /// linkID → the copy whose Resource is currently in flight on that link. One per link:
        /// `resourceDeliveredOnLink` / `resourceFailedOnLink` resolve exactly that copy.
        public var linkResourceInFlight: [Data: DeliveryKey] = [:]
        /// Destination (recipient or propagation node) → Resource copies waiting for its link's
        /// transfer slot, oldest first; each is `.queued` in `pendingDeliveries`. One transfer per
        /// link: `LinkSession` keeps a single split-send slot, and reference's several concurrent
        /// Resources per link is out of scope (spec §4).
        public var resourceQueue: [Data: [DeliveryKey]] = [:]
        /// linkID → message hashes whose propagated copy went out on that link as a link packet, in the
        /// order of each copy's first packet there (a resend keeps its place). The PN's
        /// `ERROR_INVALID_STAMP` signal on the link rejects the first one still awaiting its receipt
        /// (`.propagationLinkSignal`). Entries for settled copies are pruned on the next append; a
        /// link's list goes with the link (`clearDirectLink`).
        public var propagationPacketsOnLink: [Data: [Data]] = [:]
        /// The configured store-and-forward propagation node (all PROPAGATED sends link to it).
        public var outboundPropagationNode: Data? = nil
        /// PN hash → propagated messages queued until a link to the PN becomes active.
        var propagationQueue: [Data: [PropagationItem]] = [:]
        /// Set when a sync was requested but the PN link is not yet active; drained on `.linkEstablished`.
        var pendingDownloadFromPN: Bool = false
        /// `.syncFinished` closed the node link and its close has not been reported yet. That close
        /// leaves `complete` and its last result as they are (`closed`). Cleared by any close of the
        /// node's link, a link-up to it, a new sync request and a node switch, so it can never apply
        /// to a later link's close.
        var syncClosedItsLink = false
        /// Another sync is wanted once the running one ends: the app asked while a sync was in
        /// progress (or waiting for its link, or `LXMFNode` held it back during the purge), or our
        /// own close of the node link (a lost proof, a failed upload) cut a sync off. One slot: any
        /// number of such requests make one sync. Cleared whenever a sync sends its list request
        /// (`startSync`): that sync answers every request made before it, including those made while
        /// it waited for its link, so only a request made after the list request went out wants
        /// another. Consumed where the running sync ends:
        /// `.syncFinished` runs it on the same link instead of closing it; a close that ends the
        /// sync `transferFailed`, or a completed sync's link closing early, runs it on a new link a
        /// retry wait later; any other outcome (`noIdentityReceived`, `noAccess`, the give-up's
        /// `noPath` / `linkFailed`) drops it, as does a node switch. Held, the new link waits for
        /// the release like any other establishment.
        public var syncWanted = false
        /// Where the propagation node sync stands, on reference's `PR_*` scale
        /// (`LXMRouter.propagation_transfer_state`). Failure states are sticky until the next
        /// `.syncFromPropagationNode`; see `PropagationTransferState`. Every change is reported as
        /// `.delegate(.propagationTransferStateChanged)`.
        public var propagationTransferState: PropagationTransferState = .idle
        /// The number of messages the last completed sync downloaded (0 for an empty offer), as
        /// reference's `propagation_transfer_last_result`. Cleared to nil when the sync's link
        /// closes, as `acknowledge_sync_completion` does (LXMRouter.py:1875), except the close
        /// `.syncFinished` makes itself, which keeps it (see `syncClosedItsLink`).
        public var propagationTransferLastResult: Int? = nil
        /// What `.propagationTransferStateChanged` last reported; the body reports when it differs.
        var reportedTransfer = TransferReport(state: .idle, lastResult: nil)
        /// Client "have" set: transient_ids already downloaded from a PN. Drives the wants/haves split on
        /// the next offer (wants = offered we lack; haves = offered we have → PN purges). Unbounded for now.
        public var downloadedTransientIds: Set<Data> = []
        /// Consecutive failed link-establishment attempts per destination.
        ///
        /// `pendingDeliveries.attempts` bounds the retry-TIMER saga; a message sitting in
        /// `outboundQueue` is not armed with a timer until `linkEstablished` drains it, so without
        /// this counter `linkClosed -> establish -> requestLink -> linkFailed -> linkClosed` recurs
        /// forever.
        ///
        /// Two drivers reach this counter, and only one of them repeats:
        ///
        ///  • A LINK-shaped failure charges one attempt per route BELIEF. `establish` charges on
        ///    entry to its `knownPaths.contains` branch; whatever comes back then decides the rest.
        ///    A PATH-shaped answer (`.noPath` from either endpoint's `openLink`, `.pathStale` from
        ///    `BLEEndpoint.openLink`'s reachability gate, or an establishment `.timedOut`) is routed
        ///    by `LXMFNode` through `.pathLostAndClosed`, which FORGETS the route — so the next
        ///    `establish` takes the park branch and cannot charge again under that belief. Only
        ///    `.handshakeRejected` — the peer answered, so the route is fine — keeps the route, and
        ///    is therefore the one reason that charges repeatedly.
        ///  • `.pathRequestDeadline`: when `establish()` parks in `.awaitingPath` and the path
        ///    response never arrives, the park timer fires and increments this counter, re-emitting
        ///    `requestPath` until the budget is exhausted. The two establish branches therefore
        ///    share ONE budget — a destination cannot ping-pong between them to get a fresh allowance.
        ///
        /// So the ordinary unreachable-peer timeline is: at most one link attempt, then the park
        /// spends the remainder at `pathRequestWaitSeconds` intervals, ending in `deliveryFailed`.
        /// A BLE stale binding skips the link delay entirely (`openLink` gates synchronously); a
        /// silent peer pays one `LinkSession.establishmentTimeout` first. The outbound propagation
        /// node, while a propagated copy needs it, is reopened only after a retry wait
        /// (`propagationLinkRetryWaits`), so its attempts are spaced as reference spaces them.
        ///
        /// DELIBERATELY NOT STATED HERE: the wall-clock totals. This comment has been falsified
        /// three times by multiplying these constants out, because any change to `maxAttempts`,
        /// `pathRequestWaitSeconds`, `establishmentTimeout`, or the routing itself invalidates the
        /// arithmetic while leaving the prose confidently wrong. The authoritative figures are the
        /// clock advances in `establishmentTimeoutReachesRouterAndDoesNotWedgeDestination` and
        /// `routerBoundsTheAwaitingPathPark` — those are executable and cannot go stale silently.
        ///
        /// The TRADE, which is durable and worth stating: routing path-shaped failures into the
        /// park SHORTENS the deadline for both shapes relative to retrying links (the park interval
        /// is well under the establishment timeout). A peer whose reconnect-and-re-announce is
        /// slower than the park budget is now failed where a pure link-retry cycle would still have
        /// caught it. Judged the better default because the park actively SOLICITS the path with
        /// `requestPath` rather than retrying a route already known to be wrong, and because a
        /// failed message is re-sendable whereas a burned budget was not. If it proves too tight,
        /// raise `pathRequestWaitSeconds` before `maxAttempts` — the budget is shared, so raising
        /// the count also lengthens every other saga that draws on it.
        ///
        /// Queued copies are failed at the ceiling through `fail` (`deliveryFailed` unless the
        /// message's other copy is outstanding or already succeeded); a PN SYNC has no message
        /// to fail: its flag is cleared and `propagationTransferState` becomes `noPath` (the park ran
        /// out) or `linkFailed` (the establishment ceiling). See the give-up branch.
        ///
        /// Reset on `linkEstablished` — the one event that proves the destination is
        /// reachable again. Deliberately NOT reset on `learnedPath`; see that case for why a
        /// re-announce must not refresh the budget, and for the invariant tying this map to
        /// `knownPaths`.
        public var establishAttempts: [Data: Int] = [:]
        /// Propagation nodes whose link closed while a propagated copy still needed it, waiting their
        /// retry wait (`nextHopRetryWaits`, default `LXMFDelivery.retryWaitSeconds`) before the next
        /// establishment, which `.linkRetryWaitElapsed` starts. Reference schedules the next attempt
        /// `DELIVERY_RETRY_WAIT` after it finds the propagation link closed (LXMF 1.3.0
        /// LXMRouter.py:3269-3272, `schedule_attempt` 2016-2026); reopening at once spent the whole
        /// establishment budget within five establishment timeouts, so a node away for a minute was
        /// given up although it came back.
        ///
        /// While a node is here, or its link is `.establishing` or `.awaitingPath`, its propagated
        /// copies are charged no attempt by their retry timers (`.retryDue`): reference counts an
        /// attempt only when it starts a link or a path request, never while one is pending
        /// (LXMRouter.py:3273-3284). The establishment budget bounds that saga instead, and `giveUp`
        /// fails those copies with it. Every `.linkEstablished` sends the destination's retrying
        /// propagated copies at once, as reference sends a waiting message when its link comes up
        /// (`established_callback=self.process_outbound`, LXMRouter.py:3291); the charge is
        /// ReTiCA's: reference charges `delivery_attempts` only when it STARTS a link (3281-3282).
        ///
        /// The bound, per propagated copy, from the constants (`maxAttempts` = 5), by kind. Before
        /// each link-up at most 5 charged establishment steps (a link attempt or a park deadline);
        /// the sixth is `giveUp`, which fails the copy.
        ///  • Resource-sized: at most 5 uploads, one per link-up that carries it; a lost link or a
        ///    failed transfer at the fifth fails it (`orphanTransfer`, `.resourceFailedOnLink`). So at
        ///    most 5 link-ups and 25 link requests.
        ///  • Packet-sized: a dropped link fails nothing (no transfer to orphan), so it is sent 5
        ///    times and failed, without a send, at the next link-up: at most 6 link-ups (counting the
        ///    one that drained it from the queue) and 30 link requests.
        ///    `aNodeLinkThatKeepsComingUpAndDroppingStillFailsAPacketCopyAtItsBudget` pins the sends.
        ///    A lost proof is a dropped link too: its receipt timeout closes the node link and charges
        ///    nothing (`.propagatedPacketTimedOut`). At the default wait every link-up that loses its
        ///    proof costs TWO charges: its send, and the retry timer's resend at 10 s, which always
        ///    fires before the receipt deadline (`LinkSession`: 11.25 s + 6 · rtt). Worked worst case
        ///    for a node that accepts links but never proves, hand-over at 0 on an open link: sends at
        ///    0 and 10, close at 11.25 + 6r; reopened at 21.25 + 6r, up at about 21.25 + 7r, sends
        ///    there and 10 s later, close at 32.5 + 13r; reopened at 42.5 + 13r, up at about
        ///    42.5 + 14r, send; the retry at 52.5 + 14r is the sixth attempt and fails the copy. So 3
        ///    link-ups (2 new link requests), 5 packets, terminal about 52 s + 14 · rtt after the
        ///    hand-over. Reference charges per link opened and sends once per link (LXMRouter.py:
        ///    3264-3286), so the same node fails a message there after about 100 s or more (read, not
        ///    run): four links of about 21 s + 7 · rtt each, after the first send's timeout.
        /// A step usually costs the retry wait plus the establishment timeout (25 s on TCP with a 15 s
        /// timeout), so about 125 s for a node that never answers and about 10.5 minutes, plus the
        /// transfers' own timeouts, for a node whose link keeps coming up and failing every upload. A
        /// step that reopens with no path also waits out up to `pathRequestWaitSeconds` of park
        /// first: worst case about 32 s a step, so about 2.7 minutes for a node that never answers,
        /// and about 13 (Resource) or 16 (packet) minutes for one that keeps coming up and failing.
        ///
        /// Remaining differences from reference, which keeps ONE `delivery_attempts` counter per
        /// message across links (LXMRouter.py:3277-3300): (b) the node's establishment budget resets
        /// at every link-up, so up to 5 failing establishments may precede each link-up, where
        /// reference allows 4 link or path attempts in all; each link-up is still charged to the
        /// copy, so the reset cannot extend the saga past the bound above. (d) On a slow path
        /// reference lowers the limit to max(3, round(5 · 10 / rtt)) (LXMRouter.py:2025); ReTiCA
        /// keeps 5 and stretches the wait (`nextHopRetryWaits`), so with an 80 s stretched wait and,
        /// say, a 30 s establishment timeout a never-answering node fails after about 5 · 110 s ≈ 9
        /// minutes where reference fails after about 3 attempts. And ReTiCA allows `maxAttempts` = 5
        /// establishments where reference opens at most 4 links (`delivery_attempts < 5`, 3286).
        ///
        /// Bounded: only `outboundPropagationNode` is inserted, at most once (a set), each entry with
        /// one `CancelID.linkRetryWait` timer. An entry leaves when its timer fires, when `establish`
        /// runs for the node, at `.linkEstablished`, at `giveUp`, and when a cancel leaves the node
        /// with no work.
        var propagationLinkRetryWaits: Set<Data> = []
        /// destinationHash → retry wait (seconds) for copies addressed there, for destinations whose
        /// next hop is slow enough to stretch it (`LXMFDelivery.retryWait(nextHopBitrate:)`).
        /// ABSENT means `LXMFDelivery.retryWaitSeconds`: fast paths are never stored, so on TCP/BLE
        /// this map stays empty. Written by `LXMFNode`, which can read Transport; the router only reads it.
        public var nextHopRetryWaits: [Data: Int] = [:]
        /// Outbound retries are held (`setHold`): nothing can carry a message (spec Amendment A3).
        /// A retry or park deadline that runs out while held counts nothing and sends nothing: it is
        /// recorded (`retriesDueWhileHeld`, `parksDueWhileHeld`) and acted on once, at the release.
        /// New copies are armed but not sent (due at once), and establishment is deferred. So nothing
        /// fails, and no fallback hands off, while held. The one rule for every timer is at
        /// `Action.setHold`.
        ///
        /// Paths that run only on live connectivity still transmit while held — `.linkEstablished`
        /// draining its queues, a sync over an active link, `startNextQueued` — and every attempt
        /// they count is real. A transfer that started while held and is killed is refunded; one
        /// that started while connected keeps its attempt (`killedTransferCharge`, ruling R56).
        ///
        /// The contract with the app (`LXMFNode.Action.holdOutbound`):
        ///  • Hold before or after closing the sockets: the same rule counts attempts. Only when the
        ///    link is requested differs: closed before the hold, the link is re-requested at once
        ///    (that request counts only copies already due, R55); closed while held, it is
        ///    requested at the release.
        ///  • Hold for any period in which nothing can carry a message, and release when something
        ///    can. ReTiCAMsgr holds whenever no interface is connected, from launch, and releases
        ///    when one connects. While held every send stays "sending": nothing fails and nothing
        ///    falls back to the propagation node.
        ///
        public var held = false
        /// Copies whose retry is due while held: their timer ran out, or they were armed while held
        /// and never sent. No timer runs for them; the release acts on them once. Bound: a subset of
        /// `pendingDeliveries`' keys, emptied at every release.
        public var retriesDueWhileHeld: Set<DeliveryKey> = []
        /// Destinations whose path-request park deadline ran out while held. No park timer runs for
        /// them; the release runs the deadline once. Bound: destinations parked `.awaitingPath`,
        /// emptied at every release.
        public var parksDueWhileHeld: Set<Data> = []
        /// Link copies that are due while their link is not up (ruling R55). A delivery copy here
        /// has no timer and counts nothing until something goes on the wire for it: the next link
        /// request (or park path request) for its destination counts its attempt
        /// (`chargeDueLinkCopies`), and `.linkEstablished` sends it at once. A propagated copy here
        /// (due at a release with its node link down) keeps its ordinary timer, which re-arms
        /// uncharged while the link is reopened. Bound: a subset of `pendingDeliveries`' keys; an
        /// entry leaves when the copy is charged, retries or settles.
        public var dueAwaitingLink: Set<DeliveryKey> = []
        /// Per destination with a link request outstanding that counted an attempt for some copy:
        /// those copies, each with its `prepaid` before the charge. The request's transmission
        /// (`.linkRequestSent`) or, failing that, its outcome (`.linkEstablished`, or the close of the
        /// still-establishing link) concludes it: only then is its count final and the hand-off it
        /// may arm armed (ruling R58). A refund (`.refundEstablishment`: the
        /// request never left this node) gives each attempt back instead. Bound: at most one entry
        /// per destination `.establishing`, removed at the request's outcome, refund or give-up.
        public var linkRequestCharges: [Data: [DeliveryKey: Bool]] = [:]
        /// Destinations whose outstanding link request was refunded (it never left this node), so
        /// its close is not an outcome that arms hand-offs. Bound: destinations `.establishing`,
        /// removed at that close, the link-up, or give-up.
        public var refundedLinkRequests: Set<Data> = []
        /// Messages whose hand-off a link request's transmission or outcome reached while held: they
        /// hand off at the release, as nothing hands off while held. Bound: a subset of
        /// `fallbackEligible`, emptied at every release.
        public var handOffsDeferred: Set<Data> = []
        /// Destination → when this router last asked for its path (an instant of the router's
        /// clock), reference's `path_request_times` (LXMF 1.3.0 LXMRouter.py:1986-2005). A request
        /// within the debounce (`LXMFDelivery.pathRequestDebounce`: 60 s while an interface under
        /// 2000 bit/s is online, else the path request wait) of the last is not repeated
        /// (`request_path`, :1986-1999), and a destination asked for within the path request wait
        /// (`LXMFDelivery.pathRequestWait`) has a request pending (`path_request_pending`,
        /// :2001-2005), so a rediscovery waits for that answer instead of dropping the path again.
        /// Bound: entries older than the debounce are pruned at every write, as reference prunes
        /// (:1995).
        public var pathRequestTimes: [Data: AnyHashable] = [:]
        /// The lowest bitrate of the interfaces online (reference `Transport.lowest_interface_bitrate`,
        /// RNS Transport.py:708, read by LXMRouter.py:1982 and `medium_path_timeout`), which sets the
        /// path request wait and debounce above. Kept only when it moves them off their 7 s default
        /// (`LXMFDelivery.pathTimingBitrate`: under 8000 bit/s), else nil. Written by `LXMFNode` from
        /// Transport's interfaces before every router action; the router only reads it.
        public var lowestInterfaceBitrate: Int?
        public init() {}
    }

    /// How an LXMF message travels. Inbound it is the arrival path reported on `messageDelivered`:
    /// a single packet (`opportunistic`), a link packet or Resource (`direct`), or a download from a
    /// propagation node (`propagated`). Outbound, `.send` accepts `opportunistic` and `direct` only;
    /// propagated sends go through `.sendViaPropagation`.
    public enum DeliveryMethod: Equatable, Sendable { case opportunistic, direct, propagated }
    public enum LinkStatus: Equatable { case awaitingPath; case establishing; case active(linkID: Data) }

    /// Which copy of an outbound message a pending delivery tracks. `delivery` is the copy addressed
    /// to the recipient — opportunistic, or direct over a link, including an opportunistic send
    /// promoted to direct because it does not fit one packet. `propagated` is the copy handed to the
    /// outbound propagation node.
    public enum Leg: Hashable, Sendable { case delivery, propagated }

    /// Key of `pendingDeliveries` and of each copy's retry timer.
    public struct DeliveryKey: Hashable, Sendable {
        public var messageHash: Data
        public var leg: Leg
        public init(messageHash: Data, leg: Leg) {
            self.messageHash = messageHash
            self.leg = leg
        }
        public static func delivery(_ messageHash: Data) -> DeliveryKey { DeliveryKey(messageHash: messageHash, leg: .delivery) }
        public static func propagated(_ messageHash: Data) -> DeliveryKey { DeliveryKey(messageHash: messageHash, leg: .propagated) }
    }

    public enum ResendInfo: Equatable {
        case opportunistic(destinationHash: Data, payload: Data)
        case direct(destinationHash: Data, data: Data, asResource: Bool)
        case propagated(destinationHash: Data, data: Data)
    }
    /// Where a pending copy is in its life (spec §1).
    public enum Phase: Equatable, Sendable {
        /// Armed with a retry timer: opportunistic packets, link packets, and a Resource copy whose
        /// last transfer failed and is waiting for its retry.
        case retrying
        /// A Resource is in flight for this copy. No retry timer: the transfer decides the outcome,
        /// as reference does while a message is SENDING (LXMRouter.py:2788-2796).
        case transferring
        /// Waiting for its link's current Resource transfer to finish (one transfer per link).
        case queued
    }
    public struct PendingDelivery: Equatable {
        public var resend: ResendInfo
        public var attempts: Int
        public var phase: Phase
        /// A link copy whose latest attempt was counted for a request made for it (a link request,
        /// or a park's path request) and not yet for the message itself: its next send on the link
        /// is that attempt's, and counts nothing more (ruling R55; reference counts one attempt per
        /// link or path request and sends on the link it opened without counting again,
        /// LXMRouter.py:3174-3184, 3215-3231).
        public var prepaid: Bool
        /// The Resource transfer in flight for this copy started while held. Nothing could carry it,
        /// so a hold that kills it gives its attempt back (ruling R56).
        public var startedWhileHeld: Bool
        /// An opportunistic copy whose last attempt was sent while a path was known (reference
        /// `sent_on_path`, LXMRouter.py:3139). Two such attempts with no proof make the next one
        /// drop and rediscover the path (:3120-3135).
        public var sentOnPath: Bool
        /// An opportunistic copy that asked for its path and waits for it (reference `awaiting_path`,
        /// LXMRouter.py:2020, 3124): the path's arrival (`.learnedPath`) runs its next attempt at
        /// once, and its path wait timer (`CancelID.pathWait`) runs it if no path comes.
        public var awaitingPath: Bool
        /// Counted attempts this copy may make before it fails. An opportunistic copy makes
        /// reference's six: `delivery_attempts` 0 through `MAX_DELIVERY_ATTEMPTS` (5) are each
        /// processed (`<= attempt_limit`, LXMF 1.3.0 LXMRouter.py:3108) and the next fails
        /// (:3147-3149). Link and propagated copies keep `maxAttempts`, which already allows more
        /// than reference's direct rule (`delivery_attempts < attempt_limit` after counting,
        /// :3216-3220: four links). A host showing "attempt n of m" reads m here.
        public var attemptLimit: Int {
            if case .opportunistic = resend { return LXMFDelivery.opportunisticAttemptLimit }
            return LXMFDelivery.maxAttempts
        }
        /// Explicit because the synthesised memberwise init on a `public struct` is INTERNAL,
        /// which made this type public in name only — no other module could construct one.
        public init(resend: ResendInfo, attempts: Int, phase: Phase = .retrying,
                    prepaid: Bool = false, startedWhileHeld: Bool = false,
                    sentOnPath: Bool = false, awaitingPath: Bool = false) {
            self.resend = resend
            self.attempts = attempts
            self.phase = phase
            self.prepaid = prepaid
            self.startedWhileHeld = startedWhileHeld
            self.sentOnPath = sentOnPath
            self.awaitingPath = awaitingPath
        }
    }
    /// Why a copy failed for good; the terminal delegate says which.
    enum FailureReason: Equatable { case exhausted, rejected }
    /// Why a propagated copy was not attempted at all.
    public enum RefusalReason: Equatable, Sendable {
        /// Larger than the propagation node's announced per-transfer limit. Not produced by
        /// `LXMFNode` any more (reference has no sender-side check, LXMessage.py:433-451); kept so
        /// hosts that switch over the reason still compile.
        @available(*, deprecated, message: "never sent since IS-11: reference has no sender-side size check on a propagated copy (LXMessage.py:433-451)")
        case tooLargeForNode
    }
    /// Why an inbound message was dropped before delivery (`.messageRejected`).
    public enum RejectReason: Equatable, Sendable {
        /// A `.direct` or `.propagated` message whose destination is not our delivery destination,
        /// or one that arrived before any delivery destination was registered.
        case notAddressedToUs
        /// The sender's identity is known and the signature does not verify against it.
        case badSignature
    }
    public struct PropagationItem: Equatable { public var messageHash: Data; public var propagationPacked: Data }

    /// Reference's client sync states, raw values verbatim from `LXMRouter.PR_*` (lxmf 1.3.0
    /// LXMRouter.py:78-91). A CLIENT STATE space: 0xF0/0xF1 here are `noPath`/`linkFailed`, while
    /// the same bytes on the wire are `ERROR_NO_IDENTITY`/`ERROR_NO_ACCESS` (`LXMFPropagation`).
    ///
    /// Transitions follow reference (LXMRouter.py:579-621, 1096-1106, 1683-1692, 1780-1883):
    /// a sync request sets `pathRequested`, `linkEstablishing` or `requestSent`; an empty offer or a
    /// download sets `complete`; `ERROR_NO_IDENTITY` / `ERROR_NO_ACCESS` set `noIdentityReceived` /
    /// `noAccess`. When the sync's link closes: `complete` → `idle` (unless the router closed it
    /// itself for `.syncFinished`: then `complete` stays until the next sync request or a later
    /// close of a link to the node); below `linkEstablished` →
    /// `linkFailed`; from `linkEstablished` up to `complete` → `transferFailed`; anything above
    /// `complete` is kept (sticky until the next sync request).
    ///
    /// ReTiCA retries link establishment (`establishAttempts`) where reference fails on the first
    /// closed link, so `noPath` and `linkFailed` are set only where the router gives up: the park
    /// ending at `.pathRequestDeadline` gives `noPath`, the establishment ceiling `linkFailed`.
    /// `receiving` and `responseReceived` are declared but never entered: there is no response
    /// progress for link requests. `failed` is reference's catch-all, also never entered.
    public enum PropagationTransferState: UInt8, Equatable, Sendable {
        case idle = 0x00
        case pathRequested = 0x01
        case linkEstablishing = 0x02
        case linkEstablished = 0x03
        case requestSent = 0x04
        case receiving = 0x05
        case responseReceived = 0x06
        case complete = 0x07
        case noPath = 0xF0
        case linkFailed = 0xF1
        case transferFailed = 0xF2
        case noIdentityReceived = 0xF3
        case noAccess = 0xF4
        case failed = 0xFE

        /// A sync is under way: from `pathRequested` up to `responseReceived`. Every other state
        /// (`idle`, `complete` and each failure) is an outcome, and a new sync request may start
        /// from it. While this holds (or the sync still waits for its link), `.syncFromPropagationNode`
        /// does not start or restart a sync: it is remembered in `State.syncWanted` and run once
        /// when the running sync ends.
        public var isInProgress: Bool {
            rawValue >= PropagationTransferState.pathRequested.rawValue
                && rawValue < PropagationTransferState.complete.rawValue
        }
    }

    /// A propagation node's sync response that is not a usable answer, as `LXMFNode` classifies it.
    /// `noIdentity`: `ERROR_NO_IDENTITY` (0xF0). `noAccess`: `ERROR_NO_ACCESS` (0xF1). `invalid`:
    /// anything else that is not a list (another error code, nil, garbage).
    public enum SyncError: Equatable, Sendable { case noIdentity, noAccess, invalid }

    public enum Action: Equatable {
        /// Restore dedup state from a previous session so a cold-start does not re-deliver messages
        /// the router already processed, and does not re-request transient IDs already downloaded
        /// from a propagation node.
        ///
        /// **`seenHashes` — ordering is load-bearing.**
        /// Supply hashes **oldest-first** (ascending `storedAt`, matching the app's `ORDER BY storedAt`
        /// query). `seen` is a bounded `RingSet(capacity: 10_000)`: inserting more entries than the
        /// capacity evicts the oldest ones. If entries are supplied newest-first the wrong 10 000 are
        /// retained — the newest are evicted and the oldest survive, which is the opposite of what is
        /// wanted. Oldest-first ensures that eviction during rehydration matches what would have
        /// happened had those inserts been live.
        ///
        /// **`downloadedTransientIds` — unbounded growth is known, accepted, and deliberate.**
        /// This set grows without bound: every transient ID ever downloaded from a propagation node
        /// accumulates here. A cap would trade disk space against re-downloading old messages from the
        /// PN (any evicted ID would look "new" again on the next offer), and there is no field data yet
        /// to price that trade. The decision is deferred until real usage reveals how large the set
        /// grows in practice. Revisit trigger: a user report that the table is growing uncomfortably
        /// large, or operational data showing a representative steady-state size.
        case rehydrateDedup(seenHashes: [Data], downloadedTransientIds: [Data])
        /// Propagated messages for us that reached our OWN propagation node (synced in by a peer or
        /// uploaded by a client) and were delivered locally: recorded as downloaded, so a later `/get`
        /// at our outbound propagation node reports them as haves (and so purges them there) rather
        /// than fetching them again. Unlike `messagesDownloaded` it is not the end of a sync and
        /// leaves `propagationTransferState` alone. A host that persists downloaded ids persists these.
        case propagatedMessagesDeliveredLocally(transientIds: [Data])
        case learnedIdentity(destinationHash: Data, identity: Identity)
        /// `destinationHash`: for `.opportunistic`, the packet's destination, from which the message
        /// is rebuilt. For `.direct` and `.propagated`, OUR delivery destination hash (empty when none
        /// is registered); the message's own destination must equal it.
        case received(method: DeliveryMethod, destinationHash: Data, data: Data)
        case send(message: LXMessage, desiredMethod: DeliveryMethod)
        case setOutboundPropagationNode(Data?)
        case sendViaPropagation(message: LXMessage, propagationPacked: Data)
        case syncFromPropagationNode
        /// The PN's answer to the list request. An empty list completes the sync (last result 0).
        case offeredMessageList(transientIds: [Data])
        /// The PN's answer to the wanted-messages request: completes the sync (last result `count`).
        case messagesDownloaded(transientIds: [Data])
        /// `LXMFNode` has nothing more to ask on `linkID` for the sync that completed there: the
        /// offer was empty, the download brought nothing, or the node answered the purge that
        /// followed a download. If `linkID` is the current propagation node's active link, the sync
        /// is `complete`, and nothing else needs that link (`hasLinkWork`, and no propagated copy in
        /// its stamp search), the link is closed. Otherwise the link stays and its idle timer decides.
        ///
        /// A deliberate departure from reference: its client leaves the link open after a sync
        /// (`message_list_response` / `message_get_response`, LXMF 1.3 LXMRouter.py:1815-1818,
        /// 1850-1861, tear it down only on an error) and lets the node close it (`clean_links` tears
        /// an inbound propagation link down after `P_LINK_MAX_INACTIVITY`, 180 s without data,
        /// :1072-1080). Here both ends waited `linkMaxInactivitySeconds` (600 s: the client's idle
        /// timer, and a ReTiCA-hosted node's client router, which holds the inbound link), so the
        /// link sent keepalives for ten minutes after every sync.
        ///
        /// A sync wanted meanwhile (`State.syncWanted`) runs now, on this link, instead of the close.
        /// `stampingForNode`: `LXMFNode` holds a propagated copy in its stamp search, which the router
        /// cannot see; it keeps the link like any other work for the node.
        case syncFinished(linkID: Data, stampingForNode: Bool)
        /// The PN answered a sync request on `linkID` with an error or with something that is not a
        /// list. `LXMFNode` tears that link down itself. If `linkID` is the active link to the current
        /// propagation node, `noIdentity` / `noAccess` set their (sticky) state; otherwise nothing.
        case syncError(SyncError, linkID: Data)
        /// The propagation node sent `signal`, the first element of a list, as a link packet on `linkID`
        /// (reference `propagation_transfer_signalling_packet`, LXMRouter.py:3035-3048). Only
        /// `ERROR_INVALID_STAMP` does anything: the propagated copy whose packet on `linkID` is the
        /// oldest still awaiting its receipt is REJECTED. With no such packet, nothing is.
        case propagationLinkSignal(linkID: Data, signal: UInt64)
        case linkEstablished(destinationHash: Data, linkID: Data)
        case linkClosed(destinationHash: Data)
        /// A path to `destinationHash` is held now (Transport learned or confirmed one). Besides
        /// recording it in `knownPaths`, it ends the wait of every opportunistic copy waiting for
        /// that path (`PendingDelivery.awaitingPath`): the copy's next attempt runs now, as
        /// reference's delivery announce handler makes a message waiting for its path due at once
        /// (LXMF 1.3.0 Handlers.py:23-32) and `attempt_due` does on the next pass (LXMRouter.py:2014).
        case learnedPath(destinationHash: Data)
        /// Transport removed its routes to these destinations (`Transport.Action.Delegate.pathsRemoved`:
        /// a culled spawned interface, an expiry, a `.dropPath`). They leave `knownPaths`, so the next
        /// attempt for each finds no path, as reference's `RNS.Transport.has_path` does at every
        /// attempt (LXMRouter.py:3111). Nothing else changes: reference reacts at the next attempt.
        case pathsRemoved(destinationHashes: Set<Data>)
        /// The host wants `destinationHash`'s path for a message it has not handed over yet
        /// (`LXMFNode`'s wait for a first send's stamp cost). Asked through this router's debounce
        /// and recorded in `pathRequestTimes`, so it and the router's own requests for that
        /// destination share one window, as reference has only `request_path` (LXMF 1.3.0
        /// LXMRouter.py:1986-1999, called once for such a send at :2105-2108). Counts nothing.
        case requestPathForHost(destinationHash: Data)
        /// Internal: the path wait of an opportunistic copy (`LXMFDelivery.pathRequestWaitSeconds`)
        /// ran out with no path answered. Ignored unless the copy still waits for its path: an answer
        /// already ran its attempt (`learnedPath`), and its own timer may not have been cancelled in
        /// time (a `.run`'s cancel id registers only when its task starts).
        case pathWaitElapsed(messageHash: Data, leg: Leg)
        /// The link the last establishment attempt for this destination asked for never sent its
        /// request (`LXMFNode`: a `.pathStale` failure with little clock behind it): that attempt is
        /// not counted. Sent just before the `.pathLostAndClosed` it explains.
        case refundEstablishment(destinationHash: Data)
        /// The LINKREQUEST of the link this router asked for to `destinationHash` went on the wire
        /// (`LXMFNode`, from LinkPlane's `localLinkOpened`): it can no longer be refunded, so the
        /// hand-offs its count reaches are armed now (ruling R58), not at its outcome an
        /// establishment timeout later. Ignored unless the destination is `.establishing`.
        case linkRequestSent(destinationHash: Data)
        /// `linkClosed`, preceded by the inverse of `learnedPath`: forget that a usable route to
        /// `dest` exists, THEN close. Sent when a link failure was PATH-shaped — the route is
        /// falsified, so re-establishing against it is wasted budget. `establish` consequently
        /// takes its `.awaitingPath` branch and requests a fresh path.
        ///
        /// Deliberately ONE action rather than a `pathLost` + `linkClosed` pair. The pair had an
        /// ordering requirement (clear before close, or `establish` reads the stale `knownPaths`
        /// and emits `requestLink` anyway), and any gap between the two — a `.run` with two
        /// `await send`s opens a MainActor suspension — is a window in which an inbound
        /// `learnedPath` from a routine announce can re-insert the very entry just removed,
        /// restoring the pre-fix behaviour non-deterministically. Fusing them removes the window
        /// and the requirement together: there is no ordering left to get wrong.
        ///
        /// The cost of getting the old ordering wrong was a SPENT BUDGET, not a stuck destination
        /// — `establish` charges an attempt only on its `knownPaths.contains` branch, and the park
        /// branch is free. `stalePathLinkFailureRequestsAPathInsteadOfRetryingTheLink` pins that
        /// via `establishAttempts == nil`, and it remains the mutation catcher for this action:
        /// drop the `knownPaths.remove` below and it fails.
        case pathLostAndClosed(destinationHash: Data)
        /// Give the delivery copy of this message back, silently, if it has not gone out yet
        /// (`State.holdsUnsentDeliveryCopy`): `LXMFNode` learned the recipient's stamp cost after
        /// handing it over unstamped, and hands it over again stamped. Nothing is reported; the copy
        /// stays outstanding (`withdrawnDeliveryCopies`) until it comes back.
        case withdrawUnsentDeliveryCopy(messageHash: Data)
        /// A receipt for one copy of a message. The copy is named by the path that produced the
        /// receipt, never inferred from which copy was armed last.
        case delivered(messageHash: Data, leg: Leg)
        /// A single-packet proof arrived for one of this message's opportunistic packets (Transport
        /// `singlePacketDelivered`, token = message hash). Confirms the DELIVERY copy.
        case opportunisticDelivered(messageHash: Data)
        case resourceDeliveredOnLink(linkID: Data)
        /// The Resource in flight on `linkID` failed. `rejected`: the peer refused it (terminal).
        /// Otherwise the link is closed and the copy retried once, after the destination's retry wait (`nextHopRetryWaits`, default `retryWaitSeconds`).
        case resourceFailedOnLink(linkID: Data, rejected: Bool)
        /// The receipt of a link packet carrying this message's propagated copy timed out (no proof
        /// from the node). Reference `LXMessage.__link_packet_timed_out` (LXMessage.py:638-643): the
        /// link is torn down and the message returns to OUTBOUND, where an attempt is charged only
        /// when a link is opened again (LXMRouter.py:3269-3284). So nothing is charged here: the node
        /// link is closed, the copy waits uncharged while it is reopened (`.retryDue`), and the
        /// link-up sends it as its next counted attempt, exactly as after a failed Resource
        /// (`.resourceFailedOnLink`). Ignored unless the copy is still retrying with its node link up.
        case propagatedPacketTimedOut(messageHash: Data)
        /// The app cancelled this message: drop every copy, cancel a Resource in flight, report
        /// `deliveryCancelled` once — or nothing, when a copy already succeeded (that success was the
        /// message's terminal outcome). Reference `LXMRouter.cancel_outbound` (LXMRouter.py:1719-1744).
        case cancelOutbound(messageHash: Data)
        /// Resource traffic on `linkID` (either direction). Re-arms the idle timer of the
        /// destination it serves, so a long transfer never trips `linkMaxInactivitySeconds` (spec §5).
        case linkActivity(linkID: Data)
        /// `LXMFNode` started the stamp search for this message's propagated copy.
        case propagatedCopyPending(messageHash: Data)
        /// This message's propagated copy is a fallback: it is requested with `propagationFallbackDue`
        /// only if the delivery copy stalls. Send before the delivery copy is handed over.
        case markFallbackEligible(messageHash: Data)
        /// `LXMFNode`'s `.cancelDeliveryStamps` stopped this message's delivery copy in its stamp
        /// search: that copy has failed, through `fail`, with no fallback started. So `deliveryFailed`
        /// is reported only if no other copy is out and none succeeded, and a stamped copy handed
        /// over late is refused (`abandonedDeliveryCopies`).
        case deliveryCopyAbandoned(messageHash: Data)
        /// `LXMFNode` could not pack the propagated copy `propagationFallbackDue` asked for: that
        /// copy has failed, through `fail`. Ignored unless the copy is still pending.
        case propagatedCopyFailed(messageHash: Data)
        /// `LXMFNode` did not start this message's propagated copy at all (spec §6).
        case propagatedCopyRefused(messageHash: Data, reason: RefusalReason)
        /// Every propagated-copy stamp search was cancelled: those copies have failed. A message in
        /// `stillSearching` (its delivery copy is still in `LXMFNode`'s delivery-stamp search, which
        /// this router cannot see) only loses its marker: its delivery copy decides the outcome.
        case abandonPendingPropagatedCopies(stillSearching: Set<Data>)
        case retryDue(messageHash: Data, leg: Leg)
        case idleDeadline(destinationHash: Data, linkID: Data)
        case pathRequestDeadline(destinationHash: Data)
        /// The retry wait of a propagation node whose link closed with work left is over
        /// (`State.propagationLinkRetryWaits`): establish again, if a link is still needed and none
        /// is under way.
        case linkRetryWaitElapsed(destinationHash: Data)
        /// Hold (`true`) or release outbound retries; see `State.held`.
        ///
        /// **The one rule for every timer across a hold.** Held time counts toward every wait (retry,
        /// path-request park, a propagation node's retry wait): timers keep running while held. A
        /// deadline that runs out while held counts nothing and sends nothing; it is recorded and
        /// acted on ONCE, at the release, as the clock alone would have acted on it. A release never
        /// starts a full wait over and never restarts a timer that is running: a wait that has not
        /// run out goes on from where it stood. Hence (A) no starvation: a waiting copy is never
        /// stalled by the holds themselves. Nothing fails or hands off while held, so in WALL time a
        /// terminal state can come as late as the clock's own time plus the held time (a deadline
        /// that ran out inside a hold is acted on at its release); what is bounded is the work: every
        /// attempt counts only once the copy is due (one retry wait after the last), and only when
        /// something for it goes on the wire (ruling R55: the message, or a link or path request made
        /// for it), so it reaches its fallback and failure after the same number of counted attempts
        /// as the clock alone. And (B) no spend: holds and releases with no clock time between them
        /// count no attempt and fail nothing.
        ///
        /// At the release: every hand-off a link request reached while held goes
        /// (`handOffsDeferred`); every copy due while held retries (`.retryDue`) when it can transmit; a
        /// due link copy whose link is down waits for it (`dueAwaitingLink`), its attempt counted by
        /// the request for its link, and goes at once when the link comes up; every park due while
        /// held runs its deadline; every other parked destination asks for its path again without
        /// its deadline moving; and a destination whose establishment the hold deferred (no link
        /// under way, not in a node's retry wait) is established.
        case setHold(Bool)
        case delegate(Delegate)

        public enum Delegate: Equatable {
            case messageDelivered(message: LXMessage, signatureValidated: Bool, method: DeliveryMethod)
            case duplicateDropped(hash: Data)
            /// The message was dropped by a forgery check and NOT marked seen, so a genuine copy with
            /// the same hash is still delivered.
            case messageRejected(hash: Data, reason: RejectReason)
            /// `messageHash` becomes the packet's receipt token, so a proof for ANY attempt of this
            /// message comes back as `.opportunisticDelivered(messageHash:)`.
            case sendOpportunistic(destinationHash: Data, payload: Data, messageHash: Data)
            case requestLink(destinationHash: Data)
            case requestPath(destinationHash: Data)
            /// Drop the path held to `destinationHash` and ask for it again: an opportunistic copy
            /// was sent on that path twice with no proof (reference `drop_path` then `request_path`,
            /// LXMRouter.py:3120-3135). The router has already taken it out of `knownPaths`. The host
            /// drops the route in Transport BEFORE asking, so the answer is taken as a new route.
            case rediscoverPath(destinationHash: Data)
            case sendDirect(linkID: Data, data: Data, asResource: Bool)
            case sendPropagated(linkID: Data, propagationPacked: Data)
            case sendPropagatedPacket(linkID: Data, propagationPacked: Data, messageHash: Data)
            case requestMessageList(linkID: Data)
            case requestMessages(linkID: Data, wants: [Data], haves: [Data])
            case closeLink(destinationHash: Data)
            /// The link to `destinationHash` is still `.establishing` and the last work that needed it
            /// has gone (cancelled, failed, or made unnecessary by a success). The router stays
            /// `.establishing`: the host may stop that work and report `.linkClosed`, or let the
            /// establishment finish and report its outcome as usual. `LXMFNode` stops a link-request
            /// key search this way.
            case abandonLink(destinationHash: Data)
            case deliveryConfirmed(messageHash: Data)
            case propagationAccepted(messageHash: Data)
            case deliveryFailed(messageHash: Data)
            /// Every copy is over, none succeeded, and the last to fail was REJECTED by its peer.
            case deliveryRejected(messageHash: Data)
            /// The app cancelled the message. Nothing else is reported for it afterwards.
            case deliveryCancelled(messageHash: Data)
            /// Cancel our Resource in flight on `linkID` (its copy was cancelled).
            case cancelResource(linkID: Data)
            /// The propagated copy was not attempted. Not terminal: the delivery copy decides.
            case propagationRefused(messageHash: Data, reason: RefusalReason)
            /// A fallback-eligible message's delivery copy stalled: pack and hand over its propagated
            /// copy (`.sendViaPropagation`). Already marked pending. For `LXMFNode`, not the app.
            case propagationFallbackDue(messageHash: Data)
            /// `State.propagationTransferState` or `propagationTransferLastResult` changed. Once per
            /// change, with the new values.
            case propagationTransferStateChanged(PropagationTransferState, lastResult: Int?)
        }
    }

    public init() {}

    /// How many recently-succeeded message hashes `succeededMessages` remembers. A copy that fails
    /// more than this many successes later could be reported failed; far beyond any retry saga.
    static let succeededMessageMemory = 1024

    /// `transitions`, plus one `.propagationTransferStateChanged` whenever an action changed the sync
    /// state or its last result — whichever case changed it.
    public var body: some ReducerOf<Self> {
        transitions
        Reduce { state, _ in
            let current = TransferReport(state: state.propagationTransferState,
                                         lastResult: state.propagationTransferLastResult)
            guard current != state.reportedTransfer else { return .none }
            state.reportedTransfer = current
            return .send(.delegate(.propagationTransferStateChanged(current.state, lastResult: current.lastResult)))
        }
    }

    /// The sync state and last result as last reported by `.propagationTransferStateChanged`.
    struct TransferReport: Equatable {
        var state: PropagationTransferState
        var lastResult: Int?
    }

    var transitions: some ReducerOf<Self> {
        Reduce { [clock] state, action in
            /// Reference `acknowledge_sync_completion` (LXMRouter.py:1874-1883): clear the last result,
            /// and move to `failure` (or idle) only from a state up to `complete`. A state above
            /// `complete` is a failure already reported, kept until the next sync request.
            func acknowledgeSync(_ state: inout State, failure: PropagationTransferState?) {
                state.propagationTransferLastResult = nil
                if state.propagationTransferState.rawValue <= PropagationTransferState.complete.rawValue {
                    state.propagationTransferState = failure ?? .idle
                }
            }
            /// A sync waiting for its link reports how the link is coming: a path request or an
            /// establishment. Unchanged when no link is under way (held).
            func syncAwaitingLink(_ state: inout State, _ pn: Data) {
                switch state.directLinks[pn] {
                case .awaitingPath: state.propagationTransferState = .pathRequested
                case .establishing: state.propagationTransferState = .linkEstablishing
                case .active, nil: break
                }
            }
            /// Reference `clean_links` on a closed outbound propagation link (LXMRouter.py:1096-1106).
            /// One departure: from `idle` nothing changes. Reference would report `linkFailed` when a
            /// link it opened only to SEND propagated messages closes with no sync ever run; here the
            /// PN link also carries those sends, and its routine idle close is not a sync failure.
            func syncLinkClosed(_ state: inout State) {
                let current = state.propagationTransferState
                guard current != .idle else { return }
                if current == .complete {
                    acknowledgeSync(&state, failure: nil)
                } else if current.rawValue < PropagationTransferState.linkEstablished.rawValue {
                    acknowledgeSync(&state, failure: .linkFailed)
                } else if current.rawValue < PropagationTransferState.complete.rawValue {
                    acknowledgeSync(&state, failure: .transferFailed)
                } else {
                    acknowledgeSync(&state, failure: nil)
                }
            }
            /// A sync starts on `linkID`: its list request goes out. Every request made before this
            /// one is answered by it, so a sync wanted meanwhile (`syncWanted`) is satisfied here; only
            /// a request made after the list request has gone out wants another. The one place a
            /// list request is sent: a request on an open link, a link-up draining a waiting sync,
            /// and a wanted sync run at `.syncFinished`.
            func startSync(_ state: inout State, on linkID: Data) -> Effect<Action> {
                state.syncWanted = false
                state.propagationTransferState = .requestSent
                return .send(.delegate(.requestMessageList(linkID: linkID)))
            }
            /// We are about to close `dest`'s link for a copy's sake (a lost proof, a failed upload). A
            /// sync running on it is cut off by that, through no fault of the node: it is wanted again,
            /// and runs once on the link reopened for the copy (`closed`).
            func syncCutOffByOurClose(_ state: inout State, _ dest: Data) {
                guard dest == state.outboundPropagationNode, state.propagationTransferState.isInProgress,
                      !state.pendingDownloadFromPN else { return }
                state.syncWanted = true
            }
            func retryTimer(_ key: DeliveryKey, _ seconds: Int) -> Effect<Action> {
                .run { send in
                    try await clock.sleep(for: .seconds(seconds))
                    await send(.retryDue(messageHash: key.messageHash, leg: key.leg))
                }.cancellable(id: CancelID.retry(key), cancelInFlight: true)
            }
            /// Reference's `path_request_wait()` now: max(7, medium_path_timeout) over the interfaces
            /// online (LXMRouter.py:1978-1979; `LXMFDelivery.pathRequestWait`).
            func pathRequestWait(_ state: State) -> Duration {
                .seconds(LXMFDelivery.pathRequestWait(lowestInterfaceBitrate: state.lowestInterfaceBitrate))
            }
            /// Reference's `request_path` window now: 60 s while an interface under 2000 bit/s is
            /// online, else `pathRequestWait` (LXMRouter.py:1986-1988; `LXMFDelivery.pathRequestDebounce`).
            func pathRequestDebounce(_ state: State) -> Duration {
                .seconds(LXMFDelivery.pathRequestDebounce(lowestInterfaceBitrate: state.lowestInterfaceBitrate))
            }
            /// An opportunistic copy asked for its path (or is rediscovering it): its next attempt is
            /// `wait` from now unless the path arrives first. The callers pass `pathRequestWait`, as
            /// reference waits max(PATH_REQUEST_WAIT, medium_path_timeout) after a pathless try
            /// (`schedule_attempt(path_request=True)`, LXMRouter.py:2016-2020) and `path_request_wait()`
            /// after a rediscovery (:3135); 7 s unless a slow interface is online.
            func pathWaitTimer(_ key: DeliveryKey, _ wait: Duration) -> Effect<Action> {
                .run { send in
                    try await clock.sleep(for: wait)
                    await send(.pathWaitElapsed(messageHash: key.messageHash, leg: key.leg))
                }.cancellable(id: CancelID.pathWait(key), cancelInFlight: true)
            }
            /// A request for `dest`'s path went out within the path request wait (reference
            /// `path_request_pending`, LXMRouter.py:2001-2005: its window is `path_request_wait()`, not
            /// the debounce).
            func pathRequestPending(_ state: State, _ dest: Data) -> Bool {
                guard let stamp = state.pathRequestTimes[dest],
                      let age = lxmfClockAge(of: stamp, on: clock) else { return false }
                return age < pathRequestWait(state)
            }
            /// A request for `dest`'s path went out within the debounce (reference `request_path`'s
            /// test, LXMRouter.py:1987-1993).
            func pathRequestDebounced(_ state: State, _ dest: Data) -> Bool {
                guard let stamp = state.pathRequestTimes[dest],
                      let age = lxmfClockAge(of: stamp, on: clock) else { return false }
                return age < pathRequestDebounce(state)
            }
            /// Record a request for `dest`'s path now, pruning the records the debounce has outlived
            /// (reference :1995-1996). Above about 148 bit/s the debounce is at least the path request
            /// wait, so a pruned record is one neither test reads. Below it (Meshtastic LongSlow,
            /// LongModerate) the wait exceeds the 60 s debounce, and pruning can end
            /// `pathRequestPending` early for another destination, which only lets its rediscovery
            /// through sooner: more lenient than reference, never stricter.
            func notePathRequest(_ state: inout State, _ dest: Data) {
                let window = pathRequestDebounce(state)
                var times = state.pathRequestTimes
                for (other, stamp) in times where (lxmfClockAge(of: stamp, on: clock).map { $0 >= window } ?? true) {
                    times[other] = nil
                }
                times[dest] = lxmfClockStamp(clock)
                state.pathRequestTimes = times
            }
            /// Ask for `dest`'s path, unless this router asked within the debounce (reference
            /// `request_path`, LXMRouter.py:1986-1999: one request per destination per window, however
            /// many messages or links want it; the window is 60 s while an interface under 2000 bit/s
            /// is online, else the path request wait). `force`: ask anyway (a hold's release, whose
            /// earlier request may have died with the socket); it is still recorded.
            func requestPath(_ state: inout State, _ dest: Data, force: Bool = false) -> Effect<Action> {
                guard force || !pathRequestDebounced(state, dest) else { return .none }
                notePathRequest(&state, dest)
                return .send(.delegate(.requestPath(destinationHash: dest)))
            }
            /// Stop both of `key`'s timers. Each `.cancel` acts where it is constructed (TCA cancels
            /// eagerly), so call this only where the timers are to stop.
            func cancelTimers(_ key: DeliveryKey) -> Effect<Action> {
                .merge(.cancel(id: CancelID.retry(key)), .cancel(id: CancelID.pathWait(key)))
            }
            /// Arm `key`'s retry timer at its destination's wait. EVERY delivery-retry site uses this
            /// (the path-request wait is separate); `key` is armed in `pendingDeliveries` first.
            func deliveryRetryTimer(_ state: State, _ key: DeliveryKey) -> Effect<Action> {
                let wait = state.pendingDeliveries[key].flatMap { state.nextHopRetryWaits[$0.resend.destinationHash] }
                    ?? LXMFDelivery.retryWaitSeconds
                return retryTimer(key, wait)
            }
            /// `.abandonLink` for `dest`, if its link is still being established and no work for it is
            /// left. Call after removing work for `dest`.
            func abandonIfIdle(_ state: State, _ dest: Data) -> Effect<Action> {
                guard state.directLinks[dest] == .establishing, !state.hasLinkWork(for: dest) else { return .none }
                return .send(.delegate(.abandonLink(destinationHash: dest)))
            }
            func idleTimer(_ dest: Data, _ linkID: Data) -> Effect<Action> {
                .run { send in
                    try await clock.sleep(for: .seconds(LXMFDelivery.linkMaxInactivitySeconds))
                    await send(.idleDeadline(destinationHash: dest, linkID: linkID))
                }.cancellable(id: CancelID.idle(dest), cancelInFlight: true)
            }
            /// One `.linkRetryWaitElapsed` for `dest` after its retry wait; re-arming replaces it.
            func linkRetryWaitTimer(_ state: State, _ dest: Data) -> Effect<Action> {
                let wait = state.nextHopRetryWaits[dest] ?? LXMFDelivery.retryWaitSeconds
                return .run { send in
                    try await clock.sleep(for: .seconds(wait))
                    await send(.linkRetryWaitElapsed(destinationHash: dest))
                }.cancellable(id: CancelID.linkRetryWait(dest), cancelInFlight: true)
            }
            /// A link's park: the path is requested and the next establishment step is `pathRequestWait`
            /// later, as reference's DIRECT branch schedules a pathless attempt
            /// (`schedule_attempt(path_request=True)`, LXMRouter.py:3229-3230, :2016-2020).
            func pathRequestTimer(_ state: State, _ dest: Data) -> Effect<Action> {
                let wait = pathRequestWait(state)
                return .run { send in
                    try await clock.sleep(for: wait)
                    await send(.pathRequestDeadline(destinationHash: dest))
                }.cancellable(id: CancelID.pathRequest(dest), cancelInFlight: true)
            }
            func arm(_ state: inout State, _ key: DeliveryKey, _ resend: ResendInfo) {
                state.pendingDeliveries[key] = PendingDelivery(resend: resend, attempts: 1)
            }
            /// `arm` while held: nothing is sent, so no attempt is counted. The first send is due now,
            /// as it would be without the hold, so the copy is due at the release (`setHold`'s rule):
            /// no timer, and that release's `.retryDue` counts and sends the first attempt.
            func armHeld(_ state: inout State, _ key: DeliveryKey, _ resend: ResendInfo) -> Effect<Action> {
                state.pendingDeliveries[key] = PendingDelivery(resend: resend, attempts: 0)
                state.retriesDueWhileHeld.insert(key)
                return cancelTimers(key)
            }
            /// A propagated copy that is a link packet still awaiting its receipt: armed, retrying (a
            /// Resource copy is `.transferring` or `.queued`), and small enough to go as a packet.
            func awaitsPacketReceipt(_ state: State, _ hash: Data) -> Bool {
                guard let pending = state.pendingDeliveries[.propagated(hash)], pending.phase == .retrying,
                      case let .propagated(_, data) = pending.resend else { return false }
                return data.count <= Link.mdu
            }
            /// `hash`'s propagated copy just went out on `linkID` as a link packet: record it for the
            /// PN's upload signal. Prunes settled copies and the lists of links no longer active.
            func notePropagatedPacket(_ state: inout State, linkID: Data, _ hash: Data) {
                let active = Set(state.directLinks.values.compactMap { status -> Data? in
                    if case let .active(id) = status { return id } else { return nil }
                })
                var lists = state.propagationPacketsOnLink.filter { active.contains($0.key) }
                for (id, hashes) in lists { lists[id] = hashes.filter { awaitsPacketReceipt(state, $0) } }
                var list = lists[linkID] ?? []
                if !list.contains(hash) { list.append(hash) }
                lists[linkID] = list
                state.propagationPacketsOnLink = lists.filter { !$0.value.isEmpty }
            }
            /// The destination whose ACTIVE link is `linkID`, if any.
            func destination(ofLink linkID: Data, _ state: State) -> Data? {
                state.directLinks.first { $0.value == .active(linkID: linkID) }?.key
            }
            /// Start this Resource copy's transfer on `linkID`: it becomes `.transferring` and owns the
            /// link's transfer slot. No retry timer — `resourceDeliveredOnLink` / `resourceFailedOnLink`
            /// (or losing the link, see `orphanTransfer`) decide what happens next.
            func startResource(_ state: inout State, _ key: DeliveryKey, linkID: Data) -> Effect<Action> {
                guard var pending = state.pendingDeliveries[key] else { return .none }
                pending.phase = .transferring
                pending.startedWhileHeld = state.held
                state.pendingDeliveries[key] = pending
                state.linkResourceInFlight[linkID] = key
                switch pending.resend {
                case let .direct(_, data, _):
                    return .send(.delegate(.sendDirect(linkID: linkID, data: data, asResource: true)))
                case let .propagated(_, data):
                    return .send(.delegate(.sendPropagated(linkID: linkID, propagationPacked: data)))
                case .opportunistic:
                    return .none
                }
            }
            /// Start this Resource copy now if `linkID` has no transfer in flight, else queue it.
            func startOrQueueResource(_ state: inout State, _ key: DeliveryKey, dest: Data, linkID: Data) -> Effect<Action> {
                guard state.linkResourceInFlight[linkID] == nil else {
                    state.pendingDeliveries[key]?.phase = .queued
                    state.resourceQueue[dest, default: []].append(key)
                    return .none
                }
                return startResource(&state, key, linkID: linkID)
            }
            /// `dest`'s transfer slot may be free: start its oldest copy still waiting, if the link is up.
            func startNextQueued(_ state: inout State, dest: Data) -> Effect<Action> {
                guard case let .active(linkID) = state.directLinks[dest],
                      state.linkResourceInFlight[linkID] == nil else { return .none }
                while var queue = state.resourceQueue[dest], !queue.isEmpty {
                    let key = queue.removeFirst()
                    state.resourceQueue[dest] = queue.isEmpty ? nil : queue
                    if state.pendingDeliveries[key]?.phase == .queued {
                        return startResource(&state, key, linkID: linkID)
                    }
                }
                return .none
            }
            /// `linkID` is going away with a Resource in flight. A closing `LinkSession` reaps its
            /// transfers without reporting them, so this IS that transfer's failure: back to
            /// `.retrying` with one retry timer, exactly as `.resourceFailedOnLink` would — UNLESS
            /// this copy already used its last transfer (Ruling P6): a lost link is a failed attempt
            /// too, so at `maxAttempts` it fails the copy outright rather than arming a sixth. While
            /// held nothing fails: the copy waits for its retry wait, and fails when that runs out
            /// (at the release). See `killedTransferCharge` for what a killed transfer costs.
            func orphanTransfer(_ state: inout State, linkID: Data) -> Effect<Action> {
                guard let key = state.linkResourceInFlight.removeValue(forKey: linkID),
                      var pending = state.pendingDeliveries[key],
                      pending.phase == .transferring else { return .none }
                killedTransferCharge(&pending)
                guard pending.attempts < LXMFDelivery.maxAttempts || state.held else {
                    return fail(&state, key)
                }
                pending.phase = .retrying
                state.pendingDeliveries[key] = pending
                return deliveryRetryTimer(state, key)
            }
            /// Ruling R56. A transfer that started while connected put its advertisement on the wire,
            /// so losing it keeps its attempt, even when a hold killed it. That costs at most one
            /// attempt per retry wait of clock: the loss arms the copy's retry timer, and the copy
            /// starts again only when that wait has run out (a counted `.retryDue`, or a link request
            /// counted for it as due, `chargeDueLinkCopies`). So on an interface that drops faster
            /// than the transfer can finish, the copy hands off and fails on the clock's schedule
            /// (review F2: refunding every killed transfer restarted it 121 times in 20 minutes and
            /// it never ended). A transfer that started while held had nothing to carry it: free.
            func killedTransferCharge(_ pending: inout PendingDelivery) {
                if pending.startedWhileHeld { pending.attempts = max(0, pending.attempts - 1) }
                pending.startedWhileHeld = false
            }
            /// One copy of a message was confirmed: settle that copy only, stop its retries, remember
            /// the success, and report the outcome that copy stands for. A receipt for a copy no
            /// longer pending is ignored. A confirmed delivery copy also drops the propagated copy
            /// if it has not gone out yet (`dropUnsentPropagatedCopy`).
            func succeed(_ state: inout State, _ key: DeliveryKey) -> Effect<Action> {
                state.dueAwaitingLink.remove(key)
                guard let settled = state.pendingDeliveries.removeValue(forKey: key) else { return .none }
                state.succeededMessages.insert(key.messageHash)
                var dropped: Effect<Action> = .none
                if key.leg == .delivery {
                    state.confirmedDeliveryCopies.insert(key.messageHash)
                    state.fallbackEligible.remove(key.messageHash)
                    dropped = dropUnsentPropagatedCopy(&state, key.messageHash)
                }
                let outcome: Action.Delegate = key.leg == .propagated
                    ? .propagationAccepted(messageHash: key.messageHash)
                    : .deliveryConfirmed(messageHash: key.messageHash)
                // The settled copy may have been the last work for a link still re-establishing.
                let abandoned = abandonIfIdle(state, settled.resend.destinationHash)
                return .merge(cancelTimers(key), dropped, abandoned, .send(.delegate(outcome)))
            }
            /// The delivery copy of `hash` succeeded: its propagated copy is not needed, so one that has
            /// not gone out is dropped silently — still in its stamp search (`LXMFNode` stops that
            /// search on `deliveryConfirmed`), queued behind the node's link, or armed but never sent
            /// (attempts 0: armed while held). Otherwise it would go out long after the message
            /// arrived, perhaps at a hold's release, and reach the recipient twice. A copy already
            /// transmitted is left to finish: its `propagationAccepted` is a second success, not a
            /// contradiction.
            func dropUnsentPropagatedCopy(_ state: inout State, _ hash: Data) -> Effect<Action> {
                state.pendingPropagatedCopies.remove(hash)
                var emptied: [Data] = []
                for (dest, items) in state.propagationQueue where items.contains(where: { $0.messageHash == hash }) {
                    let rest = items.filter { $0.messageHash != hash }
                    state.propagationQueue[dest] = rest.isEmpty ? nil : rest
                    emptied.append(dest)
                }
                let key = DeliveryKey.propagated(hash)
                var cancelRetry: Effect<Action> = .none
                if state.pendingDeliveries[key]?.attempts == 0 {
                    state.pendingDeliveries[key] = nil
                    cancelRetry = cancelTimers(key)
                }
                return .merge([cancelRetry] + emptied.map { abandonIfIdle(state, $0) })
            }
            /// Whether the `leg` copy of `hash` can still succeed: armed with a retry timer, or queued
            /// behind its link (not yet armed, but it will be when the link comes up).
            ///
            /// Accepted gap: a delivery copy still in its stamp search (in `LXMFNode`, not yet handed
            /// to this router) is invisible here, so it does not count as outstanding.
            func isOutstanding(_ state: State, _ hash: Data, _ leg: Leg) -> Bool {
                if state.pendingDeliveries[DeliveryKey(messageHash: hash, leg: leg)] != nil { return true }
                switch leg {
                case .delivery:
                    return state.withdrawnDeliveryCopies.contains(hash)
                        || state.outboundQueue.values.contains { $0.contains { $0.hash == hash } }
                case .propagated:
                    return state.pendingPropagatedCopies.contains(hash)
                        || state.fallbackEligible.contains(hash)
                        || state.propagationQueue.values.contains { $0.contains { $0.messageHash == hash } }
                }
            }
            /// One copy of a message has failed for good. `deliveryFailed` is reported only when no
            /// other copy can still succeed and none already did (spec §3). Every router failure path
            /// goes through here, `LXMFNode`'s `.cancelDeliveryStamps` included (`.deliveryCopyAbandoned`).
            func fail(_ state: inout State, _ key: DeliveryKey, reason: FailureReason = .exhausted) -> Effect<Action> {
                state.dueAwaitingLink.remove(key)
                let dest = state.pendingDeliveries.removeValue(forKey: key)?.resend.destinationHash
                if key.leg == .propagated { state.pendingPropagatedCopies.remove(key.messageHash) }
                let abandoned = dest.map { abandonIfIdle(state, $0) } ?? .none
                // A delivery copy that ran out before its hand-off hands off now, and the propagated
                // copy it starts keeps the message alive below. A REJECTED one was answered, not
                // stalled: it ends the message as it always did.
                var handOff: Effect<Action> = .none
                if key.leg == .delivery {
                    if reason == .rejected {
                        state.fallbackEligible.remove(key.messageHash)
                    } else {
                        handOff = startFallbackIfEligible(&state, key.messageHash)
                    }
                }
                let other: Leg = key.leg == .delivery ? .propagated : .delivery
                guard !isOutstanding(state, key.messageHash, other),
                      !state.succeededMessages.contains(key.messageHash)
                else { return .merge(abandoned, handOff) }
                // The terminal outcome carries the reason of the copy that ended the message.
                let outcome: Action.Delegate = reason == .rejected
                    ? .deliveryRejected(messageHash: key.messageHash)
                    : .deliveryFailed(messageHash: key.messageHash)
                return .merge(abandoned, handOff, .send(.delegate(outcome)))
            }
            /// A fallback-eligible message's delivery copy has stalled: its propagated copy is now
            /// pending, and `LXMFNode` is asked for it. The ONE place the hand-off happens; it fires
            /// at most once per message, because it ends the eligibility (spec Amendment A2).
            func startFallbackIfEligible(_ state: inout State, _ hash: Data) -> Effect<Action> {
                guard state.fallbackEligible.remove(hash) != nil else { return .none }
                state.pendingPropagatedCopies.insert(hash)
                return .send(.delegate(.propagationFallbackDue(messageHash: hash)))
            }
            /// `dest`'s establishment budget reached `attempts`: an attempt for every copy queued
            /// behind it, so each may be due its hand-off. Both establish branches charge the budget.
            func startFallbackForQueued(_ state: inout State, _ dest: Data, attempts: Int) -> Effect<Action> {
                guard attempts >= LXMFDelivery.propagationFallbackAfterAttempts else { return .none }
                let queued = state.outboundQueue[dest] ?? []
                return .merge(queued.map { startFallbackIfEligible(&state, $0.hash) })
            }
            /// Ruling R55: a request for `dest` is going on the wire (a link request, or a park's
            /// path request), so each delivery copy that is due and waiting for that link
            /// (`dueAwaitingLink`) counts its attempt now, as reference counts one per link or path
            /// request made for a due message (LXMRouter.py:3215-3231). The copy is `prepaid` (the
            /// link's send of it counts nothing more) and its next retry wait starts. A copy whose
            /// attempts are spent fails instead, as its `.retryDue` would have. Returns the copies
            /// counted, each with its `prepaid` before, for `linkRequestCharges`.
            ///
            /// A copy that is not due is not counted: a link that drops and is re-requested with no
            /// time passing spends nothing (Invariant B), and a copy counts at most once per retry
            /// wait.
            ///
            /// The one exception to "counted only when something goes on the wire": a link whose key
            /// search fails `.stampFailure` (the destination's link cost is above
            /// `LinkPlane.maxLinkStampCost`, or the search timed out) sent no LINKREQUEST, yet keeps
            /// this count. `LXMFNode` reports it as a plain close, which the router cannot tell from a
            /// refused handshake. Reference counts one attempt per link it creates, stamped or not
            /// (LXMRouter.py:3215-3231), and the establishment budget bounds it. Only `.pathStale` is
            /// refunded (`.refundEstablishment`).
            func chargeDueLinkCopies(_ state: inout State, _ dest: Data) -> (Effect<Action>, [DeliveryKey: Bool]) {
                let due = state.dueAwaitingLink.filter {
                    guard $0.leg == .delivery, case let .direct(d, _, _) = state.pendingDeliveries[$0]?.resend
                    else { return false }
                    return d == dest
                }.sorted { $0.messageHash.lexicographicallyPrecedes($1.messageHash) }
                var effects: [Effect<Action>] = []
                var charged: [DeliveryKey: Bool] = [:]
                for key in due {
                    state.dueAwaitingLink.remove(key)
                    guard var pending = state.pendingDeliveries[key] else { continue }
                    guard pending.attempts < LXMFDelivery.maxAttempts else {
                        effects.append(fail(&state, key))
                        continue
                    }
                    charged[key] = pending.prepaid
                    pending.attempts += 1
                    pending.prepaid = true
                    state.pendingDeliveries[key] = pending
                    effects.append(deliveryRetryTimer(state, key))
                }
                return (.merge(effects), charged)
            }
            /// `dest`'s outstanding link request is known to have gone on the wire (ruling R58): its
            /// LINKREQUEST was transmitted (`.linkRequestSent`, the normal case, the moment it leaves),
            /// or its outcome came in (`.linkEstablished`, or the close of the still-establishing link;
            /// a fallback for a request whose transmission was not reported). Only a request that never
            /// left can be refunded (`.pathStale`: the stale-route gate at the open, or a key search
            /// ended first), and that refund comes before the close (`refundedLinkRequests`). So what
            /// the request counted is final, and the hand-off it reaches is armed now: for each copy it
            /// counted, and for messages queued behind it (by the destination's establishment
            /// attempts). Hand-offs are armed by counted attempts only (R55); a park's path request
            /// cannot be refunded, so `.pathRequestDeadline` arms them at once. Held, they wait for the
            /// release (`armHandOffs`). A second call for the same request (its outcome after its
            /// transmission) re-arms nothing already armed (each hand-off fires once per message); it
            /// does arm a message queued behind the destination since the transmission, by the
            /// destination's establishment attempts, as `startFallbackForQueued` always has.
            func linkRequestConcluded(_ state: inout State, _ dest: Data) -> Effect<Action> {
                let charged = state.linkRequestCharges.removeValue(forKey: dest) ?? [:]
                let refunded = state.refundedLinkRequests.remove(dest) != nil
                guard state.directLinks[dest] == .establishing, !refunded else { return .none }
                var hashes: [Data] = []
                if (state.establishAttempts[dest] ?? 0) >= LXMFDelivery.propagationFallbackAfterAttempts {
                    hashes += (state.outboundQueue[dest] ?? []).map(\.hash)
                }
                for key in charged.keys.sorted(by: { $0.messageHash.lexicographicallyPrecedes($1.messageHash) })
                where (state.pendingDeliveries[key]?.attempts ?? 0) >= LXMFDelivery.propagationFallbackAfterAttempts {
                    hashes.append(key.messageHash)
                }
                return armHandOffs(&state, hashes)
            }
            /// Hand off these messages now, or, held, at the release (`handOffsDeferred`): nothing
            /// hands off while held (`State.held`, spec Amendment A3).
            func armHandOffs(_ state: inout State, _ hashes: [Data]) -> Effect<Action> {
                guard !state.held else {
                    state.handOffsDeferred.formUnion(hashes.filter { state.fallbackEligible.contains($0) })
                    return .none
                }
                return .merge(hashes.map { startFallbackIfEligible(&state, $0) })
            }
            // Tear down a direct link, reaping its in-flight Resource entry. `linkResourceInFlight`
            // is keyed on the linkID carried by `.active`, so it can only be reaped BEFORE
            // `directLinks[dest]` is cleared — do both here so no teardown path can strand an entry (F7).
            // The copy that owned the entry goes back to retrying (`orphanTransfer`); the returned
            // effect is its retry timer.
            func clearDirectLink(_ state: inout State, _ dest: Data) -> Effect<Action> {
                var orphaned: Effect<Action> = .none
                if case let .active(linkID) = state.directLinks[dest] {
                    orphaned = orphanTransfer(&state, linkID: linkID)
                    state.propagationPacketsOnLink[linkID] = nil
                }
                state.directLinks[dest] = nil
                return orphaned
            }
            /// Give up on `dest`: cancel the path-request park timer, fail everything queued for it,
            /// forget the path, and clear all establishment state. Both call sites (the `establish`
            /// ceiling and `.pathRequestDeadline`) must terminate identically — extract here rather
            /// than duplicate.
            ///
            /// `syncFailure` is the state an outstanding sync to this destination ends in: `noPath`
            /// when the path-request park ran out, `linkFailed` at the establishment ceiling.
            func giveUp(_ state: inout State, _ dest: Data, syncFailure: PropagationTransferState) -> Effect<Action> {
                state.establishAttempts[dest] = nil
                state.linkRequestCharges[dest] = nil
                state.refundedLinkRequests.remove(dest)
                state.knownPaths.remove(dest)
                let orphaned = clearDirectLink(&state, dest)
                let queued = state.outboundQueue[dest] ?? []
                let propQueued = state.propagationQueue[dest] ?? []
                state.outboundQueue[dest] = nil
                state.propagationQueue[dest] = nil
                // An outstanding sync needs an explicit terminus too. Unlike the queues above
                // (drained here) and `pendingDeliveries` (self-clearing via the retry saga),
                // `pendingDownloadFromPN` is otherwise cleared ONLY when `.linkEstablished`
                // drains it. Left set, it would (a) keep this destination permanently "has work"
                // so every later `linkClosed(pn)` re-enters establish, and (b) let an unrelated
                // future PN link resurrect the abandoned sync with a surprise `requestMessageList`.
                // Guarded on the PN: an unrelated destination giving up says nothing about the sync.
                if dest == state.outboundPropagationNode {
                    if state.pendingDownloadFromPN { acknowledgeSync(&state, failure: syncFailure) }
                    state.pendingDownloadFromPN = false
                    state.syncWanted = false   // the same request would give up the same way
                }
                var effects: [Effect<Action>] = [orphaned, .cancel(id: CancelID.pathRequest(dest))]
                if state.propagationLinkRetryWaits.remove(dest) != nil {
                    effects.append(.cancel(id: CancelID.linkRetryWait(dest)))
                }
                // `fail` hands off a fallback-eligible copy whose earlier trigger never fired.
                for message in queued { effects.append(fail(&state, .delivery(message.hash))) }
                for item in propQueued { effects.append(fail(&state, .propagated(item.messageHash))) }
                // A link copy retrying for this destination is charged nothing while its link is
                // reopened (`.retryDue`; a delivery copy counts only the requests made while it is
                // due, R55), so the destination's budget is its bound: it fails here, as reference
                // fails the message when its link attempts run out (LXMRouter.py:3298-3300).
                let stranded = state.pendingDeliveries
                    .filter { $0.value.phase == .retrying && $0.value.resend.destinationHash == dest
                              && $0.value.resend.needsLink }
                    .keys.sorted { $0.messageHash.lexicographicallyPrecedes($1.messageHash) }
                for key in stranded {
                    effects.append(cancelTimers(key))
                    effects.append(fail(&state, key))
                }
                // Resource copies waiting for this destination's link have no timer of their own.
                for key in state.resourceQueue.removeValue(forKey: dest) ?? [] where state.pendingDeliveries[key] != nil {
                    effects.append(fail(&state, key))
                }
                return .merge(effects)
            }
            /// `.retryDue`'s next attempt for `key`, already counted: resend it, or wait and re-check.
            func resend(_ state: inout State, _ key: DeliveryKey, _ info: ResendInfo) -> Effect<Action> {
                let hash = key.messageHash
                switch info {
                case let .opportunistic(destinationHash, payload):
                    // Reference's per-attempt path check (LXMF 1.3.0 LXMRouter.py:3110-3143), with its
                    // `delivery_attempts` as it stood before this attempt (ours is already counted).
                    guard var pending = state.pendingDeliveries[key] else { return .none }
                    let triesBefore = pending.attempts - 1
                    let pathKnown = state.knownPaths.contains(destinationHash)
                    let sentOnPathBefore = pending.sentOnPath
                    pending.awaitingPath = false
                    pending.sentOnPath = false
                    if triesBefore >= LXMFDelivery.maxPathlessTries && !pathKnown {
                        // No path after a pathless try: ask for one instead of sending, and wait for
                        // it (:3113-3119). Its arrival runs the next attempt at once (`.learnedPath`).
                        // The request is debounced as reference's `request_path` is (:3117,
                        // :1986-1999); the wait and the counted attempt are not.
                        pending.awaitingPath = true
                        state.pendingDeliveries[key] = pending
                        let wait = pathRequestWait(state)   // `schedule_attempt(path_request=True)`, :3118
                        return .merge(requestPath(&state, destinationHash), pathWaitTimer(key, wait))
                    }
                    if triesBefore == LXMFDelivery.maxPathlessTries + 1 && pathKnown && sentOnPathBefore {
                        // Two attempts sent on this path and no proof: drop the path and rediscover it
                        // (:3120-3136). Forgotten here at once; the host drops Transport's route and
                        // asks again, and the answer runs the next attempt.
                        pending.awaitingPath = true
                        state.pendingDeliveries[key] = pending
                        if pathRequestPending(state, destinationHash) {
                            // A request for this path is already out (another copy's, a link's
                            // park): wait for its answer, path kept (:3125-3126). The path is still
                            // held, so reference's next pass makes this copy due (`attempt_due`,
                            // :2014, `awaiting_path` and `has_path`): within a pass, not 7 s.
                            return pathWaitTimer(key, .seconds(LXMFDelivery.processingIntervalSeconds))
                        }
                        // Not debounced: reference calls `RNS.Transport.request_path` directly (:3133),
                        // gated only by `path_request_pending` above, and records the time (:3129).
                        notePathRequest(&state, destinationHash)   // :3129
                        state.knownPaths.remove(destinationHash)
                        return .merge(.send(.delegate(.rediscoverPath(destinationHash: destinationHash))),
                                      pathWaitTimer(key, pathRequestWait(state)))   // :3135
                    }
                    pending.sentOnPath = pathKnown
                    state.pendingDeliveries[key] = pending
                    return .merge(.send(.delegate(.sendOpportunistic(destinationHash: destinationHash, payload: payload,
                                                                     messageHash: hash))),
                                  deliveryRetryTimer(state, key))
                case let .direct(destinationHash, data, asResource):
                    if case let .active(linkID) = state.directLinks[destinationHash] {
                        if asResource { return startOrQueueResource(&state, key, dest: destinationHash, linkID: linkID) }
                        return .merge(.send(.delegate(.sendDirect(linkID: linkID, data: data, asResource: false))),
                                      deliveryRetryTimer(state, key))
                    }
                    // Defensive: `.retryDue` sends a direct copy here only with its link up (R55: a
                    // copy whose link is down waits in `dueAwaitingLink` instead). Wait and re-check.
                    return deliveryRetryTimer(state, key)
                case let .propagated(destinationHash, data):
                    if case let .active(linkID) = state.directLinks[destinationHash] {
                        if data.count <= Link.mdu {
                            notePropagatedPacket(&state, linkID: linkID, hash)
                            return .merge(.send(.delegate(.sendPropagatedPacket(linkID: linkID,
                                                                                propagationPacked: data,
                                                                                messageHash: hash))),
                                          deliveryRetryTimer(state, key))
                        } else {
                            return startOrQueueResource(&state, key, dest: destinationHash, linkID: linkID)
                        }
                    }
                    // Link down/re-establishing: no live link; wait and re-check (bounded by maxAttempts).
                    return deliveryRetryTimer(state, key)
                }
            }
            func establish(_ state: inout State, _ dest: Data) -> Effect<Action> {
                // Held: no link or path request, and no attempt counted. The release re-establishes
                // every destination that still has work (`destinationsAwaitingLinks`).
                guard !state.held else { return .none }
                // Establishing now ends a retry wait (a new send or a sync may get here first);
                // its timer then finds nothing to do.
                state.propagationLinkRetryWaits.remove(dest)
                if state.knownPaths.contains(dest) {
                    let attempts = (state.establishAttempts[dest] ?? 0) + 1
                    if attempts > LXMFDelivery.maxAttempts {
                        // Give up on this destination: fail everything queued for it, and forget the
                        // path — our belief that we know a usable route has been empirically falsified,
                        // so the NEXT send should request a fresh one rather than retry links.
                        return giveUp(&state, dest, syncFailure: .linkFailed)
                    }
                    // The request counts an attempt for each copy due and waiting for this link (R55).
                    // A copy whose attempts are spent fails there instead, and may take the last
                    // work for this destination with it: then no request is made, and the saga ends.
                    let (charges, charged) = chargeDueLinkCopies(&state, dest)
                    guard state.hasLinkWork(for: dest) else {
                        state.establishAttempts[dest] = nil
                        guard state.directLinks[dest] == .awaitingPath else { return charges }
                        state.directLinks[dest] = nil
                        return .merge(charges, .cancel(id: CancelID.pathRequest(dest)))
                    }
                    state.establishAttempts[dest] = attempts
                    if !charged.isEmpty { state.linkRequestCharges[dest] = charged }
                    let wasAwaitingPath = state.directLinks[dest] == .awaitingPath
                    state.directLinks[dest] = .establishing
                    // The hand-offs this request reaches are armed when it is known to have gone on
                    // the wire: at its transmission (`.linkRequestSent`), or its outcome as a fallback
                    // (`linkRequestConcluded`).
                    let requestLink = Effect<Action>.merge(
                        charges, .send(.delegate(.requestLink(destinationHash: dest))))
                    // Leaving `.awaitingPath` ends the park, so the park timer must die with it.
                    // Cancelling HERE rather than in the calling case keeps the cancel adjacent to
                    // the state transition it pairs with, so any future caller that reaches
                    // establish() while parked is covered automatically. Today `learnedPath` is the
                    // only such caller (every other caller either requires `directLinks[dest] == nil`
                    // or nils it first), so this is defence-in-depth, not a live fix.
                    return wasAwaitingPath
                        ? .merge(requestLink, .cancel(id: CancelID.pathRequest(dest)))
                        : requestLink
                }
                state.directLinks[dest] = .awaitingPath
                return .merge(requestPath(&state, dest), pathRequestTimer(state, dest))   // REF :3229
            }
            /// The link to `dest` is gone. Drop it, and re-establish iff work remains. Shared by
            /// `.linkClosed` and `.pathLostAndClosed` — the only difference between them is whether
            /// `knownPaths` was cleared before this runs, which decides which branch `establish`
            /// takes.
            func closed(_ state: inout State, _ dest: Data) -> Effect<Action> {
                // The sync's state on its link closing. A sync still waiting for a link (it never
                // got one) re-establishes below and reports how; `giveUp` ends it at the ceiling.
                // Otherwise the link the sync ran on is gone: reference `clean_links`.
                let isPN = dest == state.outboundPropagationNode
                let syncWasWaiting = isPN && state.pendingDownloadFromPN
                // The close `.syncFinished` made itself keeps `complete` and its result: in reference
                // they last until the node reaps the link, minutes later, and the app shows them.
                let closedBySync = isPN && state.syncClosedItsLink
                if isPN { state.syncClosedItsLink = false }
                // The sync that ran on this link ends here (`clean_links`). A sync wanted meanwhile
                // (`syncWanted`) runs once more, on a new link a retry wait later, when the outcome
                // is one a retry can change: `transferFailed` (the link went mid-sync, our own
                // receipt-timeout close included) or a completed sync whose link closed before it
                // could run on it. After `noIdentityReceived` / `noAccess` it would fail the same
                // way, so it is dropped; the next request from the app starts afresh.
                var rerunSync = false
                if isPN, !syncWasWaiting, !closedBySync {
                    let before = state.propagationTransferState
                    syncLinkClosed(&state)
                    if state.syncWanted {
                        state.syncWanted = false
                        if state.propagationTransferState == .transferFailed || before == .complete {
                            state.pendingDownloadFromPN = true
                            rerunSync = true
                        }
                    }
                }
                defer {
                    if isPN, state.pendingDownloadFromPN { syncAwaitingLink(&state, dest) }
                }
                // A link that closes while still establishing is its request's outcome (R55).
                let concluded = linkRequestConcluded(&state, dest)
                let orphaned = Effect<Action>.merge(concluded, clearDirectLink(&state, dest))
                if state.hasLinkWork(for: dest) {
                    // The propagation node's link is reopened a retry wait later, as reference
                    // does (`State.propagationLinkRetryWaits`). Held, `establish` defers it anyway.
                    if !state.held, dest == state.outboundPropagationNode,
                       state.hasPropagatedCopyWork(for: dest) || rerunSync {
                        state.propagationLinkRetryWaits.insert(dest)
                        return .merge(orphaned, linkRetryWaitTimer(state, dest))
                    }
                    return .merge(orphaned, establish(&state, dest))
                }
                // No work left for this destination: the establishment saga is OVER, so its budget
                // ends with it. The other clearers are `.linkEstablished` (success) and `giveUp`
                // (the ceiling) — on the FAILURE path `giveUp` is the only one, and it is reachable
                // only while work still exists. So without this the counter is stranded at whatever
                // it had reached, and the NEXT message to this peer inherits a spent budget,
                // truncating or instantly failing a delivery that deserved a full allowance.
                //
                // `knownPaths` is deliberately NOT removed here. This is the ordinary healthy close,
                // where the path is fine and discarding it would be wrong. A caller that KNOWS the
                // route was falsified uses `.pathLostAndClosed` instead, which clears it first.
                //
                // That does mean a ceiling-stranded destination keeps a route five failed
                // establishments argued against — the same evidence `giveUp` cites when it DOES
                // discard — so the next message spends another full saga before reaching the
                // `requestPath` recovery. Accepted: distinguishing the two cases needs a
                // budget-aware condition here.
                //
                // Reachable with a NON-NIL budget whenever the establishment saga outlasts the work
                // that started it, so the final close arrives with nothing to do. Do not re-derive
                // that from saga durations — routing path-shaped failures into the park changed the
                // relative lengths, and the previous version of this sentence kept a conclusion
                // whose supporting arithmetic had been deleted. The durable statement is
                // STRUCTURAL: a `.handshakeRejected` cycle charges repeatedly while the retry saga
                // runs its own independent course, and an ordinary healthy close reaches here too.
                // `routerStaleEstablishBudgetDoesNotTruncateTheNextMessage` drives it.
                //
                // The zero-delay cascade this comment used to describe is GONE: a `.pathStale`
                // bounce from `BLEEndpoint.openLink` no longer re-enters `requestLink`, because
                // `LXMFNode` routes every path-shaped failure through `.pathLostAndClosed`, which
                // parks instead. A stale binding now costs ONE attempt, not the whole budget.
                state.establishAttempts[dest] = nil
                return orphaned
            }
            /// `key`'s next attempt is due: its retry wait ran out (`.retryDue`), its path wait did
            /// (`.pathWaitElapsed`), or the path it waited for arrived (`.learnedPath`). Counts and
            /// makes the attempt, or records it as due while held.
            func attempt(_ state: inout State, _ key: DeliveryKey) -> Effect<Action> {
                let (hash, leg) = (key.messageHash, key.leg)
                guard var pending = state.pendingDeliveries[key] else { return .none }
                // Only a `.retrying` copy has a timer. One whose Resource is in flight (or queued
                // behind one) is decided by its transfer, so a stray retry must not count or resend.
                guard pending.phase == .retrying else { return .none }
                // Held (`setHold`'s rule): the wait ran out, so the copy is due; it counts and sends
                // nothing now, and no timer is armed. The release acts on it once.
                guard !state.held else {
                    state.retriesDueWhileHeld.insert(key)
                    state.dueAwaitingLink.remove(key)
                    return .none
                }
                state.dueAwaitingLink.remove(key)
                // A propagated copy whose node link is being reopened sends nothing, so it is charged
                // nothing: reference counts a propagated attempt only when it starts a link or a path
                // request, and waits while one is pending (LXMRouter.py:3273-3284). The node's
                // establishment budget bounds the wait; `giveUp` fails this copy when it runs out.
                if leg == .propagated, state.isReopeningLink(to: pending.resend.destinationHash) {
                    return deliveryRetryTimer(state, key)
                }
                // R55: a delivery link copy whose link is down or still being set up counts nothing
                // now: nothing can go on the wire for it. It stays due, with no timer: the next link
                // request (or park path request) for its destination counts its attempt
                // (`chargeDueLinkCopies`), and `.linkEstablished` sends it at once. Reference waits the
                // same way while the link is pending (LXMRouter.py:3208-3210). A copy whose attempts
                // are spent fails now, as the clock alone fails it: the terminal state does not wait
                // for the link. Otherwise the destination's establishment saga bounds the wait:
                // `giveUp` fails the copy when that budget runs out.
                if leg == .delivery, case let .direct(dest, _, _) = pending.resend {
                    let linkUp: Bool
                    if case .active = state.directLinks[dest] { linkUp = true } else { linkUp = false }
                    if !linkUp {
                        if pending.attempts >= LXMFDelivery.maxAttempts { return fail(&state, key) }
                        state.dueAwaitingLink.insert(key)
                        return .none
                    }
                }
                // A request already counted this attempt (R55): the send on its link is part of it.
                if pending.prepaid {
                    pending.prepaid = false
                    state.pendingDeliveries[key] = pending
                    return resend(&state, key, pending.resend)
                }
                pending.attempts += 1
                if pending.attempts > pending.attemptLimit {   // `PendingDelivery.attemptLimit`
                    return fail(&state, key)
                }
                state.pendingDeliveries[key] = pending
                // A stalled delivery copy hands off to the propagation node, and keeps retrying (A2).
                let handOff = leg == .delivery && pending.attempts >= LXMFDelivery.propagationFallbackAfterAttempts
                    ? startFallbackIfEligible(&state, hash) : .none
                return .merge(handOff, resend(&state, key, pending.resend))
            }
            switch action {
            case let .rehydrateDedup(seenHashes, transientIds):
                // Insert hashes one by one through the RingSet's normal insert path.
                // Caller must supply oldest-first: the RingSet evicts at capacity, so insertion order
                // determines which hashes survive. Oldest-first ensures the newest 10 000 are retained,
                // matching what would have happened had the same inserts been live.
                for hash in seenHashes { state.seen.insert(hash) }
                state.downloadedTransientIds.formUnion(transientIds)
                return .none

            case let .propagatedMessagesDeliveredLocally(transientIds):
                state.downloadedTransientIds.formUnion(transientIds)
                return .none

            case let .learnedIdentity(destinationHash, identity):
                state.knownIdentities[destinationHash] = identity
                return .none

            case let .received(method, destinationHash, data):
                // `LXMFNode`'s `LoadGate` has already waited for the sender's rows (`sender(of:)`),
                // so a stored sender's identity is in `knownIdentities` by now.
                let reconstructed: LXMessage?
                switch method {
                case .opportunistic:
                    reconstructed = LXMessage.fromOpportunistic(destinationHash: destinationHash, payload: data)
                case .direct, .propagated:
                    // Both carry the full packed message, destination hash included: a link packet or
                    // Resource for `.direct`, a decrypted propagation entry for `.propagated`.
                    reconstructed = LXMessage.unpack(data)
                }
                guard let message = reconstructed else { return .none }   // malformed → drop
                // Addressing: a link packet or Resource, and a propagated download, each carry the
                // message's own destination hash, which must be ours; otherwise a link peer or a
                // propagation node could hand us a validly-signed message meant for someone else.
                // Reference `LXMRouter.lxmf_delivery` drops these only incidentally, when
                // `self.delivery_destinations[message.destination_hash]` (LXMRouter.py:1861, LXMF
                // 1.1.0) raises into its catch-all. An opportunistic message is rebuilt from the
                // packet's destination, which Transport only decrypts for us.
                if method != .opportunistic {
                    guard !destinationHash.isEmpty, message.destinationHash == destinationHash else {
                        return .send(.delegate(.messageRejected(hash: message.hash, reason: .notAddressedToUs)))
                    }
                }
                // A known sender's signature must verify. Deliberate departure from reference
                // `lxmf_delivery`, which delivers such a message flagged `signature_validated = False`:
                // a forgery would then show as the contact's. Unknown senders cannot be checked, so
                // they are delivered unvalidated (the app marks them). Both drops come BEFORE `seen`:
                // a forged copy arriving first must not make the genuine one look like a duplicate.
                let validated: Bool
                if let identity = state.knownIdentities[message.sourceHash] {
                    guard message.validateSignature(source: identity) else {
                        return .send(.delegate(.messageRejected(hash: message.hash, reason: .badSignature)))
                    }
                    validated = true
                } else {
                    validated = false
                }
                guard state.seen.insert(message.hash) else {
                    return .send(.delegate(.duplicateDropped(hash: message.hash)))
                }
                return .send(.delegate(.messageDelivered(message: message, signatureValidated: validated,
                                                         method: method)))

            case let .send(message, desiredMethod):
                state.withdrawnDeliveryCopies.remove(message.hash)
                state.withdrawnLinkCopies[message.hash] = nil
                // A cancelled message is never armed again, whichever path hands it over late. Nor is
                // a delivery copy abandoned in its stamp search: it was already reported over.
                guard !state.cancelledMessages.contains(message.hash),
                      !state.abandonedDeliveryCopies.contains(message.hash)
                else { return .none }
                let effective: DeliveryMethod =
                    (desiredMethod == .opportunistic && !message.opportunisticFits) ? .direct : desiredMethod
                switch effective {
                case .opportunistic:
                    let key = DeliveryKey.delivery(message.hash)
                    let resend = ResendInfo.opportunistic(destinationHash: message.destinationHash,
                                                          payload: message.opportunisticPayload)
                    if state.held { return armHeld(&state, key, resend) }
                    // No path: ask for one now and wait for it, counting nothing; the attempt runs
                    // when the path arrives (`.learnedPath`) or the wait runs out (reference
                    // `handle_outbound`, LXMRouter.py:2104-2109, 2121).
                    if !state.knownPaths.contains(message.destinationHash) {
                        state.pendingDeliveries[key] = PendingDelivery(resend: resend, attempts: 0, awaitingPath: true)
                        // Debounced (`request_path`, :2107 → :1986-1999): N sends ask once.
                        // The wait is `schedule_attempt(path_request=True)`'s (:2108, :2017-2020).
                        let wait = pathRequestWait(state)
                        return .merge(requestPath(&state, message.destinationHash), pathWaitTimer(key, wait))
                    }
                    arm(&state, key, resend)
                    state.pendingDeliveries[key]?.sentOnPath = true
                    return .merge(.send(.delegate(.sendOpportunistic(destinationHash: message.destinationHash,
                                                                     payload: message.opportunisticPayload,
                                                                     messageHash: message.hash))),
                                  deliveryRetryTimer(state, key))
                case .direct:
                    let dest = message.destinationHash
                    if case let .active(linkID) = state.directLinks[dest] {
                        let key = DeliveryKey.delivery(message.hash)
                        let asResource = message.directRepresentation == .resource
                        let resend = ResendInfo.direct(destinationHash: dest, data: message.packed, asResource: asResource)
                        if state.held { return .merge(armHeld(&state, key, resend), idleTimer(dest, linkID)) }
                        arm(&state, key, resend)
                        if asResource {
                            return .merge(startOrQueueResource(&state, key, dest: dest, linkID: linkID),
                                          idleTimer(dest, linkID))
                        }
                        return .merge(.send(.delegate(.sendDirect(linkID: linkID, data: message.packed,
                                                                  asResource: false))),
                                      deliveryRetryTimer(state, key),
                                      idleTimer(dest, linkID))
                    }
                    state.outboundQueue[dest, default: []].append(message)
                    if state.directLinks[dest] == nil {
                        return establish(&state, dest)
                    }
                    return .none   // a link/path request is already in flight
                case .propagated:
                    // A propagated copy needs a packed propagation container, which `.send` cannot
                    // build; `.sendViaPropagation` is the entry point. Fail this copy rather than send
                    // it some other way.
                    return fail(&state, .delivery(message.hash))
                }

            case let .setOutboundPropagationNode(pn):
                let old = state.outboundPropagationNode
                state.outboundPropagationNode = pn
                if old != pn {
                    state.syncClosedItsLink = false
                    state.syncWanted = false   // wanted from the old node
                }
                // A sync to the old node is abandoned, as reference's `cancel_propagation_node_requests`
                // ends one (LXMRouter.py:623-628, `reset_state=True`): back to idle. Left in progress,
                // nothing would end it (the old node's link events are no longer the sync's), and
                // `.syncFromPropagationNode` would ignore every request from then on.
                if old != pn, state.propagationTransferState.isInProgress || state.pendingDownloadFromPN {
                    state.pendingDownloadFromPN = false
                    state.propagationTransferState = .idle
                    state.propagationTransferLastResult = nil
                }
                // The old node's retry wait, when nothing addressed to it is left (a copy dropped
                // while it waited), ends here with its budget, rather than when its timer fires.
                guard let old, old != pn, !state.hasLinkWork(for: old),
                      state.propagationLinkRetryWaits.remove(old) != nil else { return .none }
                state.establishAttempts[old] = nil
                return .cancel(id: CancelID.linkRetryWait(old))

            case let .sendViaPropagation(message, propagationPacked):
                state.pendingPropagatedCopies.remove(message.hash)       // handed over: armed or failed below
                guard !state.cancelledMessages.contains(message.hash) else { return .none }
                guard let pn = state.outboundPropagationNode else {
                    return fail(&state, .propagated(message.hash))
                }
                if case let .active(linkID) = state.directLinks[pn] {
                    let key = DeliveryKey.propagated(message.hash)
                    let resend = ResendInfo.propagated(destinationHash: pn, data: propagationPacked)
                    if state.held { return .merge(armHeld(&state, key, resend), idleTimer(pn, linkID)) }
                    arm(&state, key, resend)
                    if propagationPacked.count <= Link.mdu {
                        // Small container: send as a proof-requesting link packet. token = message.hash,
                        // and LXMFNode maps its packetDelivered back to THIS copy (leg .propagated).
                        notePropagatedPacket(&state, linkID: linkID, message.hash)
                        return .merge(.send(.delegate(.sendPropagatedPacket(linkID: linkID,
                                                                            propagationPacked: propagationPacked,
                                                                            messageHash: message.hash))),
                                      deliveryRetryTimer(state, key),
                                      idleTimer(pn, linkID))
                    } else {
                        // Large container: send as Resource; its transfer decides the outcome.
                        return .merge(startOrQueueResource(&state, key, dest: pn, linkID: linkID),
                                      idleTimer(pn, linkID))
                    }
                }
                state.propagationQueue[pn, default: []].append(
                    PropagationItem(messageHash: message.hash, propagationPacked: propagationPacked))
                if state.directLinks[pn] == nil {
                    return establish(&state, pn)
                }
                return .none

            case .syncFromPropagationNode:
                guard let pn = state.outboundPropagationNode else { return .none }
                // A sync already under way is not restarted: reference starts over
                // (`request_messages_from_propagation_node` sends a new list request on an active
                // link, LXMRouter.py:587-597), and here that reset `LXMFNode`'s phase and request id,
                // so a download in flight was dropped on arrival and fetched again. Nor is the
                // request dropped: it often means new mail (a push for a message just stored), so it
                // is remembered (`syncWanted`) and run once when the running sync ends. Every
                // in-progress state ends (`PropagationTransferState.isInProgress`): a link close, a
                // request timeout, the give-up, or a node switch moves it to an outcome.
                guard !state.propagationTransferState.isInProgress, !state.pendingDownloadFromPN else {
                    state.syncWanted = true
                    return .none
                }
                state.syncClosedItsLink = false
                // A new request overwrites any outcome, a sticky failure included
                // (`request_messages_from_propagation_node`, LXMRouter.py:588-616).
                if case let .active(linkID) = state.directLinks[pn] { return startSync(&state, on: linkID) }
                // Waiting for its link, the sync has not asked yet: requests made meanwhile set
                // `syncWanted` (above), and the link-up's `startSync` answers them all.
                state.pendingDownloadFromPN = true
                if state.directLinks[pn] == nil {
                    // Set before `establish`, which may give up at once (a spent budget): the give-up
                    // must then see a state it can fail, not a sticky failure from the last sync.
                    state.propagationTransferState = state.knownPaths.contains(pn) ? .linkEstablishing : .pathRequested
                    let effect = establish(&state, pn)
                    if state.pendingDownloadFromPN { syncAwaitingLink(&state, pn) }
                    return effect
                }
                syncAwaitingLink(&state, pn)
                return .none

            case let .offeredMessageList(offered):
                guard !offered.isEmpty else {
                    // Empty offer: nothing to fetch, the sync is complete (LXMRouter.py:1815-1818).
                    state.propagationTransferState = .complete
                    state.propagationTransferLastResult = 0
                    return .none
                }
                let wants = offered.filter { !state.downloadedTransientIds.contains($0) }
                let haves = offered.filter { state.downloadedTransientIds.contains($0) }
                guard let pn = state.outboundPropagationNode,
                      case let .active(linkID) = state.directLinks[pn] else { return .none }  // link gone → abort
                return .send(.delegate(.requestMessages(linkID: linkID, wants: wants, haves: haves)))

            case let .messagesDownloaded(transientIds):
                state.downloadedTransientIds.formUnion(transientIds)
                // LXMRouter.py:1858-1861. The purge request `LXMFNode` sends next does not change it:
                // the link dropping before the purge lands goes from here to idle, not to a failure.
                state.propagationTransferState = .complete
                state.propagationTransferLastResult = transientIds.count
                return .none

            case let .syncFinished(linkID, stampingForNode):
                // Only the current node's active link, after a sync that completed there. Anything
                // still bound for the node keeps the link: a copy pending in any phase (a link packet
                // awaiting its proof, a Resource in flight or queued), one queued behind the link or
                // withdrawn from that queue, or one in its stamp search. That work's own outcome, and
                // the idle timer, decide the link from here (`.propagatedPacketTimedOut` may close it
                // under a lost proof; this case then finds no active link and does nothing).
                guard let pn = state.outboundPropagationNode, state.directLinks[pn] == .active(linkID: linkID),
                      state.propagationTransferState == .complete
                else { return .none }
                // A sync the app asked for while this one ran: once, here, on the open link.
                if state.syncWanted { return startSync(&state, on: linkID) }
                guard !stampingForNode, !state.hasLinkWork(for: pn), state.pendingPropagatedCopies.isEmpty
                else { return .none }
                // Nothing is in flight here (no pending copy), so the orphan effect is empty. The close
                // that the host reports next leaves `complete` and its result (`syncClosedItsLink`).
                // From there: a new sync request starts over; a later close of a link to the node (a
                // link opened since, closed by either end) goes to idle, as `clean_links` does; an
                // error answer on a later sync sets its own state; a node switch leaves it.
                let orphaned = clearDirectLink(&state, pn)
                state.syncClosedItsLink = true
                return .merge(orphaned, .cancel(id: CancelID.idle(pn)),
                              .send(.delegate(.closeLink(destinationHash: pn))))

            case let .syncError(error, linkID):
                // LXMRouter.py:1781-1791, 1820-1823, 1826-1836. `LXMFNode` tears down `linkID`, the link
                // the answer arrived on. The two PN error codes set their state, which the close that
                // follows keeps (it is above `complete`); anything else leaves it, so the close reports
                // `transferFailed`. Only an answer on the CURRENT propagation node's active link is the
                // sync's: an old PN's link answering after a switch must not mark the new one.
                guard let pn = state.outboundPropagationNode, state.directLinks[pn] == .active(linkID: linkID)
                else { return .none }
                switch error {
                case .noIdentity: state.propagationTransferState = .noIdentityReceived
                case .noAccess: state.propagationTransferState = .noAccess
                case .invalid: break
                }
                return .none

            case let .propagationLinkSignal(linkID, signal):
                // Reference cancels `link.for_lxmessage`, the message that OPENED the link
                // (LXMRouter.py:3293), as REJECTED. Plan ruling 2: we reject the copy whose packet on
                // this link is the oldest still awaiting its receipt. With none (a Resource copy has
                // its own rejection path), nothing is rejected.
                guard signal == LXMFPropagation.errorInvalidStamp,
                      var list = state.propagationPacketsOnLink[linkID],
                      let index = list.firstIndex(where: { awaitsPacketReceipt(state, $0) })
                else { return .none }
                let hash = list.remove(at: index)
                state.propagationPacketsOnLink[linkID] = list.isEmpty ? nil : list
                let key = DeliveryKey.propagated(hash)
                return .merge(cancelTimers(key), fail(&state, key, reason: .rejected))

            case let .linkEstablished(dest, linkID):
                // Defensive (unreachable through `establish` today, which only runs with no active
                // link): a new link replacing a still-active one would otherwise strand the old
                // link's transfer — its `linkResourceInFlight` entry and its `.transferring` copy,
                // which no event names any more. Treat it as lost with that link.
                var orphaned: Effect<Action> = .none
                if case let .active(oldLink) = state.directLinks[dest], oldLink != linkID,
                   state.linkResourceInFlight[oldLink] != nil {
                    orphaned = orphanTransfer(&state, linkID: oldLink)
                }
                // The link request's outcome (R55): its counts are final, and the hand-offs they
                // reach are armed, before the attempts reset and the queues drain.
                orphaned = .merge(orphaned, linkRequestConcluded(&state, dest))
                state.directLinks[dest] = .active(linkID: linkID)
                state.establishAttempts[dest] = nil
                state.propagationLinkRetryWaits.remove(dest)   // its timer then finds nothing to do
                if dest == state.outboundPropagationNode { state.syncClosedItsLink = false }
                // Defensive: if a link arrived while we were still parked in awaitingPath, cancel
                // the park timer — the park is over.
                let cancelPathTimer: Effect<Action> = .cancel(id: CancelID.pathRequest(dest))
                // A propagated copy retrying for this destination goes out now, as its next counted
                // attempt, through the path a due retry takes (its pending timer is replaced, as at a
                // hold's release); the sends follow the queue drain below. Reference opens the node
                // link with `established_callback=self.process_outbound` (LXMRouter.py:3291), so a
                // waiting message is sent the moment its link is up. This is also what bounds a node
                // link that keeps coming up and dropping: `establishAttempts` resets here, so without
                // a charge per link-up the copy, uncharged while its link is reopened (`.retryDue`),
                // would retry forever. Selected BEFORE the queues drain: a packet-sized copy drained
                // below is armed `.retrying` and sent there, and selecting it too sent it twice and
                // charged it twice. A copy transferring or queued on this link, or still in its
                // stamp search (not in `pendingDeliveries`), is left alone.
                //
                // A delivery copy that came due while this link was down (`dueAwaitingLink`, R55)
                // goes out now the same way, rather than at the end of another wait: a link that is
                // up for short windows would otherwise never see it (review N1). So does one whose
                // attempt a request already counted (`prepaid`): reference sends a message the moment
                // the link opened for it is up, without counting again (LXMRouter.py:3224, 3174-3184).
                state.dueAwaitingLink = state.dueAwaitingLink.filter { state.pendingDeliveries[$0] != nil }
                let dueHere = state.dueAwaitingLink.filter {
                    state.pendingDeliveries[$0]?.resend.destinationHash == dest
                }
                state.dueAwaitingLink.subtract(dueHere)
                let waiting = state.pendingDeliveries
                    .filter { $0.value.phase == .retrying && $0.value.resend.destinationHash == dest
                              && ($0.key.leg == .propagated || dueHere.contains($0.key) || $0.value.prepaid) }
                    .keys.sorted { $0.messageHash.lexicographicallyPrecedes($1.messageHash) }
                let queued = state.outboundQueue[dest] ?? []
                state.outboundQueue[dest] = nil
                let propQueued = state.propagationQueue[dest] ?? []
                state.propagationQueue[dest] = nil
                // Copies queued on a previous link go first; newly drained ones queue behind them.
                var effects: [Effect<Action>] = [orphaned, startNextQueued(&state, dest: dest)]
                for m in queued {
                    let key = DeliveryKey.delivery(m.hash)
                    let asResource = m.directRepresentation == .resource
                    arm(&state, key, .direct(destinationHash: dest, data: m.packed, asResource: asResource))
                    if asResource {
                        effects.append(startOrQueueResource(&state, key, dest: dest, linkID: linkID))
                    } else {
                        effects.append(.send(.delegate(.sendDirect(linkID: linkID, data: m.packed, asResource: false))))
                        effects.append(deliveryRetryTimer(state, key))
                    }
                }
                for item in propQueued {
                    let key = DeliveryKey.propagated(item.messageHash)
                    arm(&state, key, .propagated(destinationHash: dest, data: item.propagationPacked))
                    if item.propagationPacked.count <= Link.mdu {
                        notePropagatedPacket(&state, linkID: linkID, item.messageHash)
                        effects.append(.send(.delegate(.sendPropagatedPacket(linkID: linkID,
                                                                              propagationPacked: item.propagationPacked,
                                                                              messageHash: item.messageHash))))
                        effects.append(deliveryRetryTimer(state, key))
                    } else {
                        effects.append(startOrQueueResource(&state, key, dest: dest, linkID: linkID))
                    }
                }
                for key in waiting {
                    effects.append(.concatenate(cancelTimers(key),
                                                .send(.retryDue(messageHash: key.messageHash, leg: key.leg))))
                }
                // Always arm — not only when a queue was drained. A link re-established for a
                // still-pending delivery or a PN sync drains no queue, so the old "only if queued"
                // left it with no timer while the prior link's stale timer lived on (F5.2). The
                // cancelInFlight on CancelID.idle(dest) also cancels that stale timer here.
                effects.append(idleTimer(dest, linkID))
                // The waiting sync starts; it answers every request made while it waited.
                if dest == state.outboundPropagationNode, state.pendingDownloadFromPN {
                    state.pendingDownloadFromPN = false
                    effects.append(startSync(&state, on: linkID))
                }
                effects.append(cancelPathTimer)
                return .merge(effects)

            case let .linkClosed(dest):
                return closed(&state, dest)

            case let .linkRequestSent(dest):
                return linkRequestConcluded(&state, dest)

            case let .refundEstablishment(dest):
                // The copies that request counted (R55) get their attempts back too, and are due
                // again: the next request made for them counts them. No hand-off was armed for
                // them: that waits for a request's transmission (`.linkRequestSent`), or its
                // outcome as a fallback (`linkRequestConcluded`), and this one was never sent.
                var effects: [Effect<Action>] = []
                for (key, prepaidBefore) in state.linkRequestCharges.removeValue(forKey: dest) ?? [:] {
                    guard var pending = state.pendingDeliveries[key], pending.phase == .retrying else { continue }
                    pending.attempts -= 1
                    pending.prepaid = prepaidBefore
                    state.pendingDeliveries[key] = pending
                    state.dueAwaitingLink.insert(key)
                    effects.append(cancelTimers(key))
                }
                if state.directLinks[dest] == .establishing { state.refundedLinkRequests.insert(dest) }
                if let attempts = state.establishAttempts[dest], attempts > 0 {
                    state.establishAttempts[dest] = attempts > 1 ? attempts - 1 : nil
                }
                return .merge(effects)

            case let .pathLostAndClosed(dest):
                // ONE reduction: forget the falsified route, then run the ordinary close. Because
                // both happen in a single pass, `closed`'s call to `establish` is guaranteed to see
                // the cleared `knownPaths` and take the park branch. Nothing can interleave between
                // the two halves — which is the entire reason this is one action and not two.
                state.knownPaths.remove(dest)
                return closed(&state, dest)

            case let .withdrawUnsentDeliveryCopy(hash):
                guard state.holdsUnsentDeliveryCopy(hash) else { return .none }
                state.withdrawnDeliveryCopies.insert(hash)
                var effects: [Effect<Action>] = []
                let key = DeliveryKey.delivery(hash)
                if state.pendingDeliveries.removeValue(forKey: key) != nil {
                    effects.append(cancelTimers(key))
                }
                // A park or establishment for this destination is left alone: the `learnedPath` that
                // follows opens the link, and the stamped copy queues behind it when it comes back.
                for (dest, messages) in state.outboundQueue where messages.contains(where: { $0.hash == hash }) {
                    let rest = messages.filter { $0.hash != hash }
                    state.outboundQueue[dest] = rest.isEmpty ? nil : rest
                    state.withdrawnLinkCopies[hash] = dest
                }
                return .merge(effects)

            case let .learnedPath(dest):
                // Deliberately does NOT reset the establishment budget.
                //
                // There is no longer any invariant tying `establishAttempts` to `knownPaths`:
                // `.pathRequestDeadline` increments the budget for a destination that is by
                // definition NOT in `knownPaths` (it is parked in `.awaitingPath` precisely
                // because no path is known). So on reaching here the budget may be non-nil and
                // already partly spent by the PARK, not just by link attempts.
                //
                // That is exactly why a reset here would be wrong, and the argument no longer
                // depends on which branch spent the budget:
                //
                //  • The park and the link attempts deliberately SHARE one budget, so that a
                //    destination cannot alternate between the two establish branches and draw a
                //    fresh allowance from each. `learnedPath` is the very transition between
                //    those branches — resetting here would hand out that fresh allowance and
                //    reopen the unbounded cycle assembled from two bounded halves.
                //  • `knownPaths` is a bare Set with no epoch, so a live peer re-announcing on
                //    its normal period reaches here repeatedly; resetting would refresh the
                //    budget forever.
                //
                // Consequence to keep in mind (accepted, not a bug): a path learned late in the
                // park can arrive with the budget nearly or fully spent, so the destination may
                // give up with few or no link attempts. The bound is on the whole establishment
                // saga, not on either half.
                state.knownPaths.insert(dest)
                // Every opportunistic copy waiting for this path makes its attempt now: reference's
                // delivery announce handler makes it due at once (Handlers.py:23-32), and
                // `attempt_due` does on the next 4 s pass (LXMRouter.py:2014). Its path wait stops.
                let waiting = state.pendingDeliveries
                    .filter { $0.value.awaitingPath && $0.value.resend.destinationHash == dest }
                    .keys.sorted { $0.messageHash.lexicographicallyPrecedes($1.messageHash) }
                if !waiting.isEmpty {
                    var released: [Effect<Action>] = []
                    for key in waiting {
                        released.append(.cancel(id: CancelID.pathWait(key)))
                        released.append(attempt(&state, key))
                    }
                    if state.directLinks[dest] == .awaitingPath { released.append(establish(&state, dest)) }
                    return .merge(released)
                }
                if state.directLinks[dest] == .awaitingPath {
                    // Route through establish() so there is exactly ONE counted emitter of
                    // requestLink. Behaviour is unchanged (knownPaths now contains dest, so
                    // establish takes the requestLink branch and sets .establishing).
                    // `establish` cancels the path-request park timer when transitioning from
                    // .awaitingPath to .establishing — no extra cancel needed here.
                    return establish(&state, dest)
                }
                return .none

            case let .requestPathForHost(dest):
                return requestPath(&state, dest)

            case let .pathsRemoved(dests):
                // One copy out and back for the whole report (a sweep can remove thousands).
                var knownPaths = state.knownPaths
                for dest in dests { knownPaths.remove(dest) }
                state.knownPaths = knownPaths
                return .none

            case let .delivered(hash, leg):
                return succeed(&state, DeliveryKey(messageHash: hash, leg: leg))

            case let .opportunisticDelivered(hash):
                return succeed(&state, .delivery(hash))

            case let .resourceDeliveredOnLink(linkID):
                guard let key = state.linkResourceInFlight[linkID] else { return .none }
                state.linkResourceInFlight[linkID] = nil
                var next: Effect<Action> = .none
                if let dest = destination(ofLink: linkID, state) { next = startNextQueued(&state, dest: dest) }
                return .merge(.send(.delivered(messageHash: key.messageHash, leg: key.leg)), next)

            case let .resourceFailedOnLink(linkID, rejected):
                // Reference `LXMessage.__resource_concluded` (LXMessage.py:619-628): for a delivery
                // copy REJECTED is terminal; any other failure tears the link down and returns the
                // message to OUTBOUND, where the next pass counts an attempt after
                // DELIVERY_RETRY_WAIT. A PROPAGATED copy has no REJECTED case: a node refusing the
                // upload (over its per-sync limit, LXMRouter.py:2555-2559) is handled as any other
                // failure, retried until the attempts run out (`__propagation_resource_concluded`,
                // LXMessage.py:630-636).
                guard let key = state.linkResourceInFlight.removeValue(forKey: linkID),
                      var pending = state.pendingDeliveries[key] else { return .none }
                if rejected, key.leg == .delivery {
                    // The link stays up (reference does not tear it down on REJECTED): next copy.
                    let failed = fail(&state, key, reason: .rejected)
                    var next: Effect<Action> = .none
                    if let dest = destination(ofLink: linkID, state) { next = startNextQueued(&state, dest: dest) }
                    return .merge(failed, next)
                }
                var close: Effect<Action> = .none
                if let dest = destination(ofLink: linkID, state) {
                    syncCutOffByOurClose(&state, dest)
                    close = .merge(clearDirectLink(&state, dest), .send(.delegate(.closeLink(destinationHash: dest))))
                }
                // `attempts` counts transfers started: the `maxAttempts`-th failure is the last
                // (held: at the end of its retry wait, as in `orphanTransfer`).
                killedTransferCharge(&pending)
                guard pending.attempts < LXMFDelivery.maxAttempts || state.held else {
                    return .merge(close, fail(&state, key))
                }
                pending.phase = .retrying
                state.pendingDeliveries[key] = pending
                return .merge(close, deliveryRetryTimer(state, key))

            case let .propagatedPacketTimedOut(hash):
                // Charging a `.retryDue` here, as this did, spent two attempts per lost proof (the
                // copy's retry timer already charges each resend), so a minute of silence on an open
                // link failed a short message that a long one survives. Close the node link instead,
                // as `.resourceFailedOnLink` does: `.linkClosed` then reopens it a retry wait later
                // (`propagationLinkRetryWaits`), the copy is charged nothing meanwhile, and the
                // link-up sends it once as its next counted attempt (`.linkEstablished`'s `waiting`).
                // The retry timer stays armed: it re-arms uncharged while the link is reopened.
                //
                // Only a copy still waiting for its proof on the node's ACTIVE link: one settled,
                // failed, or cancelled is gone, and a link already closed or being reopened has
                // nothing to tear down. A timeout cannot come from an earlier link than the active
                // one: a closed session is removed with its pending receipts, and their timers are
                // cancelled with it.
                let key = DeliveryKey.propagated(hash)
                guard let pending = state.pendingDeliveries[key], pending.phase == .retrying,
                      case .active = state.directLinks[pending.resend.destinationHash]
                else { return .none }
                let dest = pending.resend.destinationHash
                syncCutOffByOurClose(&state, dest)
                return .merge(clearDirectLink(&state, dest), .send(.delegate(.closeLink(destinationHash: dest))))

            case let .cancelOutbound(hash):
                let hadWork = state.hasOutboundState(for: hash)
                state.cancelledMessages.insert(hash)
                state.withdrawnDeliveryCopies.remove(hash)
                let withdrawnFrom = state.withdrawnLinkCopies.removeValue(forKey: hash)
                state.pendingPropagatedCopies.remove(hash)
                state.fallbackEligible.remove(hash)
                guard hadWork else { return .none }
                var effects: [Effect<Action>] = []
                var freed: [Data] = []
                // Every destination this message's work named: one now without work, whose link is
                // still being established, is abandoned (below).
                var touched: [Data] = withdrawnFrom.map { [$0] } ?? []
                for leg in [Leg.delivery, .propagated] {
                    let key = DeliveryKey(messageHash: hash, leg: leg)
                    guard let pending = state.pendingDeliveries.removeValue(forKey: key) else { continue }
                    touched.append(pending.resend.destinationHash)
                    effects.append(cancelTimers(key))
                    switch pending.phase {
                    case .retrying:
                        break
                    case .queued:
                        for (dest, keys) in state.resourceQueue where keys.contains(key) {
                            let rest = keys.filter { $0 != key }
                            state.resourceQueue[dest] = rest.isEmpty ? nil : rest
                        }
                    case .transferring:
                        guard let linkID = state.linkResourceInFlight.first(where: { $0.value == key })?.key
                        else { break }
                        state.linkResourceInFlight[linkID] = nil
                        effects.append(.send(.delegate(.cancelResource(linkID: linkID))))
                        if let dest = destination(ofLink: linkID, state) { freed.append(dest) }
                    }
                }
                for (dest, messages) in state.outboundQueue where messages.contains(where: { $0.hash == hash }) {
                    let rest = messages.filter { $0.hash != hash }
                    state.outboundQueue[dest] = rest.isEmpty ? nil : rest
                    touched.append(dest)
                }
                for (dest, items) in state.propagationQueue where items.contains(where: { $0.messageHash == hash }) {
                    let rest = items.filter { $0.messageHash != hash }
                    state.propagationQueue[dest] = rest.isEmpty ? nil : rest
                    touched.append(dest)
                }
                for dest in Set(touched).sorted(by: { $0.lexicographicallyPrecedes($1) }) {
                    effects.append(abandonIfIdle(state, dest))
                    // A node waiting to reopen its link for this message alone: the wait stops, and
                    // its saga ends with its budget, as `closed` ends one with no work left.
                    if !state.hasLinkWork(for: dest), state.propagationLinkRetryWaits.remove(dest) != nil {
                        state.establishAttempts[dest] = nil
                        effects.append(.cancel(id: CancelID.linkRetryWait(dest)))
                    }
                }
                // A message one of whose copies already succeeded has had its terminal outcome
                // (`deliveryConfirmed` / `propagationAccepted`): the remaining copy is torn down
                // above, silently — reporting `deliveryCancelled` after a success would be a second,
                // contradictory terminal.
                if !state.succeededMessages.contains(hash) {
                    effects.append(.send(.delegate(.deliveryCancelled(messageHash: hash))))
                }
                // The cancel reaches the link (above) before the next copy starts on it (below).
                for dest in freed { effects.append(startNextQueued(&state, dest: dest)) }
                return .merge(effects)

            case let .linkActivity(linkID):
                guard let dest = destination(ofLink: linkID, state) else { return .none }
                return idleTimer(dest, linkID)

            case let .propagatedCopyPending(hash):
                state.markPropagatedCopyPending(hash)
                return .none

            case let .markFallbackEligible(hash):
                state.fallbackEligible.insert(hash)
                return .none

            case let .deliveryCopyAbandoned(hash):
                // Eligibility goes first, so `fail` hands off nothing: the app stopped this work.
                state.fallbackEligible.remove(hash)
                state.withdrawnDeliveryCopies.remove(hash)
                let withdrawnFrom = state.withdrawnLinkCopies.removeValue(forKey: hash)
                state.abandonedDeliveryCopies.insert(hash)
                // A copy withdrawn from behind a link may have been that link's last work.
                let failed = fail(&state, .delivery(hash))
                return .merge(failed, withdrawnFrom.map { abandonIfIdle(state, $0) } ?? .none)

            case let .propagatedCopyFailed(hash):
                // A cancel (or an abandon) that got here first already settled this copy.
                guard state.pendingPropagatedCopies.contains(hash) else { return .none }
                return fail(&state, .propagated(hash))

            case let .propagatedCopyRefused(hash, reason):
                // Never started, so there is nothing to fail: the delivery copy's own outcome decides
                // the message. Running `fail` here could report `deliveryFailed` while the delivery copy
                // is still in ITS stamp search, which the router cannot see.
                state.pendingPropagatedCopies.remove(hash)
                return .send(.delegate(.propagationRefused(messageHash: hash, reason: reason)))

            case let .abandonPendingPropagatedCopies(stillSearching):
                let abandoned = state.pendingPropagatedCopies.sorted { $0.lexicographicallyPrecedes($1) }
                state.pendingPropagatedCopies = []
                var effects: [Effect<Action>] = []
                // A delivery copy still searching its stamp is invisible to `fail`'s outstanding
                // check, so failing here would report `deliveryFailed` and then, once that copy is
                // handed over and confirmed, a second terminal.
                for hash in abandoned where !stillSearching.contains(hash) {
                    effects.append(fail(&state, .propagated(hash)))
                }
                return .merge(effects)

            case let .retryDue(hash, leg):
                return attempt(&state, DeliveryKey(messageHash: hash, leg: leg))

            case let .pathWaitElapsed(hash, leg):
                // Stale when the path's arrival already ran the attempt (`.learnedPath` cancels this
                // timer, but a cancel misses a `.run` whose task has not started).
                let key = DeliveryKey(messageHash: hash, leg: leg)
                guard state.pendingDeliveries[key]?.awaitingPath == true else { return .none }
                return attempt(&state, key)

            case let .idleDeadline(dest, linkID):
                // Close ONLY the link this timer was armed for. A stale timer from a prior link on
                // this dest (or one that fired in the close→re-establish gap) finds a different
                // linkID — or none — and no-ops (F5.2).
                guard case let .active(current) = state.directLinks[dest], current == linkID
                else { return .none }
                let orphaned = clearDirectLink(&state, dest)
                return .merge(orphaned, .send(.delegate(.closeLink(destinationHash: dest))))

            case let .pathRequestDeadline(dest):
                // The park timer fired: the path response never arrived (or was rejected by
                // shouldReplace). Reuse `establishAttempts` — the park is part of the same
                // establishment saga, so the destination cannot get a fresh budget by alternating
                // between the requestLink branch and the awaitingPath branch.
                guard state.directLinks[dest] == .awaitingPath else { return .none }
                // Held (`setHold`'s rule): the park ran out, so it is due; nothing is counted or
                // requested now and no timer is armed. The release runs this deadline once.
                guard !state.held else {
                    state.parksDueWhileHeld.insert(dest)
                    return .none
                }
                let attempts = (state.establishAttempts[dest] ?? 0) + 1
                if attempts > LXMFDelivery.maxAttempts {
                    return giveUp(&state, dest, syncFailure: .noPath)
                }
                state.establishAttempts[dest] = attempts
                // The path request counts an attempt for each copy due and waiting for this link
                // (R55). It cannot be refunded, so the hand-offs it reaches are armed at once.
                let (charges, charged) = chargeDueLinkCopies(&state, dest)
                var handOffs = [startFallbackForQueued(&state, dest, attempts: attempts)]
                for key in charged.keys.sorted(by: { $0.messageHash.lexicographicallyPrecedes($1.messageHash) })
                where (state.pendingDeliveries[key]?.attempts ?? 0) >= LXMFDelivery.propagationFallbackAfterAttempts {
                    handOffs.append(startFallbackIfEligible(&state, key.messageHash))
                }
                return .merge(charges, .merge(handOffs),
                              requestPath(&state, dest), pathRequestTimer(state, dest))

            case let .linkRetryWaitElapsed(dest):
                // Ended early (an establishment, a link, a give-up, a cancel): nothing to do.
                guard state.propagationLinkRetryWaits.remove(dest) != nil, state.directLinks[dest] == nil
                else { return .none }
                // The work went while waiting (a copy settled or failed on another path): the saga
                // ends with its budget, as in `closed`.
                guard state.hasLinkWork(for: dest) else {
                    state.establishAttempts[dest] = nil
                    return .none
                }
                let reopened = establish(&state, dest)
                // A sync waiting on this link reports how it is coming, as `closed` would have.
                if dest == state.outboundPropagationNode, state.pendingDownloadFromPN { syncAwaitingLink(&state, dest) }
                return reopened

            case let .setHold(held):
                let wasHeld = state.held
                state.held = held
                // Only a release ends a hold. The app may release on every reconnect, and firing
                // every retry then would resend early and spend an attempt each time.
                guard wasHeld, !held else { return .none }
                // The rule is at `Action.setHold`: act ONCE on what came due while held; leave every
                // running timer alone (spec Amendment A3, "resume where it stood").
                var effects: [Effect<Action>] = []
                // Hand-offs a link request reached while held go now (`handOffsDeferred`).
                let deferred = state.handOffsDeferred.sorted { $0.lexicographicallyPrecedes($1) }
                state.handOffsDeferred = []
                effects.append(contentsOf: deferred.map { startFallbackIfEligible(&state, $0) })
                // Copies due while held first, so that a delivery copy whose link is down is due
                // (`dueAwaitingLink`) when the establishments below request its link, and that request
                // counts its attempt (R55).
                let dueWhileHeld = state.retriesDueWhileHeld
                state.retriesDueWhileHeld = []
                let retrying = state.pendingDeliveries.filter {
                    $0.value.phase == .retrying && dueWhileHeld.contains($0.key)
                }
                let due = retrying.keys.sorted {
                    $0.messageHash == $1.messageHash
                        ? $0.leg == .delivery
                        : $0.messageHash.lexicographicallyPrecedes($1.messageHash)
                }
                for key in due {
                    guard let pending = retrying[key] else { continue }
                    var canTransmit = false
                    if case let .opportunistic(dest, _) = pending.resend {
                        canTransmit = true
                        // A request sent before the hold may have died with the socket, so this
                        // attempt's request is not debounced against it (as the parks below force
                        // theirs). It is recorded again when it is sent.
                        state.pathRequestTimes[dest] = nil
                    }
                    if case .active = state.directLinks[pending.resend.destinationHash] { canTransmit = true }
                    if canTransmit {
                        effects.append(.concatenate(cancelTimers(key),
                                                    .send(.retryDue(messageHash: key.messageHash, leg: key.leg))))
                    } else if key.leg == .delivery {
                        // Its link is down: as `.retryDue` does, it fails if its attempts are spent,
                        // and otherwise waits, due, for its link (counted by the request for it).
                        if pending.attempts >= LXMFDelivery.maxAttempts {
                            effects.append(fail(&state, key))
                        } else {
                            state.dueAwaitingLink.insert(key)
                        }
                    } else {
                        // A propagated copy goes when its node link comes up (`.linkEstablished`);
                        // its ordinary timer re-arms uncharged meanwhile.
                        state.dueAwaitingLink.insert(key)
                        effects.append(deliveryRetryTimer(state, key))
                    }
                }
                let dueParks = state.parksDueWhileHeld
                state.parksDueWhileHeld = []
                for dest in state.destinationsAwaitingLinks {
                    if state.directLinks[dest] == .awaitingPath {
                        // A park that ran out while held runs its deadline now (counted, as the clock
                        // alone would); any other asks again, its deadline unmoved (a request sent
                        // before the hold may have died with the socket).
                        effects.append(dueParks.contains(dest)
                            ? .send(.pathRequestDeadline(destinationHash: dest))
                            : requestPath(&state, dest, force: true))
                    } else if !state.propagationLinkRetryWaits.contains(dest) {
                        // Establishment the hold deferred. A node still in its retry wait is left
                        // to its timer (`.linkRetryWaitElapsed`).
                        effects.append(establish(&state, dest))
                    }
                }
                return .merge(effects)

            case .delegate:
                return .none
            }
        }
    }

    /// The sender (source hash) an inbound `.received` claims, read from the header bytes without
    /// unpacking the message; nil for any other action and for data too short to hold a header.
    /// An opportunistic payload starts with the source hash (the destination hash travelled in the
    /// packet header); a link message or propagated download carries the destination hash first.
    /// Unauthenticated: it only says whose rows to load before `.received` checks the signature.
    static func sender(of action: Action) -> Data? {
        guard case let .received(method, _, data) = action else { return nil }
        let length = LXMessage.destinationLength
        let offset = method == .opportunistic ? 0 : length
        guard data.count >= offset + length + LXMessage.signatureLength else { return nil }
        let start = data.startIndex + offset
        return Data(data[start..<(start + length)])
    }
}

extension LXMFRouter.State {
    /// Whether the router holds any outbound work for `messageHash`: a pending copy in any phase, or
    /// a message queued behind link establishment. `cancelOutbound` reports `deliveryCancelled` only
    /// when this is true; `LXMFNode` reports it itself when the only work was a delivery stamp search.
    func hasOutboundState(for messageHash: Data) -> Bool {
        pendingDeliveries.keys.contains { $0.messageHash == messageHash }
            || outboundQueue.values.contains { $0.contains { $0.hash == messageHash } }
            || propagationQueue.values.contains { $0.contains { $0.messageHash == messageHash } }
            || pendingPropagatedCopies.contains(messageHash)
            || withdrawnDeliveryCopies.contains(messageHash)
    }

    /// Every message hash `hasOutboundState(for:)` is true for, built in one pass, so a caller asking
    /// about many messages pays O(outbound work) once instead of per message. Keep the two in step.
    func outboundMessageHashes() -> Set<Data> {
        var hashes = Set(pendingDeliveries.keys.map(\.messageHash))
        for queued in outboundQueue.values { hashes.formUnion(queued.map(\.hash)) }
        for queued in propagationQueue.values { hashes.formUnion(queued.map(\.messageHash)) }
        hashes.formUnion(pendingPropagatedCopies)
        hashes.formUnion(withdrawnDeliveryCopies)
        return hashes
    }

    /// Whether this router holds the delivery copy of `messageHash` and can give it back: queued
    /// behind a link that is not up (so not transmitted), or armed as an opportunistic copy.
    ///
    /// The opportunistic case relies on the caller. That copy went out at once when it was handed
    /// over, and each retry sends it again once a path is known; Transport drops every such send to
    /// a destination it has not learned. `LXMFNode` only asks for a copy it handed over while the
    /// destination was unlearned, and only at the first announce since, so none of it left the node.
    /// A link copy already armed (sent on an active link) or transferring is never given back.
    func holdsUnsentDeliveryCopy(_ messageHash: Data) -> Bool {
        if let pending = pendingDeliveries[.delivery(messageHash)] {
            if case .opportunistic = pending.resend { return true }
            return false
        }
        return outboundQueue.values.contains { $0.contains { $0.hash == messageHash } }
    }

    /// Whether `dest` has work that needs a link to it: a pending direct or propagated copy, a queued
    /// message (or one withdrawn from that queue to be re-stamped), or an outstanding sync.
    ///
    /// A closed link with work re-establishes; one without it ends its retry budget.
    func hasLinkWork(for dest: Data) -> Bool {
        let hasPending = pendingDeliveries.values.contains {
            switch $0.resend {
            case let .direct(d, _, _): return d == dest
            case let .propagated(d, _): return d == dest
            case .opportunistic: return false
            }
        }
        let hasQueued = !(outboundQueue[dest]?.isEmpty ?? true)
            || !(propagationQueue[dest]?.isEmpty ?? true)
            || withdrawnLinkCopies.values.contains(dest)
        // An outstanding sync is work too. `pendingDownloadFromPN` is only cleared when the
        // `.linkEstablished` case actually drains it into `requestMessageList` (see that
        // case; deliberately not a line number — this citation has drifted three times), so
        // if it is still set here the sync never happened — without this the PN link would un-wedge
        // but never retry, since a bare `syncFromPropagationNode` queues no message and arms
        // no timer. Bounded by `establish()`'s budget like any other destination.
        let hasPendingSync = dest == outboundPropagationNode && pendingDownloadFromPN
        return hasPending || hasQueued || hasPendingSync
    }

    /// Whether a propagated copy needs a link to `dest`: one pending for it in any phase, or one queued
    /// behind that link. A sync alone is not such work.
    func hasPropagatedCopyWork(for dest: Data) -> Bool {
        !(propagationQueue[dest]?.isEmpty ?? true) || pendingDeliveries.contains {
            if case let .propagated(d, _) = $0.value.resend { return d == dest }
            return false
        }
    }

    /// Whether a link to `dest` is on its way back: being established, parked awaiting a path, or
    /// waiting out a propagation node's retry wait (`propagationLinkRetryWaits`).
    func isReopeningLink(to dest: Data) -> Bool {
        switch directLinks[dest] {
        case .establishing, .awaitingPath: return true
        case .active: return false
        case nil: return propagationLinkRetryWaits.contains(dest)
        }
    }

    /// Destinations with link work and no link under way (none, or parked awaiting a path): those a
    /// hold deferred, which its release re-establishes. Sorted, so the release's effects are ordered.
    var destinationsAwaitingLinks: [Data] {
        var candidates = Set(outboundQueue.keys).union(propagationQueue.keys)
        candidates.formUnion(pendingDeliveries.values.map(\.resend.destinationHash))
        if pendingDownloadFromPN, let pn = outboundPropagationNode { candidates.insert(pn) }
        return candidates
            .filter { (directLinks[$0] == nil || directLinks[$0] == .awaitingPath) && hasLinkWork(for: $0) }
            .sorted { $0.lexicographicallyPrecedes($1) }
    }

    /// Mark `hash`'s propagated copy pending — UNLESS the message is cancelled, in which case there
    /// is nothing to mark. (A deliberate re-send from the app is not cancelled: `LXMFNode` calls
    /// `uncancel` before this.) A cancelled message must not be revived (the
    /// router holds no delivery copy for it either, so marking it pending here would make
    /// `hasOutboundState` report work that doesn't exist, and a later `abandonPendingPropagatedCopies`
    /// would `fail` it into a stray `deliveryFailed` with no preceding send).
    ///
    /// The ONE place this rule is applied: `.propagatedCopyPending` goes through here. (A fallback's
    /// copy is marked by `startFallbackIfEligible` instead, which a cancel has already disarmed.)
    mutating func markPropagatedCopyPending(_ hash: Data) {
        guard !cancelledMessages.contains(hash) else { return }
        pendingPropagatedCopies.insert(hash)
    }

    /// The app is sending `hash` afresh: forget that it was cancelled, so this send is an ordinary
    /// send. `LXMFNode`'s app-facing send actions call this FIRST, synchronously. The guards on
    /// `cancelledMessages` exist for LATE hand-overs from a cancelled attempt's stamp search, not
    /// for a deliberate re-send, which they would otherwise swallow (the row stuck on "sending").
    mutating func uncancel(_ hash: Data) {
        cancelledMessages.remove(hash)
        abandonedDeliveryCopies.remove(hash)
        confirmedDeliveryCopies.remove(hash)
    }
}

extension LXMFRouter.ResendInfo {
    /// The destination this copy is addressed to: the recipient, or the propagation node.
    var destinationHash: Data {
        switch self {
        case let .opportunistic(destinationHash, _): return destinationHash
        case let .direct(destinationHash, _, _): return destinationHash
        case let .propagated(destinationHash, _): return destinationHash
        }
    }
    /// Whether this copy is sent on a link (direct or propagated), not as a single packet.
    var needsLink: Bool {
        if case .opportunistic = self { return false }
        return true
    }
}

/// `clock`'s now, type-erased for `State.pathRequestTimes` (the router's clock is an existential,
/// so its instant type is only known here, where it is opened).
func lxmfClockStamp<C: Clock<Duration>>(_ clock: C) -> AnyHashable { AnyHashable(clock.now) }

/// Time since `stamp` (made by `lxmfClockStamp` on the same clock); nil for a stamp of another clock.
func lxmfClockAge<C: Clock<Duration>>(of stamp: AnyHashable, on clock: C) -> Duration? {
    guard let then = stamp.base as? C.Instant else { return nil }
    return then.duration(to: clock.now)
}
