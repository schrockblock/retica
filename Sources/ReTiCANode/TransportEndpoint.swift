import Foundation
import ComposableArchitecture
import ReTiCA
import ReTiCAInterfaces
import ReTiCATransport

/// A Reticulum endpoint that may run SEVERAL interface drivers at once over ONE shared router
/// and ONE shared link plane. Presents a single unified action/delegate surface so compositions
/// above it (`LXMFNode`, `PNNode`) stay transport-agnostic: `.send`/`.openLink`/… reach the
/// shared router regardless of which driver carries the bytes, and every driver's delegates
/// surface under the same unified names.
///
/// Task-1b hoist: the router (`transport`) and the link/resource/request machinery (`linkPlane`)
/// live HERE, one of each, shared across all drivers. Each driver is a thin, KIND-indexed slot
/// (`tcpClients`, `tcpServer`, `ble`) owning only its interface(s); the container performs ALL the
/// wiring — inbound driver bytes are tagged with the arriving `InterfaceID` into the shared
/// router, and the router's outbound `.transmit(InterfaceID, data)` is routed back to whichever
/// driver owns that id. A packet arriving over one driver can therefore leave over another.
///
/// Transport-specific driving stays available through the KIND-addressed
/// `.tcpClients(.element(id:action:))` / `.ble(...)` escape hatches — which is also where
/// BLE-only delegates (`peerOnline`/`peerOffline`) remain observable; they are deliberately
/// absent from the unified surface because LXMF has no use for them.
@Reducer
public struct TransportEndpoint {
    @ObservableState
    public struct State: Equatable {
        /// The ONE shared router.
        public var transport: Transport.State
        /// The ONE shared link/resource/request plane.
        public var linkPlane: LinkPlane.State
        /// The TCP-client driver slots, one per dialed node, keyed by `interfaceID`. Each owns
        /// its own socket (`TCPConnectionPool`); the router, link plane and maintenance loop are
        /// shared by all of them, exactly as they are shared with the server and BLE slots.
        public var tcpClients: IdentifiedArrayOf<TCPEndpoint.State>
        /// The TCP-server driver slot (at most one; owns N accepted connections internally).
        public var tcpServer: TCPServerEndpoint.State?
        /// The BLE driver slot.
        public var ble: BLEEndpoint.State?
        /// The Meshtastic radio slot: at most one radio, with ONE `InterfaceID`
        /// (`meshtastic:<UUID>`) and the TCP-client lifecycle — registered when the radio comes
        /// online, deregistered when it drops. A broadcast medium has no per-peer interfaces.
        public var meshtastic: MeshtasticEndpoint.State?
        /// The MeshCore radio slot: at most one radio, with ONE `InterfaceID` (`meshcore:<UUID>`)
        /// and the same TCP-client lifecycle as the Meshtastic slot. Its interface state also
        /// holds the §5.5 limiter, which only this reducer mutates (in `transmit` and on inbound
        /// packets); it survives drops and stop/start and dies with the slot.
        public var meshCore: MeshCoreEndpoint.State?
        /// The RNode radio slot: at most one radio, with ONE `InterfaceID` (`rnode:<UUID>`) and
        /// the same TCP-client lifecycle as the other radio slots. Counters and telemetry live in
        /// the slot and die with it.
        public var rnode: RNodeEndpoint.State?
        /// The AutoInterface slot (at most one; owns N discovered peers, each its own
        /// `InterfaceID` `auto:<nic>/<addr>`, the BLE / TCP-server 1:N shape). Remove it with
        /// `.removeAuto`, never by assigning nil: that cancels the interface's effects without
        /// running `driver.stop()`, so its sockets stay bound and its peers stay registered.
        public var auto: AutoEndpoint.State?

        /// Learned-destination table of the shared router (identity / appData / path).
        public var learned: SplitDictionary<Data, LearnedDestination> { transport.learned }

        /// Known-destination table of the shared router (every announced identity heard; outlives
        /// the path) — see `Transport.State.knownDestinations`. Persist it and restore it with
        /// `.transport(.rehydrateKnownDestinations(_:))` so recall survives a relaunch.
        public var knownDestinations: SplitDictionary<Data, KnownDestination> { transport.knownDestinations }

        /// RNS `Identity.recall(destination_hash)` — see `Transport.State.recall(destinationHash:)`.
        /// For an unknown hash, send `.requestPath(destinationHash:)` and recall again on
        /// `.delegate(.pathLearned)`.
        public func recall(destinationHash: Data) -> Identity? {
            transport.recall(destinationHash: destinationHash)
        }

        /// RNS `Identity.recall(identity_hash, from_identity_hash=True)` — see
        /// `Transport.State.recall(identityHash:)`.
        public func recall(identityHash: Data) -> Identity? {
            transport.recall(identityHash: identityHash)
        }

        /// Connected interfaces of the shared router. Paired with `learned`: an entry in
        /// `learned` names an `interfaceID`, and only an id present HERE is still reachable —
        /// which is the test `Transport.reachableLearned` performs and `openLink` gates on.
        public var interfaces: [InterfaceID: InterfaceProfile] { transport.interfaces }

        /// Live links of the shared link plane.
        public var links: IdentifiedArrayOf<LinkSession.State> { linkPlane.links }

        /// Request-handler registrations of the shared link plane.
        public var registrations: [Data: RequestRegistration] { linkPlane.registrations }

        public init(transport: Transport.State = Transport.State(),
                    linkPlane: LinkPlane.State = LinkPlane.State(),
                    tcpClients: IdentifiedArrayOf<TCPEndpoint.State> = [],
                    tcpServer: TCPServerEndpoint.State? = nil,
                    ble: BLEEndpoint.State? = nil,
                    meshtastic: MeshtasticEndpoint.State? = nil,
                    meshCore: MeshCoreEndpoint.State? = nil,
                    rnode: RNodeEndpoint.State? = nil,
                    auto: AutoEndpoint.State? = nil) {
            self.transport = transport
            self.linkPlane = linkPlane
            self.tcpClients = tcpClients
            self.tcpServer = tcpServer
            self.ble = ble
            self.meshtastic = meshtastic
            self.meshCore = meshCore
            self.rnode = rnode
            self.auto = auto
        }

        /// Convenience factory: an endpoint running over a single TCP-client driver.
        public static func tcp(_ driver: TCPEndpoint.State) -> State {
            State(tcpClients: [driver])
        }

        /// Convenience factory: an endpoint running over a TCP-server (listener) driver.
        public static func tcpServer(_ driver: TCPServerEndpoint.State) -> State {
            State(tcpServer: driver)
        }

        /// Convenience factory: an endpoint running over a BLE driver.
        public static func ble(_ driver: BLEEndpoint.State) -> State {
            State(ble: driver)
        }

        /// Convenience factory: an endpoint running over one Meshtastic radio.
        public static func meshtastic(_ driver: MeshtasticEndpoint.State) -> State {
            State(meshtastic: driver)
        }

        /// Convenience factory: an endpoint running over one MeshCore radio.
        public static func meshCore(_ driver: MeshCoreEndpoint.State) -> State {
            State(meshCore: driver)
        }

        /// Convenience factory: an endpoint running over one RNode.
        public static func rnode(_ driver: RNodeEndpoint.State) -> State {
            State(rnode: driver)
        }

        /// Convenience factory: an endpoint running over an AutoInterface.
        public static func auto(_ driver: AutoEndpoint.State) -> State {
            State(auto: driver)
        }
    }

    public enum Action: Equatable {
        case tcpClients(IdentifiedActionOf<TCPEndpoint>)
        /// Drop one TCP-client slot: deregister its interface (when registered), remove the slot
        /// (which cancels its connection stream, reconnect timer and writer — `forEach` cancels a
        /// removed element's effects) and close its socket. The explicit-disconnect arm is NOT
        /// enough on its own: it leaves the slot, and `.start` would dial it again.
        case removeTCPClient(InterfaceID)
        case tcpServer(TCPServerEndpoint.Action)
        case ble(BLEEndpoint.Action)
        case meshtastic(MeshtasticEndpoint.Action)
        case meshCore(MeshCoreEndpoint.Action)
        case rnode(RNodeEndpoint.Action)
        case auto(AutoEndpoint.Action)
        /// Drop the AutoInterface slot: deregister every peer at once, stop the interface, and
        /// clear the slot only once its `driver.stop()` has returned (`removalPending` meanwhile).
        /// An idle slot is cleared at once. A `.start` while the removal is pending is refused.
        case removeAuto
        case transport(Transport.Action)
        case linkPlane(LinkPlane.Action)
        case link(IdentifiedActionOf<LinkSession>)

