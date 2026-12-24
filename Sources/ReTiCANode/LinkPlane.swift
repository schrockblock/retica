import Foundation
import CryptoKit
import ComposableArchitecture
import ReTiCA
import ReTiCATransport

/// Why a link could not be opened. Distinguishes failures that mean "our PATH is wrong"
/// (recoverable by requesting a fresh one) from "the PEER did not complete" (recoverable only
/// by retrying the link). `LXMFNode` routes on this — see its `linkFailed` handler.
///
/// Three are PATH-shaped: `.noPath`, `.pathStale` and `.establishmentTimedOut` all describe a route
/// we cannot reach the peer over. `.handshakeRejected` is PEER-shaped — the one case where the peer
/// demonstrably received our packets. `.stampFailure` is neither: nothing was sent.
public enum LinkFailure: Equatable, Sendable {
    /// No learned path at all for the destination.
    case noPath
    /// A learned path exists but names an interface that is gone (BLE peer reconnected with a
    /// new InterfaceID, interface removed). `Transport.reachableLearned` is the detector.
    case pathStale
    /// A link was minted and no proof came back within the establishment timeout. Treated as
    /// PATH-shaped: the peer never responded, so the most likely cause is that our route to it is
    /// wrong. Requesting a fresh path is cheap and bounded; retrying the link against a dead route
    /// costs the whole budget.
    case establishmentTimedOut
    /// The peer answered and the handshake failed to validate. PEER-shaped — a path request would
    /// not help, because the path demonstrably works.
    case handshakeRejected
    /// The destination announced a link cost and we could not produce a LINKREQUEST key meeting it:
    /// the cost is above `LinkPlane.maxLinkStampCost`, or the search ran out its
    /// `NetworkStamp.linkStampTimeout`. Reference `Link.STAMP_FAILURE` (Link.py:337-342). No packet
    /// left this node, so it says nothing about the path or the peer. A search ended because its
    /// interface went away, or the endpoint stopped, reports `.pathStale` instead.
    case stampFailure
}

/// The interface-agnostic link/resource/request plane: owns the live `LinkSession`s and the
/// request-handler registry, and surfaces link lifecycle + resource + request delegates.
///
/// It never reads `Transport` state — the host passes in whatever a link needs at creation
/// time (identity, destination hash, the `InterfaceID` the link rides). Outbound link packets
/// are surfaced as `.delegate(.transmit(interfaceID, raw))`; the host resolves that
/// `InterfaceID` to a concrete interface (one fixed ID for TCP; a per-peer map for BLE).
@Reducer
public struct LinkPlane {
    @ObservableState
    public struct State: Equatable {
        public var links: IdentifiedArrayOf<LinkSession.State> = []
        public var registrations: [Data: RequestRegistration] = [:]
        /// Upper bound on concurrently-held ESTABLISHED responder links — those that reached
        /// `.active`, i.e. whose peer completed a handshake and therefore demonstrably holds the
        /// session key. `nil` disables the cap; `0` means zero, NOT unlimited (same rule
        /// `PropagationNode` documents for its transfer limit).
        ///
        /// Enforced at PROMOTION, in the `.delegate(.established)` handler — never in
        /// `acceptLinkRequest`. Unauthenticated input must not be able to spend this budget; it
        /// spends `maxIncompleteResponderLinks` instead.
        ///
        /// Only responder links are capped. Initiator links are ours; capping them would let an
        /// inbound flood evict our own outbound links and turn the cap into a DoS amplifier.
        public var maxResponderLinks: Int?
        /// Upper bound on concurrently-held responder links that have NOT reached `.active`.
        /// `nil` disables the bound; `0` means zero, NOT unlimited.
        ///
        /// This is the only budget an unauthenticated LINKREQUEST can spend, and it is deliberately
        /// a separate and much smaller one than `maxResponderLinks`. The two populations have
        /// nothing in common: a half-open element is minted for anyone who can put bytes on the
        /// wire and is held for at most one `establishmentTimeout`, whereas an `.active` responder
        /// link cost its peer a completed handshake and may live indefinitely.
        ///
        /// Sizing. A legitimate handshake occupies a slot for about one round trip, not for the
        /// whole establishment timeout, so even a busy propagation node holds far fewer half-open
        /// elements at once than this allows. Keeping the bound well below `maxResponderLinks`
        /// means the worst a flood can do is deny NEW inbound establishment for the length of an
        /// establishment timeout; it can neither consume the plane nor touch a link that is
        /// already up.
        public var maxIncompleteResponderLinks: Int?
        /// Upper bound on half-open responder links with a STRETCHED establishment timeout
        /// (strictly greater than `LinkTiming.defaultEstablishmentTimeout`) held per ARRIVAL
        /// interface. Applies in addition to `maxIncompleteResponderLinks`, never instead of it.
        ///
        /// Why. `maxIncompleteResponderLinks` is one budget shared by every interface, and its
        /// sizing assumed a half-open element leaves within 15 s, so pinning all of it takes about
        /// 32/15 ≈ 2.1 requests per second — more than LongFast airtime carries. Contract 4 stretches
        /// a responder that a LINKREQUEST reached over a slow interface to `2·L(b_recv) + 6`
        /// (≈ 45.6 s at 202 bps), which drops that rate to ≈ 0.7 req/s, and that a radio CAN send.
        /// Without this bound one slow interface could hold the whole shared budget and refuse
        /// every TCP/BLE link request behind it. Capping the stretched population per interface at
        /// ⌈32/4⌉ = 8 lets one slow interface spend at most a quarter of the shared budget.
        ///
        /// Requests that get the default 15 s (TCP, BLE, unknown bitrate) are never counted against
        /// or refused by this bound. Only INCOMPLETE links count: a slot frees when its link
        /// reaches `.active` or leaves on its establishment deadline.
        public static let maxStretchedIncompleteResponderLinksPerInterface = 8
        /// Initiator links waiting for a stamped LINKREQUEST key, one per in-flight search. Each
        /// becomes a `LinkSession` in `links` only when its search finds a key, so its establishment
        /// timeout starts after the search, as reference's does (`Link.__initiate` sends the request,
        /// and starts the watchdog, only once the key exists).
        public var stampingLinks: IdentifiedArrayOf<StampingLink> = []
        /// Initiator links (and their key searches) opened with `.openOwnedLink`, by element id. Their
        /// establishment and failure are reported only as `ownedLinkEstablished` / `ownedLinkFailed`,
        /// so a consumer that opens plain links never mistakes one for its own. Removed when the link
        /// closes or fails.
        public var linkOwners: [UUID: LinkOwner] = [:]
        /// Local destination hash → the largest plain Resource, in bytes of advertised data size,
        /// that a link to it accepts (`LinkSession.State.incomingResourceLimit`, set when the
        /// responder link is created). A destination not here accepts every Resource. Reference sets
        /// this per destination with `ACCEPT_APP` and a size callback: `lxmf.delivery` refuses over
        /// `delivery_per_transfer_limit` (LXMF 1.3.0 LXMRouter.py:2295-2296, 2313-2320),
        /// `lxmf.propagation` over `propagation_per_sync_limit` (:2525-2526, 2555-2559). Links opened
        /// before an entry changes keep the limit they were created with.
        public var incomingResourceLimits: [Data: Int] = [:]
        /// Remote destination hash → the same limit for a plain Resource arriving on the NEXT link WE
        /// open to it; consumed when that link is created. A destination not here gets an unlimited
        /// link, as every link of ours had before: an app's own links (a sync service pushing large
        /// blobs as plain Resources) must not inherit LXMF's limit.
        ///
        /// `LXMFNode` puts an entry here only for the direct link it opens to an `lxmf.delivery`
        /// destination. Reference makes that link a delivery link once it has delivered a message:
        /// it identifies on it and calls `delivery_link_established` (LXMF 1.3.0
        /// LXMRouter.py:3069-3081), which sets `ACCEPT_APP` with the delivery limit, so a peer's
        /// message back over it is refused over the limit. Before that, reference accepts nothing on
        /// the link (`ACCEPT_NONE`), so the limit from the start is never stricter than reference.
        /// Bounded: one entry per destination whose link open never reached creation.
        public var initiatorResourceLimits: [Data: Int] = [:]
        /// Stamp a link request to a destination whose link cost we do not know, at
        /// `NetworkStamp.defaultLinkRequestCost` (RNS `Transport.ALWAYS_STAMP_LRS`, on from 1.6.2). A
        /// 1.6.2 destination demands that much whether or not we heard its cost (Destination.get_link_cost,
        /// Link.py:198). Off by default, as in 1.6.0. A host sets it at construction.
        public var alwaysStampLinkRequests = false
        public init(links: IdentifiedArrayOf<LinkSession.State> = [],
                    registrations: [Data: RequestRegistration] = [:],
                    maxResponderLinks: Int? = 256,
                    maxIncompleteResponderLinks: Int? = 32) {
            self.links = links
            self.registrations = registrations
            self.maxResponderLinks = maxResponderLinks
            self.maxIncompleteResponderLinks = maxIncompleteResponderLinks
        }
    }

