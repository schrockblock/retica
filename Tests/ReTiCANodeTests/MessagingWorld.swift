import Testing
import Foundation
import CryptoKit
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCAInterfaces
@testable import ReTiCATransport

// MARK: - A small simulated network of real nodes
//
// Support for `MessagingIntegrationTests` and `AnnounceAndPathIntegrationTests`. Each node is a REAL
// `LXMFNode`, `LXMFServiceNode` or relaying `TransportEndpoint` store; only the sockets, radios and
// adapters are replaced. Everything a node writes is carried to the other nodes by the world, so a
// test never bridges a frame by hand and never names an internal action: it drives a node the way
// the host app does and reads back what the host app would be told.
//
// Every interface kind ReTiCA has is a medium, and a node may sit on any set of them. Each runs the
// library's REAL endpoint and interface reducer for that kind; only the driver under it (socket,
// radio, adapter) is the world's.
//  - `.hub`: a shared TCP segment. Every node on it hears every other directly; nothing relays.
//  - `.uplink`: a TCP connection to the world's relay (`MessagingWorld.relay`), a real transport
//    node. Nodes on uplinks reach each other only THROUGH it: it rebroadcasts their announces,
//    answers path requests from what it has heard, and forwards their packets and links.
//  - `.lan`: AutoInterface. Multicast discovery reaches every node on the LAN, unicast reaches the
//    node holding that link-local address.
//  - `.tcpServer`: a node's TCP listener (`TCPServerEndpoint` over a world `TCPListener`) and the
//    nodes that dial it (`messenger(_:on:dialing:)`, a `TCPEndpoint` slot `tcp:<listener>`). A dial
//    is accepted while the listener listens and both are on the medium, refused otherwise.
//  - `.ble`: `BLEEndpoint` / `BLEInterface` over a world BLE adapter. Every node on BLE that is in
//    range is reported discovered (at most once per 5 s per peer, as the FCB adapter's scan does);
//    the real interface reads the identity, opens a GATT channel (the peer sees an inbound channel
//    and the handshake write), fragments at MTU 185 and resolves duplicate channels itself.
//  - `.meshtastic(preset:)`, `.rnode`, `.meshCore`: one shared channel each (a Meshtastic preset is
//    a channel of its own): everything a node puts on the air is heard by every other node on that
//    channel that is in range. The real interfaces fragment and pace on the world's clock:
//    Meshtastic one 200-byte fragment per preset delay (0.4-15 s), MeshCore 148-byte fragments at
//    least 2.5 s apart (at most 473 bit/s, `WorldRadio.meshCoreParams`). An RNode carries whole
//    packets; the world's RNode holds each for its airtime at the params' bitrate (3 125 bit/s)
//    before it is heard and before the next goes out (stop-and-wait).
//
// Faults: `unplug`/`plug` a node (every medium at once), or `loseNextFrames(from:)` (TCP only). On
// every medium the same three (see "Faults on every medium" below): `take`/`putBack` (the interface
// goes down and the node is told), `silence`/`restore` (out of reach, the interface stays up),
// `flap`. `changeNetwork` is the Wi-Fi to cellular change under an uplink. The older names remain:
// `leaveLAN`/`rejoinLAN` = silence/restore on `.lan`, `stopLAN` = take off `.lan`, `flapLAN` =
// flap on `.lan`, `dropUplink(of:redialable:)` fails the hub socket (the client redials if built
// with `reconnectingUplinks`).
//
// What the TCP model does not do: a socket never notices on its own that its peer is gone (only
// `changeNetwork` models the keepalive giving up), so `silence` on TCP lasts for ever; the relay's
// end of an uplink is never told of a drop; a refused dial is refused at once (a dial into a silent
// network would wait out its 15 s connect timeout); `DialRoute` (Wi-Fi versus cellular dials) is not
// modelled.
//
// What the LAN model does not do: there is ONE LAN segment, and every node on it hears every other
// (no partial reachability between three nodes: A hears B and B hears C but A does not hear C); a
// node's addresses never change (`changeNetwork` takes it off the LAN, no more); and `leaveLAN`
// raises NO interface-down event at the node. The node's AutoInterface stays up and learns the peer
// is gone only as production does, by the peer's discovery packets stopping (peering timeout 22 s,
// found by a 4 s job, so 22-26 s later).
//
// What the BLE model does not do: L2CAP (every node is GATT-only, `l2capEnabled: false`), throughput
// or write back-pressure (fragments arrive at once), and the link-layer supervision timeout. Out of
// range (`silence`) a real link drops within seconds and the channel closes; here a silenced
// channel stays open for as long as the silence lasts, so `silence` on BLE stands only for a fade
// shorter than that timeout. Use `take` for a peer that has really gone. The adapter's peer limit,
// greylist and duplicate rule are the real interface's.
//
// What the radio model does not do: collisions, CSMA and duty-cycle limits (two nodes may transmit
// at once and both are heard), packet loss short of `silence`, partial range (one node hears every
// other on the channel), hops through other radios (no Meshtastic rebroadcast, no MeshCore repeater),
// signal reports (RSSI/SNR nil), REQ retransmission (nothing is lost, so none is asked for),
// MeshCore BIND (one channel, never rebound), and the radio's own LoRa airtime on Meshtastic and
// MeshCore (their pacing is the interface's, which covers it). The RNode airtime is bitrate-only
// (no preamble or header symbols).
//
// Restarts: `relaunch(_:restoring:)` ends a client's process and starts a new one with the same
// identity, handing back whatever the test chooses of what the host had saved. A relaunched node
// keeps its radio ids, BLE token and listener (they are derived from its name).

/// What the host app is told about a message.
enum MessagingEvent: Equatable, Sendable {
    case received(Received)
    case confirmed(Data)
    case acceptedByPropagationNode(Data)
    case failed(Data)
    case rejected(Data)
    case cancelled(Data)

    /// The outbound message a terminal outcome is about.
    var outboundHash: Data? {
        switch self {
        case .received: nil
        case let .confirmed(h), let .acceptedByPropagationNode(h), let .failed(h), let .rejected(h),
             let .cancelled(h): h
        }
    }
}

/// A message as the recipient's app sees it.
struct Received: Equatable, Sendable {
    var content: String
    var from: Data
    var validated: Bool
    var method: LXMFRouter.DeliveryMethod
}

enum Medium: Hashable, Sendable, CustomTestStringConvertible {
    /// A shared TCP segment (every node a `TCPEndpoint` slot; nothing relays).
    case hub
    /// A TCP connection to the world's relay.
    case uplink
    /// AutoInterface.
    case lan
    /// TCP to a node's listener: the listening node runs `TCPServerEndpoint` (one `tcpserver:<conn>`
    /// interface per accepted connection), the dialing node a `TCPEndpoint` slot `tcp:<listener>`.
    case tcpServer
    /// BLE (`BLEEndpoint` over a world BLE adapter): one `ble:<token>` interface per connected peer.
    case ble
    /// A Meshtastic radio on `preset` (`MeshtasticEndpoint`): one shared channel per preset.
    case meshtastic(preset: MeshtasticPreset)
    /// An RNode (`RNodeEndpoint`): one shared LoRa channel.
    case rnode
    /// A MeshCore radio (`MeshCoreEndpoint`): one shared channel.
    case meshCore

    /// Every kind of interface ReTiCA has, once each (Meshtastic on its fastest preset, so a case
    /// costs least): what a test that must cover every medium runs over.
    static let everyKind: [Medium] = [.hub, .uplink, .lan, .tcpServer, .ble, .meshtastic(preset: .shortTurbo),
                                      .rnode, .meshCore]

    /// The radio media: one shared channel each, paced on the virtual clock.
    var isRadio: Bool {
        switch self {
        case .meshtastic, .rnode, .meshCore: true
        case .hub, .uplink, .lan, .tcpServer, .ble: false
        }
    }

    var testDescription: String {
        switch self {
        case .hub: "hub"
        case .uplink: "uplink"
        case .lan: "lan"
        case .tcpServer: "tcpServer"
        case .ble: "ble"
        case let .meshtastic(preset): "meshtastic(\(preset))"
        case .rnode: "rnode"
        case .meshCore: "meshCore"
        }
    }
}

/// A Meshtastic modem preset, by its raw `Config.LoRaConfig.ModemPreset` value (the keys of
/// `MeshtasticModemPreset.delayTable`).
enum MeshtasticPreset: Int, Hashable, Sendable, CaseIterable {
    case longFast = 0, longSlow = 1, mediumSlow = 3, mediumFast = 4, shortSlow = 5, shortFast = 6,
         longModerate = 7, shortTurbo = 8
}

/// A message size named by the total `LXMessage.packed.count` it produces.
enum MessageSize: Int, CaseIterable, Sendable, CustomTestStringConvertible {
    /// Content "hi"; the packed size is whatever that gives.
    case tiny = 0
    /// Opportunistic payload 383 = `Packet.encryptedMDU`: the largest single packet any header carries.
    case fitsAnyHeader = 399
    /// Payload 384: one over what every header carries.
    case oneOverAnyHeader = 400
    /// Payload 391 = `LXMessage.encryptedPacketMDU`: the reference implementation's single-packet limit.
    case referenceOnePacket = 407
    case oneOverReference = 408
    /// `Link.mdu`: the most one link packet carries.
    case fillsALinkPacket = 431
    /// The first size that goes as a Resource.
    case oneOverALinkPacket = 432
    case resource = 2000

    /// `.opportunistic` up to `.fitsAnyHeader`, `.direct` above.
    var expectedMethod: LXMFRouter.DeliveryMethod {
        rawValue <= MessageSize.fitsAnyHeader.rawValue ? .opportunistic : .direct
    }

    var testDescription: String {
        switch self {
        case .tiny: "tiny"
        case .fitsAnyHeader: "fitsAnyHeader (399)"
        case .oneOverAnyHeader: "oneOverAnyHeader (400)"
        case .referenceOnePacket: "referenceOnePacket (407)"
        case .oneOverReference: "oneOverReference (408)"
        case .fillsALinkPacket: "fillsALinkPacket (431)"
        case .oneOverALinkPacket: "oneOverALinkPacket (432)"
        case .resource: "resource (2000)"
        }
    }
}

/// Where two clients sit relative to each other.
enum Topology: CaseIterable, Sendable, CustomTestStringConvertible {
    case sharedSegment, throughRelay, lan

    var testDescription: String {
        switch self {
        case .sharedSegment: "sharedSegment"
        case .throughRelay: "throughRelay"
        case .lan: "lan"
        }
    }
}

/// What a host app keeps on disk between launches, as far as announces, paths and messages go.
/// Every field is a `var` so a test can launch with part of it missing.
struct SavedSession {
    /// The path table (`endpoint.learned`).
    var paths: [Data: LearnedDestination]
    /// Every identity heard (`endpoint.knownDestinations`).
    var knownDestinations: [Data: KnownDestination]
    /// Names and stamp costs from delivery announces (`learnedPeers`).
    var contacts: [Data: LXMFNode.LearnedPeer]
    /// Hashes of the messages received.
    var receivedMessages: [Data]
    /// Propagation-node entries already downloaded.
    var downloadedTransientIds: [Data]
    /// Our own ratchet private keys, newest first (empty when ratchets are off).
    var ratchetRing: [Data]
    /// The announce governor's memory (`LXMFNode.State.lastFullAnnounce`, `.lastFullAnnounceContent`).
    var lastFullAnnounce: [InterfaceID: Date] = [:]
    var lastFullAnnounceContent: [InterfaceID: Data] = [:]
}

/// Runs `tap` on every action before `base` reduces it.
private struct Tapped<Base: Reducer>: Reducer {
    let base: Base
    let tap: @Sendable (Base.Action) -> Void
    /// Sees the state after the base has reduced each action.
    var after: @Sendable (Base.State) -> Void = { _ in }

    var body: some Reducer<Base.State, Base.Action> {
        Reduce { _, action in
            tap(action)
            return .none
        }
        base
        Reduce { state, _ in
            after(state)
            return .none
        }
    }
}

private enum AutoDatagram: Sendable {
    case multicast(token: Data)
    case unicast(addr: String, port: UInt16, datagram: Data)
}

/// One node's radio of one kind, as its driver sees it: the sessions the interface started, and
/// what it put on the air.
private final class RadioLink<Event: Sendable>: Sendable {
    /// What a started session reports at once: the radio finished its handshake.
    let online: Event
    /// What the radio reports when the phone loses it (`MessagingWorld.take`).
    let offline: Event
    private let sessions = LockIsolated<[AsyncStream<Event>.Continuation]>([])
    /// While set the node is off this radio: a session it starts stays unconnected.
    let taken = LockIsolated(false)
    /// What the node sent, each frame with the virtual time it went on the air.
    let out = LockIsolated<[(frame: Data, at: Duration)]>([])

    init(online: Event, offline: Event) {
        self.online = online
        self.offline = offline
    }

    func start() -> AsyncStream<Event> {
        let (stream, continuation) = AsyncStream<Event>.makeStream()
        sessions.withValue { $0.append(continuation) }
        if !taken.value { continuation.yield(online) }
        return stream
    }

    func stop() { sessions.value.last?.finish() }

    /// Hands the node's live session `event`. False when no session takes it.
    @discardableResult
    func deliver(_ event: Event) -> Bool {
        guard let session = sessions.value.last, case .enqueued = session.yield(event) else { return false }
        return true
    }

    func record(_ frame: Data, at: Duration) { out.withValue { $0.append((frame, at)) } }
}

/// A call the BLE interface made on its driver.
private enum BLECall: Sendable {
    case readIdentity(BLEPeerHandle)
    case openChannel(BLEPeerHandle)
    case send(BLEChannelID, [Data])
    case close(BLEChannelID)
    case stop
}

/// One node's BLE adapter, as its driver sees it.
private final class BLELink: Sendable {
    /// How every other node's adapter names this one (one handle per node, the same for all).
    let handle: BLEPeerHandle
    /// The 16-byte token the node serves and sends as its handshake.
    let token: Data
    private let sessions = LockIsolated<[AsyncStream<BLEDriverEvent>.Continuation]>([])
    /// A session is running (started and not stopped).
    let live = LockIsolated(false)
    /// Every driver call, with the virtual time it was made.
    let calls = LockIsolated<[(call: BLECall, at: Duration)]>([])

    init(handle: BLEPeerHandle, token: Data) {
        self.handle = handle
        self.token = token
    }

    func start() -> AsyncStream<BLEDriverEvent> {
        let (stream, continuation) = AsyncStream<BLEDriverEvent>.makeStream()
        sessions.withValue { $0.append(continuation) }
        live.setValue(true)
        continuation.yield(.ready)
        return stream
    }

    func stop(at: Duration) {
        live.setValue(false)
        record(.stop, at: at)
        sessions.value.last?.finish()
    }

    @discardableResult
    func deliver(_ event: BLEDriverEvent) -> Bool {
        guard let session = sessions.value.last, case .enqueued = session.yield(event) else { return false }
        return true
    }

    func record(_ call: BLECall, at: Duration) { calls.withValue { $0.append((call, at)) } }
}

/// One node's TCP listener, as its `TCPListener` dependency sees it.
private final class ListenerLink: Sendable {
    private let sessions = LockIsolated<[AsyncStream<TCPListenerEvent>.Continuation]>([])
    /// Listening (started and not stopped).
    let live = LockIsolated(false)
    /// Framed bytes the node wrote to an accepted connection, with the virtual time.
    let sends = LockIsolated<[(conn: TCPConnID, frame: Data, at: Duration)]>([])
    let closes = LockIsolated<[TCPConnID]>([])
    let stops = LockIsolated(0)

    func listen() -> AsyncStream<TCPListenerEvent> {
        let (stream, continuation) = AsyncStream<TCPListenerEvent>.makeStream()
        sessions.withValue { $0.append(continuation) }
        live.setValue(true)
        continuation.yield(.started)
        return stream
    }

    func stop() {
        live.setValue(false)
        stops.withValue { $0 += 1 }
        sessions.value.last?.finish()
    }

    @discardableResult
    func deliver(_ event: TCPListenerEvent) -> Bool {
        guard let session = sessions.value.last, case .enqueued = session.yield(event) else { return false }
        return true
    }
}