        case start
        case stop
        /// Register a local destination; `linkCost` as `Transport.Action.registerLocalDestination`.
        case registerLocalDestination(Destination, linkCost: Double? = nil)
        /// Hand back a persisted destination stamp — see `Transport.Action.rehydrateDestinationStamp`.
        case rehydrateDestinationStamp(destinationHash: Data, stamp: Data)
        /// Enable our own ratchets on a destination with the ring the host saved — see
        /// `Transport.Action.enableRatchets`.
        case enableRatchets(destinationHash: Data, ring: [Data])
        /// Enforce our own ratchets on a destination — see `Transport.Action.setEnforceRatchets`.
        case setEnforceRatchets(destinationHash: Data, Bool)
        /// Stop serving a local destination (RNS `Transport.deregister_destination`): the shared
        /// router forgets it (`Transport.Action.deregisterLocalDestination`) and every inbound link
        /// on it is closed — an established one at once (LINKCLOSE to the peer, `linkClosed`), one
        /// still in its handshake the moment it would go active, without ever surfacing
        /// `linkEstablished`. Reference leaves existing links up; closing them is deliberate here,
        /// so that after deregistration nothing on the destination is still being served. Only
        /// links to THIS destination are touched; other local destinations' links stay up.
        ///
        /// This stops this node serving the hash; it does not withdraw paths the network already
        /// learned (Reticulum has no un-announce). Peers keep their path until it expires, and what
        /// they still send here is dropped.
        case deregisterLocalDestination(destinationHash: Data)
        case announce(destinationHash: Data, appData: Data?)
        /// Announce on ONE interface only (nothing when it is not connected) — see
        /// `Transport.Action.announce(interface:)`. A separate case so existing
        /// `.announce(_, appData)` pattern matches keep compiling. `quiet: true` sends a quiet
        /// announce (context PATH_RESPONSE, no ratchet rotation): see `Transport.Action.announce(quiet:)`.
        case announceOn(interface: InterfaceID, destinationHash: Data, appData: Data?, quiet: Bool = false)
        case send(destinationHash: Data, plaintext: Data, receiptToken: Data? = nil)
        case enableRelay(Identity)
        /// Hand Transport the identity that signs tunnel-synthesis packets on each TCP client
        /// connect (`Transport.Action.setTunnelIdentity`). Not a transport identity: relay mode is
        /// unchanged. Send it before `.start`.
        case setTunnelIdentity(Identity?)
        case requestPath(destinationHash: Data)
        /// A path request on ONE interface only (nothing when it is not connected) — see
        /// `Transport.Action.requestPathOn`. A separate case, as `.announceOn` is, so existing
        /// `.requestPath(dest)` pattern matches keep compiling.
        case requestPathOn(interface: InterfaceID, destinationHash: Data)
        case openLink(destinationHash: Data)
        /// `.openLink` on behalf of `owner`: its establishment and every failure before it come back
        /// only as `ownedLinkEstablished` / `ownedLinkFailed` (see `LinkPlane.openOwnedLink`), so a
        /// composition that opens plain links (`LXMFNode`) never takes it for its own.
        case openOwnedLink(destinationHash: Data, owner: LinkPlane.LinkOwner)
        case sendOverLink(linkID: Data, data: Data)
        case sendResourceOverLink(linkID: Data, data: Data)
        case cancelResource(linkID: Data, hash: Data)
        case identifyOverLink(linkID: Data, identity: Identity)
        /// `maxResponseSize`: see `LinkSession.Action.sendRequest`.
        case sendRequestOverLink(linkID: Data, path: String, data: Data, maxResponseSize: Int? = nil)
        case sendResponseOverLink(linkID: Data, requestID: Data, data: Data)
        case sendWithReceiptOverLink(linkID: Data, data: Data, token: Data)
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
        /// Prove a single (non-link) packet we received — see `Transport.Action.proveSingle`.
        case proveSinglePacket(packetHash: Data, interfaceID: InterfaceID, identity: Identity)
        case closeLink(linkID: Data)
        case registerRequestHandler(path: String, policy: RequestPolicy)
        case deregisterRequestHandler(path: String)

        case delegate(Delegate)
        @CasePathable
        public enum Delegate: Equatable {
            case messageReceived(destinationHash: Data, plaintext: Data, packetHash: Data, interfaceID: InterfaceID)
            case pathLearned(destinationHash: Data, hops: UInt8)
            /// Forwarded from `Transport.Action.Delegate.announceReceived`, right after the
            /// `.pathLearned` it accompanies; see there.
            case announceReceived(destinationHash: Data, hops: UInt8, isPathResponse: Bool, appData: Data?)
            /// Forwarded from `Transport.Action.Delegate.pathConfirmed`: an announce already taken
            /// arrived again and confirmed the route held, or moved it off a gone interface. Not an
            /// announce; a host has nothing to do on it (see there).
            case pathConfirmed(destinationHash: Data, hops: UInt8)
            case sendFailed(destinationHash: Data, reason: Transport.SendFailure)
            case linkEstablished(linkID: Data, destinationHash: Data)
            case linkDataReceived(linkID: Data, data: Data, packetHash: Data)
            case linkClosed(linkID: Data, reason: LinkSession.CloseReason)
            case linkFailed(destinationHash: Data, reason: LinkFailure)
            /// Forwarded from `LinkPlane` for links opened with `.openOwnedLink`, in place of
            /// `linkEstablished` / `linkFailed`.
            case ownedLinkEstablished(owner: LinkPlane.LinkOwner, linkID: Data, destinationHash: Data)
            case ownedLinkFailed(owner: LinkPlane.LinkOwner, destinationHash: Data, reason: LinkFailure)
            /// A request went out on `linkID` under `requestID`, which its response will carry.
            case requestSent(linkID: Data, requestID: Data, path: String)
            case resourceReceived(linkID: Data, data: Data)
            /// Our plain outbound Resource on `linkID` was taken on under `resourceHash`, before it
            /// is prepared or advertised: the hash `.cancelResource` takes from then on.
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
            /// Forwarded from `LinkPlane`: a link's channel delegates, keyed by the link.
            case channelMessageReceived(linkID: Data, msgType: UInt16, payload: Data)
            case channelMessageSent(linkID: Data, token: Data, sequence: UInt16)
            case channelMessageDelivered(linkID: Data, token: Data)
            case channelSendRejected(linkID: Data, token: Data, reason: ChannelSendRejection)
            /// Forwarded from `LinkPlane`: a link's stream delegates, keyed by the link.
            case streamDataReceived(linkID: Data, streamID: UInt16, data: Data, eof: Bool)
            case streamWritten(linkID: Data, token: Data, consumed: Int)
            case streamIDRejected(linkID: Data, streamID: UInt16, token: Data?)
            /// A single (non-link) packet sent with a receipt token was proved. Distinct from
            /// `packetDelivered(token:)`, which stays link-only.
            case singlePacketDelivered(token: Data)
            /// A stamp was mined for one of our destinations: persist it and hand it back with
            /// `.rehydrateDestinationStamp` after a relaunch. See `Transport.Action.Delegate`.
            case destinationStampGenerated(destinationHash: Data, stamp: Data, value: Double)
            /// A destination's own ratchet ring rotated: persist the whole ring (private keys) and
            /// hand it back with `.enableRatchets` after a relaunch. See `Transport.Action.Delegate`.
            case ratchetsChanged(destinationHash: Data, ring: [Data])
        }
    }

    @Dependency(\.tcpConnectionPool) var connectionPool
    /// "Now" for the MeshCore limiter, read once per packet.
    @Dependency(\.meshCoreDate) var meshCoreDate

    public init() {}