    /// An initiator link whose LINKREQUEST key is still being searched for. Everything `openLink` was
    /// given, plus the Ed25519 half of the ephemeral key, which is fixed before the search because it
    /// is part of the stamp material (Link.py:355-358).
    public struct StampingLink: Equatable, Identifiable, Sendable {
        public let id: UUID
        public let destinationIdentity: Identity
        public let destinationHash: Data
        public let interfaceID: InterfaceID
        public let relayNextHop: Data?
        public let establishmentTimeout: TimeInterval
        public let linkCost: Double
        let ed25519PrivateKey: Data
        public let ed25519PublicKey: Data
        public var bitrate: Int? = nil
    }

    /// Who opened a link that is not the host's ordinary (client) link. Reference keeps such links
    /// apart by being separate `RNS.Link` objects with their own callbacks; here the owner tag routes
    /// their establishment and failure to the owner only.
    public struct LinkOwner: Hashable, Sendable {
        public let name: String
        public init(_ name: String) { self.name = name }
        /// `LXMFServiceNode`'s outbound propagation-node sync links.
        public static let propagationPeerSync = LinkOwner("lxmf.propagation.peer-sync")
    }

    /// The highest announced link cost we will search for. Above it, `openLink` fails the link at once
    /// with `LinkFailure.stampFailure`.
    ///
    /// Reference has no such ceiling below `LINK_COST_CAP` (40): it searches any announced cost and
    /// lets `LINK_STAMP_TIMEOUT` (15 s) end the attempt. A key search costs one X25519 key per round,
    /// about 14,000 rounds/s on a Mac and fewer on a phone (`NetworkStamp`), so 15 s covers a cost of
    /// about 17 on a Mac. Cost 20 needs about 2^20 rounds, over a minute, and every point above
    /// doubles it, so a search above 20 would only burn 15 s of CPU (and battery) and then fail. LXMF
    /// 1.3.0 announces 3.25 and RNS's own default `LR_COST` is 12.5, both far below. At or below the
    /// ceiling we search and let the timeout decide, as reference does.
    public static let maxLinkStampCost: Double = 20

    public enum Action: Equatable {
        case link(IdentifiedActionOf<LinkSession>)

        /// Create an initiator link and start establishment. `establishmentTimeout` is computed by
        /// the host, which can see Transport (`LinkTiming.initiatorEstablishmentTimeout`); this
        /// plane never reads Transport state.
        ///
        /// `linkCost` is the link-request stamp cost the destination announced (reference
        /// `Identity.recall_link_cost`), or nil. With a positive cost the plane first searches for an
        /// ephemeral X25519 key meeting it (Link.py:344-382) and opens the link only once it has one;
        /// see `maxLinkStampCost` and `NetworkStamp.linkStampTimeout`.
        ///
        /// `bitrate` is the next hop's interface bitrate (nil: unknown). The link's rtt is never
        /// taken below its handshake's airtime at that bitrate (`LinkSession.State.interfaceBitrate`).
        case openLink(initiatorTo: Identity, destinationHash: Data,
                      interfaceID: InterfaceID, relayNextHop: Data?,
                      establishmentTimeout: TimeInterval = LinkTiming.defaultEstablishmentTimeout,
                      linkCost: Double? = nil, bitrate: Int? = nil)
        /// `.openLink` for `owner`: the same link, but its establishment and every failure before it
        /// are reported only as `ownedLinkEstablished` / `ownedLinkFailed`, and
        /// `abandonStampSearches` never touches its key search.
        case openOwnedLink(owner: LinkOwner, initiatorTo: Identity, destinationHash: Data,
                           interfaceID: InterfaceID, relayNextHop: Data?,
                           establishmentTimeout: TimeInterval = LinkTiming.defaultEstablishmentTimeout,
                           linkCost: Double? = nil, bitrate: Int? = nil)
        /// A search for `stampingLinks[id]` found an X25519 key meeting the cost.
        case stampedKeyFound(id: UUID, x25519PrivateKey: Data, x25519PublicKey: Data)
        /// A search for `stampingLinks[id]` ran out `NetworkStamp.linkStampTimeout`.
        case stampSearchTimedOut(id: UUID)
        /// Cancel every in-flight key search and fail its link with `.pathStale`. The host sends this
        /// when it stops, so no search outlives the endpoint. (`.interfaceDisconnected` does the same
        /// for the searches bound to that one interface.)
        case cancelStampSearches
        /// Cancel the key searches for links to `destinationHash` and drop them, reporting nothing.
        /// The host sends this when it has given up on that destination's link, so nobody is waiting
        /// for the outcome. A link already minted (its search done, or none needed) is not touched.
        ///
        /// It drops only the plain (`.openLink`) searches: an owned link's search is its owner's, and
        /// the owner must hear how it ends (`ownedLinkFailed`), so it is never abandoned here.
        case abandonStampSearches(destinationHash: Data)
        /// Create a responder link for an inbound LINKREQUEST and accept it. `arrivalBitrate` is
        /// the bitrate of the interface the request arrived on (`nil` = unknown → 15 s); it sets the
        /// establishment deadline via `LinkTiming.responderEstablishmentTimeout`.
        ///
        /// Stamp enforcement for inbound LINKREQUESTs happens in `Transport`, before it sends this
        /// action. Sending the action directly accepts the request without checking any stamp.
        case acceptLinkRequest(owner: Identity, destinationHash: Data,
                               interfaceID: InterfaceID, data: Data, arrivalBitrate: Int? = nil)
        /// Route an inbound link-addressed packet to the link that owns it.
        case routeLinkPacket(linkID: Data, arrivalInterface: InterfaceID, data: Data)