/// The radio and BLE settings every node of the world uses.
enum WorldRadio {
    /// RNode LoRa settings: SF 8, 125 kHz, CR 4:5, 3 125 bit/s (`RNodeLoRaParams.bitrate`).
    static let rnodeParams = RNodeLoRaParams(frequencyHz: 869_525_000, bandwidthHz: 125_000, txPowerDBm: 14,
                                             spreadingFactor: 8, codingRate: 5)
    /// MeshCore LoRa settings: SF 7, 250 kHz, CR 4:5, so the fragment delay is its 2.5 s floor and the
    /// rate its 473 bit/s ceiling (`MeshCoreLinkPacing`).
    static let meshCoreParams = MeshCoreLinkParams(spreadingFactor: 7, bandwidthHz: 250_000, codingRate: 5)
    /// The GATT MTU every BLE channel opens with (an iPhone central's usual ATT MTU).
    static let bleMTU = 185
    /// The BLE adapter reports a peer it still sees advertising at most this often
    /// (`FCBDriverAdapter.discoveryCooldown`).
    static let bleDiscoveryCooldown: Duration = .seconds(5)

    /// How long an RNode takes to put `bytes` on the air at `rnodeParams`.
    static func rnodeAirtime(_ bytes: Int) -> Duration {
        .nanoseconds(Int64(bytes) * 8 * 1_000_000_000 / Int64(rnodeParams.bitrate))
    }
}

/// One mock TCP connection of one node.
private final class Socket: Sendable {
    enum Role: Sendable, Equatable {
        /// On the shared segment.
        case segment
        /// A client's connection to the relay.
        case uplink
        /// The relay's connection to the client of that name.
        case downlink(String)
        /// A dialer's connection to the TCP listener of the node of that name (`.tcpServer`).
        case listener(String)
    }

    static let port: UInt16 = 4242
    let role: Role
    let host: String
    /// What the node wrote, each frame with the virtual time (since the world began) it was written.
    let out = LockIsolated<[(frame: Data, at: Duration)]>([])
    /// Whether the connection is down: nothing written to it arrives, nothing reaches it.
    let down = LockIsolated(false)
    /// A `.listener` socket's dials (true) and closes (false), in the order the node made them. The
    /// world answers each dial when it carries it: accepted, or refused.
    let dials = LockIsolated<[Bool]>([])

    /// The medium this connection is part of.
    var medium: Medium {
        switch role {
        case .segment: .hub
        case .uplink, .downlink: .uplink
        case .listener: .tcpServer
        }
    }

    private struct Channel {
        var stream: AsyncStream<TCPEvent>
        var input: AsyncStream<TCPEvent>.Continuation
        var opens = 0
    }
    private let channel: LockIsolated<Channel>

    init(role: Role, host: String) {
        self.role = role
        self.host = host
        let (stream, input) = AsyncStream<TCPEvent>.makeStream()
        channel = LockIsolated(Channel(stream: stream, input: input))
    }

    /// Where the world hands this connection what arrives for it.
    var input: AsyncStream<TCPEvent>.Continuation { channel.value.input }

    /// The node dials. The first dial gets the stream the world has been feeding since launch; a
    /// redial (after a drop) gets a fresh connection, which is up as soon as it opens.
    func open() -> AsyncStream<TCPEvent> {
        if case .listener = role {
            // A dial to a listener is answered by the world (`MessagingWorld.carryDials`): every
            // dial gets a fresh connection, connected only once the listener accepts it.
            return channel.withValue { channel in
                let (stream, input) = AsyncStream<TCPEvent>.makeStream()
                channel.stream = stream
                channel.input = input
                down.setValue(false)
                dials.withValue { $0.append(true) }
                return stream
            }
        }
        return channel.withValue { channel in
            channel.opens += 1
            if channel.opens == 1 { return channel.stream }
            let (stream, input) = AsyncStream<TCPEvent>.makeStream()
            input.yield(.connected)
            channel.stream = stream
            channel.input = input
            down.setValue(false)
            return stream
        }
    }

    /// The node closed the connection (`TCPConnection.close`).
    func close() {
        if case .listener = role { dials.withValue { $0.append(false) } }
    }

    /// `TCPClientInterface.State.connectionKey` of the client that owns this socket.
    var key: String { "\(host):\(Socket.port)" }
    static func uplinkKey(_ relay: String = "relay") -> String { "\(relay):\(port)" }
    static func downlinkKey(_ client: String) -> String { "\(client):\(port)" }
}

/// One node's attachment to the simulated network: what its mock sockets wrote, and where to hand
/// it what the others wrote.
@MainActor
final class NetworkPort {
    let name: String
    let media: Set<Medium>
    /// The relay an `.uplink` connects to.
    let uplinkTo: String
    fileprivate let isRelay: Bool
    fileprivate let wiring: Wiring
    fileprivate var carried: [String: Int] = [:]
    fileprivate var lanCarried = 0
    fileprivate var online = false
    fileprivate var plugged = true
    fileprivate var framesToLose = 0
    /// Until this much virtual time has passed since the world began, the hub ignores what this
    /// node writes to it.
    fileprivate var deafUntil: Duration?
    /// A relay with this set never gets an announce with context PATH_RESPONSE from a client: its
    /// transport drops them (a non-reference hub that ignores quiet announces).
    fileprivate var dropsPathResponseAnnounces = false
    /// A relay with this set never answers a path request: every announce with context
    /// PATH_RESPONSE it writes is lost (a hub that is not a transport node, or one that ignores
    /// requests from its clients).
    fileprivate var answersNoPathRequests = false
    /// While set, nothing this node writes is carried yet (`MessagingWorld.advanceHoldingOutput`).
    fileprivate var outputHeld = false
    /// The next this-many link-packet proofs (`PROOF` packets with no context) this node writes are
    /// lost on the way (`MessagingWorld.loseNextPacketProofs`).
    fileprivate var packetProofsToLose = 0
    /// The node of this name whose TCP listener this node dials (`.tcpServer`); nil: it listens.
    let dialsListener: String?
    /// Media on which nothing leaves this node or reaches it (`MessagingWorld.silence`). Its
    /// interfaces stay up and the node is told nothing.
    fileprivate var silenced: Set<Medium> = []
    /// Media this node was taken off (`MessagingWorld.take`): its interfaces there reported down.
    fileprivate var taken: Set<Medium> = []
    /// What reached this node on each medium, by the name of the node that sent it: frames on TCP,
    /// datagrams on the LAN, packets' fragments on BLE, frames on a radio.
    fileprivate var heard: [Medium: [String: Int]] = [:]
    /// Radio frames already carried, by medium.
    fileprivate var radioCarried: [Medium: Int] = [:]
    /// BLE driver calls already carried.
    fileprivate var bleCarried = 0
    /// TCP-listener sends, closes and stops already carried.
    fileprivate var listenerSendsCarried = 0
    fileprivate var listenerClosesCarried = 0
    fileprivate var listenerStopsCarried = 0
    /// Dials and closes already carried, by `.listener` socket key.
    fileprivate var dialsCarried: [String: Int] = [:]
    /// `changeNetwork`: when (virtual time since the world began) the uplink socket's keepalive
    /// gives up and the node is told it dropped.
    fileprivate var uplinkDiesAt: Duration?

    /// While set, no LAN datagram leaves this node or reaches it (`MessagingWorld.leaveLAN`).
    fileprivate var offLAN: Bool { silenced.contains(.lan) }

    fileprivate init(name: String, media: Set<Medium>, uplinkTo: String, isRelay: Bool, dialsListener: String?,
                     wiring: Wiring) {
        self.name = name
        self.media = media
        self.uplinkTo = uplinkTo
        self.isRelay = isRelay
        self.dialsListener = dialsListener
        self.wiring = wiring
    }

    fileprivate var reachable: Bool { online && plugged }

    /// Whether this node can hear and be heard on `medium` now.
    fileprivate func onAir(_ medium: Medium) -> Bool {
        reachable && media.contains(medium) && !silenced.contains(medium) && !taken.contains(medium)
    }

    /// Whether this node runs a TCP listener.
    fileprivate var listens: Bool { media.contains(.tcpServer) && dialsListener == nil }

    /// Its Meshtastic medium, if it has one.
    fileprivate var meshtasticMedium: Medium? {
        media.first { if case .meshtastic = $0 { true } else { false } }
    }

    fileprivate func noteHeard(on medium: Medium, from sender: String) {
        heard[medium, default: [:]][sender, default: 0] += 1
    }
}

/// The mock sockets of one node. Sendable, so the dependency closures can hold it.
private struct Wiring: Sendable {
    /// By `connectionKey`.
    let sockets: [String: Socket]
    let nic: AutoNIC
    let lanOut = LockIsolated<[AutoDatagram]>([])
    /// The virtual time (since the world began) each datagram in `lanOut` was written, same index.
    let lanOutAt = LockIsolated<[Duration]>([])
    let lanSessions = LockIsolated<[AsyncStream<AutoSocketEvent>.Continuation]>([])
    let clock: TestClock<Duration>
    let epoch: TestClock<Duration>.Instant
    /// Whether the client's sockets redial after a drop.
    let reconnectOnDrop: Bool
    /// Draws made so far by every node of the world, for `randomBytes`.
    let draws: LockIsolated<UInt64>
    /// The node's radios, BLE adapter and TCP listener. Each exists for every node; only the slots
    /// its media give it ever use them.
    let mesh: RadioLink<MeshtasticDriverEvent>
    let core: RadioLink<MeshCoreDriverEvent>
    let rnode: RadioLink<RNodeDriverEvent>
    let ble: BLELink
    let listener: ListenerLink
    /// The node's radio (one per device: the Meshtastic, MeshCore and RNode slots all use it).
    let radioID: UUID
    /// Its Meshtastic node number and MeshCore key prefix.
    let meshNodeNum: UInt32
    let corePrefix: Data
    let corePacketID: UInt16

    var linkLocal: String { nic.linkLocals[0] }

    /// Ids, keys and tokens for the node named `name`, derived from the name so a relaunched node
    /// (same device) keeps them.
    init(name: String, sockets: [String: Socket], nic: AutoNIC, preset: MeshtasticPreset?, clock: TestClock<Duration>,
         epoch: TestClock<Duration>.Instant, reconnectOnDrop: Bool, draws: LockIsolated<UInt64>) {
        self.sockets = sockets
        self.nic = nic
        self.clock = clock
        self.epoch = epoch
        self.reconnectOnDrop = reconnectOnDrop
        self.draws = draws
        let seed = Data(SHA256.hash(data: Data("node:\(name)".utf8)))
        func uuid(_ bytes: Data) -> UUID {
            let b = Array(bytes.prefix(16))
            return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                               b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
        }
        radioID = uuid(seed)
        meshNodeNum = seed.dropFirst(16).prefix(4).reduce(0) { $0 << 8 | UInt32($1) }
        corePrefix = Data(seed.dropFirst(20).prefix(4))
        corePacketID = seed.dropFirst(24).prefix(2).reduce(0) { $0 << 8 | UInt16($1) }
        let bleSeed = Data(SHA256.hash(data: Data("ble:\(name)".utf8)))
        ble = BLELink(handle: BLEPeerHandle(id: uuid(bleSeed)), token: Data(bleSeed.dropFirst(16).prefix(16)))
        listener = ListenerLink()
        mesh = RadioLink(online: .connected(myNodeNum: meshNodeNum, modemPreset: preset?.rawValue),
                         offline: .disconnected(reason: "radio link lost"))
        core = RadioLink(online: .connected(selfPrefix: corePrefix, publicKey: corePrefix + Data(seed.prefix(28)),
                                            params: WorldRadio.meshCoreParams),
                         offline: .disconnected(reason: "radio link lost"))
        rnode = RadioLink(online: .connected(RNodeRadioReport(firmwareMajor: 1, firmwareMinor: 74, platform: 0x80,
                                                              params: WorldRadio.rnodeParams)),
                          offline: .disconnected(reason: "radio link lost"))
    }

    /// One TCP-client slot per socket.
    var tcpClients: IdentifiedArrayOf<TCPEndpoint.State> {
        IdentifiedArray(uniqueElements: sockets.values.sorted { $0.key < $1.key }.map {
            TCPEndpoint.State(host: $0.host, port: Socket.port, reconnectOnDrop: reconnectOnDrop,
                              interfaceID: InterfaceID("tcp:\($0.host)"))
        })
    }

    func apply(_ values: inout DependencyValues) {
        values.tcpConnectionPool = TCPConnectionPool(connection: { key in
            guard let socket = sockets[key] else {
                return TCPConnection(open: { _, _ in AsyncStream { $0.finish() } }, send: { _ in }, close: { })
            }
            return TCPConnection(
                open: { _, _ in socket.open() },
                send: { frame in
                    let at = epoch.duration(to: clock.now)
                    socket.out.withValue { $0.append((frame, at)) }
                },
                close: { socket.close() })
        })
        values.autoInterfaceDriver = AutoInterfaceDriver(
            interfaces: { [nic] },
            run: { _ in
                let session = AsyncStream<AutoSocketEvent>.makeStream()
                lanSessions.withValue { $0.append(session.continuation) }
                return session.stream
            },
            rebind: { _ in }, unbind: { _ in },
            sendMulticast: { _, token, _ in
                let at = epoch.duration(to: clock.now)
                lanOut.withValue {
                    $0.append(.multicast(token: token))
                    lanOutAt.withValue { $0.append(at) }
                }
                return .sent
            },
            sendUnicast: { addr, _, port, datagram in
                let at = epoch.duration(to: clock.now)
                lanOut.withValue {
                    $0.append(.unicast(addr: addr, port: port, datagram: datagram))
                    lanOutAt.withValue { $0.append(at) }
                }
                return .sent
            },
            stop: { lanSessions.value.last?.finish() })
        // Wall time follows the test clock, so timeouts and measured round trips are virtual time.
        let now = DateGenerator {
            let d = epoch.duration(to: clock.now).components
            return MessagingWorld.base.addingTimeInterval(Double(d.seconds) + Double(d.attoseconds) / 1e18)
        }
        let at: @Sendable () -> Duration = { epoch.duration(to: clock.now) }
        // Radios: the real interfaces pace and fragment on the world's clock; the drivers only carry.
        let mesh = mesh, core = core, rnode = rnode, ble = ble, listener = listener
        values.meshtasticDriver = MeshtasticDriver(
            start: { _ in mesh.start() },
            send: { frame in
                mesh.record(frame, at: at())
                return true
            },
            stop: { mesh.stop() })
        values.meshtasticClock = clock
        values.meshtasticDate = now
        let packetID = corePacketID
        values.meshCoreDriver = MeshCoreDriver(
            start: { _ in core.start() },
            send: { datagram in
                core.record(datagram, at: at())
                return true
            },
            removeChannel: { true },
            stop: { core.stop() })
        values.meshCoreClock = clock
        values.meshCoreDate = now
        values.meshCoreRandom = MeshCoreRandom(packetID: { packetID }, bindDelay: { .seconds(3) })
        // An RNode carries whole packets; its firmware holds each for its airtime, so the driver's
        // send returns (and the packet is heard) only once that time has passed.
        values.rnodeDriver = RNodeDriver(
            start: { _ in rnode.start() },
            send: { packet in
                do { try await clock.sleep(for: WorldRadio.rnodeAirtime(packet.count)) } catch { return false }
                rnode.record(packet, at: at())
                return true
            },
            stop: { rnode.stop() })
        values.bleDriver = BLEDriver(
            start: { _ in ble.start() },
            readIdentity: { ble.record(.readIdentity($0), at: at()) },
            openChannel: { ble.record(.openChannel($0), at: at()) },
            openL2CAPChannel: { handle, _ in ble.record(.openChannel(handle), at: at()) },
            send: { channel, fragments in ble.record(.send(channel, fragments), at: at()) },
            closeChannel: { ble.record(.close($0), at: at()) },
            disconnect: { _ in },
            stop: { ble.stop(at: at()) })
        values.bleDate = now
        values.tcpListener = TCPListener(
            listen: { _ in listener.listen() },
            send: { conn, frame in listener.sends.withValue { $0.append((conn, frame, at())) } },
            close: { conn in listener.closes.withValue { $0.append(conn) } },
            stop: { listener.stop() })
        values.continuousClock = clock
        values.date = now
        values.transportDate = now
        values.uuid = .incrementing
        values.withRandomNumberGenerator = WithRandomNumberGenerator(SystemRandomNumberGenerator())
        // The test default is a fixed ramp, which gives every path request the same tag, and a hub
        // drops a request whose (destination, tag) it has already seen: a node's second request
        // for a destination would never be answered.
        // A per-world counter, so runs repeat exactly and no two draws (of any node) are alike.
        let draws = draws
        values.randomBytes = RandomBytesGenerator { count in
            let n = draws.withValue { value -> UInt64 in
                value += 1
                return value
            }
            var bytes = Data()
            var block: UInt32 = 0
            while bytes.count < count {
                var input = withUnsafeBytes(of: n.bigEndian) { Data($0) }
                input.append(contentsOf: withUnsafeBytes(of: block.bigEndian) { Data($0) })
                bytes.append(contentsOf: SHA256.hash(data: input))
                block += 1
            }
            return bytes.prefix(count)
        }
    }
}