    public var body: some ReducerOf<Self> {
        Scope(state: \.transport, action: \.transport) { Transport() }
        Scope(state: \.linkPlane, action: \.linkPlaneRoute) { LinkPlane() }
        wiring
            .forEach(\.tcpClients, action: \.tcpClients) { TCPEndpoint() }
            .ifLet(\.tcpServer, action: \.tcpServer) { TCPServerEndpoint() }
            .ifLet(\.ble, action: \.ble) { BLEEndpoint() }
            .ifLet(\.meshtastic, action: \.meshtastic) { MeshtasticEndpoint() }
            .ifLet(\.meshCore, action: \.meshCore) { MeshCoreEndpoint() }
            .ifLet(\.rnode, action: \.rnode) { RNodeEndpoint() }
            .ifLet(\.auto, action: \.auto) { AutoEndpoint() }
    }

    /// The container's own wiring, a separate property (with a concrete type) so the compiler
    /// type-checks its closure apart from the driver-slot chain above.
    private var wiring: Reduce<State, Action> {
        Reduce { state, action in
            switch action {
            // --- unified verbs → shared router / link plane ---
            case .start:
                return .merge(state.tcpClients.ids.map { .send(.tcpClients(.element(id: $0, action: .connect))) }
                              + [state.tcpServer != nil ? .send(.tcpServer(.start)) : .none,
                                 state.ble != nil ? .send(.ble(.start)) : .none,
                                 state.meshtastic != nil ? .send(.meshtastic(.start)) : .none,
                                 state.meshCore != nil ? .send(.meshCore(.start)) : .none,
                                 state.rnode != nil ? .send(.rnode(.start)) : .none,
                                 autoStartEffect(state)])
            case .stop:
                // Link-request key searches are CPU work, not I/O, so no driver stopping ends them:
                // cancel them here, not when each interface reports its disconnect, because a
                // Meshtastic radio reports offline only after `driver.stop()` returns. Each link
                // fails with `.pathStale` (see `LinkPlane.failStampSearches` for why not
                // `.stampFailure`). The network stamp worker likewise, in one action so that cancelling
                // one kind of search does not start a queued search of the other: its running search
                // (path request or destination) is cancelled and both queues are emptied. A cancelled
                // path request sends nothing; what waited for a destination stamp is dropped, and the
                // next announce after a restart searches again (or uses the stamp the host rehydrates).
                return .merge(state.tcpClients.ids.map { .send(.tcpClients(.element(id: $0, action: .disconnect))) }
                              + [state.tcpServer != nil ? .send(.tcpServer(.stop)) : .none,
                                 state.ble != nil ? .send(.ble(.stop)) : .none,
                                 state.meshtastic != nil ? .send(.meshtastic(.stop)) : .none,
                                 state.meshCore != nil ? .send(.meshCore(.stop)) : .none,
                                 state.rnode != nil ? .send(.rnode(.stop)) : .none,
                                 state.auto != nil ? .send(.auto(.stop)) : .none,
                                 state.linkPlane.stampingLinks.isEmpty ? .none : .send(.linkPlane(.cancelStampSearches)),
                                 state.transport.hasNetworkStampWork
                                     ? .send(.transport(.cancelNetworkStamps)) : .none])
            case let .registerLocalDestination(d, linkCost):
                return .send(.transport(.registerLocalDestination(d, linkCost: linkCost)))
            case let .rehydrateDestinationStamp(h, stamp):
                return .send(.transport(.rehydrateDestinationStamp(destinationHash: h, stamp: stamp)))
            case let .enableRatchets(h, ring):
                return .send(.transport(.enableRatchets(destinationHash: h, ring: ring)))
            case let .setEnforceRatchets(h, enforce):
                return .send(.transport(.setEnforceRatchets(destinationHash: h, enforce)))
            case let .deregisterLocalDestination(hash):
                // Router first, so a LINKREQUEST racing this action is no longer handed up. Then
                // close the ESTABLISHED responder links on the destination; `LinkSession.close` is
                // a no-op before `.active`, so a half-open one is caught where it goes active (the
                // `.linkPlane(.delegate(.linkEstablished))` arm below), as is one accepted from a
                // request that was already in flight.
                let open = state.linkPlane.links.filter {
                    $0.role == .responder && $0.destinationHash == hash && $0.status == .active
                }
                return .merge([.send(.transport(.deregisterLocalDestination(destinationHash: hash)))]
                              + open.map { .send(.closeLink(linkID: $0.linkID)) })
            case let .announce(h, a):               return .send(.transport(.announce(destinationHash: h, appData: a)))
            case let .announceOn(i, h, a, q):       return .send(.transport(.announce(destinationHash: h, appData: a,
                                                                                      interface: i, quiet: q)))
            case let .send(h, p, token):            return .send(.transport(.send(destinationHash: h, plaintext: p,
                                                                                  receiptToken: token)))
            case let .enableRelay(identity):        return .send(.transport(.setTransportIdentity(identity)))
            case let .setTunnelIdentity(identity):  return .send(.transport(.setTunnelIdentity(identity)))
            case let .requestPath(h):               return .send(.transport(.requestPath(destinationHash: h)))
            case let .requestPathOn(i, h):          return .send(.transport(.requestPathOn(interface: i, destinationHash: h)))
            case let .proveSinglePacket(h, id, identity):
                return .send(.transport(.proveSingle(packetHash: h, interfaceID: id, identity: identity)))

            case let .openLink(destinationHash):
                let joined = joinWorkingSet(state, destinationHash)
                return .merge(joined, openLink(state, destinationHash, owner: nil))
            case let .openOwnedLink(destinationHash, owner):
                let joined = joinWorkingSet(state, destinationHash)
                return .merge(joined, openLink(state, destinationHash, owner: owner))

            // The link verbs (`.sendOverLink`, `.closeLink`, `.registerRequestHandler`, …) are
            // NOT forwarded here: they are aliased straight into the shared `LinkPlane` by
            // `linkPlaneRoute` and have already been consumed by the `Scope` above. Forwarding
            // them again would double-deliver (e.g. two `.close`s to one element — a "forEach
            // received an action for a missing element" crash).
            default:
                return wiringRest(&state, action)
            }
        }
    }

    /// A destination we open a link to joins the working set where its rows have to be loaded (normal
    /// mode, or during the full-table load), through Transport's own `.addToWorkingSet`, which marks it
    /// loading and loads it from the store. The link opens from what state holds now.
    ///
    /// In plain full-table mode nothing changes: there the set filters nothing, and a host that never
    /// leaves full-table mode must see `.openLink` exactly as before (no new action, no state change).
    /// Unlike Transport's `.send`, which joins in every mode.
    ///
    /// This matters for a host of a bare `TransportEndpoint`. Under `LXMFNode`, `LoadGate` has
    /// already joined the destination (and held the open until its load landed), so here it is
    /// already in the set and nothing more is sent.
    private func joinWorkingSet(_ state: State, _ destinationHash: Data) -> Effect<Action> {
        guard !state.transport.workingSet.contains(destinationHash),
              state.transport.tableMode == .workingSet || state.transport.fullTableLoading
        else { return .none }
        return .send(.transport(.addToWorkingSet([destinationHash])))
    }