        /// A local interface went away. Grants each link bound to it ONE unauthenticated re-home
        /// so a reconnected peer is not stranded — see `LinkSession.State.rehomePermitted`.
        case interfaceDisconnected(InterfaceID)

        case sendOverLink(linkID: Data, data: Data)
        case sendResourceOverLink(linkID: Data, data: Data)
        /// Cancel our outbound Resource `hash` on `linkID` (see `LinkSession.Action.cancelResource`).
        case cancelResource(linkID: Data, hash: Data)
        case identifyOverLink(linkID: Data, identity: Identity)
        /// `maxResponseSize`: see `LinkSession.Action.sendRequest`.
        case sendRequestOverLink(linkID: Data, path: String, data: Data, maxResponseSize: Int? = nil)
        case sendResponseOverLink(linkID: Data, requestID: Data, data: Data)
        case sendWithReceiptOverLink(linkID: Data, data: Data, token: Data)
        /// Prove one inbound data packet on `linkID` (reference `RNS.Packet.prove()`).
        case provePacketOverLink(linkID: Data, packetHash: Data)
        /// Channel on `linkID` (see `LinkSession.Action.openChannel` and its siblings).
        case openChannelOverLink(linkID: Data)
        case registerChannelMessageTypeOverLink(linkID: Data, type: ChannelMessageType)
        case sendChannelMessageOverLink(linkID: Data, type: ChannelMessageType, payload: Data, token: Data)
        /// Buffer streams on `linkID` (see `LinkSession.Action.openStreamReader` and its siblings).
        case openStreamReaderOverLink(linkID: Data, streamID: UInt16)
        case closeStreamReaderOverLink(linkID: Data, streamID: UInt16)
        case writeStreamOverLink(linkID: Data, streamID: UInt16, data: Data, token: Data)
        case closeStreamWriterOverLink(linkID: Data, streamID: UInt16, token: Data)
        case closeLink(linkID: Data)
        case registerRequestHandler(path: String, policy: RequestPolicy)
        case deregisterRequestHandler(path: String)

        case delegate(Delegate)
        @CasePathable
        public enum Delegate: Equatable {
            /// Send `data` on the interface identified by this `InterfaceID`.
            case transmit(InterfaceID, Data)
            case linkEstablished(linkID: Data, destinationHash: Data)
            case linkDataReceived(linkID: Data, data: Data, packetHash: Data)
            case linkClosed(linkID: Data, reason: LinkSession.CloseReason)
            case linkFailed(destinationHash: Data, reason: LinkFailure)
            /// `linkEstablished` / `linkFailed` for a link opened with `.openOwnedLink`, in place of
            /// them. Everything after establishment (`linkClosed`, data, requests, resources) is
            /// reported as for any link, keyed by its link id.
            case ownedLinkEstablished(owner: LinkOwner, linkID: Data, destinationHash: Data)
            case ownedLinkFailed(owner: LinkOwner, destinationHash: Data, reason: LinkFailure)
            /// A request went out on `linkID` under `requestID` (see `LinkSession`'s `requestSent`).
            case requestSent(linkID: Data, requestID: Data, path: String)
            case resourceReceived(linkID: Data, data: Data)
            /// Our plain outbound Resource on `linkID` was taken on under `resourceHash`, before it
            /// is prepared or advertised (see `LinkSession`'s `resourceStarted`).
            case resourceStarted(linkID: Data, resourceHash: Data)
            case resourceConcluded(linkID: Data, resourceHash: Data)
            case resourceFailed(linkID: Data, resourceHash: Data, rejected: Bool)
            case resourceProgress(linkID: Data, resourceHash: Data, role: ResourceTransfer.Role,
                                  bytesDone: Int, bytesTotal: Int, segment: Int, segments: Int)
            case linkIdentified(linkID: Data, remoteIdentity: Identity)
            case requestReceived(linkID: Data, requestID: Data, pathHash: Data, data: Data)
            case responseReceived(linkID: Data, requestID: Data, data: Data)
            case requestFailed(linkID: Data, requestID: Data)
            case packetDelivered(token: Data)
            case packetDeliveryFailed(token: Data)
            /// `LinkSession`'s channel delegates, keyed by the link they happened on.
            case channelMessageReceived(linkID: Data, msgType: UInt16, payload: Data)
            case channelMessageSent(linkID: Data, token: Data, sequence: UInt16)
            case channelMessageDelivered(linkID: Data, token: Data)
            case channelSendRejected(linkID: Data, token: Data, reason: ChannelSendRejection)
            /// `LinkSession`'s stream delegates, keyed by the link they happened on.
            case streamDataReceived(linkID: Data, streamID: UInt16, data: Data, eof: Bool)
            case streamWritten(linkID: Data, token: Data, consumed: Int)
            case streamIDRejected(linkID: Data, streamID: UInt16, token: Data?)
            /// A local link's linkID was assigned / released — Transport tracks these to avoid
            /// relaying or shadowing links we are an endpoint of.
            case localLinkOpened(linkID: Data)
            case localLinkClosed(linkID: Data)
        }
    }

    public init() {}

    @Dependency(\.uuid) var uuid
    @Dependency(\.requestResponder) var requestResponder
    @Dependency(\.continuousClock) var clock
    @Dependency(\.linkKeyStampGenerator) var linkKeyStampGenerator

    private enum CancelID: Hashable { case stampSearch(UUID) }

    /// Cancel these key searches, drop them, and fail each link with `.pathStale`: the interface the
    /// link would ride is gone or going (it disconnected, or the endpoint is stopping).
    ///
    /// Deliberately not `.stampFailure`. LXMFNode retries a stamp failure at once (`requestLink`),
    /// and on a stopping endpoint whose interface outlives `.stop` (a Meshtastic radio reports
    /// offline only after `driver.stop()` returns) that retry started a NEW 15 s search. A
    /// path-shaped failure parks the destination for a fresh path instead, which is also the right
    /// recovery when the interface really went away.
    private func failStampSearches(_ searches: IdentifiedArrayOf<StampingLink>,
                                   from state: inout State) -> Effect<Action> {
        for pending in searches { state.stampingLinks.remove(id: pending.id) }
        return .merge(searches.map { pending in
            .merge(.cancel(id: CancelID.stampSearch(pending.id)),
                   Self.failed(&state, id: pending.id, pending.destinationHash, .pathStale))
        })
    }