@MainActor
final class MessagingWorld {
    nonisolated static let base = Date(timeIntervalSince1970: 1_700_000_000.5)

    let clock = TestClock<Duration>()
    private let epoch: TestClock<Duration>.Instant
    private var ports: [NetworkPort] = []
    private var messengers: [Messenger] = []
    private var propagationHosts: [PropagationHost] = []
    private var relays: [RelayHub] = []
    /// See `floodedAnnounces(of:)`.
    var observer: Messenger?
    private var addressesIssued = 0
    private let draws = LockIsolated<UInt64>(0)
    /// Per client name: packets the relay wrote to that client's connection while it was not
    /// reachable, oldest first.
    private var missedByRelay: [String: [Data]] = [:]
    /// Open TCP connections to listeners: by the listener's name, the dialer's port and socket by
    /// connection id; and each `.listener` socket's current connection.
    private var serverConns: [String: [UInt64: (dialer: NetworkPort, socket: Socket)]] = [:]
    private var socketConns: [ObjectIdentifier: (listener: String, conn: UInt64)] = [:]
    private var connsIssued: UInt64 = 0
    /// Open BLE channels: each end by its id, with the node it belongs to and the other end.
    private var bleChannels: [BLEChannelID: (owner: NetworkPort, twin: BLEChannelID)] = [:]
    private var bleChannelsIssued = 0
    /// When each node's adapter last reported each other node discovered ("seer>seen").
    private var bleLastDiscovered: [String: Duration] = [:]

    init() { epoch = clock.now }

    /// Virtual time since the world began. Zero means no timer of any node has had to fire.
    var elapsed: Duration { epoch.duration(to: clock.now) }

    var now: Date {
        let d = elapsed.components
        return MessagingWorld.base.addingTimeInterval(Double(d.seconds) + Double(d.attoseconds) / 1e18)
    }

    // MARK: Building nodes

    private func newLinkLocal() -> String {
        addressesIssued += 1
        return "fe80::\(addressesIssued)"
    }

    private func makePort(_ name: String, _ media: Set<Medium>, linkLocal: String, uplinkTo: String = "relay",
                          relayClients: [String]? = nil, reconnectOnDrop: Bool = false,
                          dialing listener: String? = nil) -> NetworkPort {
        precondition(media.filter { if case .meshtastic = $0 { true } else { false } }.count <= 1,
                     "a node has one Meshtastic radio")
        precondition(listener == nil || media.contains(.tcpServer), "dialing a listener needs .tcpServer")
        var sockets: [Socket] = []
        if let relayClients {
            sockets = relayClients.map { Socket(role: .downlink($0), host: $0) }
            if media.contains(.uplink) { sockets.append(Socket(role: .uplink, host: uplinkTo)) }
        } else {
            if media.contains(.hub) { sockets.append(Socket(role: .segment, host: name)) }
            if media.contains(.uplink) { sockets.append(Socket(role: .uplink, host: uplinkTo)) }
            if let listener { sockets.append(Socket(role: .listener(listener), host: listener)) }
        }
        var preset: MeshtasticPreset?
        for case let .meshtastic(p) in media { preset = p }
        let wiring = Wiring(name: name, sockets: Dictionary(uniqueKeysWithValues: sockets.map { ($0.key, $0) }),
                            nic: AutoNIC(name: "en0", index: 4, linkLocals: [linkLocal]), preset: preset,
                            clock: clock, epoch: epoch, reconnectOnDrop: reconnectOnDrop,
                            draws: draws)
        let port = NetworkPort(name: name, media: media, uplinkTo: uplinkTo, isRelay: relayClients != nil,
                               dialsListener: listener, wiring: wiring)
        ports.append(port)
        return port
    }

    private func endpoint(_ port: NetworkPort) -> TransportEndpoint.State {
        let wiring = port.wiring
        return TransportEndpoint.State(
            tcpClients: wiring.tcpClients,
            tcpServer: port.listens ? TCPServerEndpoint.State(port: Socket.port) : nil,
            ble: port.media.contains(.ble) ? BLEEndpoint.State(localIdentity: wiring.ble.token, l2capEnabled: false) : nil,
            meshtastic: port.meshtasticMedium.map { _ in
                MeshtasticEndpoint.State(config: MeshtasticDriverConfig(radio: wiring.radioID))
            },
            meshCore: port.media.contains(.meshCore)
                ? MeshCoreEndpoint.State(config: MeshCoreDriverConfig(radio: wiring.radioID,
                                                                      channelSecret: Data(repeating: 0x22, count: 16)))
                : nil,
            rnode: port.media.contains(.rnode)
                ? RNodeEndpoint.State(config: RNodeDriverConfig(radio: wiring.radioID, params: WorldRadio.rnodeParams))
                : nil,
            auto: port.media.contains(.lan) ? AutoEndpoint.State() : nil)
    }

    /// A messaging client, not yet online. `configure` sets what the host would have set before
    /// launch (a display name, a stamp cost). With `ratchets`, the host enables ratchets on the
    /// delivery destination at every launch, as ReTiCAMsgr does. With `reconnectingUplinks`, the
    /// client's sockets redial after a drop (see `dropSocket(of:)`). With `announcesOnReconnect`
    /// (the default), the host announces on every interface that comes up after the first one
    /// registered delivery, as ReTiCAMsgr does (AppFeature `.interfaceConnected`: the first connect
    /// registers delivery, every later one sends `announceDeliveryOnInterface`); false is a silent host.
    ///
    /// `via` names the relay an `.uplink` client connects to. With `quietAnnounces`, the host allows
    /// quiet announces on that uplink at every launch (`.setQuietAnnouncesAllowed`), as ReTiCAMsgr
    /// does for a hub that binds path responses.
    ///
    /// On `.tcpServer` the client listens, unless `dialing` names the node whose listener it dials
    /// (create and launch the listener first).
    func messenger(_ name: String, on media: Set<Medium> = [.hub], via relay: String = "relay",
                   dialing listener: String? = nil,
                   ratchets: Bool = false, reconnectingUplinks: Bool = false, announcesOnReconnect: Bool = true,
                   quietAnnounces: Bool = false,
                   configure: @escaping (inout LXMFNode.State) -> Void = { _ in }) -> Messenger {
        makeMessenger(name, identity: Identity(), media: media, uplinkTo: relay, dialing: listener,
                      linkLocal: newLinkLocal(),
                      ratchets: ratchets, reconnects: reconnectingUplinks,
                      announcesOnReconnect: announcesOnReconnect, quietAnnounces: quietAnnounces,
                      configure: configure)
    }

    private func makeMessenger(_ name: String, identity: Identity, media: Set<Medium>, uplinkTo: String,
                               dialing listener: String?,
                               linkLocal: String, ratchets: Bool, reconnects: Bool, announcesOnReconnect: Bool,
                               quietAnnounces: Bool,
                               configure: @escaping (inout LXMFNode.State) -> Void) -> Messenger {
        let port = makePort(name, media, linkLocal: linkLocal, uplinkTo: uplinkTo, reconnectOnDrop: reconnects,
                            dialing: listener)
        var state = LXMFNode.State(identity: identity, endpoint: endpoint(port))
        configure(&state)
        let journal = Messenger.Journal()
        let wiring = port.wiring
        let store = TestStore(initialState: state) {
            Tapped(base: LXMFNode(), tap: { action in journal.record(action) },
                   after: { state in journal.sampleAttempts(state.router.pendingDeliveries) })
        } withDependencies: {
            wiring.apply(&$0)
        }
        store.exhaustivity = .off
        let messenger = Messenger(name: name, identity: identity, store: store, port: port, journal: journal,
                                  ratchets: ratchets, reconnects: reconnects,
                                  announcesOnReconnect: announcesOnReconnect, quietAnnounces: quietAnnounces,
                                  configure: configure, world: self)
        messengers.append(messenger)
        return messenger
    }

    /// A node that is also an LXMF propagation node, not yet online. Its stamp cost is low so the
    /// real proof-of-work for a propagated copy takes no time worth noticing. With
    /// `reconnectingUplinks`, its sockets redial after a drop (see `dropSocket(of:)`); its host never
    /// sends anything on a reconnect (a standalone node: node mode is enabled once, at launch).
    ///
    /// With `reenablesNodeModeOnReconnect`, the host sends `setNodeMode(true)` on every interface
    /// that comes up after the first enable, as ReTiCAMsgr does for its own node mode.
    func propagationHost(_ name: String, on media: Set<Medium> = [.hub],
                         reconnectingUplinks: Bool = false,
                         reenablesNodeModeOnReconnect: Bool = false) -> PropagationHost {
        let port = makePort(name, media, linkLocal: newLinkLocal(), reconnectOnDrop: reconnectingUplinks)
        let identity = Identity()
        let state = LXMFServiceNode.State(identity: identity, endpoint: endpoint(port), targetStampCost: 1)
        let stored = LockIsolated(0)
        let served = LockIsolated(0)
        let connected = LockIsolated<[InterfaceID]>([])
        let wiring = port.wiring
        let store = TestStore(initialState: state) {
            Tapped(base: LXMFServiceNode()) { action in
                switch action {
                case let .delegate(.messagesStored(entries)): stored.withValue { $0 += entries.count }
                case let .pn(.delegate(.deliverMessages(_, entries))): served.withValue { $0 += entries.count }
                case let .client(.endpoint(.transport(.interfaceConnected(id, _)))): connected.withValue { $0.append(id) }
                default: break
                }
            }
        } withDependencies: {
            wiring.apply(&$0)
        }
        store.exhaustivity = .off
        let host = PropagationHost(name: name, identity: identity, store: store, port: port,
                                   stored: stored, served: served, connected: connected,
                                   reenablesNodeModeOnReconnect: reenablesNodeModeOnReconnect, world: self)
        propagationHosts.append(host)
        return host
    }

    /// The transport node every `.uplink` client connects to, not yet online. Create it AFTER the
    /// clients: it gets one connection per uplink client that exists now (a relaunched client keeps
    /// its connection).
    ///
    /// With `uplinkTo`, the relay is itself connected to that relay as one of its clients (a second
    /// hub interface of the network); create it before that relay too.
    func relay(_ name: String = "relay", uplinkTo upstream: String? = nil) -> RelayHub {
        makeRelay(name, identity: Identity(), uplinkTo: upstream)
    }

    fileprivate func makeRelay(_ name: String, identity: Identity, uplinkTo upstream: String? = nil) -> RelayHub {
        let clients = ports.filter { $0.media.contains(.uplink) && $0.uplinkTo == name }.map(\.name)
        let port = makePort(name, upstream == nil ? [] : [.uplink], linkLocal: newLinkLocal(),
                            uplinkTo: upstream ?? "relay", relayClients: clients)
        let wiring = port.wiring
        let store = TestStore(initialState: endpoint(port)) {
            TransportEndpoint()
        } withDependencies: {
            wiring.apply(&$0)
        }
        store.exhaustivity = .off
        let relay = RelayHub(name: name, identity: identity, store: store, port: port, world: self)
        relays.append(relay)
        return relay
    }

    /// Bring these clients online, then have every client online announce, and give the network
    /// time to carry it, so everyone online has heard everyone else.
    func bringOnline(_ nodes: Messenger...) async {
        for node in nodes { await node.comeOnline() }
        // LAN peers must find each other before an announce can reach anyone.
        if nodes.contains(where: { $0.port.media.contains(.lan) }) { await advance(seconds: 5) }
        await introduce()
        // A radio paces what it sends, so the announces take virtual time to cross.
        let crossing = nodes.map { Self.introductionSeconds($0.port.media) }.max() ?? 0
        if crossing > 0 { await advance(seconds: crossing) }
    }

    /// Seconds a node's launch and introduction announces (four, queued back to back) take to cross
    /// its slowest paced medium: zero on TCP and the LAN.
    static func introductionSeconds(_ media: Set<Medium>) -> Int {
        media.map { medium -> Int in
            switch medium {
            case .hub, .uplink, .lan, .tcpServer: 0
            case .ble: 2
            // One fragment an announce, one fragment per preset delay.
            case let .meshtastic(preset):
                4 * MeshtasticModemPreset.fragmentDelayMilliseconds(preset.rawValue) / 1000 + 2
            // Two fragments an announce, 2.5 s apart.
            case .meshCore: 22
            case .rnode: 4
            }
        }.max() ?? 0
    }

    /// Every client online announces its delivery destination. A relay rebroadcasts after a short
    /// random wait, so time passes when anyone is behind one.
    func introduce() async {
        for node in messengers where node.port.online { await node.announce() }
        if !relays.isEmpty { await advance(seconds: 5) }
    }

    /// Let a minute pass, so nothing announced so far is still being repeated by a relay: what a
    /// node hears after this, it hears because of what the test does next.
    func quiet() async { await advance(seconds: 60, step: 5) }

    /// End `old`'s process and start a new one for the same person on the same device: same
    /// identity, same interfaces, same settings, an empty memory. `saved` is what the host hands
    /// back at launch (nil: nothing, a fresh install with a kept identity). The new client
    /// announces at launch, as every launch does; nobody else announces.
    func relaunch(_ old: Messenger, restoring saved: SavedSession?) async -> Messenger {
        let fresh = await replace(old)
        await fresh.comeOnline(restoring: saved)
        return fresh
    }

    /// `relaunch`, but the host names its propagation node before handing back what it saved.
    func relaunch(_ old: Messenger, restoring saved: SavedSession?,
                  namingNodeFirst node: PropagationHost) async -> Messenger {
        let fresh = await replace(old)
        await fresh.comeOnline(restoring: saved, namingNodeFirst: node)
        return fresh
    }

    private func replace(_ old: Messenger) async -> Messenger {
        await quit(old)
        return makeMessenger(old.name, identity: old.identity, media: old.port.media, uplinkTo: old.port.uplinkTo,
                             dialing: old.port.dialsListener, linkLocal: old.port.wiring.linkLocal, ratchets: old.ratchets,
                             reconnects: old.reconnects, announcesOnReconnect: old.announcesOnReconnect,
                             quietAnnounces: old.quietAnnounces, configure: old.configure)
    }

    /// End a client's process. Nothing is told to anyone.
    func quit(_ node: Messenger) async {
        await node.store.send(.endpoint(.stop))
        await settle()
        node.port.online = false
        ports.removeAll { $0 === node.port }
        messengers.removeAll { $0 === node }
    }

    // MARK: Faults

    /// Cut the node off: nothing it writes arrives, and nothing reaches it. Its sockets stay open,
    /// as a phone out of range of its hub sees it until a timeout.
    func unplug(_ port: NetworkPort) { port.plugged = false }
    func plug(_ port: NetworkPort) { port.plugged = true }

    /// The connection from this client to the relay drops: the client is told, and nothing written
    /// to it or sent to it arrives until it dials again. A client built with `reconnectingUplinks`
    /// redials after 5 s of virtual time and is connected again. The relay's side of the connection is
    /// never told about the drop, so the relay's link and path state survive it (a real server would
    /// tear down the spawned interface).
    func dropSocket(of port: NetworkPort) {
        for socket in port.wiring.sockets.values where socket.role == .uplink {
            socket.down.setValue(true)
            socket.input.yield(.disconnected(reason: "dropped"))
        }
    }