    /// `.openLink` / `.openOwnedLink`: a plain link when `owner` is nil.
    private func openLink(_ state: State, _ destinationHash: Data, owner: LinkPlane.LinkOwner?) -> Effect<Action> {
                func failed(_ reason: LinkFailure) -> Effect<Action> {
                    guard let owner else {
                        return .send(.delegate(.linkFailed(destinationHash: destinationHash, reason: reason)))
                    }
                    return .send(.delegate(.ownedLinkFailed(owner: owner, destinationHash: destinationHash, reason: reason)))
                }
                // F8 stale-path gate, on the SHARED router. `learned` is deliberately
                // non-destructive, so an entry outlives the interface it names: the socket drops,
                // Transport drops the interface, the path stays. Minting a LinkSession on a dead
                // interface transmits into nothing and exits only via the establishment
                // deadline — misreported as a dead ROUTE (soliciting a pointless path request)
                // rather than a dead interface. `Transport.send` gates the same way.
                guard let learned = state.transport.learned[destinationHash] else { return failed(.noPath) }
                guard state.transport.reachableLearned(destinationHash) != nil else { return failed(.pathStale) }
                // Via a relay (a next hop that is not the destination, at on-wire hops >= 1) →
                // HEADER_2 LINKREQUEST to the relay; otherwise HEADER_1, including to a local client
                // of the next hop (`LearnedDestination.relayNextHop`, the same rule `Transport.send`
                // uses). The learned entry records which interface the destination was heard on.
                let relayNextHop = learned.relayNextHop(toward: destinationHash)
                // Contract 4: the deadline follows the next hop's bitrate and the path's length,
                // read NOW, so a re-registered interface's new bitrate applies to the next link.
                let bitrate = state.transport.nextHopInterfaceProfile(destinationHash)?.bitrate
                let timeout = LinkTiming.initiatorEstablishmentTimeout(bitrate: bitrate, wireHops: learned.hops)
                // RNS 1.6.0: a destination that announced a link cost gets a stamped LINKREQUEST
                // (Link.py:310). Read from the known destinations, which every valid announce
                // refreshes, not from `learned`, which only a better announce replaces.
                let linkCost = state.transport.recallLinkCost(destinationHash: destinationHash)
                guard let owner else {
                    return .send(.linkPlane(.openLink(initiatorTo: learned.identity,
                                                      destinationHash: destinationHash,
                                                      interfaceID: learned.interfaceID,
                                                      relayNextHop: relayNextHop,
                                                      establishmentTimeout: timeout,
                                                      linkCost: linkCost, bitrate: bitrate)))
                }
                return .send(.linkPlane(.openOwnedLink(owner: owner, initiatorTo: learned.identity,
                                                       destinationHash: destinationHash,
                                                       interfaceID: learned.interfaceID,
                                                       relayNextHop: relayNextHop,
                                                       establishmentTimeout: timeout,
                                                       linkCost: linkCost, bitrate: bitrate)))
    }