    /// The `.stampFailure` outcome for link `id` to `destinationHash`: nothing was sent.
    private static func stampFailed(_ state: inout State, id: UUID, _ destinationHash: Data) -> Effect<Action> {
        failed(&state, id: id, destinationHash, .stampFailure)
    }

    /// A link that will never establish: `ownedLinkFailed` to its owner (whose tag it drops), or the
    /// plain `linkFailed`.
    private static func failed(_ state: inout State, id: UUID, _ destinationHash: Data,
                               _ reason: LinkFailure) -> Effect<Action> {
        if let owner = state.linkOwners.removeValue(forKey: id) {
            return .send(.delegate(.ownedLinkFailed(owner: owner, destinationHash: destinationHash, reason: reason)))
        }
        return .send(.delegate(.linkFailed(destinationHash: destinationHash, reason: reason)))
    }

    /// An initiator link session. Without `ephemeral` it gets an ordinary random key.
    private static func initiatorLink(id: UUID, to identity: Identity, destinationHash: Data,
                                      interfaceID: InterfaceID, ephemeral: Identity = Identity(),
                                      establishmentTimeout: TimeInterval,
                                      relayNextHop: Data?, resourceLimit: Int?, bitrate: Int?) -> LinkSession.State {
        var link = LinkSession.State(id: id, initiatorTo: identity, destinationHash: destinationHash,
                                     interfaceID: interfaceID, ephemeral: ephemeral,
                                     establishmentTimeout: establishmentTimeout, relayNextHop: relayNextHop)
        link.incomingResourceLimit = resourceLimit
        link.interfaceBitrate = bitrate
        return link
    }

    public var body: some ReducerOf<Self> {
        // LATE ACTIONS FOR A REMOVED LINK are dropped quietly. A link element is removed on its
        // `.delegate(.closed)` / `.establishmentFailed`, and TCA drains effect actions
        // breadth-first, so a sibling chain's action for that link can already be queued — e.g. a
        // resource proof and a LINKCLOSE delivered in one TCP read: the close removes the element
        // one level before the proof's transfer `.concluded` arrives. `.forEach` reported that as
        // "received an action for a missing element" (this file's `.forEach`, seen in Nbhd's live
        // suite once Nbhd started closing request links promptly). The element's effects are
        // cancelled on removal (and `LinkSession` now reaps its transfers when it closes); this
        // catches only what was emitted before that.
        IgnoringActionsForRemovedElements(core) { (state: State, action: Action) -> Bool in
            guard case let .link(.element(id, _)) = action else { return false }
            return state.links[id: id] == nil
        }
    }

    private var core: some ReducerOf<Self> {
        Reduce { state, action in
            switch action {
            case let .openLink(identity, destinationHash, interfaceID, relayNextHop, establishmentTimeout, linkCost,
                               bitrate):
                return open(&state, owner: nil, identity, destinationHash, interfaceID, relayNextHop,
                            establishmentTimeout, linkCost, bitrate)

            case let .openOwnedLink(owner, identity, destinationHash, interfaceID, relayNextHop,
                                    establishmentTimeout, linkCost, bitrate):
                return open(&state, owner: owner, identity, destinationHash, interfaceID, relayNextHop,
                            establishmentTimeout, linkCost, bitrate)

            case let .stampedKeyFound(id, x25519PrivateKey, x25519PublicKey):
                guard let pending = state.stampingLinks.remove(id: id) else { return .none }
                // Reference re-derives the key and aborts on a mismatch (Link.py:373-376). The
                // ephemeral identity is X25519 private ‖ Ed25519 private, the same layout as any
                // `Identity`, so `LinkSession` sends its public half as the LINKREQUEST payload.
                guard let ephemeral = Identity(privateKey: x25519PrivateKey + pending.ed25519PrivateKey),
                      ephemeral.publicKey == x25519PublicKey + pending.ed25519PublicKey
                else { return Self.stampFailed(&state, id: id, pending.destinationHash) }
                state.links.append(Self.initiatorLink(id: id, to: pending.destinationIdentity,
                                                      destinationHash: pending.destinationHash,
                                                      interfaceID: pending.interfaceID,
                                                      ephemeral: ephemeral,
                                                      establishmentTimeout: pending.establishmentTimeout,
                                                      relayNextHop: pending.relayNextHop,
                                                      resourceLimit: state.linkOwners[id] == nil
                                                          ? state.initiatorResourceLimits.removeValue(forKey: pending.destinationHash)
                                                          : nil,
                                                      bitrate: pending.bitrate))
                // `.establish` arms the establishment timer, so it starts now, after the search.
                return .send(.link(.element(id: id, action: .establish)))

            case let .stampSearchTimedOut(id):
                guard let pending = state.stampingLinks.remove(id: id) else { return .none }
                return Self.stampFailed(&state, id: id, pending.destinationHash)

            case .cancelStampSearches:
                return failStampSearches(state.stampingLinks, from: &state)

            case let .abandonStampSearches(destinationHash):
                // Silent: no `linkFailed`. The host has already moved on. Plain searches only: an
                // owned link's owner is still waiting for its outcome.
                let abandoned = state.stampingLinks.filter {
                    $0.destinationHash == destinationHash && state.linkOwners[$0.id] == nil
                }
                for pending in abandoned { state.stampingLinks.remove(id: pending.id) }
                return .merge(abandoned.map { .cancel(id: CancelID.stampSearch($0.id)) })

            default:
                return coreRest(&state, action)
            }
        }
        .forEach(\.links, action: \.link) { LinkSession() }
    }