    /// Unplug `port`, let virtual time pass until every link through it has timed out at its peers
    /// (10 s at a time, up to 30 minutes, stopping when `stillLinked()` is false), plug it back.
    /// The node behind `port` announces nothing.
    func killLinks(through port: NetworkPort, stillLinked: () -> Bool) async {
        unplug(port)
        var waited = 0
        while stillLinked(), waited < 1800 {
            await advance(seconds: 10, step: 10)
            waited += 10
        }
        plug(port)
    }

    /// The next `count` frames this node writes to a TCP connection are lost on the way.
    func loseNextFrames(from port: NetworkPort, _ count: Int) { port.framesToLose += count }

    /// The next `count` link-packet proofs this node writes (the proof of one link packet, not a
    /// link-request or Resource proof) are lost on the way; everything else arrives.
    func loseNextPacketProofs(from port: NetworkPort, _ count: Int) { port.packetProofsToLose += count }

    // MARK: Running

    /// Where a frame written to `socket` by `sender` arrives.
    private func destinations(of socket: Socket, from sender: NetworkPort) -> [(port: NetworkPort, socket: Socket)] {
        switch socket.role {
        case .segment:
            return ports.filter { $0 !== sender && $0.onAir(.hub) }
                .compactMap { port in port.wiring.sockets.values.first { $0.role == .segment }.map { (port, $0) } }
        case .uplink:
            return ports.filter { $0.isRelay && $0.name == socket.host && $0.reachable }
                .compactMap { port in port.wiring.sockets[Socket.downlinkKey(sender.name)].map { (port, $0) } }
        case let .downlink(client):
            // The client may itself be a relay (`relay(_:uplinkTo:)`).
            return ports.filter { $0.name == client && $0.reachable && $0.uplinkTo == sender.name
                && !$0.silenced.contains(.uplink) && !$0.taken.contains(.uplink) }
                .compactMap { port in port.wiring.sockets[Socket.uplinkKey(sender.name)].map { (port, $0) } }
                .filter { !$0.socket.down.value }
        case .listener:
            // Carried to the listener by connection (`carry`), not to a socket.
            return []
        }
    }

    /// Whether `frame` holds an announce with context PATH_RESPONSE.
    private static func carriesPathResponseAnnounce(_ frame: Data) -> Bool {
        var deframer = HDLCDeframer()
        return deframer.ingest(frame).contains {
            guard let packet = Packet(raw: $0) else { return false }
            return packet.packetType == .announce && packet.context == .pathResponse
        }
    }

    /// Carry everything written since the last pass. Returns whether anything moved.
    private func carry() async -> Bool {
        var moved = false
        for sender in ports where !sender.outputHeld {
            if carryNetworkChange(of: sender) { moved = true }
            if carryDials(of: sender) { moved = true }
            for socket in sender.wiring.sockets.values.sorted(by: { $0.key < $1.key }) {
                let frames = socket.out.value
                while sender.carried[socket.key, default: 0] < frames.count {
                    let (frame, writtenAt) = frames[sender.carried[socket.key, default: 0]]
                    sender.carried[socket.key, default: 0] += 1
                    moved = true
                    if sender.framesToLose > 0 {
                        sender.framesToLose -= 1
                        continue
                    }
                    guard sender.reachable, !socket.down.value, !sender.silenced.contains(socket.medium),
                          !sender.taken.contains(socket.medium) else { continue }
                    if sender.packetProofsToLose > 0 {
                        var deframer = HDLCDeframer()
                        let isPacketProof = deframer.ingest(frame).contains {
                            guard let packet = Packet(raw: $0) else { return false }
                            return packet.packetType == .proof && packet.context == .none
                        }
                        if isPacketProof {
                            sender.packetProofsToLose -= 1
                            continue
                        }
                    }
                    if case let .listener(name) = socket.role {
                        // To the listener, on this socket's connection, if it has one.
                        guard let current = socketConns[ObjectIdentifier(socket)],
                              let target = ports.first(where: { $0.name == name && $0.listens }),
                              target.onAir(.tcpServer) else { continue }
                        if target.wiring.listener.deliver(.data(TCPConnID(current.conn), frame)) {
                            target.noteHeard(on: .tcpServer, from: sender.name)
                        }
                        await Task.megaYield()
                        continue
                    }
                    if socket.role == .uplink, let deafUntil = sender.deafUntil, writtenAt < deafUntil { continue }
                    if socket.role == .uplink,
                       ports.contains(where: { $0.isRelay && $0.name == socket.host && $0.dropsPathResponseAnnounces }),
                       Self.carriesPathResponseAnnounce(frame) { continue }
                    if sender.isRelay, sender.answersNoPathRequests, Self.carriesPathResponseAnnounce(frame) { continue }
                    // A relay that forgets unused paths (`RelayHub.forgetsUnusedPaths`).
                    var carriedFrame = frame
                    if sender.isRelay, let hub = relays.first(where: { $0.port === sender }) {
                        guard let kept = hub.pathTableFilter(frame, now: now) else { continue }
                        carriedFrame = kept
                    }
                    let receivers = destinations(of: socket, from: sender)
                    if case let .downlink(client) = socket.role, receivers.isEmpty {
                        var deframer = HDLCDeframer()
                        missedByRelay[client, default: []].append(contentsOf: deframer.ingest(carriedFrame))
                    }
                    for (receiver, destination) in receivers {
                        destination.input.yield(.data(carriedFrame))
                        receiver.noteHeard(on: socket.medium, from: sender.name)
                    }
                    await Task.megaYield()
                }
            }
            let datagrams = sender.wiring.lanOut.value
            while sender.lanCarried < datagrams.count {
                let datagram = datagrams[sender.lanCarried]
                sender.lanCarried += 1
                moved = true
                guard sender.reachable, !sender.offLAN else { continue }
                let source = sender.wiring.linkLocal
                for receiver in ports where receiver !== sender && receiver.reachable && !receiver.offLAN
                    && receiver.media.contains(.lan) {
                    let nic = receiver.wiring.nic
                    let event: AutoSocketEvent
                    switch datagram {
                    case let .multicast(token):
                        event = .datagram(nic: nic.name, plane: .multicastDiscovery, source: source,
                                          sourceScope: nic.index, payload: token)
                    case let .unicast(addr, port, payload):
                        guard addr == receiver.wiring.linkLocal else { continue }
                        event = .datagram(nic: nic.name,
                                          plane: port == AutoInterfaceWire.defaultDataPort ? .data : .unicastDiscovery,
                                          source: source, sourceScope: nic.index, payload: payload)
                    }
                    // Counted only when the receiver's session takes it: a stopped AutoInterface's
                    // session is finished, and a datagram yielded to it is dropped, not received.
                    if let session = receiver.wiring.lanSessions.value.last,
                       case .enqueued = session.yield(event) {
                        receiver.noteHeard(on: .lan, from: sender.name)
                    }
                }
                await Task.megaYield()
            }
            if await carryListener(of: sender) { moved = true }
            if await carryRadios(of: sender) { moved = true }
            if await carryBLE(of: sender) { moved = true }
        }
        if carryBLEDiscovery() { moved = true }
        return moved
    }

    /// `changeNetwork`: once the uplink's keepalive has given up, the node is told the socket died.
    private func carryNetworkChange(of sender: NetworkPort) -> Bool {
        guard let dies = sender.uplinkDiesAt, elapsed >= dies else { return false }
        sender.uplinkDiesAt = nil
        sender.silenced.remove(.uplink)
        dropSocket(of: sender)
        return true
    }

    /// Answer each dial a `.listener` socket made, in order, and close the connection it replaces or
    /// ends. A dial is accepted when the listener is listening and both nodes are on the medium; it
    /// is refused otherwise (the client is told at once, as a refused connection is).
    private func carryDials(of sender: NetworkPort) -> Bool {
        var moved = false
        for socket in sender.wiring.sockets.values {
            guard case let .listener(name) = socket.role else { continue }
            let dials = socket.dials.value
            var index = sender.dialsCarried[socket.key, default: 0]
            while index < dials.count {
                let opening = dials[index]
                index += 1
                moved = true
                if let current = socketConns.removeValue(forKey: ObjectIdentifier(socket)) {
                    serverConns[current.listener]?[current.conn] = nil
                    ports.first { $0.name == current.listener && $0.listens }?
                        .wiring.listener.deliver(.closed(TCPConnID(current.conn), reason: nil))
                }
                guard opening else { continue }
                if let target = ports.first(where: { $0.name == name && $0.listens }),
                   target.wiring.listener.live.value, target.onAir(.tcpServer), sender.onAir(.tcpServer) {
                    connsIssued += 1
                    serverConns[name, default: [:]][connsIssued] = (sender, socket)
                    socketConns[ObjectIdentifier(socket)] = (name, connsIssued)
                    target.wiring.listener.deliver(.accepted(TCPConnID(connsIssued)))
                    socket.input.yield(.connected)
                } else {
                    socket.input.yield(.disconnected(reason: "connection refused"))
                }
            }
            sender.dialsCarried[socket.key] = index
        }
        return moved
    }

    /// What a listening node wrote to its accepted connections, and the connections it closed or
    /// lost with a stop.
    private func carryListener(of sender: NetworkPort) async -> Bool {
        guard sender.listens else { return false }
        var moved = false
        let link = sender.wiring.listener
        let sends = link.sends.value
        while sender.listenerSendsCarried < sends.count {
            let (conn, frame, _) = sends[sender.listenerSendsCarried]
            sender.listenerSendsCarried += 1
            moved = true
            guard sender.onAir(.tcpServer), let entry = serverConns[sender.name]?[conn.rawValue],
                  entry.dialer.onAir(.tcpServer) else { continue }
            entry.socket.input.yield(.data(frame))
            entry.dialer.noteHeard(on: .tcpServer, from: sender.name)
            await Task.megaYield()
        }
        let closes = link.closes.value
        while sender.listenerClosesCarried < closes.count {
            let conn = closes[sender.listenerClosesCarried]
            sender.listenerClosesCarried += 1
            moved = true
            guard let entry = serverConns[sender.name]?.removeValue(forKey: conn.rawValue) else { continue }
            socketConns[ObjectIdentifier(entry.socket)] = nil
            entry.socket.input.yield(.disconnected(reason: "closed by the server"))
        }
        let stops = link.stops.value
        if sender.listenerStopsCarried < stops {
            sender.listenerStopsCarried = stops
            moved = true
            // A stopped listener drops every accepted connection: each dialer is told.
            for entry in (serverConns.removeValue(forKey: sender.name) ?? [:]).values {
                socketConns[ObjectIdentifier(entry.socket)] = nil
                entry.socket.input.yield(.disconnected(reason: "listener stopped"))
            }
        }
        return moved
    }

    /// What a node put on each of its radios reaches every other node on that channel (the same
    /// medium, so a Meshtastic preset is a channel of its own) that is on the air.
    private func carryRadios(of sender: NetworkPort) async -> Bool {
        var moved = false
        for medium in sender.media where medium.isRadio {
            let frames: [(frame: Data, at: Duration)] = switch medium {
            case .meshtastic: sender.wiring.mesh.out.value
            case .meshCore: sender.wiring.core.out.value
            default: sender.wiring.rnode.out.value
            }
            var index = sender.radioCarried[medium, default: 0]
            while index < frames.count {
                let frame = frames[index].frame
                index += 1
                moved = true
                guard sender.onAir(medium) else { continue }
                for receiver in ports where receiver !== sender && receiver.onAir(medium) {
                    let delivered = switch medium {
                    case .meshtastic: receiver.wiring.mesh.deliver(.fragment(from: sender.wiring.meshNodeNum, frame))
                    case .meshCore: receiver.wiring.core.deliver(.datagram(frame))
                    default: receiver.wiring.rnode.deliver(.packet(frame, rssi: nil, snr: nil))
                    }
                    if delivered { receiver.noteHeard(on: medium, from: sender.name) }
                }
                await Task.megaYield()
            }
            sender.radioCarried[medium] = index
        }
        return moved
    }

    /// Two nodes' adapters can reach each other: both on the air with BLE running.
    private func bleInRange(_ a: NetworkPort, _ b: NetworkPort) -> Bool {
        a !== b && a.onAir(.ble) && b.onAir(.ble) && a.wiring.ble.live.value && b.wiring.ble.live.value
    }

    private func blePeer(_ handle: BLEPeerHandle) -> NetworkPort? {
        ports.first { $0.media.contains(.ble) && $0.wiring.ble.handle == handle }
    }

    private func newBLEChannel() -> BLEChannelID {
        bleChannelsIssued += 1
        return BLEChannelID(id: UUID(uuidString: String(format: "B1E00000-0000-0000-0000-%012X", bleChannelsIssued))!)
    }

    /// Both ends of a channel close: each node is told.
    private func closeBLEChannel(_ id: BLEChannelID) {
        guard let end = bleChannels.removeValue(forKey: id) else { return }
        if let other = bleChannels.removeValue(forKey: end.twin) {
            other.owner.wiring.ble.deliver(.channelClosed(end.twin, reason: "closed by peer"))
        }
        end.owner.wiring.ble.deliver(.channelClosed(id, reason: nil))
    }

    /// Answer the BLE driver calls a node made, in order, as its adapter would: read the peer's
    /// identity, open a GATT channel (the peer sees an inbound channel and our handshake write), send
    /// fragments, close a channel, stop (every channel of the node closes).
    private func carryBLE(of sender: NetworkPort) async -> Bool {
        guard sender.media.contains(.ble) else { return false }
        var moved = false
        let link = sender.wiring.ble
        let calls = link.calls.value
        while sender.bleCarried < calls.count {
            let call = calls[sender.bleCarried].call
            sender.bleCarried += 1
            moved = true
            switch call {
            case let .readIdentity(handle):
                if let peer = blePeer(handle), bleInRange(sender, peer) {
                    link.deliver(.identityRead(handle, identity: peer.wiring.ble.token, psm: nil))
                } else {
                    link.deliver(.identityFailed(handle, reason: "not connectable"))
                }
            case let .openChannel(handle):
                if let peer = blePeer(handle), bleInRange(sender, peer) {
                    let mine = newBLEChannel(), theirs = newBLEChannel()
                    bleChannels[mine] = (sender, theirs)
                    bleChannels[theirs] = (peer, mine)
                    link.deliver(.channelOpened(mine, handle, direction: .outbound, mtu: WorldRadio.bleMTU))
                    peer.wiring.ble.deliver(.channelOpened(theirs, link.handle, direction: .inbound,
                                                           mtu: WorldRadio.bleMTU))
                    peer.wiring.ble.deliver(.channelData(theirs, link.token))
                } else {
                    link.deliver(.channelFailed(handle, reason: "not connectable"))
                }
            case let .send(channel, fragments):
                guard let end = bleChannels[channel], let other = bleChannels[end.twin],
                      bleInRange(sender, other.owner) else { break }
                for fragment in fragments { other.owner.wiring.ble.deliver(.channelData(end.twin, fragment)) }
                other.owner.noteHeard(on: .ble, from: sender.name)
            case let .close(channel):
                closeBLEChannel(channel)
            case .stop:
                for id in bleChannels.filter({ $0.value.owner === sender }).map(\.key) { closeBLEChannel(id) }
            }
            await Task.megaYield()
        }
        return moved
    }

    /// Each node's adapter reports every node it can reach, at most once per
    /// `WorldRadio.bleDiscoveryCooldown` per peer, as a scan with duplicates allowed does.
    private func carryBLEDiscovery() -> Bool {
        var moved = false
        let nodes = ports.filter { $0.media.contains(.ble) }
        for seer in nodes {
            for seen in nodes where bleInRange(seer, seen) {
                let key = "\(seer.name)>\(seen.name)"
                if let last = bleLastDiscovered[key], elapsed - last < WorldRadio.bleDiscoveryCooldown { continue }
                bleLastDiscovered[key] = elapsed
                if seer.wiring.ble.deliver(.peerDiscovered(seen.wiring.ble.handle)) { moved = true }
            }
        }
        return moved
    }