    /// The rest of the container's wiring (a separate function so the compiler type-checks it apart).
    private func wiringRest(_ state: inout State, _ action: Action) -> Effect<Action> {
            switch action {
            // --- TCP client interface events → shared router (per client, by id) ---
            case let .tcpClients(.element(id, .interface(.delegate(.packetReceived(data))))):
                return .send(.transport(.received(id, data)))
            case let .tcpClients(.element(id, .interface(.connectionEvent(.connected)))):
                guard let profile = state.tcpClients[id: id]?.profile else { return .none }
                return .merge([.send(.transport(.interfaceConnected(id, profile)))]
                              + maintenanceStartEffect(state))
            case let .tcpClients(.element(id, .interface(.connectionEvent(.disconnected)))):
                return .merge([.send(.transport(.interfaceDisconnected(id))),
                               .send(.linkPlane(.interfaceDisconnected(id)))]
                              + maintenanceStopEffect(state, departing: id))
            case let .tcpClients(.element(id, .disconnect)):
                // An EXPLICIT disconnect (`.stop`, or a host closing its sockets on background)
                // cancels the connection stream silently: `TCPClientInterface` deliberately emits
                // no `.disconnected` event for it, so the router would keep the interface
                // registered, links on it would stay open, and a host keying "is this node up?" on
                // `interfaceDisconnected` would never re-dial. Deregister here, exactly as a
                // dropped socket does, but only when the interface is actually registered — a
                // disconnect while still connecting has nothing to undo. Only THIS client's id.
                guard state.transport.interfaces[id] != nil else { return .none }
                return .merge([.send(.transport(.interfaceDisconnected(id))),
                               .send(.linkPlane(.interfaceDisconnected(id)))]
                              + maintenanceStopEffect(state, departing: id))

            case let .removeTCPClient(id):
                guard let driver = state.tcpClients[id: id] else { return .none }
                var effects: [Effect<Action>] = []
                if state.transport.interfaces[id] != nil {
                    effects.append(.send(.transport(.interfaceDisconnected(id))))
                    effects.append(.send(.linkPlane(.interfaceDisconnected(id))))
                    effects.append(contentsOf: maintenanceStopEffect(state, departing: id))
                }
                // Gone for good, unlike a drop: its routes go too, registered or not (reference
                // `_detach_interface`, Reticulum.py:886-902; see `Transport.Action.interfaceRemoved`).
                effects.append(.send(.transport(.interfaceRemoved(id))))
                // Removing the element makes `forEach` cancel the slot's effects; cancellation
                // stops the stream reader but never closes the socket, so close it here. Evict
                // FIRST (synchronously): a slot re-added for the same host:port in the meantime
                // then dials a fresh actor, and this late close can only ever hit the old one.
                state.tcpClients.remove(id: id)
                let key = driver.interface.connectionKey
                let connection = connectionPool.connection(key)
                connectionPool.evict(key)
                effects.append(.run { _ in await connection.close() })
                return .merge(effects)

            // --- TCP-server connection lifecycle → shared router interface set (+ maintenance) ---
            // Mirrors the BLE 1:N peer wiring: one Transport InterfaceID per accepted connection,
            // tracked in the driver's connInterfaces map so transmit can route back to it.
            case let .tcpServer(.interface(.delegate(.connectionAccepted(conn)))):
                let id = tcpServerInterfaceID(conn)
                guard let profile = state.tcpServer?.profile else { return .none }
                let startEffects = maintenanceStartEffect(state)
                state.tcpServer?.connInterfaces[id] = conn
                return .merge([.send(.transport(.interfaceConnected(id, profile)))] + startEffects)

            case let .tcpServer(.interface(.delegate(.packetReceived(conn, data)))):
                return .send(.transport(.received(tcpServerInterfaceID(conn), data)))

            // A stop cancels the listener's event effect, so no `.closed` follows for the accepted
            // connections: report each of them disconnected here, from the driver's own record of
            // them (this arm runs before the driver's, so the map is still full). The live
            // listener's `stop()` cancels the sockets themselves. Forgetting them also makes a
            // `.closed` that races the stop a no-op (see the guard below).
            case .tcpServer(.interface(.stop)):
                return disconnectAllServerConnections(&state)

            // A listener FAILURE finishes the event stream the same way, with the accepted sockets
            // still open (the driver's `.failed` arm calls `tcpListener.stop()` to close them).
            case .tcpServer(.interface(.listenerEvent(.failed))):
                return disconnectAllServerConnections(&state)

            case let .tcpServer(.interface(.delegate(.connectionClosed(conn)))):
                let id = tcpServerInterfaceID(conn)
                // Already reported (a stop got there first): a second disconnect would be a
                // duplicate, and could stop the shared loop for interfaces that are still live.
                guard state.tcpServer?.connInterfaces[id] != nil else { return .none }
                state.tcpServer?.connInterfaces[id] = nil
                return .merge([.send(.transport(.interfaceDisconnected(id))),
                               .send(.linkPlane(.interfaceDisconnected(id)))]
                              + maintenanceStopEffect(state, departing: id))

            // --- BLE peer lifecycle → shared router interface set (+ maintenance) ---
            case let .ble(.ble(.delegate(.peerOnline(token)))):
                let id = bleInterfaceID(token)
                guard let profile = state.ble?.profile else { return .none }
                let startEffects = maintenanceStartEffect(state)
                state.ble?.peerInterfaces[id] = token
                return .merge([.send(.transport(.interfaceConnected(id, profile))),
                               .send(.ble(.delegate(.peerOnline(token))))] + startEffects)

            case let .ble(.ble(.delegate(.peerOffline(token)))):
                let id = bleInterfaceID(token)
                state.ble?.peerInterfaces[id] = nil
                return .merge([.send(.transport(.interfaceDisconnected(id))),
                               .send(.linkPlane(.interfaceDisconnected(id))),
                               .send(.ble(.delegate(.peerOffline(token))))]
                              + maintenanceStopEffect(state, departing: id))

            case let .ble(.ble(.delegate(.packetReceived(token, packet)))):
                return .send(.transport(.received(bleInterfaceID(token), packet)))

            // Terminal adapter unavailability (S6): translate the interface-level delegate to the
            // BLE-only hatch delegate and surface it. Like peerOnline/peerOffline, it is deliberately
            // absent from the unified surface — LXMF has no use for it; only the app consumes it (A5).
            case let .ble(.ble(.delegate(.adapterUnavailable(cause)))):
                return .send(.ble(.delegate(.adapterUnavailable(cause))))

            // --- Meshtastic radio lifecycle → shared router interface set (+ maintenance) ---
            // ONE InterfaceID per radio, the TCP-client shape. The preset — hence the paced
            // bitrate — is only known once the radio is configured, so the profile is computed
            // here. A repeated `.online` (preset changed, or a reconnect the driver reported
            // without a drop) re-registers with the new profile; maintenance is not re-armed
            // because the shared interface set is not empty. Transport keeps the id's first
            // connect time across re-registration and reconnects (`.interfaceConnected`), so
            // neither reopens the new-interface ingress window.
            case let .meshtastic(.interface(.delegate(.online(myNodeNum, modemPreset)))):
                guard let mesh = state.meshtastic else { return .none }
                let id = mesh.interfaceID
                let startEffects = maintenanceStartEffect(state)
                return .merge([.send(.transport(.interfaceConnected(id, mesh.registeredProfile(modemPreset: modemPreset))))]
                              + startEffects
                              + [.send(.meshtastic(.delegate(.radioOnline(myNodeNum: myNodeNum,
                                                                           modemPreset: modemPreset))))])

            case let .meshtastic(.interface(.delegate(.offline(reason)))):
                guard let mesh = state.meshtastic else { return .none }
                let id = mesh.interfaceID
                var effects: [Effect<Action>] = []
                if state.transport.interfaces[id] != nil {
                    effects.append(.send(.transport(.interfaceDisconnected(id))))
                    effects.append(.send(.linkPlane(.interfaceDisconnected(id))))
                    effects.append(contentsOf: maintenanceStopEffect(state, departing: id))
                }
                effects.append(.send(.meshtastic(.delegate(.radioOffline(reason: reason)))))
                return .merge(effects)

            case let .meshtastic(.interface(.delegate(.packetReceived(packet)))):
                guard let mesh = state.meshtastic else { return .none }
                return .send(.transport(.received(mesh.interfaceID, packet)))

            // Like BLE's (S6), adapter unavailability is Meshtastic-hatch-only; the app consumes it.
            case let .meshtastic(.interface(.delegate(.adapterUnavailable(cause)))):
                return .send(.meshtastic(.delegate(.adapterUnavailable(cause))))

            // --- MeshCore radio lifecycle → shared router interface set (+ maintenance) ---
            // The Meshtastic shape: ONE InterfaceID per radio, registered at `.online` with the
            // profile the radio's LoRa params give, deregistered at `.offline`. A repeated
            // `.online` re-registers with the new params; maintenance is not re-armed.
            case let .meshCore(.interface(.delegate(.online(_, publicKey, params)))):
                guard let core = state.meshCore else { return .none }
                let id = core.interfaceID
                let startEffects = maintenanceStartEffect(state)
                return .merge([.send(.transport(.interfaceConnected(id, core.registeredProfile(params: params))))]
                              + startEffects
                              + [.send(.meshCore(.delegate(.radioOnline(publicKey: publicKey, params: params))))])

            case let .meshCore(.interface(.delegate(.offline(reason)))):
                guard let core = state.meshCore else { return .none }
                let id = core.interfaceID
                var effects: [Effect<Action>] = []
                if state.transport.interfaces[id] != nil {
                    effects.append(.send(.transport(.interfaceDisconnected(id))))
                    effects.append(.send(.linkPlane(.interfaceDisconnected(id))))
                    effects.append(contentsOf: maintenanceStopEffect(state, departing: id))
                }
                effects.append(.send(.meshCore(.delegate(.radioOffline(reason: reason)))))
                return .merge(effects)

            case let .meshCore(.interface(.delegate(.packetReceived(packet)))):
                guard let core = state.meshCore else { return .none }
                let id = core.interfaceID
                // The limiter's inbound half (Review Focus 3): note a heard path request only once
                // it passes the IFAC gate, or a stranger without the key could open the 15 s
                // bypass. Transport's own gate runs later, so this duplicates it. KEEP IN STEP
                // WITH `Transport.swift:558-565` (the `.received` arm): an IFAC interface must
                // unprotect; a plain one rejects bit 7 of byte 0.
                let plain: Data?
                if let ifac = state.transport.interfaces[id]?.ifac {
                    plain = ifac.unprotect(packet)
                } else {
                    plain = (packet.first.map { $0 & 0x80 == 0 } ?? false) ? packet : nil
                }
                // Synchronously, so the note precedes any path response Transport sends back.
                if let plain {
                    state.meshCore?.interface.limiter.noteHeard(unmasked: plain, now: meshCoreDate())
                }
                // The ORIGINAL bytes: Transport applies its own IFAC gate (and C4 replays them).
                return .send(.transport(.received(id, packet)))

            // Like Meshtastic's, adapter unavailability is MeshCore-hatch-only.
            case let .meshCore(.interface(.delegate(.adapterUnavailable(cause)))):
                return .send(.meshCore(.delegate(.adapterUnavailable(cause))))

            // --- RNode radio lifecycle → shared router interface set (+ maintenance) ---
            // The Meshtastic shape: ONE InterfaceID per radio, registered at `.online` with the
            // profile the params the radio echoed give, deregistered at `.offline`. Every
            // `.connected` reports online, so a reconnect with differently clamped params
            // re-registers with their bitrate; maintenance is not re-armed while any interface
            // is up.
            case let .rnode(.interface(.delegate(.online(report)))):
                guard let radio = state.rnode else { return .none }
                let id = radio.interfaceID
                let startEffects = maintenanceStartEffect(state)
                return .merge([.send(.transport(.interfaceConnected(id, radio.registeredProfile(params: report.params))))]
                              + startEffects
                              + [.send(.rnode(.delegate(.radioOnline(report))))])

            case let .rnode(.interface(.delegate(.offline(reason)))):
                guard let radio = state.rnode else { return .none }
                let id = radio.interfaceID
                var effects: [Effect<Action>] = []
                if state.transport.interfaces[id] != nil {
                    effects.append(.send(.transport(.interfaceDisconnected(id))))
                    effects.append(.send(.linkPlane(.interfaceDisconnected(id))))
                    effects.append(contentsOf: maintenanceStopEffect(state, departing: id))
                }
                effects.append(.send(.rnode(.delegate(.radioOffline(reason: reason)))))
                return .merge(effects)

            case let .rnode(.interface(.delegate(.packetReceived(packet)))):
                guard let radio = state.rnode else { return .none }
                return .send(.transport(.received(radio.interfaceID, packet)))

            // Like the other radios', adapter unavailability is RNode-hatch-only.
            case let .rnode(.interface(.delegate(.adapterUnavailable(cause)))):
                return .send(.rnode(.delegate(.adapterUnavailable(cause))))

            // --- shared router delegates → interface / unified delegate ---
            case let .transport(.delegate(.transmit(txID, raw))):
                // C5 IFAC outbound masking, on the interface's OWN profile. `transport.interfaces`
                // is registered per driver at `.interfaceConnected`, so the ifac key there is the
                // driver's profile — equivalent to the pre-hoist per-endpoint `state.profile.ifac`.
                // Masking centrally (not in Transport) keeps it off every emission point and off
                // the inbound C4 replay path.
                let masked = state.transport.interfaces[txID]?.ifac?.protect(raw) ?? raw
                return transmit(&state, to: txID, masked: masked, unmasked: raw)
            case let .transport(.delegate(.received(h, p, packetHash, interfaceID))):
                return .send(.delegate(.messageReceived(destinationHash: h, plaintext: p,
                                                        packetHash: packetHash, interfaceID: interfaceID)))
            case let .transport(.delegate(.singlePacketDelivered(token))):
                return .send(.delegate(.singlePacketDelivered(token: token)))
            case let .transport(.delegate(.destinationStampGenerated(h, stamp, value))):
                return .send(.delegate(.destinationStampGenerated(destinationHash: h, stamp: stamp, value: value)))
            case let .transport(.delegate(.ratchetsChanged(h, ring))):
                return .send(.delegate(.ratchetsChanged(destinationHash: h, ring: ring)))
            case let .transport(.delegate(.pathLearned(h, hops))):
                return .send(.delegate(.pathLearned(destinationHash: h, hops: hops)))
            case let .transport(.delegate(.announceReceived(h, hops, isPathResponse, appData))):
                return .send(.delegate(.announceReceived(destinationHash: h, hops: hops,
                                                         isPathResponse: isPathResponse, appData: appData)))
            case let .transport(.delegate(.pathConfirmed(h, hops))):
                return .send(.delegate(.pathConfirmed(destinationHash: h, hops: hops)))
            case let .transport(.delegate(.sendFailed(h, r))):
                return .send(.delegate(.sendFailed(destinationHash: h, reason: r)))

            // --- shared router → shared link plane ---
            case let .transport(.delegate(.linkPacket(linkID, arrivalInterface, data))):
                return .send(.linkPlane(.routeLinkPacket(linkID: linkID, arrivalInterface: arrivalInterface, data: data)))

            case let .transport(.delegate(.linkRequest(destHash, arrivalInterface, data))):
                guard let owner = state.transport.localDestinations[destHash]?.identity,
                      owner.privateKey != nil
                else { return .none }
                // Reply on the interface the request arrived from; its bitrate sets the responder
                // establishment deadline (Contract 4).
                return .send(.linkPlane(.acceptLinkRequest(owner: owner, destinationHash: destHash,
                                                           interfaceID: arrivalInterface, data: data,
                                                           arrivalBitrate: state.transport.interfaces[arrivalInterface]?.bitrate)))

            // --- shared link plane delegates → interface / unified delegate ---
            case let .linkPlane(.delegate(.transmit(txID, raw))):
                // C5 IFAC outbound masking (same rationale as transport transmit above).
                let masked = state.transport.interfaces[txID]?.ifac?.protect(raw) ?? raw
                return transmit(&state, to: txID, masked: masked, unmasked: raw)

            case let .linkPlane(.delegate(.linkEstablished(linkID, destHash))):
                // An inbound link exists only to serve a registered local destination. One that
                // finishes its handshake after `.deregisterLocalDestination` is closed instead of
                // surfaced, so nothing above ever starts serving it.
                if state.transport.localDestinations[destHash] == nil,
                   state.linkPlane.links.contains(where: { $0.linkID == linkID && $0.role == .responder }) {
                    return .send(.closeLink(linkID: linkID))
                }
                return .send(.delegate(.linkEstablished(linkID: linkID, destinationHash: destHash)))
            case let .linkPlane(.delegate(.linkDataReceived(linkID, data, packetHash))):
                return .send(.delegate(.linkDataReceived(linkID: linkID, data: data, packetHash: packetHash)))
            case let .linkPlane(.delegate(.linkClosed(linkID, reason))):
                return .send(.delegate(.linkClosed(linkID: linkID, reason: reason)))
            case let .linkPlane(.delegate(.linkFailed(destHash, reason))):
                return .send(.delegate(.linkFailed(destinationHash: destHash, reason: reason)))
            case let .linkPlane(.delegate(.ownedLinkEstablished(owner, linkID, destHash))):
                return .send(.delegate(.ownedLinkEstablished(owner: owner, linkID: linkID, destinationHash: destHash)))
            case let .linkPlane(.delegate(.ownedLinkFailed(owner, destHash, reason))):
                return .send(.delegate(.ownedLinkFailed(owner: owner, destinationHash: destHash, reason: reason)))
            case let .linkPlane(.delegate(.requestSent(linkID, rid, path))):
                return .send(.delegate(.requestSent(linkID: linkID, requestID: rid, path: path)))
            case let .linkPlane(.delegate(.resourceReceived(linkID, data))):
                return .send(.delegate(.resourceReceived(linkID: linkID, data: data)))
            case let .linkPlane(.delegate(.resourceStarted(linkID, hash))):
                return .send(.delegate(.resourceStarted(linkID: linkID, resourceHash: hash)))
            case let .linkPlane(.delegate(.resourceConcluded(linkID, hash))):
                return .send(.delegate(.resourceConcluded(linkID: linkID, resourceHash: hash)))
            case let .linkPlane(.delegate(.resourceFailed(linkID, hash, rejected))):
                return .send(.delegate(.resourceFailed(linkID: linkID, resourceHash: hash, rejected: rejected)))
            case let .linkPlane(.delegate(.resourceProgress(linkID, hash, role, done, total, segment, segments))):
                return .send(.delegate(.resourceProgress(linkID: linkID, resourceHash: hash, role: role,
                                                         bytesDone: done, bytesTotal: total,
                                                         segment: segment, segments: segments)))
            case let .linkPlane(.delegate(.linkIdentified(linkID, identity))):
                return .send(.delegate(.linkIdentified(linkID: linkID, remoteIdentity: identity)))
            case let .linkPlane(.delegate(.requestReceived(linkID, rid, ph, data))):
                return .send(.delegate(.requestReceived(linkID: linkID, requestID: rid, pathHash: ph, data: data)))
            case let .linkPlane(.delegate(.responseReceived(linkID, rid, data))):
                return .send(.delegate(.responseReceived(linkID: linkID, requestID: rid, data: data)))
            case let .linkPlane(.delegate(.requestFailed(linkID, rid))):
                return .send(.delegate(.requestFailed(linkID: linkID, requestID: rid)))
            case let .linkPlane(.delegate(.packetDelivered(token))):
                return .send(.delegate(.packetDelivered(token: token)))
            case let .linkPlane(.delegate(.packetDeliveryFailed(token))):
                return .send(.delegate(.packetDeliveryFailed(token: token)))
            case let .linkPlane(.delegate(.channelMessageReceived(linkID, msgType, payload))):
                return .send(.delegate(.channelMessageReceived(linkID: linkID, msgType: msgType, payload: payload)))
            case let .linkPlane(.delegate(.channelMessageSent(linkID, token, sequence))):
                return .send(.delegate(.channelMessageSent(linkID: linkID, token: token, sequence: sequence)))
            case let .linkPlane(.delegate(.channelMessageDelivered(linkID, token))):
                return .send(.delegate(.channelMessageDelivered(linkID: linkID, token: token)))
            case let .linkPlane(.delegate(.channelSendRejected(linkID, token, reason))):
                return .send(.delegate(.channelSendRejected(linkID: linkID, token: token, reason: reason)))
            case let .linkPlane(.delegate(.streamDataReceived(linkID, streamID, data, eof))):
                return .send(.delegate(.streamDataReceived(linkID: linkID, streamID: streamID, data: data, eof: eof)))
            case let .linkPlane(.delegate(.streamWritten(linkID, token, consumed))):
                return .send(.delegate(.streamWritten(linkID: linkID, token: token, consumed: consumed)))
            case let .linkPlane(.delegate(.streamIDRejected(linkID, streamID, token))):
                return .send(.delegate(.streamIDRejected(linkID: linkID, streamID: streamID, token: token)))
            case let .linkPlane(.delegate(.localLinkOpened(linkID))):
                return .send(.transport(.registerLocalLink(linkID)))
            case let .linkPlane(.delegate(.localLinkClosed(linkID))):
                return .send(.transport(.unregisterLocalLink(linkID)))

            // --- AutoInterface peer lifecycle → shared router interface set (+ maintenance) ---
            // The BLE / TCP-server 1:N shape (spec §5.7): one InterfaceID per discovered peer,
            // `auto:<nic>/<addr>`, all registered with the slot's profile; the parent is never
            // registered (the reference's parent is a no-op sink, AutoInterface.py:617). Each peer is
            // its own ingress-control domain, as each spawned AutoInterfacePeer is in RNS 1.6.0
            // (Transport.py:2066 consults `packet.receiving_interface`).
            case let .auto(.interface(.delegate(.peerAdded(addr, nic)))):
                // The interface reduced this action's cause first and still holds the peer, unless a
                // `.stop` intervened: registering a peer it no longer backs would leave an interface
                // (and the shared maintenance loop) that nothing deregisters.
                guard let auto = state.auto, !auto.removalPending, auto.interface.peers[addr] != nil
                else { return .none }
                let id = AutoEndpoint.autoInterfaceID(nic: nic, addr: addr)
                guard auto.peerInterfaces[id] == nil else { return .none }
                let startEffects = maintenanceStartEffect(state)
                state.auto?.peerInterfaces[id] = AutoEndpoint.AutoPeer(addr: addr, nic: nic)
                return .merge([.send(.transport(.interfaceConnected(id, auto.profile)))] + startEffects)

            case let .auto(.interface(.delegate(.peersRemoved(addrs)))):
                // The interface reports addresses only: the slot's map gives back the NICs. All of
                // them leave in this one arm, so the stop check sees them depart together (one arm
                // per peer would each see the others still registered, and never stop the loop).
                var departing = Set<InterfaceID>()
                for addr in addrs {
                    guard let (id, _) = state.auto?.peer(addr: addr) else { continue }
                    state.auto?.peerInterfaces[id] = nil
                    departing.insert(id)
                }
                guard !departing.isEmpty else { return .none }
                var effects: [Effect<Action>] = []
                for id in departing.sorted(by: { $0.rawValue < $1.rawValue }) {
                    effects.append(.send(.transport(.interfaceDisconnected(id))))
                    effects.append(.send(.linkPlane(.interfaceDisconnected(id))))
                }
                return .merge(effects + maintenanceStopEffect(state, departing: departing))

            case let .auto(.interface(.delegate(.packetReceived(addr, data)))):
                guard let (id, _) = state.auto?.peer(addr: addr) else { return .none }
                return .send(.transport(.received(id, data)))

            // A stop clears the interface's peers without a `peersRemoved` (its stream and timers
            // are cancelled): deregister them here from the slot's own map. The interface's other
            // ways to lose peers (eviction, a vanished or skipped NIC) report them in `peersRemoved`. Its
            // stream has no terminal failure event: per-NIC failures are retried every tick (D3).
            case .auto(.interface(.stop)):
                return disconnectAllAutoPeers(&state)

            // A `.start` sent while `.removeAuto` waits for the stop to return is refused: the
            // interface defers it behind the stop, and stopping again cancels that deferred start.
            case .auto(.interface(.start)):
                guard state.auto?.removalPending == true else { return .none }
                return .send(.auto(.interface(.stop)))

            // The stop `.removeAuto` launched has returned: the slot is idle and may go now.
            case .auto(.interface(.driverStopped)):
                if state.auto?.removalPending == true, state.auto?.interface.isIdle == true {
                    state.auto = nil
                }
                return .none

            case .removeAuto:
                // Deregister every peer, then stop the driver, and only then drop the slot (spec
                // §5.7): `auto = nil` alone would cancel the interface's effects without running
                // `driver.stop()`, leaving its sockets bound (ReTiCAMsgr's BLE slot learned this).
                guard let auto = state.auto else { return .none }
                let effects = disconnectAllAutoPeers(&state)
                if auto.interface.isIdle {
                    state.auto = nil
                    return effects
                }
                state.auto?.removalPending = true
                return .merge(effects, .send(.auto(.interface(.stop))))

            // Everything else (child scopes already ran; the link verbs were consumed by the
            // `linkPlaneRoute` alias Scope).
            // (The verbs `wiring` handles never reach here.)
            default:
                return .none
            }
    }