    /// Opens an initiator link (after a key search when the destination announced a link cost),
    /// tagged with `owner` when one is given.
    private func open(_ state: inout State, owner: LinkOwner?, _ identity: Identity, _ destinationHash: Data,
                      _ interfaceID: InterfaceID, _ relayNextHop: Data?, _ establishmentTimeout: TimeInterval,
                      _ linkCost: Double?, _ bitrate: Int?) -> Effect<Action> {
                let newID = uuid()
                if let owner { state.linkOwners[newID] = owner }
                // Reference stamps when `stamp_cost` is truthy (Link.py:313): no cost, or zero, means an
                // ordinary random key and no search. A negative or NaN cost is met by any key, so it
                // gets the same. No cost known (nil) is stamped at the default only when
                // `alwaysStampLinkRequests` is on (Link.py:319-320 in 1.6.2); an announced 0 never is.
                let wanted = linkCost ?? (state.alwaysStampLinkRequests ? NetworkStamp.defaultLinkRequestCost : nil)
                guard let cost = wanted, cost > 0 else {
                    state.links.append(Self.initiatorLink(id: newID, to: identity,
                                                          destinationHash: destinationHash,
                                                          interfaceID: interfaceID,
                                                          establishmentTimeout: establishmentTimeout,
                                                          relayNextHop: relayNextHop,
                                                          resourceLimit: owner == nil
                                                              ? state.initiatorResourceLimits.removeValue(forKey: destinationHash)
                                                              : nil,
                                                          bitrate: bitrate))
                    return .send(.link(.element(id: newID, action: .establish)))
                }
                guard cost <= Self.maxLinkStampCost else { return Self.stampFailed(&state, id: newID, destinationHash) }
                // Link.py:355-361: a fresh Ed25519 key first, because the stamp material is
                // `destinationHash + ed25519Public`; then search X25519 keys against it.
                let signing = Curve25519.Signing.PrivateKey()
                let pending = StampingLink(id: newID, destinationIdentity: identity,
                                           destinationHash: destinationHash, interfaceID: interfaceID,
                                           relayNextHop: relayNextHop,
                                           establishmentTimeout: establishmentTimeout, linkCost: cost,
                                           ed25519PrivateKey: signing.rawRepresentation,
                                           ed25519PublicKey: signing.publicKey.rawRepresentation,
                                           bitrate: bitrate)
                state.stampingLinks.append(pending)
                let material = destinationHash + pending.ed25519PublicKey
                let clock = clock
                let generator = linkKeyStampGenerator
                return .run { send in
                    // Whichever ends first: the search, or `linkStampTimeout` (reference's
                    // `stamp_watchdog`, Link.py:348-353). The loser is cancelled; `generateKey` stops
                    // within `searchYieldInterval` rounds of that.
                    let found = await withTaskGroup(of: (privateKey: Data, publicKey: Data)?.self) { group in
                        group.addTask {
                            await generator.generate(material, cost)
                        }
                        group.addTask {
                            try? await clock.sleep(for: .seconds(NetworkStamp.linkStampTimeout))
                            return nil
                        }
                        let first = await group.next() ?? nil
                        group.cancelAll()
                        return first
                    }
                    // Cancelled from outside: `cancelStampSearches` / `interfaceDisconnected` report the
                    // failure, and `abandonStampSearches` reports nothing.
                    guard !Task.isCancelled else { return }
                    if let found {
                        await send(.stampedKeyFound(id: newID, x25519PrivateKey: found.privateKey,
                                                    x25519PublicKey: found.publicKey))
                    } else {
                        await send(.stampSearchTimedOut(id: newID))
                    }
                }
                .cancellable(id: CancelID.stampSearch(newID))
    }