    /// Returns whether a host announced because an interface of its came up.
    @discardableResult
    private func drain() async -> Bool {
        var announced = false
        for node in messengers {
            await node.store.skipReceivedActions(strict: false)
            // ReTiCAMsgr's outbound hold: on while no interface is connected, off when one is
            // (AppFeature `applyOutboundHold`), in the order the interfaces went and came.
            if node.holdsOutboundWhileDisconnected {
                for (id, up) in node.takeInterfaceChanges() {
                    let wasEmpty = node.upInterfaces.isEmpty
                    if up { node.upInterfaces.insert(id) } else { node.upInterfaces.remove(id) }
                    if node.upInterfaces.isEmpty != wasEmpty {
                        await node.store.send(.holdOutbound(node.upInterfaces.isEmpty))
                        await node.store.skipReceivedActions(strict: false)
                    }
                }
            }
            // The host's reaction to an interface coming up (AppFeature `.interfaceConnected`). The
            // first connect, before delivery is registered, registers instead (`comeOnline`).
            let connected = node.takeConnectedInterfaces()
            guard node.announcesOnReconnect, node.port.online,
                  node.store.state.deliveryDestinationHash != nil else { continue }
            for id in connected {
                await node.store.send(.announceDeliveryOnInterface(id))
                announced = true
            }
        }
        for host in propagationHosts {
            await host.store.skipReceivedActions(strict: false)
            // The app's reaction to an interface coming up while its node mode is on.
            let connected = host.connected.withValue { ids in
                defer { ids = [] }
                return ids
            }
            guard host.reenablesNodeModeOnReconnect, host.port.online,
                  host.store.state.nodeModeEnabled, !connected.isEmpty else { continue }
            await host.store.send(.setNodeMode(true))
            announced = true
        }
        for relay in relays { await relay.store.skipReceivedActions(strict: false) }
        return announced
    }

    /// Run the network until nothing has moved for a while. Virtual time does not pass. Work a node
    /// does off the main actor (a stamp search) may still be going: wait for its result with
    /// `run(until:)`.
    ///
    /// With `stopWhen`, stops as soon as it holds after a pass of carrying, instead of running to
    /// quiet: the way to act in the middle of an exchange that would otherwise finish in one go.
    func settle(stopWhen: (() -> Bool)? = nil) async {
        var idle = 0
        while idle < 4 {
            await Task.megaYield()
            var moved = await carry()
            if await drain() { moved = true }
            if let stopWhen, stopWhen() { return }
            if moved {
                idle = 0
            } else {
                idle += 1
                try? await Task.sleep(for: .microseconds(300))
            }
        }
    }

    /// Run the network, without virtual time passing, until `done` holds. False when it never did
    /// within `timeout` of real time.
    @discardableResult
    func run(until done: () -> Bool, timeout: Duration = .seconds(20), promptly: Bool = false) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while true {
            if promptly {
                await withoutActuallyEscaping(done) { await settle(stopWhen: $0) }
            } else {
                await settle()
            }
            if done() { return true }
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    /// Let virtual time pass, `step` seconds at a time, running the network after each step.
    /// Timers still fire in order inside a step; only the carrying of what they send waits for its
    /// end. Use a larger step for a long wait in which nothing has to arrive promptly (waiting out
    /// the retries to an unreachable peer): each step costs real time, and under a loaded test run
    /// hundreds of them add up.
    ///
    /// `LXMFNode.AnnounceProbe`: a client asks the relay for a path to itself (75 s after a delivery
    /// announce on a hub uplink, then at its backoff, then every 30 minutes) and waits
    /// `LXMFNode.announceEchoWindow` (15 s) for the answer. The relay answers at once, but the answer
    /// is carried only at the END of a step, so a step longer than the window taken across a probe
    /// would let the window run out first and make the client repair. A step therefore never
    /// crosses a client's or a propagation node's pending probe: it ends where the earliest one is
    /// due (`AnnounceProbe.dueAt`, `LXMFServiceNode.NodeProbe.dueAt`),
    /// the network is run, and while any probe awaits its answer the world steps 1 s at a time (the
    /// relay may answer after a short delay of its own). Coarse steps are safe.
    func advance(seconds: Int, step: Int = 1) async {
        var left = seconds
        while left > 0 {
            var now = min(step, left)
            if let due = secondsToNextProbe(), due < now { now = due }
            await clock.advance(by: .seconds(now))
            await settle()
            left -= now
        }
    }

    /// Whole seconds (at least 1) until the earliest probe of a client online is due, 1 while a
    /// probe awaits its answer, nil when no probe is pending.
    private func secondsToNextProbe() -> Int? {
        let current = now
        let probes = messengers.filter { $0.port.online }.flatMap { Array($0.store.state.announceProbes.values) }
        if probes.contains(where: { $0.phase == .awaitingEcho }) { return 1 }
        // A propagation node's probe of its own destination (`LXMFServiceNode.NodeProbe`) the same way.
        let nodeProbes = propagationHosts.filter { $0.port.online }.flatMap { Array($0.store.state.nodeProbes.values) }
        if nodeProbes.contains(where: { $0.phase == .awaitingEcho }) { return 1 }
        let dues = probes.compactMap { $0.phase == .waiting ? $0.dueAt : nil }
            + nodeProbes.compactMap { $0.phase == .waiting ? $0.dueAt : nil }
        guard let due = dues.filter({ $0 > current }).min() else { return nil }
        return max(1, Int(due.timeIntervalSince(current).rounded(.up)))
    }

    /// Let up to `seconds` of virtual time pass, stopping as soon as `done` holds. At each second
    /// the nodes get a moment of real time to finish work they do off the main actor.
    ///
    /// With `promptly`, `done` is also checked between passes of carrying frames, so it can be
    /// caught part-way through an exchange that finishes within one second of virtual time.
    @discardableResult
    func advance(upTo seconds: Int, promptly: Bool = false, until done: () -> Bool) async -> Bool {
        if await run(until: done, timeout: .milliseconds(50), promptly: promptly) { return true }
        for _ in 0..<seconds {
            await clock.advance(by: .seconds(1))
            if await run(until: done, timeout: .milliseconds(50), promptly: promptly) { return true }
        }
        return false
    }

    /// Run `start`, then let `seconds` of virtual time pass (1 s steps), and through both carry
    /// nothing the node behind `port` writes; at the end it all arrives, in the order it was
    /// written. What every other node writes, to `port`'s node too, arrives as usual. A slow path
    /// out of that node: a node that answers late. Keep it under the link request timeout
    /// (`LinkSession`: 11.25 s + 6 · rtt), or the request being answered times out first.
    func advanceHoldingOutput(of port: NetworkPort, seconds: Int, after start: () async -> Void = {}) async {
        port.outputHeld = true
        await start()
        await advance(seconds: seconds, step: 1)
        port.outputHeld = false
        await settle()
    }

    /// Link keepalives (`PacketContext.keepalive`) the node behind `port` wrote to any of its TCP
    /// connections at or after `since` (virtual time since the world began), lost frames included.
    func keepalivesWritten(by port: NetworkPort, since: Duration) -> Int {
        packetsWritten(by: port, context: .keepalive, since: since)
    }

    /// Packets with `context` the node behind `port` wrote to any of its TCP connections at or after
    /// `since` (default: ever), lost frames included. Link requests are `.request`.
    func packetsWritten(by port: NetworkPort, context: PacketContext, since: Duration = .zero) -> Int {
        var count = 0
        for socket in port.wiring.sockets.values {
            for (frame, at) in socket.out.value where at >= since {
                var deframer = HDLCDeframer()
                for raw in deframer.ingest(frame) {
                    if let packet = Packet(raw: raw), packet.context == context { count += 1 }
                }
            }
        }
        return count
    }

    /// Stop every node.
    func shutDown() async {
        for node in messengers where node.port.online { await node.store.send(.endpoint(.stop)) }
        for host in propagationHosts where host.port.online { await host.store.send(.client(.endpoint(.stop))) }
        for relay in relays where relay.port.online { await relay.store.send(.stop) }
        await settle()
    }

    /// What the host app does on a push wake, before its hub socket is up: ratchets, interfaces,
    /// what was saved, the delivery destination. Nothing is connected.
    fileprivate func startWithoutSocket(_ node: Messenger, restoring saved: SavedSession?) async {
        if node.ratchets {
            await node.store.send(.endpoint(.enableRatchets(destinationHash: node.address, ring: saved?.ratchetRing ?? [])))
        }
        await node.store.send(.endpoint(.start))
        if let saved {
            await node.store.send(.endpoint(.transport(.rehydrateKnownDestinations(saved.knownDestinations))))
            await node.store.send(.router(.rehydrateDedup(seenHashes: saved.receivedMessages,
                                                          downloadedTransientIds: saved.downloadedTransientIds)))
            await node.store.send(.rehydrateLearnedPeers(saved.contacts))
            await node.store.send(.endpoint(.transport(.rehydrateLearnedDestinations(saved.paths))))
        }
        await node.prepareGovernor(restoring: saved)
        await node.store.send(.registerDelivery)
        await settle()
    }

    fileprivate func packetsMissed(by client: String) -> [Data] { missedByRelay[client] ?? [] }

    fileprivate func connect(_ port: NetworkPort) {
        port.online = true
        // A dial to a listener is answered when the world carries it (`carryDials`).
        for socket in port.wiring.sockets.values {
            if case .listener = socket.role { continue }
            socket.input.yield(.connected)
        }
    }
}

private extension MessagingEvent {
    init?(_ delegate: LXMFNode.Action.Delegate) {
        switch delegate {
        case let .messageReceived(message, validated, method):
            self = .received(Received(content: String(decoding: message.content, as: UTF8.self),
                                      from: message.sourceHash, validated: validated, method: method))
        case let .deliveryConfirmed(hash): self = .confirmed(hash)
        case let .propagationAccepted(hash): self = .acceptedByPropagationNode(hash)
        case let .deliveryFailed(hash): self = .failed(hash)
        case let .deliveryRejected(hash): self = .rejected(hash)
        case let .deliveryCancelled(hash): self = .cancelled(hash)
        default: return nil
        }
    }
}

// MARK: - Nodes

/// A messaging client, driven the way the host app drives it.
@MainActor
final class Messenger {
    /// What the host app was told, and what it would have written to disk as it went.
    fileprivate final class Journal: Sendable {
        let events = LockIsolated<[MessagingEvent]>([])
        let receivedHashes = LockIsolated<[Data]>([])
        let lookedFor = LockIsolated<[Data]>([])
        let ratchetRing = LockIsolated<[Data]>([])
        /// Interfaces that came up since the world last looked.
        let connected = LockIsolated<[InterfaceID]>([])
        /// Interfaces that came up (true) or went (false) since the world last looked, in order.
        let interfaceChanges = LockIsolated<[(InterfaceID, Bool)]>([])
        /// Distinct announces (by random hash) with context NONE that reached this client, by
        /// destination: what the network flooded.
        let floodedHeard = LockIsolated<[Data: Set<Data>]>([:])
        /// Every `propagationTransferStateChanged` the app was told, in order.
        let syncReports = LockIsolated<[LXMFRouter.TransferReport]>([])
        /// Every DATA or LINKREQUEST packet that reached this client's Transport, with its
        /// destination and the interface it came in on, in order (`Messenger.arrivalMedia`).
        let arrivals = LockIsolated<[(destination: Data, interface: InterfaceID)]>([])
        /// The highest attempt count the router held for each message's delivery copy, by message
        /// hash, sampled after every action the node reduces (`Messenger.attemptsCounted(for:)`).
        let mostAttempts = LockIsolated<[Data: Int]>([:])
        /// Every interface that came up, and went down, with how many times.
        let ups = LockIsolated<[InterfaceID: Int]>([:])
        let downs = LockIsolated<[InterfaceID: Int]>([:])

        func sampleAttempts(_ pending: [LXMFRouter.DeliveryKey: LXMFRouter.PendingDelivery]) {
            var seen: [Data: Int] = [:]
            for (key, delivery) in pending where key.leg == .delivery { seen[key.messageHash] = delivery.attempts }
            guard !seen.isEmpty else { return }
            let now = seen
            mostAttempts.withValue { most in
                for (hash, attempts) in now { most[hash] = max(most[hash] ?? 0, attempts) }
            }
        }

        func record(_ action: LXMFNode.Action) {
            switch action {
            case let .endpoint(.transport(.received(id, raw))):
                if let packet = Packet(raw: raw), packet.packetType == .data || packet.packetType == .linkRequest {
                    let destination = packet.destinationHash
                    arrivals.withValue { $0.append((destination, id)) }
                }
                guard let packet = Packet(raw: raw), packet.packetType == .announce,
                      packet.context != .pathResponse, packet.payload.count >= 84 else { break }
                // Announce payload: public key (64), name hash (10), random hash (10), ...
                let randomHash = Data(packet.payload.dropFirst(74).prefix(10))
                let destination = packet.destinationHash
                floodedHeard.withValue { $0[destination, default: []].insert(randomHash) }
            case let .delegate(delegate):
                if case let .propagationTransferStateChanged(state, lastResult) = delegate {
                    syncReports.withValue { $0.append(.init(state: state, lastResult: lastResult)) }
                }
                if case let .messageReceived(message, _, _) = delegate {
                    receivedHashes.withValue { $0.append(message.hash) }
                }
                if case let .deliveryPreparing(hash, .waitingForPeer) = delegate {
                    lookedFor.withValue { $0.append(hash) }
                }
                if let event = MessagingEvent(delegate) { events.withValue { $0.append(event) } }
            case let .endpoint(.transport(.interfaceConnected(id, _))):
                connected.withValue { $0.append(id) }
                interfaceChanges.withValue { $0.append((id, true)) }
                ups.withValue { $0[id, default: 0] += 1 }
            case let .endpoint(.transport(.interfaceDisconnected(id))):
                interfaceChanges.withValue { $0.append((id, false)) }
                downs.withValue { $0[id, default: 0] += 1 }
            case let .endpoint(.delegate(.ratchetsChanged(_, ring))):
                ratchetRing.setValue(ring)
            default:
                break
            }
        }
    }

    let name: String
    let identity: Identity
    let store: TestStoreOf<LXMFNode>
    let port: NetworkPort
    fileprivate let ratchets: Bool
    fileprivate let reconnects: Bool
    fileprivate let announcesOnReconnect: Bool
    fileprivate let quietAnnounces: Bool
    fileprivate let configure: (inout LXMFNode.State) -> Void
    private let journal: Journal
    private unowned let world: MessagingWorld

    fileprivate init(name: String, identity: Identity, store: TestStoreOf<LXMFNode>, port: NetworkPort,
                     journal: Journal, ratchets: Bool, reconnects: Bool, announcesOnReconnect: Bool,
                     quietAnnounces: Bool,
                     configure: @escaping (inout LXMFNode.State) -> Void, world: MessagingWorld) {
        self.reconnects = reconnects
        self.announcesOnReconnect = announcesOnReconnect
        self.quietAnnounces = quietAnnounces
        self.name = name
        self.identity = identity
        self.store = store
        self.port = port
        self.journal = journal
        self.ratchets = ratchets
        self.configure = configure
        self.world = world
    }

    /// This client's `lxmf.delivery` address.
    var address: Data { LXMessage.deliveryHash(identityHash: identity.hash) }

    /// With this set, the host holds outbound while no interface is connected and releases when
    /// one connects, as ReTiCAMsgr does (`holdOutbound`).
    var holdsOutboundWhileDisconnected = false
    fileprivate var upInterfaces: Set<InterfaceID> = []

    /// The most attempts the router counted for `message`'s delivery copy (to the recipient, not the
    /// propagated copy) while it was pending, sampled after every action the node reduced, so an
    /// attempt that is counted and confirmed inside one drain is seen. 0 when it was never pending.
    func attemptsCounted(for message: Data) -> Int { journal.mostAttempts.value[message] ?? 0 }
    /// How many DATA or LINKREQUEST packets have reached this client so far: a mark for
    /// `arrivalMedia(since:)`.
    var arrivalMark: Int { journal.arrivals.value.count }

    /// The media on which DATA or LINKREQUEST packets addressed to this client's delivery destination
    /// reached it after `mark` (a single-packet message is DATA, a link opens with a LINKREQUEST):
    /// the media a message to it travelled by.
    func arrivalMedia(since mark: Int) -> Set<Medium> {
        let arrivals = journal.arrivals.value.dropFirst(mark)
        return Set(arrivals.filter { $0.destination == address }.compactMap { medium(of: $0.interface) })
    }