    /// `.start` reaches the auto slot unless `.removeAuto` is waiting for its stop to return.
    private func autoStartEffect(_ state: State) -> Effect<Action> {
        guard let auto = state.auto, !auto.removalPending else { return .none }
        return .send(.auto(.start))
    }

    /// The ONE maintenance loop (path-expiry / link-table / discovery-request GC) is shared by the
    /// whole router, so its start/stop MUST be driven off the SHARED interface count — not any one
    /// driver's own map. Otherwise a multi-driver node (several tcpClients, tcpServer, the slice's
    /// opt-in client+listener case) would halt GC for still-live interfaces the moment ANY one
    /// driver lost its last interface.
    ///
    /// Evaluation order (verified): the connect/disconnect arms register the interface with the
    /// router by RETURNING `.transport(.interfaceConnected/interfaceDisconnected(...))` as effects,
    /// which the Transport scope applies LATER. So at the moment these helpers run,
    /// `state.transport.interfaces` does NOT yet contain a CONNECTING id and STILL contains a
    /// DISCONNECTING id. Hence: "first interface" ⇔ `interfaces.isEmpty` (before the pending
    /// connect); "last interface" ⇔ only the departing id remains (`interfaces` == {departing}).
    /// The regression tests assert the resulting maintenance behaviour, not this reasoning.