    /// Every action but opening links and their key searches.
    private func coreRest(_ state: inout State, _ action: Action) -> Effect<Action> {
            switch action {
            case let .acceptLinkRequest(owner, destinationHash, interfaceID, data, arrivalBitrate):
                // A responder cannot sign the LRPROOF without a private key: `Link.buildProof` →
                // `Identity.sign` `preconditionFailure`s (the only one in `Sources`). The endpoints
                // guard `owner.privateKey != nil` before forwarding here, but this method is public
                // API, so a direct-composition caller can reach it with a public-only identity.
                // Refuse rather than crash — a keyless owner can never complete a handshake anyway.
                guard owner.privateKey != nil else { return .none }
                // DEDUPE BEFORE CRYPTO. A duplicate LINKREQUEST costs a DH, an HKDF, an Ed25519
                // signature with our long-term destination key, and — because we do not pass
                // `ephemeral:` below — a fresh keypair generation from the defaulted
                // `ephemeral: Identity = Identity()`. Transport hands LINKREQUESTs to us BEFORE
                // its seenPacketHashes dedup, so byte-identical replays arrive freely.
                //
                // Dropping a duplicate is always correct: both we and RNS mint a fresh ephemeral
                // per attempt (`Link.__init__` calls X25519PrivateKey.generate()) and neither
                // retransmits a LINKREQUEST, so an identical linkID is a replay or a multipath
                // copy — never a legitimate retry. Note HEADER_1 and relayed HEADER_2 copies of
                // the same request share a linkID (`hashablePart` excludes hops/headerType/
                // transportType/transportId), so this also collapses non-adversarial mesh
                // duplicates.
                //
                // Same shape as the dedup-before-PoW guard in `PropagationStore.ingest`.
                guard let requestPacket = Packet(raw: data) else { return .none }
                let requestLinkID = Link.linkID(requestPacket: requestPacket)
                guard !state.links.contains(where: { $0.linkID == requestLinkID }) else { return .none }
                // CAP THE HALF-OPEN POPULATION, AND ONLY THAT. This branch runs on bytes anyone
                // can put on the wire — opening a link is unauthenticated by protocol design — so
                // the only budget it may spend is the INCOMPLETE one. An unauthenticated request
                // must never displace a link whose peer completed a handshake.
                //
                // It used to. Until this guard replaced it, the `maxResponderLinks` cap was
                // enforced HERE and paid for by evicting an `.active` responder. That was
                // exploitable, not merely unfair: a LINKREQUEST whose 64-byte payload is random
                // bytes is viable all the way to `.handshake`. `Link.sessionKey` succeeds on such a
                // payload — several canonical low-order X25519 values (all-zeros among them) are
                // rejected by CryptoKit, but a random 32-byte key is overwhelmingly likely to be
                // accepted; it was choosing all-zeros that made the original F14 probe look mild. A
                // `.handshake` element is not evictable, so each junk request evicted an
                // authenticated link on
                // its way in and then parked in the slot it had just freed. A burst the size of
                // the cap flushed every established responder link and left the plane refusing
                // everything behind it, for an attacker holding no key at all. The eviction now
                // happens at PROMOTION — see the `.delegate(.established)` handler below, which
                // runs only after a peer has demonstrated it holds the session key.
                //
                // REFUSE rather than evict when this budget is full. Nothing here is evictable in
                // the first place: `LinkSession.close` guards on `status == .active`, so `.close`
                // to a `.pending`/`.handshake` element is a silent no-op, and appending regardless
                // would grow `links` without bound in exactly the flood this bound exists to stop.
                // Refusing strands nothing — every incomplete element leaves on its own
                // establishment deadline.
                //
                // Residual availability cost, accepted: a flood fills the half-open budget and new
                // inbound links are refused until those elements time out. Links that are already
                // up are untouched, which is the property the old shape did not have.
                if let incompleteCap = state.maxIncompleteResponderLinks {
                    let incomplete = state.links.filter { $0.role == .responder && $0.status != .active }
                    guard incomplete.count < incompleteCap else { return .none }
                }
                // No hop term: the request's hop count is unauthenticated and must not lengthen a half-open hold.
                let timeout = LinkTiming.responderEstablishmentTimeout(bitrate: arrivalBitrate)
                // A STRETCHED half-open hold also spends a per-arrival-interface budget, refused the
                // same way as the shared one above — see `maxStretchedIncompleteResponderLinksPerInterface`.
                // A 15 s request never reaches this check, so TCP/BLE admission is unchanged.
                if timeout > LinkTiming.defaultEstablishmentTimeout {
                    let stretchedHere = state.links.filter {
                        $0.role == .responder && $0.status != .active
                            && $0.interfaceID == interfaceID
                            && $0.establishmentTimeout > LinkTiming.defaultEstablishmentTimeout
                    }
                    guard stretchedHere.count < State.maxStretchedIncompleteResponderLinksPerInterface
                    else { return .none }
                }
                let newID = uuid()
                var responder = LinkSession.State(id: newID, responderFor: owner,
                                                  destinationHash: destinationHash,
                                                  interfaceID: interfaceID,
                                                  establishmentTimeout: timeout)
                responder.incomingResourceLimit = state.incomingResourceLimits[destinationHash]
                responder.interfaceBitrate = arrivalBitrate
                state.links.append(responder)
                return .send(.link(.element(id: newID, action: .acceptRequest(data))))

            case let .routeLinkPacket(linkID, arrivalInterface, data):
                guard let element = state.links.first(where: { $0.linkID == linkID }) else { return .none }
                // Re-homing is decided INSIDE LinkSession, after decryption — see its `.received`
                // handler. Routing by cleartext linkID is addressing, not authentication, so this
                // layer must not move the binding.
                return .send(.link(.element(id: element.id,
                                            action: .received(data, arrivalInterface: arrivalInterface))))

            case let .interfaceDisconnected(interfaceID):
                // DELIBERATELY NOT FILTERED BY ROLE, and the consequence is real: after a local
                // disconnect, one unauthenticated packet from any interface re-homes one of OUR
                // OWN outbound links just as readily as an inbound one (F10 in the handoff).
                //
                // Restricting the grant to responders would not fix that — it would only trade it
                // for a worse failure. Our initiator links go stale on exactly the same event: a
                // BLE peer reconnects under a new token, so the `InterfaceID` we bound at creation
                // is dead. An initiator link's peer is the responder, which never initiates
                // keepalives (it only replies to ours, which would be going to the dead
                // interface), and if the peer is mid-transfer to us the segments it sends never
                // set `sawAuthenticatedData` — see the `.rehomed` handler below. Without the grant
                // those links recover only by timing out, aborting the transfer with them.
                for id in state.links.ids where state.links[id: id]?.interfaceID == interfaceID {
                    state.links[id: id]?.rehomePermitted = true
                }
                // A key search, unlike a link, has sent nothing yet, so there is nothing to re-home:
                // it would mint its link on this dead interface when it ends, up to 15 s from now,
                // and the link would then sit out its establishment deadline. End it now instead.
                let orphaned = state.stampingLinks.filter { $0.interfaceID == interfaceID }
                return failStampSearches(orphaned, from: &state)

            case let .sendOverLink(linkID, data):
                guard let element = state.links.first(where: { $0.linkID == linkID }) else { return .none }
                return .send(.link(.element(id: element.id, action: .send(data))))

            case let .sendResourceOverLink(linkID, data):
                guard let element = state.links.first(where: { $0.linkID == linkID }) else { return .none }
                return .send(.link(.element(id: element.id, action: .sendResource(data))))

            case let .cancelResource(linkID, hash):
                guard let element = state.links.first(where: { $0.linkID == linkID }) else { return .none }
                return .send(.link(.element(id: element.id, action: .cancelResource(hash: hash))))

            case let .identifyOverLink(linkID, identity):
                // Same crash surface as `acceptLinkRequest`: `LinkSession.identify` signs with this
                // identity, so a keyless one would `preconditionFailure` in `Identity.sign`. Public
                // API, so guard here rather than trusting every caller.
                guard identity.privateKey != nil else { return .none }
                guard let element = state.links.first(where: { $0.linkID == linkID }) else { return .none }
                return .send(.link(.element(id: element.id, action: .identify(identity))))

            case let .sendRequestOverLink(linkID, path, data, maxResponseSize):
                guard let element = state.links.first(where: { $0.linkID == linkID }) else { return .none }
                return .send(.link(.element(id: element.id, action: .sendRequest(path: path, data: data,
                                                                                    maxResponseSize: maxResponseSize))))

            case let .sendResponseOverLink(linkID, requestID, data):
                guard let element = state.links.first(where: { $0.linkID == linkID }) else { return .none }
                return .send(.link(.element(id: element.id, action: .sendResponse(requestID: requestID, data: data))))

            case let .sendWithReceiptOverLink(linkID, data, token):
                guard let element = state.links.first(where: { $0.linkID == linkID }) else { return .none }
                return .send(.link(.element(id: element.id, action: .sendWithReceipt(data: data, token: token))))

            case let .provePacketOverLink(linkID, packetHash):
                guard let element = state.links.first(where: { $0.linkID == linkID }) else { return .none }
                return .send(.link(.element(id: element.id, action: .provePacket(packetHash: packetHash))))

            case let .openChannelOverLink(linkID):
                guard let element = state.links.first(where: { $0.linkID == linkID }) else { return .none }
                return .send(.link(.element(id: element.id, action: .openChannel)))

            case let .registerChannelMessageTypeOverLink(linkID, type):
                guard let element = state.links.first(where: { $0.linkID == linkID }) else { return .none }
                return .send(.link(.element(id: element.id, action: .registerChannelMessageType(type))))

            case let .sendChannelMessageOverLink(linkID, type, payload, token):
                guard let element = state.links.first(where: { $0.linkID == linkID }) else { return .none }
                return .send(.link(.element(id: element.id,
                                            action: .sendChannelMessage(type: type, payload: payload, token: token))))

            case let .openStreamReaderOverLink(linkID, streamID):
                guard let element = state.links.first(where: { $0.linkID == linkID }) else { return .none }
                return .send(.link(.element(id: element.id, action: .openStreamReader(streamID: streamID))))

            case let .closeStreamReaderOverLink(linkID, streamID):
                guard let element = state.links.first(where: { $0.linkID == linkID }) else { return .none }
                return .send(.link(.element(id: element.id, action: .closeStreamReader(streamID: streamID))))

            case let .writeStreamOverLink(linkID, streamID, data, token):
                guard let element = state.links.first(where: { $0.linkID == linkID }) else { return .none }
                return .send(.link(.element(id: element.id,
                                            action: .writeStream(streamID: streamID, data: data, token: token))))

            case let .closeStreamWriterOverLink(linkID, streamID, token):
                guard let element = state.links.first(where: { $0.linkID == linkID }) else { return .none }
                return .send(.link(.element(id: element.id,
                                            action: .closeStreamWriter(streamID: streamID, token: token))))

            case let .closeLink(linkID):
                guard let element = state.links.first(where: { $0.linkID == linkID }) else { return .none }
                return .send(.link(.element(id: element.id, action: .close)))

            case let .registerRequestHandler(path, policy):
                state.registrations[Crypto.truncatedHash(Data(path.utf8))] = RequestRegistration(path: path, policy: policy)
                return .none

            case let .deregisterRequestHandler(path):
                state.registrations[Crypto.truncatedHash(Data(path.utf8))] = nil
                return .none

            // --- LinkSession element delegates → LinkPlane delegates ---

            case let .link(.element(_, .delegate(.transmit(txID, raw)))):
                return .send(.delegate(.transmit(txID, raw)))

            case let .link(.element(elementID, .delegate(.established(linkID, _)))):
                guard let promoted = state.links[id: elementID] else { return .none }
                if let owner = state.linkOwners[elementID] {
                    // An owned link is an initiator link: nothing below (responder eviction) applies.
                    return .send(.delegate(.ownedLinkEstablished(owner: owner, linkID: linkID,
                                                                 destinationHash: promoted.destinationHash)))
                }
                let established = Effect<Action>
                    .send(.delegate(.linkEstablished(linkID: linkID, destinationHash: promoted.destinationHash)))
                // EVICT HERE, NOT AT THE REQUEST. This action is emitted only after a handshake
                // completed — a responder reaches it by decrypting the peer's LRRTT under the
                // session key — so the party whose arrival costs an existing link a slot has
                // demonstrably paid for one. `acceptLinkRequest` deliberately evicts nothing.
                //
                // Responder promotions only. An initiator promotion does not change the responder
                // population, and initiator links are ours: an inbound flood must never be able to
                // make us close a link we opened.
                guard promoted.role == .responder, let cap = state.maxResponderLinks else { return established }
                let active = state.links.filter { $0.role == .responder && $0.status == .active }
                guard active.count > cap else { return established }
                // Evict on `lastData`, never on `lastInbound`: keepalives advance `lastInbound`,
                // so an LRU over it would preserve an attacker's keepalive-fed link and evict a
                // quiet legitimate one. `lastData` only advances on traffic that decrypted.
                //
                // Skip links with a PROGRESSING transfer: a sender-role transfer (we are sending),
                // or a receiver-role transfer that has received at least one part (`receivedFirstPart`).
                // Resource SEGMENT contexts forward raw bytes to `ResourceTransfer` children that
                // decrypt internally, so a link genuinely receiving a large resource never advances
                // `lastData` and would otherwise look idle — the part-receiving transfer is what marks
                // it as busy and protects it mid-transfer. Sender-role transfers are always in-progress
                // by construction (they begin sending immediately on advertisement).
                // A receiver transfer that was only ADVERTISED (no part yet) confers no immunity:
                // otherwise a peer could advertise a resource it never sends and pin this slot
                // forever (F11).
                //
                // The element being promoted is excluded by id, not left to the comparator. It has
                // just stamped `lastData`, so a real clock would never choose it — but under a
                // constant clock every key ties and `sorted` is not documented to be stable, so
                // relying on the key would make "the newcomer cannot evict itself" an accident.
                //
                // Evict via `.close` so the element leaves through the normal `.delegate(.closed)`
                // path that removes it and reaps its transfers. A bare `state.links.remove` here
                // would strand `LXMFRouter.linkResourceInFlight`.
                let evictable = active
                    .filter { $0.id != elementID && $0.transfers.allSatisfy { $0.role == .receiver && !$0.receivedFirstPart } }
                    .sorted { ($0.lastData ?? $0.activatedAt ?? 0) < ($1.lastData ?? $1.activatedAt ?? 0) }
                    .prefix(active.count - cap)
                // Nothing evictable: REFUSE the promotion by closing the link that just arrived,
                // rather than letting the active population climb past the cap. Every candidate is
                // an authenticated peer, so preferring the incumbents is the same
                // availability-for-memory trade the plane already makes — and the alternative is
                // unbounded growth, since a peer can make itself un-evictable by advertising.
                // `linkEstablished` still goes out ahead of the close: consumers key their link
                // bookkeeping on it, and a link that closes immediately after establishing is a
                // sequence they already handle.
                guard !evictable.isEmpty else {
                    return .merge(established, .send(.link(.element(id: elementID, action: .close))))
                }
                return .merge([established] + evictable.map {
                    .send(.link(.element(id: $0.id, action: .close)))
                })

            case let .link(.element(elementID, .delegate(.dataReceived(data, packetHash)))):
                guard let linkID = state.links[id: elementID]?.linkID else { return .none }
                return .send(.delegate(.linkDataReceived(linkID: linkID, data: data, packetHash: packetHash)))

            case let .link(.element(elementID, .delegate(.closed(reason)))):
                guard let linkID = state.links[id: elementID]?.linkID else { return .none }
                state.links.remove(id: elementID)
                state.linkOwners[elementID] = nil
                return .merge(.send(.delegate(.linkClosed(linkID: linkID, reason: reason))),
                              .send(.delegate(.localLinkClosed(linkID: linkID))))

            case let .link(.element(elementID, .delegate(.establishmentFailed(kind)))):
                guard let session = state.links[id: elementID] else { return .none }
                let releasedLinkID = session.linkID
                state.links.remove(id: elementID)
                let unregister = Effect<Action>.send(.delegate(.localLinkClosed(linkID: releasedLinkID)))
                // Only an INITIATOR failure names a remote peer. A responder's destinationHash is the
                // destination WE serve (set by `acceptLinkRequest` above), so reporting linkFailed for
                // it would tell the delivery layer that a peer it never contacted is unreachable.
                // Still remove the element either way — that is the leak-prevention half, and it must
                // not become conditional on role.
                guard session.role == .initiator else { state.linkOwners[elementID] = nil; return unregister }
                // Exhaustive switch, deliberately not a ternary: a new EstablishmentFailure case must
                // be a COMPILE error here, not a silent default into `.handshakeRejected` — that is
                // the one PEER-shaped reason, and the only one the delivery layer does NOT answer
                // with a path request. A mislabel there costs a full establishment budget.
                let reason: LinkFailure
                switch kind {
                case .timedOut:          reason = .establishmentTimedOut
                case .handshakeRejected: reason = .handshakeRejected
                }
                return .merge(unregister, Self.failed(&state, id: elementID, session.destinationHash, reason))

            case let .link(.element(elementID, .delegate(.resourceReceived(data)))):
                guard let linkID = state.links[id: elementID]?.linkID else { return .none }
                return .send(.delegate(.resourceReceived(linkID: linkID, data: data)))

            case let .link(.element(elementID, .delegate(.resourceStarted(hash)))):
                guard let linkID = state.links[id: elementID]?.linkID else { return .none }
                return .send(.delegate(.resourceStarted(linkID: linkID, resourceHash: hash)))

            case let .link(.element(elementID, .delegate(.resourceConcluded(hash)))):
                guard let linkID = state.links[id: elementID]?.linkID else { return .none }
                return .send(.delegate(.resourceConcluded(linkID: linkID, resourceHash: hash)))

            case let .link(.element(elementID, .delegate(.resourceFailed(hash, rejected)))):
                guard let linkID = state.links[id: elementID]?.linkID else { return .none }
                return .send(.delegate(.resourceFailed(linkID: linkID, resourceHash: hash, rejected: rejected)))

            case let .link(.element(elementID, .delegate(.resourceProgress(hash, role, done, total, segment, segments)))):
                guard let linkID = state.links[id: elementID]?.linkID else { return .none }
                return .send(.delegate(.resourceProgress(linkID: linkID, resourceHash: hash, role: role,
                                                         bytesDone: done, bytesTotal: total,
                                                         segment: segment, segments: segments)))

            case let .link(.element(elementID, .delegate(.identified(identity)))):
                guard let linkID = state.links[id: elementID]?.linkID else { return .none }
                return .send(.delegate(.linkIdentified(linkID: linkID, remoteIdentity: identity)))

            case let .link(.element(elementID, .delegate(.requestReceived(rid, ph, data)))):
                guard let linkID = state.links[id: elementID]?.linkID else { return .none }
                guard let reg = state.registrations[ph] else {
                    // No registered handler for this path: surface to the app.
                    return .send(.delegate(.requestReceived(linkID: linkID, requestID: rid, pathHash: ph, data: data)))
                }
                let identity = state.links[id: elementID]?.remoteIdentity
                guard isAllowed(reg.policy, identity) else { return .none }   // denied → silent drop
                let path = reg.path
                let responder = requestResponder
                return .run { send in
                    if let response = await responder(path, data, identity) {
                        await send(.sendResponseOverLink(linkID: linkID, requestID: rid, data: response))
                    }
                }

            case let .link(.element(elementID, .delegate(.requestSent(rid, path)))):
                guard let linkID = state.links[id: elementID]?.linkID else { return .none }
                return .send(.delegate(.requestSent(linkID: linkID, requestID: rid, path: path)))

            case let .link(.element(elementID, .delegate(.responseReceived(rid, data)))):
                guard let linkID = state.links[id: elementID]?.linkID else { return .none }
                return .send(.delegate(.responseReceived(linkID: linkID, requestID: rid, data: data)))

            case let .link(.element(elementID, .delegate(.requestFailed(rid)))):
                guard let linkID = state.links[id: elementID]?.linkID else { return .none }
                return .send(.delegate(.requestFailed(linkID: linkID, requestID: rid)))

            case let .link(.element(_, .delegate(.packetDelivered(token)))):
                return .send(.delegate(.packetDelivered(token: token)))

            case let .link(.element(_, .delegate(.packetDeliveryFailed(token)))):
                return .send(.delegate(.packetDeliveryFailed(token: token)))

            case let .link(.element(elementID, .delegate(.channelMessageReceived(msgType, payload)))):
                guard let linkID = state.links[id: elementID]?.linkID else { return .none }
                return .send(.delegate(.channelMessageReceived(linkID: linkID, msgType: msgType, payload: payload)))

            case let .link(.element(elementID, .delegate(.channelMessageSent(token, sequence)))):
                guard let linkID = state.links[id: elementID]?.linkID else { return .none }
                return .send(.delegate(.channelMessageSent(linkID: linkID, token: token, sequence: sequence)))

            case let .link(.element(elementID, .delegate(.channelMessageDelivered(token)))):
                guard let linkID = state.links[id: elementID]?.linkID else { return .none }
                return .send(.delegate(.channelMessageDelivered(linkID: linkID, token: token)))

            case let .link(.element(elementID, .delegate(.channelSendRejected(token, reason)))):
                guard let linkID = state.links[id: elementID]?.linkID else { return .none }
                return .send(.delegate(.channelSendRejected(linkID: linkID, token: token, reason: reason)))

            case let .link(.element(elementID, .delegate(.streamDataReceived(streamID, data, eof)))):
                guard let linkID = state.links[id: elementID]?.linkID else { return .none }
                return .send(.delegate(.streamDataReceived(linkID: linkID, streamID: streamID, data: data, eof: eof)))

            case let .link(.element(elementID, .delegate(.streamWritten(token, consumed)))):
                guard let linkID = state.links[id: elementID]?.linkID else { return .none }
                return .send(.delegate(.streamWritten(linkID: linkID, token: token, consumed: consumed)))

            case let .link(.element(elementID, .delegate(.streamIDRejected(streamID, token)))):
                guard let linkID = state.links[id: elementID]?.linkID else { return .none }
                return .send(.delegate(.streamIDRejected(linkID: linkID, streamID: streamID, token: token)))

            case let .link(.element(elementID, .delegate(.rehomed(interfaceID)))):
                // ResourceTransfer.State.interfaceID is a snapshot taken at creation and every
                // transfer transmit uses that stored copy, so a transfer running when the peer
                // reconnects would keep firing parts, hashmap updates, proofs and cancels at the
                // dead interface.
                //
                // When a transfer's OWN traffic can trigger that repair depends on which half of
                // `LinkSession`'s re-home gate is available, and the two halves differ:
                //
                // • On the AUTHENTICATION half alone, it cannot. `LinkSession` sets
                //   `sawAuthenticatedData` only inside its `authDecrypt` helper, and the resource
                //   SEGMENT branches (`.resource`, `.resourceRequest`, `.resourceHashmapUpdate`,
                //   `.resourceProof`, and the two cancels) forward raw bytes to `ResourceTransfer`
                //   children that decrypt internally — they never call it. Only
                //   `.resourceAdvertisement`, at transfer START, does. So with no grant
                //   outstanding, some other authenticated packet on the link has to arrive first.
                //
                // • On the LOCAL-DISCONNECT half it can, and that is the mid-transfer BLE
                //   reconnect case this handler exists for. `interfaceDisconnected` above sets
                //   `rehomePermitted` on every link bound to the departing interface, and
                //   `LinkSession` re-homes on `sawAuthenticatedData || rehomePermitted`. A bare
                //   resource SEGMENT arriving from the reconnected peer's new interface therefore
                //   spends the grant and re-homes both the session and — via this handler — its
                //   in-flight transfers. That path DOES self-heal.
                //
                // Which also means the grant, not authentication, is what a bystander spends to
                // redirect a transfer mid-flight; see F10 in the handoff.
                for tid in state.links[id: elementID]?.transfers.ids ?? [] {
                    state.links[id: elementID]?.transfers[id: tid]?.interfaceID = interfaceID
                }
                return .none

            case let .link(.element(_, .delegate(.linkIDAssigned(linkID)))):
                return .send(.delegate(.localLinkOpened(linkID: linkID)))

            case .link, .delegate, .openLink, .openOwnedLink, .stampedKeyFound, .stampSearchTimedOut,
                 .cancelStampSearches, .abandonStampSearches:
                return .none
            }
    }
}