    /// The medium of one of this client's interfaces, nil for one that is none of its media.
    func medium(of id: InterfaceID) -> Medium? {
        let raw = id.rawValue
        if raw.hasPrefix("auto:") { return .lan }
        if raw.hasPrefix("tcpserver:") { return port.listens ? .tcpServer : nil }
        if raw.hasPrefix("ble:") { return port.media.contains(.ble) ? .ble : nil }
        if raw.hasPrefix("meshtastic:") { return port.meshtasticMedium }
        if raw.hasPrefix("meshcore:") { return port.media.contains(.meshCore) ? .meshCore : nil }
        if raw.hasPrefix("rnode:") { return port.media.contains(.rnode) ? .rnode : nil }
        if port.media.contains(.uplink), id == relaySlotID { return .uplink }
        if port.media.contains(.hub), raw == "tcp:\(name)" { return .hub }
        if let listener = port.dialsListener, raw == "tcp:\(listener)" { return .tcpServer }
        return nil
    }

    /// How many times the interface `id` came up, and went down, at this client so far.
    func timesConnected(_ id: InterfaceID) -> Int { journal.ups.value[id] ?? 0 }
    func timesDisconnected(_ id: InterfaceID) -> Int { journal.downs.value[id] ?? 0 }

    fileprivate func takeInterfaceChanges() -> [(InterfaceID, Bool)] {
        journal.interfaceChanges.withValue { changes in
            defer { changes = [] }
            return changes
        }
    }

    fileprivate func takeConnectedInterfaces() -> [InterfaceID] {
        journal.connected.withValue { ids in
            defer { ids = [] }
            return ids
        }
    }

    // MARK: What the app was told

    /// Everything the host app has been told about messages, in order.
    var events: [MessagingEvent] { journal.events.value }

    /// Messages delivered to the app, in order.
    var inbox: [Received] {
        events.compactMap { if case let .received(r) = $0 { r } else { nil } }
    }

    /// The terminal outcomes reported for one outbound message, in order.
    func outcomes(of hash: Data) -> [MessagingEvent] { events.filter { $0.outboundHash == hash } }

    /// Whether the app was told this send is waiting to find its recipient ("Looking for them").
    func hadToLookForRecipient(of hash: Data) -> Bool { journal.lookedFor.value.contains(hash) }

    /// Every propagation sync state change the app was told, in order.
    var syncReports: [LXMFRouter.TransferReport] { journal.syncReports.value }

    /// Links this client holds to `destination` that are not closed (pending, handshake or active).
    func openLinks(to destination: Data) -> Int {
        store.state.endpoint.linkPlane.links.filter { $0.destinationHash == destination && $0.status != .closed }.count
    }

    // MARK: What the app can read

    /// The name `other` announces, as this client's contact list would show it. Nil when no
    /// delivery announce of theirs has been heard (or restored).
    func nameKnown(for other: Messenger) -> String? { store.state.learnedPeers[other.address]?.displayName }

    /// Whether this client has heard (or been handed back) an announce of `other` at all.
    func hasHeardOf(_ other: Messenger) -> Bool { store.state.learnedPeers[other.address] != nil }

    /// Whether this client holds a route to `other`.
    func hasPath(to other: Messenger) -> Bool { store.state.endpoint.learned[other.address] != nil }

    /// The transport node the route to `other` goes through, or nil for a direct neighbour (or no route).
    func nextHop(to other: Messenger) -> Data? {
        guard let hop = store.state.endpoint.learned[other.address]?.nextHop, hop != other.address else { return nil }
        return hop
    }

    /// Whether the router holds an established (active) link to `destination`.
    func hasActiveLink(to destination: Data) -> Bool {
        if case .active = store.state.router.directLinks[destination] { return true }
        return false
    }

    /// Whether a Resource is being sent to `destination` over its active link.
    func isTransferring(to destination: Data) -> Bool {
        guard case let .active(linkID) = store.state.router.directLinks[destination] else { return false }
        return store.state.router.linkResourceInFlight[linkID] != nil
    }

    /// Whether the router holds an active or establishing link to `destination`.
    func isLinked(to destination: Data) -> Bool {
        switch store.state.router.directLinks[destination] {
        case .establishing, .active: true
        case .awaitingPath, nil: false
        }
    }

    /// When this client last heard `other` announce, as the contact list shows it.
    func lastHeard(_ other: Messenger) -> Date? { store.state.learnedPeers[other.address]?.learnedAt }

    /// What the host has on disk right now.
    func saved() -> SavedSession {
        SavedSession(paths: store.state.endpoint.learned.flatDictionary,
                     knownDestinations: store.state.endpoint.knownDestinations.flatDictionary,
                     contacts: store.state.learnedPeers.flatDictionary,
                     receivedMessages: journal.receivedHashes.value,
                     downloadedTransientIds: Array(store.state.router.downloadedTransientIds),
                     ratchetRing: journal.ratchetRing.value,
                     lastFullAnnounce: store.state.lastFullAnnounce,
                     lastFullAnnounceContent: store.state.lastFullAnnounceContent)
    }

    /// What the host does at every launch before anything announces: allow quiet announces on the
    /// uplink when built with `quietAnnounces`, and hand back the governor's memory.
    fileprivate func prepareGovernor(restoring saved: SavedSession?) async {
        if quietAnnounces { await store.send(.setQuietAnnouncesAllowed(relaySlotID, true)) }
        if let saved {
            await store.send(.rehydrateLastFullAnnounces(at: saved.lastFullAnnounce,
                                                         content: saved.lastFullAnnounceContent))
        }
    }

    // MARK: What the app does

    /// Launch, in the order ReTiCAMsgr does it: ratchets, interfaces, what was saved, then (once
    /// connected) the delivery destination, which announces.
    func comeOnline(restoring saved: SavedSession? = nil) async {
        if ratchets {
            await store.send(.endpoint(.enableRatchets(destinationHash: address, ring: saved?.ratchetRing ?? [])))
        }
        await store.send(.endpoint(.start))
        if let saved {
            await store.send(.endpoint(.transport(.rehydrateKnownDestinations(saved.knownDestinations))))
            await store.send(.router(.rehydrateDedup(seenHashes: saved.receivedMessages,
                                                     downloadedTransientIds: saved.downloadedTransientIds)))
            await store.send(.rehydrateLearnedPeers(saved.contacts))
            await store.send(.endpoint(.transport(.rehydrateLearnedDestinations(saved.paths))))
        }
        await prepareGovernor(restoring: saved)
        world.connect(port)
        await world.settle()
        await store.send(.registerDelivery)
        await world.settle()
    }

    /// `comeOnline`, but the host names its propagation node BEFORE handing back what it saved
    /// (the order ReTiCAMsgr had on 2026-11-11, fix 4d1d775), and asks it for waiting mail at once:
    /// the node is parked for a route before the saved paths are loaded.
    func comeOnline(restoring saved: SavedSession?, namingNodeFirst node: PropagationHost) async {
        if ratchets {
            await store.send(.endpoint(.enableRatchets(destinationHash: address, ring: saved?.ratchetRing ?? [])))
        }
        await store.send(.endpoint(.start))
        await store.send(.setPropagationNode(destinationHash: node.address))
        await store.send(.syncFromPropagationNode)
        if let saved {
            await store.send(.endpoint(.transport(.rehydrateKnownDestinations(saved.knownDestinations))))
            await store.send(.router(.rehydrateDedup(seenHashes: saved.receivedMessages,
                                                     downloadedTransientIds: saved.downloadedTransientIds)))
            await store.send(.rehydrateLearnedPeers(saved.contacts))
            await store.send(.endpoint(.transport(.rehydrateLearnedDestinations(saved.paths))))
        }
        await prepareGovernor(restoring: saved)
        world.connect(port)
        await world.settle()
        await store.send(.registerDelivery)
        await world.settle()
    }

    func announce() async {
        await store.send(.announceDelivery)
        await world.settle()
    }

    /// Change the display name and announce it.
    func rename(to name: String) async {
        await store.send(.setDisplayName(name, stampCost: store.state.deliveryStampCost))
        await announce()
    }

    /// Ask the network for a route to `other`.
    func lookUp(_ other: Messenger) async {
        await store.send(.endpoint(.requestPath(destinationHash: other.address)))
        await world.settle()
    }

    /// Send a text message as the app does. Returns its hash, which the outcomes name.
    @discardableResult
    func send(_ text: String, to recipient: Messenger, fallbackToPropagation: Bool = false) async -> Data {
        let message = LXMessage.create(source: identity, destinationHash: recipient.address,
                                       timestamp: world.now.timeIntervalSince1970,
                                       title: Data(), content: Data(text.utf8))
        await store.send(.sendMessage(message: message, fallbackToPropagation: fallbackToPropagation))
        await world.settle()
        return message.hash
    }

    func usePropagationNode(_ host: PropagationHost) async {
        await store.send(.setPropagationNode(destinationHash: host.address))
        await world.settle()
    }

    /// Ask the propagation node for waiting messages.
    func sync() async {
        await store.send(.syncFromPropagationNode)
        await world.settle()
    }
}

extension Messenger {
    /// Text whose message from this client to `recipient` packs to exactly `size.rawValue` bytes
    /// (`.tiny`: "hi"). Packs a probe and adjusts the character count by the difference, until the
    /// packed size is exact (the content's length prefix can change width on the way).
    func text(_ size: MessageSize, to recipient: Messenger) -> String {
        if size == .tiny { return "hi" }
        func packedCount(_ length: Int) -> Int {
            LXMessage.create(source: identity, destinationHash: recipient.address,
                             timestamp: world.now.timeIntervalSince1970, title: Data(),
                             content: Data(String(repeating: "x", count: length).utf8)).packed.count
        }
        var length = 300
        for _ in 0..<4 {
            let count = packedCount(length)
            if count == size.rawValue { break }
            length += size.rawValue - count
        }
        precondition(packedCount(length) == size.rawValue, "no text packs to \(size.rawValue) bytes")
        return String(repeating: "x", count: length)
    }
}

extension Messenger {
    /// Announce `count` times, `Transport.ratchetInterval` + 60 s apart, so the ring gains `count`
    /// new ratchets. Nobody unplugged hears them.
    /// The first 240 s after each announce go in 5 s steps, so the announce probe that follows it is
    /// answered (see the hazard on `MessagingWorld.advance(seconds:step:)`).
    func rotateRatchets(_ count: Int) async {
        for _ in 0..<count {
            await world.advance(seconds: 240, step: 5)
            await world.advance(seconds: Int(Transport.ratchetInterval) + 60 - 240, step: 600)
            await announce()
        }
    }

    /// How many ratchets this client keeps (what its last ratchets-changed notice carried).
    var ratchetRingCount: Int { journal.ratchetRing.value.count }

    /// Distinct flooded (context NONE) announces of `other`'s delivery destination this client heard.
    func floodedAnnouncesHeard(of other: Messenger) -> Int { journal.floodedHeard.value[other.address]?.count ?? 0 }

    /// The ratchet public key this client holds for `other` (from `other`'s announces).
    func ratchetKnown(for other: Messenger) -> Data? { store.state.endpoint.knownDestinations[other.address]?.ratchet }

    /// The ratchet public key this client's announces carry now (its newest ratchet).
    var newestRatchet: Data? {
        store.state.endpoint.transport.ownRatchets[address]?.ring.first.flatMap { Identity.ratchetPublicKey(privateKey: $0) }
    }

    /// The host's TCP slot redials: the connection drops, and (with `reconnectingUplinks`) the client
    /// is connected again 5 s later and, as a host that announces on reconnect, announces there.
    func dropAndRedial() async {
        world.dropSocket(of: port)
        await world.advance(seconds: 5)
    }
}

extension MessagingWorld {
    /// Our delivery announces `client` wrote to its relay connection, with context NONE (full) or
    /// PATH_RESPONSE (quiet), in the order written.
    func announcesSent(by client: Messenger) -> (full: Int, quiet: Int) {
        guard let socket = client.port.wiring.sockets[Socket.uplinkKey(client.port.uplinkTo)] else { return (0, 0) }
        var full = 0, quiet = 0
        for (frame, _) in socket.out.value {
            var deframer = HDLCDeframer()
            for raw in deframer.ingest(frame) {
                guard let packet = Packet(raw: raw), packet.packetType == .announce,
                      packet.destinationHash == client.address else { continue }
                if packet.context == .pathResponse { quiet += 1 } else { full += 1 }
            }
        }
        return (full, quiet)
    }

    /// The client that stands for the rest of the network: it sits on another hub interface, and
    /// hears of a node only what the network floods. Set by the scenario that builds it.
    func floodedAnnounces(of node: Messenger) -> Int { observer?.floodedAnnouncesHeard(of: node) ?? 0 }

    /// The path the relay `node` connects to holds for it: the relay's interface (one slot per
    /// client in this world, kept across the client's reconnects) and the emission second of the
    /// announce it learned it from. Nil when it holds none.
    func hubPath(for node: Messenger) -> (interface: InterfaceID, emitted: UInt64)? {
        guard let relay = relays.first(where: { $0.name == node.port.uplinkTo }),
              let path = relay.store.state.learned[node.address] else { return nil }
        return (path.interfaceID, path.announceEmitted)
    }

    func hubPathInterface(for node: Messenger) -> InterfaceID? { hubPath(for: node)?.interface }

    /// Whether the relay `node` connects to holds a path to it that it has not forgotten
    /// (`RelayHub.forgetsUnusedPaths`).
    func hubKnows(_ node: Messenger) -> Bool {
        relays.first(where: { $0.name == node.port.uplinkTo })?.knowsPath(to: node.address, now: now) ?? false
    }

    /// Whether the relay named `relay` holds a path to `destination`.
    func hubHoldsPath(to destination: Data, relay name: String = "relay") -> Bool {
        relays.first(where: { $0.name == name })?.store.state.learned[destination] != nil
    }

    /// Full announces (context NONE, not path responses) of `destination` that the node behind
    /// `port` wrote to its TCP connections, lost frames included, at or after `since`.
    func announcesWritten(by port: NetworkPort, of destination: Data, since: Duration = .zero) -> Int {
        var count = 0
        for socket in port.wiring.sockets.values {
            for (frame, at) in socket.out.value where at >= since {
                var deframer = HDLCDeframer()
                for raw in deframer.ingest(frame) {
                    if let packet = Packet(raw: raw), packet.packetType == .announce,
                       packet.context != .pathResponse,
                       packet.destinationHash == destination { count += 1 }
                }
            }
        }
        return count
    }

    /// Wall-clock seconds now, as an announce stamps its emission time.
    var nowSecond: UInt64 { UInt64(now.timeIntervalSince1970) }

    /// From now on the relay's transport drops every announce with context PATH_RESPONSE it gets
    /// from a client (a non-reference hub that ignores quiet announces).
    func dropPathResponseAnnounces(at relay: RelayHub) { relay.port.dropsPathResponseAnnounces = true }

    /// From now on the relay answers no path request: what it writes as a path response is lost.
    func hubAnswersNoPathRequests(_ relay: RelayHub, _ deaf: Bool = true) { relay.port.answersNoPathRequests = deaf }

    /// Path requests for its own delivery destination (the announce probe) that `client` wrote to
    /// its relay connection, lost frames included.
    func probesSent(by client: Messenger) -> Int {
        guard let socket = client.port.wiring.sockets[Socket.uplinkKey(client.port.uplinkTo)] else { return 0 }
        var count = 0
        for (frame, _) in socket.out.value {
            var deframer = HDLCDeframer()
            for raw in deframer.ingest(frame) {
                guard let packet = Packet(raw: raw), packet.destinationHash == Transport.pathRequestDestinationHash,
                      Data(packet.payload.prefix(16)) == client.address else { continue }
                count += 1
            }
        }
        return count
    }
}

extension MessagingWorld {
    /// For `seconds` of virtual time from now, everything `client` writes to the relay is lost while
    /// its socket stays open and it believes it is connected (rnsd drops every packet until its
    /// transport identity has loaded). What the relay writes to it still arrives. A frame is judged
    /// by the virtual time it was written, not the time the world carried it.
    func hubIsDeaf(to client: NetworkPort, forSeconds seconds: Int) {
        client.deafUntil = elapsed + .seconds(seconds)
    }