    /// Arm the shared maintenance loop iff this is the node's 0→1 interface transition (across ALL
    /// drivers). Call BEFORE mutating any driver's own map — reads the pre-connect router state.
    private func maintenanceStartEffect(_ state: State) -> [Effect<Action>] {
        state.transport.interfaces.isEmpty ? [.send(.transport(.startMaintenance))] : []
    }

    /// Stop the shared maintenance loop iff `departing` is the node's LAST interface across ALL
    /// drivers — i.e. the router's interface set is exactly {departing} at call time (the
    /// disconnect effect that removes it is still pending). Any other live interface keeps GC up.
    private func maintenanceStopEffect(_ state: State, departing: InterfaceID) -> [Effect<Action>] {
        maintenanceStopEffect(state, departing: [departing])
    }

    /// The same rule for several interfaces leaving at once: stop iff nothing outside `departing`
    /// is registered. THE one place that decides whether anything else is still live.
    private func maintenanceStopEffect(_ state: State, departing: Set<InterfaceID>) -> [Effect<Action>] {
        Set(state.transport.interfaces.keys).isSubset(of: departing)
            ? [.send(.transport(.stopMaintenance))] : []
    }

    /// Report every accepted server connection disconnected, from the driver's own record of them
    /// (callers run before the driver's reducer, so the map is still full), and forget them so a
    /// `.closed` that arrives afterwards is a no-op. Stops the shared loop iff none else is live.
    private func disconnectAllServerConnections(_ state: inout State) -> Effect<Action> {
        guard let conns = state.tcpServer?.connInterfaces, !conns.isEmpty else { return .none }
        state.tcpServer?.connInterfaces = [:]
        let departing = Set(conns.keys)
        var effects: [Effect<Action>] = []
        for id in departing.sorted(by: { $0.rawValue < $1.rawValue }) {
            effects.append(.send(.transport(.interfaceDisconnected(id))))
            effects.append(.send(.linkPlane(.interfaceDisconnected(id))))
        }
        effects.append(contentsOf: maintenanceStopEffect(state, departing: departing))
        return .merge(effects)
    }

    /// Report every registered auto peer disconnected, from the slot's own map, and forget them so a
    /// late `peersRemoved` is a no-op. Stops the shared loop iff nothing else is live.
    private func disconnectAllAutoPeers(_ state: inout State) -> Effect<Action> {
        guard let peers = state.auto?.peerInterfaces, !peers.isEmpty else { return .none }
        state.auto?.peerInterfaces = [:]
        let departing = Set(peers.keys)
        var effects: [Effect<Action>] = []
        for id in departing.sorted(by: { $0.rawValue < $1.rawValue }) {
            effects.append(.send(.transport(.interfaceDisconnected(id))))
            effects.append(.send(.linkPlane(.interfaceDisconnected(id))))
        }
        effects.append(contentsOf: maintenanceStopEffect(state, departing: departing))
        return .merge(effects)
    }