    /// The relay's process ends and a new one starts with the same identity and an empty memory.
    /// Every client's connection drops (they redial if built with `reconnectingUplinks`) and the
    /// relay gets a connection for each of them again. Nobody is told to announce.
    func restartRelay(_ relay: RelayHub) async -> RelayHub {
        await relay.store.send(.stop)
        await settle()
        relay.port.online = false
        ports.removeAll { $0 === relay.port }
        relays.removeAll { $0 === relay }
        // A relay connected to this one keeps its connection, carried over to the new process.
        for port in ports where !port.isRelay && port.online && port.media.contains(.uplink)
            && port.uplinkTo == relay.name { dropSocket(of: port) }
        let fresh = makeRelay(relay.name, identity: relay.identity,
                              uplinkTo: relay.port.media.contains(.uplink) ? relay.port.uplinkTo : nil)
        await fresh.comeOnline()
        return fresh
    }
}

// MARK: Per-medium faults

extension MessagingWorld {
    /// From now on no multicast or unicast LAN datagram leaves `node` or reaches it. Its hub or uplink
    /// socket is untouched. Its AutoInterface stays up and the node is told nothing: no interface
    /// goes down at it. It learns each LAN peer is gone only when the peer's discovery packets stop,
    /// after the peering timeout (22-26 s), and every other node learns the same of it.
    func leaveLAN(_ node: Messenger) { silence(node, on: .lan) }

    /// `node` is on the LAN again. Datagrams written while it was away were lost, not queued.
    func rejoinLAN(_ node: Messenger) { restore(node, on: .lan) }

    /// The node's connection to its relay fails: it is told, the relay's side is not, and nothing
    /// crosses until it dials again. The LAN is untouched. With `redialable`, the node must have been
    /// built with `reconnectingUplinks` and dials again 5 s later; without, it must not have been, and
    /// it stays down.
    func dropUplink(of node: Messenger, redialable: Bool) {
        precondition(node.reconnects == redialable,
                     "redialable: \(redialable) needs a node built with reconnectingUplinks: \(redialable)")
        precondition(node.port.media.contains(.uplink), "\(node.name) has no uplink")
        dropSocket(of: node.port)
    }

    /// The medium of `sender`'s learned route to `recipient` (`Messenger.medium(of:)`): `.lan` for an
    /// `auto:` id, `.uplink` for the sender's connection to its relay, `.hub` for its TCP slot on the
    /// shared segment, `.tcpServer` for an accepted connection (`tcpserver:`) or its dial to a
    /// listener, `.ble`, `.meshtastic(preset:)`, `.meshCore`, `.rnode` by their prefixes; nil with no
    /// route. An id that is none of the sender's media records an issue and returns nil (chosen over
    /// an extra case: a later task that meets such a route sees a failure, not an abort).
    func routeMedium(from sender: Messenger, to recipient: Messenger) -> Medium? {
        guard let route = sender.store.state.endpoint.transport.learned[recipient.address] else { return nil }
        if let medium = sender.medium(of: route.interfaceID) { return medium }
        // A route on an interface that is none of the sender's media (for example the "push" id that
        // `drainPushInbox` credits packets to): record it and answer nil, so a scenario that probes
        // such a state fails with a message instead of aborting the test process.
        let id = route.interfaceID.rawValue
        Issue.record("\(sender.name)'s route to \(recipient.name) is on \(id), which is no medium it has")
        return nil
    }

    /// DATA and LINKREQUEST packets for `destination` (what the push hub pushes) that the node wrote
    /// to any of its TCP connections at or after `since` (virtual time since the world began), lost
    /// frames included.
    func packetsWrittenToHub(by node: Messenger, to destination: Data, since: Duration) -> Int {
        var count = 0
        for socket in node.port.wiring.sockets.values {
            for (frame, at) in socket.out.value where at >= since {
                var deframer = HDLCDeframer()
                for raw in deframer.ingest(frame) {
                    guard let packet = Packet(raw: raw), packet.destinationHash == destination,
                          packet.packetType == .data || packet.packetType == .linkRequest else { continue }
                    count += 1
                }
            }
        }
        return count
    }

    /// DATA and LINKREQUEST packets for `destination` that the node wrote at or after `since`
    /// (virtual time since the world began), on any medium: to its TCP connections (as
    /// `packetsWrittenToHub`) and as LAN unicast data datagrams, lost ones included. For a message
    /// sent as one packet these are its copies; for one that needs a link, its link requests (the
    /// link's own packets are addressed to the link, not the destination).
    func packetsSent(by node: Messenger, to destination: Data, since: Duration) -> Int {
        var count = packetsWrittenToHub(by: node, to: destination, since: since)
        let datagrams = node.port.wiring.lanOut.value
        let times = node.port.wiring.lanOutAt.value
        for (datagram, at) in zip(datagrams, times) where at >= since {
            guard case let .unicast(_, port, payload) = datagram, port == AutoInterfaceWire.defaultDataPort,
                  let packet = Packet(raw: payload), packet.destinationHash == destination,
                  packet.packetType == .data || packet.packetType == .linkRequest else { continue }
            count += 1
        }
        return count
    }

    /// LAN datagrams that reached `node` from `sender`, ever: handed to a live AutoInterface session
    /// of `node`'s. A datagram sent while `node`'s AutoInterface is stopped (`stopLAN`) is not counted.
    func lanDatagramsReceived(by node: Messenger, from sender: Messenger) -> Int {
        heard(by: node, from: sender, on: .lan)
    }

    /// The host stops the node's AutoInterface cleanly. It sends `.auto(.stop)`, as ReTiCAMsgr does on
    /// iOS when it goes to the background, and stands for any clean LAN stop: turning the LAN setting
    /// off (`.removeAuto`) runs the same `disconnectAllAutoPeers` (TransportEndpoint.swift:855-866).
    /// Every LAN peer is reported down AT THE NODE at once
    /// (`TransportEndpoint` `.auto(.interface(.stop))` → `disconnectAllAutoPeers`), and it neither
    /// sends nor hears anything on the LAN from now on. Its TCP sockets are untouched. The OTHER
    /// nodes are told nothing and evict it after the peering timeout (22-26 s).
    func stopLAN(_ node: Messenger) async {
        await take(node, offOf: .lan)
    }

    /// Path requests for `destination` the node wrote at or after `since` (virtual time since the
    /// world began), to any of its TCP connections or as LAN unicast data datagrams, lost ones
    /// included.
    func pathRequestsSent(by node: Messenger, for destination: Data, since: Duration = .zero) -> Int {
        func isRequest(_ raw: Data) -> Bool {
            guard let packet = Packet(raw: raw) else { return false }
            return packet.destinationHash == Transport.pathRequestDestinationHash
                && Data(packet.payload.prefix(16)) == destination
        }
        var count = 0
        for socket in node.port.wiring.sockets.values {
            for (frame, at) in socket.out.value where at >= since {
                var deframer = HDLCDeframer()
                count += deframer.ingest(frame).filter(isRequest).count
            }
        }
        let datagrams = node.port.wiring.lanOut.value
        let times = node.port.wiring.lanOutAt.value
        for (datagram, at) in zip(datagrams, times) where at >= since {
            if case let .unicast(_, port, payload) = datagram, port == AutoInterfaceWire.defaultDataPort,
               isRequest(payload) { count += 1 }
        }
        return count
    }

    /// What `flap` saw: how many times the node was off the medium, and in how many of those
    /// windows nothing of its reached any node there (the fault really cut it off).
    struct FlapEvidence: Equatable { var offWindows: Int; var silentOffWindows: Int }

    /// `flap(node, on: .lan, …)`.
    func flapLAN(_ node: Messenger, every period: Int, for seconds: Int, step: Int = 5,
                 tick: (Int) async -> Void) async -> FlapEvidence {
        await flap(node, on: .lan, period: period, for: seconds, step: step, tick: tick)
    }
}

// MARK: Faults on every medium
//
// Three faults, the same on every medium, so a scenario names the medium and nothing else:
//  - `take(_:offOf:)` / `putBack(_:onto:)`: the node's interface on the medium goes down and the
//    node is told (its Transport deregisters it); `putBack` brings it up again.
//      hub, uplink: the host disconnects that TCP slot (`.disconnect`), and redials it (`.connect`).
//        The relay's end of an uplink is not told (see `dropSocket`).
//      lan: the host stops AutoInterface (`.auto(.stop)`), and starts it again.
//      tcpServer: a listening node stops its listener (every dialer is dropped and told; a
//        reconnecting dialer's redials are refused until it listens again); a dialing node
//        disconnects its slot (the listener sees the connection close).
//      ble: the host stops BLE (every channel closes at both ends), and starts it again.
//      meshtastic, rnode, meshCore: the phone loses its radio (the driver reports `.disconnected`),
//        and the radio comes back (`.connected`).
//  - `silence(_:on:)` / `restore(_:on:)`: the node is out of reach on the medium. Nothing it sends
//    there reaches anyone and nothing reaches it, and NO interface goes down: it learns its peers
//    are gone only the way production does (the LAN's peering timeout; on TCP a socket that stays
//    "connected"; on a radio nothing at all). What was sent meanwhile is lost, not queued.
//  - `flap(_:on:period:for:)`: silence and restore, alternately.
// Plus `changeNetwork`, the Wi-Fi to cellular change under a TCP uplink.

extension MessagingWorld {
    /// The node's interface on `medium` goes down, and the node is told (see the table above).
    func take(_ node: Messenger, offOf medium: Medium) async {
        precondition(node.port.media.contains(medium), "\(node.name) is not on \(medium)")
        node.port.taken.insert(medium)
        switch medium {
        case .hub:
            await node.store.send(.endpoint(.tcpClients(.element(id: InterfaceID("tcp:\(node.name)"), action: .disconnect))))
        case .uplink:
            await node.store.send(.endpoint(.tcpClients(.element(id: node.relaySlotID, action: .disconnect))))
        case .lan:
            await node.store.send(.endpoint(.auto(.stop)))
        case .tcpServer:
            if let listener = node.port.dialsListener {
                await node.store.send(.endpoint(.tcpClients(.element(id: InterfaceID("tcp:\(listener)"),
                                                                     action: .disconnect))))
            } else {
                await node.store.send(.endpoint(.tcpServer(.stop)))
            }
        case .ble:
            await node.store.send(.endpoint(.ble(.stop)))
        case .meshtastic:
            node.port.wiring.mesh.taken.setValue(true)
            node.port.wiring.mesh.deliver(node.port.wiring.mesh.offline)
        case .meshCore:
            node.port.wiring.core.taken.setValue(true)
            node.port.wiring.core.deliver(node.port.wiring.core.offline)
        case .rnode:
            node.port.wiring.rnode.taken.setValue(true)
            node.port.wiring.rnode.deliver(node.port.wiring.rnode.offline)
        }
        await settle()
    }

    /// The node's interface on `medium` comes up again after `take`.
    func putBack(_ node: Messenger, onto medium: Medium) async {
        precondition(node.port.media.contains(medium), "\(node.name) is not on \(medium)")
        node.port.taken.remove(medium)
        switch medium {
        case .hub:
            await node.store.send(.endpoint(.tcpClients(.element(id: InterfaceID("tcp:\(node.name)"), action: .connect))))
        case .uplink:
            await node.store.send(.endpoint(.tcpClients(.element(id: node.relaySlotID, action: .connect))))
        case .lan:
            await node.store.send(.endpoint(.auto(.start)))
        case .tcpServer:
            if let listener = node.port.dialsListener {
                await node.store.send(.endpoint(.tcpClients(.element(id: InterfaceID("tcp:\(listener)"),
                                                                     action: .connect))))
            } else {
                await node.store.send(.endpoint(.tcpServer(.start)))
            }
        case .ble:
            await node.store.send(.endpoint(.ble(.start)))
        case .meshtastic:
            node.port.wiring.mesh.taken.setValue(false)
            node.port.wiring.mesh.deliver(node.port.wiring.mesh.online)
        case .meshCore:
            node.port.wiring.core.taken.setValue(false)
            node.port.wiring.core.deliver(node.port.wiring.core.online)
        case .rnode:
            node.port.wiring.rnode.taken.setValue(false)
            node.port.wiring.rnode.deliver(node.port.wiring.rnode.online)
        }
        await settle()
    }

    /// From now on nothing `node` sends on `medium` reaches anyone and nothing reaches it there. Its
    /// interfaces stay up and it is told nothing.
    func silence(_ node: Messenger, on medium: Medium) {
        precondition(node.port.media.contains(medium), "\(node.name) is not on \(medium)")
        node.port.silenced.insert(medium)
    }

    /// `node` is reachable on `medium` again. What was sent while it was silenced was lost.
    func restore(_ node: Messenger, on medium: Medium) { node.port.silenced.remove(medium) }

    /// For `seconds` of virtual time, `node` is silenced on `medium`, `period` seconds later restored,
    /// `period` seconds later silenced again, and so on (silenced for the first `period`). `tick` is
    /// called at the start of every `period`, with the seconds passed since the flapping began,
    /// before the time passes. Time passes in `step`-second steps.
    func flap(_ node: Messenger, on medium: Medium, period: Int, for seconds: Int, step: Int = 5,
              tick: (Int) async -> Void = { _ in }) async -> FlapEvidence {
        var evidence = FlapEvidence(offWindows: 0, silentOffWindows: 0)
        func heardFromNode() -> Int { ports.reduce(0) { $0 + ($1.heard[medium]?[node.name] ?? 0) } }
        var passed = 0
        var off = true
        while passed < seconds {
            if off { silence(node, on: medium) } else { restore(node, on: medium) }
            // Counted from before `tick`, so what it sends (carried at once) counts in the window.
            let heardBefore = heardFromNode()
            await tick(passed)
            await advance(seconds: period, step: step)
            if off {
                evidence.offWindows += 1
                if heardFromNode() == heardBefore { evidence.silentOffWindows += 1 }
            }
            passed += period
            off.toggle()
        }
        restore(node, on: medium)
        return evidence
    }

    /// The phone moves from Wi-Fi to cellular. It is off the LAN from now on (as `leaveLAN`; restore
    /// it with `restore(_:on: .lan)`). Its uplink socket is not told: from now on nothing crosses
    /// it, until the socket's keepalive gives up `socketDiesAfter` seconds later (TCP keepalive on a
    /// silent socket: first probe after 5 s idle, 12 probes 2 s apart, so 29 s, TCPConnection.swift:94-97;
    /// unacknowledged data gives up after 24 s), when the node is told it dropped. It redials 5 s
    /// later (`TCPClientInterface.reconnectDelay`) and the dial, now over cellular, succeeds.
    /// The node must be built with `reconnectingUplinks`.
    ///
    /// NOT modelled: `DialRoute` (no dial here goes over a particular network, so nothing fails on
    /// Wi-Fi and moves to cellular), a new address on another network, AutoInterface losing its
    /// interface address, and the relay noticing the old connection is gone.
    func changeNetwork(_ node: Messenger, socketDiesAfter seconds: Int = 29) {
        precondition(node.reconnects, "changeNetwork needs a node built with reconnectingUplinks")
        precondition(node.port.media.contains(.uplink), "\(node.name) has no uplink")
        if node.port.media.contains(.lan) { node.port.silenced.insert(.lan) }
        node.port.silenced.insert(.uplink)
        node.port.uplinkDiesAt = elapsed + .seconds(seconds)
    }

    /// What reached `node` on `medium` from `sender` so far (frames, datagrams, BLE packets, radio
    /// frames), counted as it is handed to the node's live interface.
    func heard(by node: Messenger, from sender: Messenger, on medium: Medium) -> Int {
        node.port.heard[medium]?[sender.name] ?? 0
    }

    /// Everything that reached `node` on `medium` so far, from anyone (a relay included).
    func heard(by node: Messenger, on medium: Medium) -> Int {
        node.port.heard[medium]?.values.reduce(0, +) ?? 0
    }

    /// What the node wrote on `medium` at or after `since` (virtual time since the world began),
    /// lost writes included: TCP frames, LAN datagrams, BLE sends (one per packet or keepalive),
    /// radio frames.
    func framesWritten(by node: Messenger, on medium: Medium, since: Duration = .zero) -> Int {
        let wiring = node.port.wiring
        switch medium {
        case .hub, .uplink:
            return wiring.sockets.values.filter { $0.medium == medium }
                .reduce(0) { $0 + $1.out.value.filter { $0.at >= since }.count }
        case .tcpServer:
            let dialed = wiring.sockets.values.filter { $0.medium == .tcpServer }
                .reduce(0) { $0 + $1.out.value.filter { $0.at >= since }.count }
            return dialed + wiring.listener.sends.value.filter { $0.at >= since }.count
        case .lan:
            return wiring.lanOutAt.value.filter { $0 >= since }.count
        case .ble:
            return wiring.ble.calls.value.filter {
                if case .send = $0.call { $0.at >= since } else { false }
            }.count
        case .meshtastic:
            return wiring.mesh.out.value.filter { $0.at >= since }.count
        case .meshCore:
            return wiring.core.out.value.filter { $0.at >= since }.count
        case .rnode:
            return wiring.rnode.out.value.filter { $0.at >= since }.count
        }
    }