    /// Routes an outbound (already IFAC-masked) buffer to whichever driver owns `txID`. Each TCP
    /// client owns its own `interfaceID` (the set key); the TCP-server owns each accepted
    /// connection in its `connInterfaces` map (1:N, like BLE); BLE owns each token in its
    /// `peerInterfaces` map. If the id maps to no live driver interface, the send is not
    /// deliverable: for BLE, surface `.sendFailed` (a stale binding otherwise dies silently on the
    /// ~60s inactivity watchdog); for TCP the id mismatch cannot occur for a live socket, so drop.
    ///
    /// `inout` for the MeshCore radio: its §5.5 limiter state lives in the slot and must keep
    /// what `admit` records.
    private func transmit(_ state: inout State, to txID: InterfaceID,
                          masked: Data, unmasked: Data) -> Effect<Action> {
        if state.tcpClients[id: txID] != nil {
            return .send(.tcpClients(.element(id: txID, action: .interface(.send(masked)))))
        }
        if let conn = state.tcpServer?.connInterfaces[txID] {
            return .send(.tcpServer(.interface(.send(conn: conn, masked))))
        }
        if let peerToken = state.ble?.peerInterfaces[txID] {
            return .send(.ble(.ble(.send(peer: peerToken, packet: masked))))
        }
        // An auto peer: one datagram of masked bytes to its address (AutoInterface.py:670-677).
        if let peer = state.auto?.peerInterfaces[txID] {
            return .send(.auto(.interface(.send(addr: peer.addr, data: masked))))
        }
        // The radio's ONE id, while the radio is online. Between a drop and the reconnect learned
        // paths still name it, so a send then falls through to `.interfaceUnavailable` below.
        let meshOwnsID = state.meshtastic?.interfaceID == txID
        if meshOwnsID, state.meshtastic?.interface.isOnline == true {
            return .send(.meshtastic(.interface(.send(masked))))
        }
        // The MeshCore radio's ONE id, while online. The limiter runs only here, for a packet that
        // would really go out, and classifies the UNMASKED bytes: IFAC masking scrambles the
        // header (the ScotMesh bug the spec warns about). A limited packet drops silently; it is
        // policy, not a delivery failure.
        let coreOwnsID = state.meshCore?.interfaceID == txID
        if coreOwnsID, state.meshCore?.interface.isOnline == true {
            guard state.meshCore?.interface.limiter.admit(unmasked: unmasked, now: meshCoreDate()) == true
            else { return .none }
            return .send(.meshCore(.interface(.send(masked))))
        }
        // The RNode's ONE id, while online. Whole packets, masked: the radio carries IFAC-sized
        // packets up to 508 bytes, so no limiter and no fragmenting here.
        let rnodeOwnsID = state.rnode?.interfaceID == txID
        if rnodeOwnsID, state.rnode?.interface.isOnline == true {
            return .send(.rnode(.interface(.send(masked))))
        }
        // Not deliverable. `Packet(raw:)` recovers the destination hash; for established link
        // traffic that value IS the link ID, so the failure correlates. An unparseable packet
        // drops silently (no destination to report).
        guard state.ble != nil || state.auto != nil || meshOwnsID || coreOwnsID || rnodeOwnsID, let destHash = Packet(raw: unmasked)?.destinationHash else { return .none }
        return .send(.delegate(.sendFailed(destinationHash: destHash, reason: .interfaceUnavailable)))
    }
}

extension TransportEndpoint.Action.AllCasePaths {
    /// The case path the shared `LinkPlane` is scoped through. Aliases every `LinkPlane.Action`
    /// that has an identically-shaped `TransportEndpoint.Action` case (`.link`, `.sendOverLink`,
    /// `.closeLink`, `.registerRequestHandler`, …) onto that case, and rides the plane-only
    /// actions (`.openLink(initiatorTo:…)`, `.acceptLinkRequest`, `.routeLinkPacket`,
    /// `.interfaceDisconnected`, `.delegate`) on `.linkPlane(...)`.
    ///
    /// It is a bijection, not a forward-plus-mirror: each `LinkPlane.Action` reaches the plane
    /// exactly once, with no re-entry. This preserves the pre-hoist spelling so callers keep
    /// sending AND matching `.link(.element(id:action:))`, `.sendResponseOverLink(...)` etc.
    public var linkPlaneRoute: AnyCasePath<TransportEndpoint.Action, LinkPlane.Action> {
        AnyCasePath(
            embed: { plane in
                switch plane {
                case let .link(action):
                    return .link(action)
                case let .sendOverLink(linkID, data):
                    return .sendOverLink(linkID: linkID, data: data)
                case let .sendResourceOverLink(linkID, data):
                    return .sendResourceOverLink(linkID: linkID, data: data)
                case let .cancelResource(linkID, hash):
                    return .cancelResource(linkID: linkID, hash: hash)
                case let .identifyOverLink(linkID, identity):
                    return .identifyOverLink(linkID: linkID, identity: identity)
                case let .sendRequestOverLink(linkID, path, data, maxResponseSize):
                    return .sendRequestOverLink(linkID: linkID, path: path, data: data, maxResponseSize: maxResponseSize)
                case let .sendResponseOverLink(linkID, requestID, data):
                    return .sendResponseOverLink(linkID: linkID, requestID: requestID, data: data)
                case let .sendWithReceiptOverLink(linkID, data, token):
                    return .sendWithReceiptOverLink(linkID: linkID, data: data, token: token)
                case let .provePacketOverLink(linkID, packetHash):
                    return .provePacketOverLink(linkID: linkID, packetHash: packetHash)
                case let .openChannelOverLink(linkID):
                    return .openChannelOverLink(linkID: linkID)
                case let .registerChannelMessageTypeOverLink(linkID, type):
                    return .registerChannelMessageTypeOverLink(linkID: linkID, type: type)
                case let .sendChannelMessageOverLink(linkID, type, payload, token):
                    return .sendChannelMessageOverLink(linkID: linkID, type: type, payload: payload, token: token)
                case let .openStreamReaderOverLink(linkID, streamID):
                    return .openStreamReaderOverLink(linkID: linkID, streamID: streamID)
                case let .closeStreamReaderOverLink(linkID, streamID):
                    return .closeStreamReaderOverLink(linkID: linkID, streamID: streamID)
                case let .writeStreamOverLink(linkID, streamID, data, token):
                    return .writeStreamOverLink(linkID: linkID, streamID: streamID, data: data, token: token)
                case let .closeStreamWriterOverLink(linkID, streamID, token):
                    return .closeStreamWriterOverLink(linkID: linkID, streamID: streamID, token: token)
                case let .closeLink(linkID):
                    return .closeLink(linkID: linkID)
                case let .registerRequestHandler(path, policy):
                    return .registerRequestHandler(path: path, policy: policy)
                case let .deregisterRequestHandler(path):
                    return .deregisterRequestHandler(path: path)
                case .openLink, .openOwnedLink, .acceptLinkRequest, .routeLinkPacket, .interfaceDisconnected, .delegate,
                     .stampedKeyFound, .stampSearchTimedOut, .cancelStampSearches, .abandonStampSearches:
                    return .linkPlane(plane)
                }
            },
            extract: { action in
                switch action {
                case let .link(elementAction):
                    return .link(elementAction)
                case let .sendOverLink(linkID, data):
                    return .sendOverLink(linkID: linkID, data: data)
                case let .sendResourceOverLink(linkID, data):
                    return .sendResourceOverLink(linkID: linkID, data: data)
                case let .cancelResource(linkID, hash):
                    return .cancelResource(linkID: linkID, hash: hash)
                case let .identifyOverLink(linkID, identity):
                    return .identifyOverLink(linkID: linkID, identity: identity)
                case let .sendRequestOverLink(linkID, path, data, maxResponseSize):
                    return .sendRequestOverLink(linkID: linkID, path: path, data: data, maxResponseSize: maxResponseSize)
                case let .sendResponseOverLink(linkID, requestID, data):
                    return .sendResponseOverLink(linkID: linkID, requestID: requestID, data: data)
                case let .sendWithReceiptOverLink(linkID, data, token):
                    return .sendWithReceiptOverLink(linkID: linkID, data: data, token: token)
                case let .provePacketOverLink(linkID, packetHash):
                    return .provePacketOverLink(linkID: linkID, packetHash: packetHash)
                case let .openChannelOverLink(linkID):
                    return .openChannelOverLink(linkID: linkID)
                case let .registerChannelMessageTypeOverLink(linkID, type):
                    return .registerChannelMessageTypeOverLink(linkID: linkID, type: type)
                case let .sendChannelMessageOverLink(linkID, type, payload, token):
                    return .sendChannelMessageOverLink(linkID: linkID, type: type, payload: payload, token: token)
                case let .openStreamReaderOverLink(linkID, streamID):
                    return .openStreamReaderOverLink(linkID: linkID, streamID: streamID)
                case let .closeStreamReaderOverLink(linkID, streamID):
                    return .closeStreamReaderOverLink(linkID: linkID, streamID: streamID)
                case let .writeStreamOverLink(linkID, streamID, data, token):
                    return .writeStreamOverLink(linkID: linkID, streamID: streamID, data: data, token: token)
                case let .closeStreamWriterOverLink(linkID, streamID, token):
                    return .closeStreamWriterOverLink(linkID: linkID, streamID: streamID, token: token)
                case let .closeLink(linkID):
                    return .closeLink(linkID: linkID)
                case let .registerRequestHandler(path, policy):
                    return .registerRequestHandler(path: path, policy: policy)
                case let .deregisterRequestHandler(path):
                    return .deregisterRequestHandler(path: path)
                case let .linkPlane(plane):
                    return plane
                default:
                    return nil
                }
            }
        )
    }
}