    /// The virtual times (since the world began) of every frame the node put on a radio medium.
    func radioFrameTimes(of node: Messenger, on medium: Medium) -> [(bytes: Int, at: Duration)] {
        let wiring = node.port.wiring
        let out: [(frame: Data, at: Duration)] = switch medium {
        case .meshtastic: wiring.mesh.out.value
        case .meshCore: wiring.core.out.value
        case .rnode: wiring.rnode.out.value
        default: []
        }
        return out.map { ($0.frame.count, $0.at) }
    }

    /// The interfaces of `node`'s Transport on `medium` now.
    func interfaces(of node: Messenger, on medium: Medium) -> Set<InterfaceID> {
        Set(node.store.state.endpoint.transport.interfaces.keys.filter { node.medium(of: $0) == medium })
    }

    /// Two clients on `medium` alone, online and introduced (the relay too for `.uplink`). On
    /// `.tcpServer` alice listens and bob dials her. On a radio the introductions are given time to
    /// cross (`introductionSeconds`).
    func pair(onlyOn medium: Medium, reconnectingUplinks: Bool = false)
        async -> (alice: Messenger, bob: Messenger, relay: RelayHub?) {
        let alice = messenger("alice", on: [medium], reconnectingUplinks: reconnectingUplinks)
        let bob = messenger("bob", on: [medium], dialing: medium == .tcpServer ? "alice" : nil,
                            reconnectingUplinks: reconnectingUplinks)
        var hub: RelayHub?
        if medium == .uplink {
            let node = relay()
            await node.comeOnline()
            hub = node
        }
        await bringOnline(alice, bob)
        return (alice, bob, hub)
    }
}

extension MessagingWorld {
    /// Two clients on `topology`, online and introduced; the relay is online for `.throughRelay`.
    func pair(on topology: Topology, ratchets: Bool = false,
              reconnectingUplinks: Bool = false,
              announcesOnReconnect: Bool = true) async -> (alice: Messenger, bob: Messenger, relay: RelayHub?) {
        let media: Set<Medium> = switch topology {
        case .sharedSegment: [.hub]
        case .throughRelay: [.uplink]
        case .lan: [.lan]
        }
        let alice = messenger("alice", on: media, ratchets: ratchets, reconnectingUplinks: reconnectingUplinks,
                              announcesOnReconnect: announcesOnReconnect)
        let bob = messenger("bob", on: media, ratchets: ratchets, reconnectingUplinks: reconnectingUplinks,
                            announcesOnReconnect: announcesOnReconnect)
        var hub: RelayHub?
        if topology == .throughRelay {
            let node = self.relay()
            await node.comeOnline()
            hub = node
        }
        await bringOnline(alice, bob)
        return (alice, bob, hub)
    }
}

/// What ships: two phones and a propagation node that reach each other only through one hub.
struct ProductionNetwork { let alice: Messenger, bob: Messenger, node: PropagationHost, relay: RelayHub }

extension MessagingWorld {
    /// All four online, clients introduced, both clients using `node`. `ratchets` applies to both clients.
    ///
    /// `clientMedia`: what alice and bob sit on (the node is always on an uplink only).
    /// `beforeLaunch` runs once both clients exist and before anyone is online: the place to take
    /// one off a medium from the start.
    func production(ratchets: Bool = true, clientMedia: Set<Medium> = [.uplink],
                    beforeLaunch: (Messenger, Messenger) -> Void = { _, _ in }) async -> ProductionNetwork {
        let alice = messenger("alice", on: clientMedia, ratchets: ratchets)
        let bob = messenger("bob", on: clientMedia, ratchets: ratchets)
        beforeLaunch(alice, bob)
        let node = propagationHost("node", on: [.uplink])
        let relay = self.relay()
        await relay.comeOnline()
        await bringOnline(alice, bob)
        await node.comeOnline()
        await advance(seconds: 5)
        await alice.usePropagationNode(node)
        await bob.usePropagationNode(node)
        return ProductionNetwork(alice: alice, bob: bob, node: node, relay: relay)
    }
}

/// A node serving as an LXMF propagation node.
@MainActor
final class PropagationHost {
    let name: String
    let identity: Identity
    let store: TestStoreOf<LXMFServiceNode>
    let port: NetworkPort
    private let stored: LockIsolated<Int>
    private let served: LockIsolated<Int>
    /// Interfaces that came up since the world last looked.
    fileprivate let connected: LockIsolated<[InterfaceID]>
    fileprivate let reenablesNodeModeOnReconnect: Bool
    private unowned let world: MessagingWorld

    fileprivate init(name: String, identity: Identity, store: TestStoreOf<LXMFServiceNode>, port: NetworkPort,
                     stored: LockIsolated<Int>, served: LockIsolated<Int>, connected: LockIsolated<[InterfaceID]>,
                     reenablesNodeModeOnReconnect: Bool, world: MessagingWorld) {
        self.name = name
        self.identity = identity
        self.store = store
        self.port = port
        self.stored = stored
        self.served = served
        self.connected = connected
        self.reenablesNodeModeOnReconnect = reenablesNodeModeOnReconnect
        self.world = world
    }

    /// This node's `lxmf.propagation` address.
    var address: Data {
        Destination.hash(identityHash: identity.hash, appName: LXMessage.appName, aspects: ["propagation"])
    }

    /// How many messages it has reported storing.
    var storedCount: Int { stored.value }

    /// How many stored messages it has sent to clients that asked for them, counting every time it
    /// sent one (a message downloaded twice counts twice).
    var servedCount: Int { served.value }

    /// Links to this node that `client` opened and identified on, not closed.
    func openLinks(from client: Messenger) -> Int {
        let state = store.state
        return state.client.endpoint.linkPlane.links.filter {
            $0.status != .closed && state.clientIdentities[$0.linkID]?.hash == client.identity.hash
        }.count
    }

    /// Launch with node mode on: registers and announces the propagation destination.
    func comeOnline() async {
        await store.send(.client(.endpoint(.start)))
        world.connect(port)
        await world.settle()
        await store.send(.setNodeMode(true))
        await world.settle()
    }
}

/// A transport node: it relays for the clients connected to it and holds no destination of its own.
@MainActor
final class RelayHub {
    let name: String
    let identity: Identity
    let store: TestStoreOf<TransportEndpoint>
    let port: NetworkPort
    private unowned let world: MessagingWorld

    fileprivate init(name: String, identity: Identity, store: TestStoreOf<TransportEndpoint>, port: NetworkPort,
                     world: MessagingWorld) {
        self.name = name
        self.identity = identity
        self.store = store
        self.port = port
        self.world = world
    }

    /// The transport id routes through this relay name as their next hop.
    var transportID: Data { identity.hash }

    func comeOnline() async {
        await store.send(.start)
        world.connect(port)
        await world.settle()
        await store.send(.enableRelay(identity))
        await world.settle()
    }

    // MARK: A hub that forgets paths nobody uses (opt-in fault, MODELLED)
    //
    // MODELS reference RNS 1.6 Transport.py `UNUSED_PATH_LINGER`; READ, NOT REPRODUCED against a real
    // rnsd. ReTiCA's relay keeps a path for `Transport.pathExpiry` (a week) whether or not anything
    // uses it. The reference rule, as read (`rns-latest`, RNS/Transport.py): a transport-enabled
    // hub's table cull (:1145, run every 5 s) removes a path whose "used" mark is still 0 once
    // `UNUSED_PATH_LINGER` (1 h 45 min, :228, :451-454) has passed since the path's timestamp. A path
    // stored from an announce starts unused (:2494) with the time it was stored (:2726). A later
    // announce adopted for it (newer emission, unheard random blob, :2517-2521) rewrites the entry
    // with a new timestamp and KEEPS the mark (:2510, :2726); that holds for context PATH_RESPONSE
    // too, since the rate limit that can leave the timestamp alone (:2714-2724) skips PATH_RESPONSE
    // (:2584). The mark is set when the hub sends a packet along the path: a packet in transport
    // for the destination (:2387), a packet of a link to it (:2440), its own outbound (:1618; never
    // for an announce, :1611), or `mark_path_responsive` (:3632-3641). Answering a path request from
    // the cached announce does not set it (:3809-3871 touch only the identity's
    // `_used_destination_data`, Identity.py:354-362). Once removed, the hub knows no path: it drops
    // what it would have routed there and ignores path requests for it.
    //
    // Here, on top of the real relay: a path counts as USED once the relay writes a DATA or
    // LINKREQUEST packet addressed to its destination. A path still unused `linger` after the time
    // the relay stored its last announce (`LearnedDestination.learnedAt`) is FORGOTTEN: from then on
    // the world drops every DATA or LINKREQUEST packet the relay writes for that destination, and
    // every path response (an announce with context PATH_RESPONSE) it writes for it. A newer
    // announce the relay stores revives it as a fresh, unused path. Not modelled: the 5 s cull
    // period (forgetting is exact here), the pool-size cull (:1150). Same model as ReTiCAMsgr's
    // `AppWorld.Hub.forgetsUnusedPaths`.

    /// How long a path nobody has routed along is kept; nil keeps every path (ReTiCA's relay).
    private(set) var unusedPathLinger: TimeInterval?
    private struct PathUse {
        var storedAt: Date
        var used: Bool
        var forgottenAt: Date?
    }
    private var pathUse: [Data: PathUse] = [:]

    /// The hub forgets a path nobody has routed anything along `seconds` after it stored the path's
    /// announce (MODELLED from reference RNS 1.6 `UNUSED_PATH_LINGER`, 6 300 s; see above).
    func forgetsUnusedPaths(after seconds: TimeInterval) { unusedPathLinger = seconds }

    /// Whether the relay holds a path to `destination` it has not forgotten.
    func knowsPath(to destination: Data, now: Date) -> Bool {
        store.state.learned[destination] != nil && currentUse(of: destination, now: now)?.forgottenAt == nil
    }

    private func currentUse(of destination: Data, now: Date) -> PathUse? {
        guard let linger = unusedPathLinger, let entry = store.state.learned[destination] else { return nil }
        var use = pathUse[destination] ?? PathUse(storedAt: entry.learnedAt, used: false)
        while true {
            if let forgottenAt = use.forgottenAt {
                guard entry.learnedAt > forgottenAt else { break }
                use = PathUse(storedAt: entry.learnedAt, used: false)
                continue
            }
            let cull = use.storedAt.addingTimeInterval(linger)
            // A newer announce adopted before the cull moved the path's time: the cull counts from
            // it. (Only the relay's latest announce is visible, so one adopted before the cull and
            // overtaken by another after it is not seen: the model would forget early there.)
            if entry.learnedAt > use.storedAt, entry.learnedAt <= cull {
                use.storedAt = entry.learnedAt
                continue
            }
            if !use.used, now > cull || entry.learnedAt > cull {
                use.forgottenAt = cull
                continue
            }
            break
        }
        return use
    }

    /// What of a frame the relay wrote leaves it under `forgetsUnusedPaths`: nil when nothing
    /// does. Records the paths the frame routed along.
    fileprivate func pathTableFilter(_ frame: Data, now: Date) -> Data? {
        guard unusedPathLinger != nil else { return frame }
        var deframer = HDLCDeframer()
        let packets = deframer.ingest(frame)
        var kept: [Data] = []
        for raw in packets {
            guard let packet = Packet(raw: raw), store.state.learned[packet.destinationHash] != nil else {
                kept.append(raw)
                continue
            }
            let routed = packet.packetType == .data || packet.packetType == .linkRequest
            let pathResponse = packet.packetType == .announce && packet.context == .pathResponse
            guard routed || pathResponse else {
                kept.append(raw)
                continue
            }
            let use = currentUse(of: packet.destinationHash, now: now)
            pathUse[packet.destinationHash] = use
            if use?.forgottenAt != nil { continue }
            if routed { pathUse[packet.destinationHash]?.used = true }
            kept.append(raw)
        }
        if kept.count == packets.count { return frame }
        if kept.isEmpty { return nil }
        return kept.reduce(into: Data()) { $0.append(HDLC.frame($1)) }
    }
}

extension MessagingWorld {
    /// Raw packets the relay wrote for `client` while it was unreachable (unplugged, not yet
    /// launched, or its connection dropped), oldest first, limited to DATA packets addressed to its
    /// delivery destination: what the hub's push service would send. Frames are deframed with the
    /// decoder `TCPClientInterface` uses. A retried packet appears once per copy the relay wrote;
    /// Transport drops repeats by packet hash.
    ///
    /// With `includingLinkRequests`, LINKREQUEST packets to the delivery destination are kept too: the
    /// push hub pushes both kinds (ReTiCAPush `docs/server-contract.md` §2, the dormant-interface rule).
    func pushedPackets(for client: Messenger, includingLinkRequests: Bool = false) -> [Data] {
        packetsMissed(by: client.name).filter {
            guard let packet = Packet(raw: $0), packet.destinationHash == client.address else { return false }
            return packet.packetType == .data || (includingLinkRequests && packet.packetType == .linkRequest)
        }
    }

    /// End `old`'s process and start a new one that restores `saved` but whose socket is NOT
    /// connected yet (a push wake). Call `connect(_:)` on it later.
    ///
    /// This is the LIBRARY path: delivery is registered with no interface up, and packets are handed
    /// over on an interface id that has no slot. The app's own sequence differs: it registers
    /// delivery at the first interface-connected event and defers the inbox drain until then
    /// (ReTiCAMsgr AppFeature.swift:1343, 1616-1624).
    func wake(_ old: Messenger, restoring saved: SavedSession?) async -> Messenger {
        let fresh = await replace(old)
        await startWithoutSocket(fresh, restoring: saved)
        return fresh
    }

    /// The app's hub socket comes up on a node started by `wake`.
    func connect(_ node: Messenger) async {
        connect(node.port)
        await settle()
    }
}

extension Messenger {
    /// Hand packets over as the app's push inbox drain does: `.receivedPushed(InterfaceID("push"), raw)`.
    ///
    /// `on`: the interface the packets are credited to. ReTiCAMsgr credits its push node's TCP slot
    /// when that slot exists (`AppFeature.State.pushInjectInterface`), so a reply Transport makes to a
    /// pushed packet is written to that slot.
    func drainPushInbox(_ packets: [Data], on interfaceID: InterfaceID = InterfaceID("push")) async {
        for raw in packets {
            await store.send(.endpoint(.transport(.receivedPushed(interfaceID, raw))))
        }
        await world.settle()
    }

    /// The TCP slot of this client's connection to the relay (`.uplink` clients only).
    var relaySlotID: InterfaceID { InterfaceID("tcp:\(port.uplinkTo)") }
    /// The relay's slot for this client's connection (`.uplink` clients only).
    var slotAtRelay: InterfaceID { InterfaceID("tcp:\(name)") }

    /// The app goes to the background, as ReTiCAMsgr does (`closeHubSockets`): it closes its hub
    /// socket, so whatever the hub writes for it from now on is what the push service would push.
    func background() async {
        world.unplug(port)
        await store.send(.endpoint(.tcpClients(.element(id: relaySlotID, action: .disconnect))))
        await world.settle()
    }

    /// The app comes back to the foreground, as ReTiCAMsgr does (`.didBecomeActive`): it redials
    /// its hub socket and, in the same turn, drains its push inbox onto that socket's slot
    /// (`.merge(redial, …, .send(.push(.drainInbox)))`): the packets reach Transport while the
    /// redial is still in progress.
    func foreground(injecting packets: [Data]) async {
        world.plug(port)
        await store.send(.endpoint(.tcpClients(.element(id: relaySlotID, action: .connect))))
        for raw in packets {
            await store.send(.endpoint(.transport(.receivedPushed(relaySlotID, raw))))
        }
        await world.settle()
    }
}
