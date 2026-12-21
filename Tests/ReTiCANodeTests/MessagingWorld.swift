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
//    packets at the params' bitrate (3 125 bit/s). The real driver's send returns once the packet
//    is handed to the radio, and the firmware queues it for the air (RNodeKit RNodeSession.swift:
//    196-197); here that queue is approximated by the driver's send blocking for the packet's
//    airtime, so a packet is heard, and the next goes out, only after it (stop-and-wait). The
//    firmware queue's depth and overflow are not modelled.
//
// Faults: `unplug`/`plug` a node (every medium at once; connections never time out of it), or
// `loseNextFrames(from:)` (TCP only). On every medium the same three (see "Faults on every
// medium" in MessagingWorld+Faults.swift): `take`/`putBack` (the interface goes down and the node
// is told), `silence`/`restore` (out of reach; the medium's own timeout notices, as on a device),
// `flap`. `changeNetwork` is the Wi-Fi to cellular change. The older names remain:
// `leaveLAN`/`rejoinLAN` = silence/restore on `.lan`, `stopLAN` = take off `.lan`, `flapLAN` =
// flap on `.lan`, `dropUplink(of:redialable:)` fails the hub socket (the client redials if built
// with `reconnectingUplinks`).
//
// The TCP model: every socket end runs the production keepalive (`WorldTCP`): silenced, an end dies
// 24 s after the silence began if it wrote since, else 29 s, and its node is told (a listener's
// accepted connection and the dialer's socket each by its own clock). A dial into a silent network
// (dialer or listener silenced, or the dialer taken off) waits: it connects as soon as the network
// carries again, else fails after the 15 s connect timeout. A dial to a reachable listener that is
// not listening is refused at once. What it does not do: the relay's end of an uplink is never told
// of a drop or a death (it keeps its slot); `unplug` kills no connection; `DialRoute` (Wi-Fi versus
// cellular dials) is not modelled; nor is the off-Wi-Fi race inside the live `TCPConnection`
// (`RacingNWDial`: a second leg kept off Wi-Fi after 2 s), and no `TCPEvent.path` is yielded; a
// dial's SYN retries are not timed (it connects at the first carry after the network comes back).
//
// What the LAN model does not do: there is ONE LAN segment, and every node on it hears every other
// (no partial reachability between three nodes: A hears B and B hears C but A does not hear C); a
// node's addresses never change (`changeNetwork` takes it off the LAN, no more); and `leaveLAN`
// raises NO interface-down event at the node. The node's AutoInterface stays up and learns the peer
// is gone only as production does, by the peer's discovery packets stopping (peering timeout 22 s,
// found by a 4 s job, so 22-26 s later).
//
// The BLE model: out of range (`silence`), the link drops at the supervision timeout
// (`WorldRadio.bleSupervisionTimeout`, 6 s, an ASSUMPTION: no value is in the code), every channel
// between the silenced node and the others closes, and both ends are told (the adapter's
// `didDisconnect` path, FCBDriverAdapter.swift:359-368); on `restore` the peers are discovered
// again. What it does not do: L2CAP (every node is GATT-only, `l2capEnabled: false`), throughput or
// write back-pressure (fragments arrive at once), a timeout that varies by link. The adapter's peer
// limit, greylist and duplicate rule are the real interface's.
//
// What the radio model does not do: collisions, CSMA and duty-cycle limits (two nodes may transmit
// at once and both are heard), packet loss short of `silence`, partial range (one node hears every
// other on the channel), hops through other radios (no Meshtastic rebroadcast, no MeshCore repeater),
// signal reports (RSSI/SNR nil), REQ retransmission (nothing is lost, so none is asked for),
// MeshCore BIND (one channel, never rebound), and the radio's own LoRa airtime on Meshtastic and
// MeshCore (their pacing is the interface's, which covers it). The RNode airtime is bitrate-only
// (no preamble or header symbols). A node's frames on all its radios are carried in the order they
// went on the air; two written at the same virtual instant on two radios are a tie the real world
// leaves open, broken by the world's `radioTieOrder` (`RadioTieOrder`, a fixed, named order; a
// scenario whose result depends on it asserts each order). Across the KINDS of medium a pass carries
// in a fixed code order (TCP, the LAN, the listener, the radios, BLE), not by write time.
//
// Determinism: wherever the world walks a Set or a Dictionary and the walk decides what a node is
// told first (sockets, accepted connections, BLE channels, radios), it walks a sorted order, so the
// process's hash seed never decides a run (fix round 2 of Task 11c, ruling S25). Production's own
// Dictionary orders are left to vary. A step ends only on quiet (WorldQuiet.swift, Task 11e): every
// job on the main serial executor, judged by what the world sees and not by real time, with stamp
// searches waited for and the clock moved from one pending deadline to the next. So a run repeats:
// the same frames at the same virtual times (`WorldDeterminismTests`). `WORLD_TRACE` set prints
// what the world carries and every action of every messenger.
//
// Push: what the relay wrote for a client it could not reach is what the push hub would push
// (`pushedPackets`). `extensionProves` stands for the phone's notification service extension, which
// proves a pushed DATA packet before the app runs; the proof reaches the relay on its slot for the
// client and is forwarded by the relay's own Transport. Not modelled: the extension's time budget
// and key access, a proof lost on the way to the hub, a packet the extension cannot decrypt. A test
// that hands pushed packets to the app without calling it models a phone with no extension (and
// `foreground(injecting:)` hands them in while the hub slot is still connecting, so a proof the
// app makes then is dropped).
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

    /// What crosses it takes virtual time (the radios, and BLE's discovery and handshake).
    var isPaced: Bool { isRadio || self == .ble }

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

/// A propagation node that, when `ignoresClientLimit`, serves a `/get` as if the client had stated
/// no transfer limit: it drops the limit `LXMFServiceNode` parsed from the request's third element
/// before the propagation store applies it (an LXMF node from before that element, or one that does
/// not read it). Everything else is the real node.
private struct NodeIgnoringClientLimit: Reducer {
    let ignoresClientLimit: Bool
    typealias State = LXMFServiceNode.State
    typealias Action = LXMFServiceNode.Action
    func reduce(into state: inout State, action: Action) -> Effect<Action> {
        if ignoresClientLimit, case let .pn(.messagesRequested(dest, wants, haves, .some)) = action {
            return .send(.pn(.messagesRequested(destinationHash: dest, wants: wants, haves: haves,
                                                transferLimitBytes: nil)))
        }
        return LXMFServiceNode().reduce(into: &state, action: action)
    }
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

enum AutoDatagram: Sendable {
    case multicast(token: Data)
    case unicast(addr: String, port: UInt16, datagram: Data)
}


/// One mock TCP connection of one node.
final class Socket: Sendable {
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
    /// Dials (true) and closes (false), in the order the node made them: every dial of a `.listener`
    /// socket, every REDIAL of the others (the first dial is answered by `MessagingWorld.connect`).
    /// The world answers each dial when it carries it (`carryDials`): connected, refused, or left
    /// waiting out the connect timeout.
    let dials = LockIsolated<[Bool]>([])
    /// The world has told this end it is connected, and has not since dropped it or seen it closed.
    let up = LockIsolated(false)

    /// A dialer's connection to a listener (`.listener`).
    var isListenerDial: Bool { if case .listener = role { true } else { false } }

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

    /// The node dials. The first dial of a segment or uplink socket gets the stream the world has
    /// been feeding since launch (`MessagingWorld.connect` connects it). Every other dial gets a
    /// fresh connection that the world answers when it carries the dial (`carryDials`).
    func open() -> AsyncStream<TCPEvent> {
        channel.withValue { channel in
            channel.opens += 1
            if channel.opens == 1, !isListenerDial { return channel.stream }
            let (stream, input) = AsyncStream<TCPEvent>.makeStream()
            channel.stream = stream
            channel.input = input
            down.setValue(false)
            up.setValue(false)
            dials.withValue { $0.append(true) }
            return stream
        }
    }

    /// The node closed the connection (`TCPConnection.close`).
    func close() {
        up.setValue(false)
        dials.withValue { $0.append(false) }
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
    let isRelay: Bool
    let wiring: Wiring
    var carried: [String: Int] = [:]
    var lanCarried = 0
    /// When set, this node's LAN datagrams leave from this address instead of the link-local its
    /// discovery token names (`MessagingWorld.sendFromAnotherLinkLocal`).
    var lanSourceOverride: String?
    var online = false
    var plugged = true
    var framesToLose = 0
    /// Until this much virtual time has passed since the world began, the hub ignores what this
    /// node writes to it.
    var deafUntil: Duration?
    /// A relay with this set never gets an announce with context PATH_RESPONSE from a client: its
    /// transport drops them (a non-reference hub that ignores quiet announces).
    var dropsPathResponseAnnounces = false
    /// A relay with this set never answers a path request: every announce with context
    /// PATH_RESPONSE it writes is lost (a hub that is not a transport node, or one that ignores
    /// requests from its clients).
    var answersNoPathRequests = false
    /// While set, nothing this node writes is carried yet (`MessagingWorld.advanceHoldingOutput`).
    var outputHeld = false
    /// The next this-many link-packet proofs (`PROOF` packets with no context) this node writes are
    /// lost on the way (`MessagingWorld.loseNextPacketProofs`).
    var packetProofsToLose = 0
    /// The node of this name whose TCP listener this node dials (`.tcpServer`); nil: it listens.
    let dialsListener: String?
    /// Media on which nothing leaves this node or reaches it (`MessagingWorld.silence`). Its
    /// interfaces stay up and the node is told nothing.
    var silenced: Set<Medium> = []
    /// Media this node was taken off (`MessagingWorld.take`): its interfaces there reported down.
    var taken: Set<Medium> = []
    /// What reached this node on each medium, by the name of the node that sent it: frames on TCP,
    /// datagrams on the LAN, one per BLE send that the peer's adapter took (a packet's fragments, or
    /// a keepalive), frames on a radio.
    var heard: [Medium: [String: Int]] = [:]
    /// Radio frames already carried, by medium.
    var radioCarried: [Medium: Int] = [:]
    /// BLE driver calls already carried.
    var bleCarried = 0
    /// TCP-listener sends, closes and stops already carried.
    var listenerSendsCarried = 0
    var listenerClosesCarried = 0
    var listenerStopsCarried = 0
    /// Dials and closes already carried, by `.listener` socket key.
    var dialsCarried: [String: Int] = [:]
    /// When (virtual time since the world began) each silence began.
    var silencedAt: [Medium: Duration] = [:]
    /// Silenced media whose connections outlive the silence (`silence(_:on:keepingConnections:)`).
    var silenceKeepsConnections: Set<Medium> = []
    /// Silenced media whose silence ends when the node's socket there dies (`changeNetwork`: the
    /// dial after it goes over cellular).
    var silenceEndsWhenSocketDies: Set<Medium> = []
    /// Dials that waited out the connect timeout and failed: when each was made and when it failed.
    var timedOutDials: [(dialedAt: Duration, failedAt: Duration)] = []

    /// When the node's connections on `medium` stopped carrying, if they are dying of it: silenced
    /// there without `keepingConnections`.
    func cutSince(on medium: Medium) -> Duration? {
        guard silenced.contains(medium), !silenceKeepsConnections.contains(medium) else { return nil }
        return silencedAt[medium]
    }

    /// While set, no LAN datagram leaves this node or reaches it (`MessagingWorld.leaveLAN`).
    var offLAN: Bool { silenced.contains(.lan) }

    init(name: String, media: Set<Medium>, uplinkTo: String, isRelay: Bool, dialsListener: String?,
                     wiring: Wiring) {
        self.name = name
        self.media = media
        self.uplinkTo = uplinkTo
        self.isRelay = isRelay
        self.dialsListener = dialsListener
        self.wiring = wiring
    }

    var reachable: Bool { online && plugged }

    /// Whether this node can hear and be heard on `medium` now.
    func onAir(_ medium: Medium) -> Bool {
        reachable && media.contains(medium) && !silenced.contains(medium) && !taken.contains(medium)
    }

    /// Whether this node runs a TCP listener.
    var listens: Bool { media.contains(.tcpServer) && dialsListener == nil }

    /// Its Meshtastic medium, if it has one.
    var meshtasticMedium: Medium? {
        media.first { if case .meshtastic = $0 { true } else { false } }
    }

    func noteHeard(on medium: Medium, from sender: String) {
        heard[medium, default: [:]][sender, default: 0] += 1
    }
}

/// The mock sockets of one node. Sendable, so the dependency closures can hold it.
struct Wiring: Sendable {
    /// By `connectionKey`.
    let sockets: [String: Socket]
    let nic: AutoNIC
    let lanOut = LockIsolated<[AutoDatagram]>([])
    /// The virtual time (since the world began) each datagram in `lanOut` was written, same index.
    let lanOutAt = LockIsolated<[Duration]>([])
    let lanSessions = LockIsolated<[AsyncStream<AutoSocketEvent>.Continuation]>([])
    /// The world's clock, which the nodes sleep on (`WorldClock`: it keeps every pending deadline).
    let worldClock: WorldClock
    var clock: TestClock<Duration> { worldClock.base }
    /// What the world sees the node do (WorldQuiet.swift): every driver call is noted.
    var activity: WorldActivity { worldClock.activity }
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
    init(name: String, sockets: [String: Socket], nic: AutoNIC, preset: MeshtasticPreset?, clock: WorldClock,
         epoch: TestClock<Duration>.Instant, reconnectOnDrop: Bool, draws: LockIsolated<UInt64>) {
        self.sockets = sockets
        self.nic = nic
        self.worldClock = clock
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

    /// The sockets by key: the order the world walks them in wherever the order can decide what a
    /// node is told first (a Dictionary's own order follows the process's hash seed).
    var socketsInOrder: [Socket] { sockets.values.sorted { $0.key < $1.key } }

    /// One TCP-client slot per socket.
    var tcpClients: IdentifiedArrayOf<TCPEndpoint.State> {
        IdentifiedArray(uniqueElements: socketsInOrder.map {
            TCPEndpoint.State(host: $0.host, port: Socket.port, reconnectOnDrop: reconnectOnDrop,
                              interfaceID: InterfaceID("tcp:\($0.host)"))
        })
    }

    func apply(_ values: inout DependencyValues) {
        // Every driver call below is activity the world sees (`WorldActivity.note`).
        let activity = activity
        values.tcpConnectionPool = TCPConnectionPool(connection: { key in
            guard let socket = sockets[key] else {
                return TCPConnection(open: { _, _ in AsyncStream { $0.finish() } }, send: { _ in }, close: { })
            }
            return TCPConnection(
                open: { _, _ in
                    activity.note()
                    return socket.open()
                },
                send: { frame in
                    activity.note()
                    let at = epoch.duration(to: clock.now)
                    socket.out.withValue { $0.append((frame, at)) }
                },
                close: {
                    activity.note()
                    socket.close()
                })
        })
        values.autoInterfaceDriver = AutoInterfaceDriver(
            interfaces: { [nic] },
            run: { _ in
                activity.note()
                let session = AsyncStream<AutoSocketEvent>.makeStream()
                lanSessions.withValue { $0.append(session.continuation) }
                return session.stream
            },
            rebind: { _ in activity.note() }, unbind: { _ in activity.note() },
            sendMulticast: { _, token, _ in
                activity.note()
                let at = epoch.duration(to: clock.now)
                lanOut.withValue {
                    $0.append(.multicast(token: token))
                    lanOutAt.withValue { $0.append(at) }
                }
                return .sent
            },
            sendUnicast: { addr, _, port, datagram in
                activity.note()
                let at = epoch.duration(to: clock.now)
                lanOut.withValue {
                    $0.append(.unicast(addr: addr, port: port, datagram: datagram))
                    lanOutAt.withValue { $0.append(at) }
                }
                return .sent
            },
            stop: {
                activity.note()
                lanSessions.value.last?.finish()
            })
        // Wall time follows the test clock, so timeouts and measured round trips are virtual time.
        let now = DateGenerator {
            let d = epoch.duration(to: clock.now).components
            return MessagingWorld.base.addingTimeInterval(Double(d.seconds) + Double(d.attoseconds) / 1e18)
        }
        // When a driver call was made; every caller of it is a driver call, so it notes activity.
        let at: @Sendable () -> Duration = {
            activity.note()
            return epoch.duration(to: clock.now)
        }
        // Radios: the real interfaces pace and fragment on the world's clock; the drivers only carry.
        let mesh = mesh, core = core, rnode = rnode, ble = ble, listener = listener
        values.meshtasticDriver = MeshtasticDriver(
            start: { _ in
                activity.note()
                return mesh.start()
            },
            send: { frame in
                mesh.record(frame, at: at())
                return true
            },
            stop: {
                activity.note()
                mesh.stop()
            })
        values.meshtasticClock = worldClock
        values.meshtasticDate = now
        let packetID = corePacketID
        values.meshCoreDriver = MeshCoreDriver(
            start: { _ in
                activity.note()
                return core.start()
            },
            send: { datagram in
                core.record(datagram, at: at())
                return true
            },
            removeChannel: {
                activity.note()
                return true
            },
            stop: {
                activity.note()
                core.stop()
            })
        values.meshCoreClock = worldClock
        values.meshCoreDate = now
        values.meshCoreRandom = MeshCoreRandom(packetID: { packetID }, bindDelay: { .seconds(3) })
        // An RNode carries whole packets; its firmware holds each for its airtime, so the driver's
        // send returns (and the packet is heard) only once that time has passed.
        values.rnodeDriver = RNodeDriver(
            start: { _ in
                activity.note()
                return rnode.start()
            },
            send: { packet in
                do { try await worldClock.sleep(for: WorldRadio.rnodeAirtime(packet.count)) } catch { return false }
                rnode.record(packet, at: at())
                return true
            },
            stop: {
                activity.note()
                rnode.stop()
            })
        values.bleDriver = BLEDriver(
            start: { _ in
                activity.note()
                return ble.start()
            },
            readIdentity: { ble.record(.readIdentity($0), at: at()) },
            openChannel: { ble.record(.openChannel($0), at: at()) },
            openL2CAPChannel: { handle, _ in ble.record(.openChannel(handle), at: at()) },
            send: { channel, fragments in ble.record(.send(channel, fragments), at: at()) },
            closeChannel: { ble.record(.close($0), at: at()) },
            disconnect: { _ in activity.note() },
            stop: { ble.stop(at: at()) })
        values.bleDate = now
        values.tcpListener = TCPListener(
            listen: { _ in
                activity.note()
                return listener.listen()
            },
            send: { conn, frame in listener.sends.withValue { $0.append((conn, frame, at())) } },
            close: { conn in
                activity.note()
                listener.closes.withValue { $0.append(conn) }
            },
            stop: {
                activity.note()
                listener.stop()
            })
        values.continuousClock = worldClock
        values.date = now
        values.transportDate = now
        // Stamp searches run in real time; the world waits for each to end before a step does
        // (WorldQuiet.swift), so a search takes no virtual time.
        values.lxmfStampGenerator = WorldActivity.counting(LXMFStampGenerator.liveValue, activity)
        values.pathRequestStampGenerator = WorldActivity.counting(PathRequestStampGenerator.liveValue, activity)
        values.destinationStampGenerator = WorldActivity.counting(DestinationStampGenerator.liveValue, activity)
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
    var ports: [NetworkPort] = []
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
    var serverConns: [String: [UInt64: (dialer: NetworkPort, socket: Socket)]] = [:]
    var socketConns: [ObjectIdentifier: (listener: String, conn: UInt64)] = [:]
    var connsIssued: UInt64 = 0
    /// Open BLE channels: each end by its id, with the node it belongs to and the other end.
    var bleChannels: [BLEChannelID: (owner: NetworkPort, twin: BLEChannelID)] = [:]
    var bleChannelsIssued = 0
    /// When each node's adapter last reported each other node discovered ("seer>seen").
    var bleLastDiscovered: [String: Duration] = [:]
    /// Dials waiting out the connect timeout: the socket, its node, which of its dials it is, when
    /// it was made.
    var pendingDials: [(socket: Socket, node: NetworkPort, dial: Int, dialedAt: Duration)] = []
    /// How a tie between two radio frames one node wrote at the same instant is carried
    /// (`carryRadios`).
    var radioTieOrder: RadioTieOrder

    /// What the world sees its nodes do, and when that has stopped (WorldQuiet.swift).
    let activity = WorldActivity()
    /// The LXMF stamp searches of the messengers made from now on; nil, the real ones. Counted
    /// like the real ones (`WorldActivity.counting`). `WorldDeterminismTests` makes one that takes
    /// real time.
    var stampGenerator: LXMFStampGenerator?
    /// The recording on when the world was made (`WorldRecording`), if any.
    private let recording = WorldRecording.sink
    /// `clock` as the nodes sleep on it (see `WorldClock`).
    let worldClock: WorldClock

    init(radioTieOrder: RadioTieOrder = .processDefault) {
        epoch = clock.now
        worldClock = WorldClock(base: clock, activity: activity)
        self.radioTieOrder = radioTieOrder
        // Before any store exists: each `TestStore` keeps the executor setting it found and puts it
        // back when released, so every store of the world finds it on (WorldQuiet.swift).
        MainSerial.keep()
    }

    /// Virtual time since the world began. Zero means no timer of any node has had to fire.
    var elapsed: Duration { epoch.duration(to: clock.now) }

    var now: Date {
        let d = elapsed.components
        return MessagingWorld.base.addingTimeInterval(Double(d.seconds) + Double(d.attoseconds) / 1e18)
    }

    // MARK: Building nodes

    func newLinkLocal() -> String {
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
                            clock: worldClock, epoch: epoch, reconnectOnDrop: reconnectOnDrop,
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
            Tapped(base: LXMFNode(), tap: { action in
                       wiring.activity.note()
                       journal.record(action)
                       if MessagingWorld.tracing {
                           print("TRACE \(wiring.epoch.duration(to: wiring.clock.now)) act \(name) \(String(describing: action).prefix(160))")
                       }
                   },
                   after: { state in
                       journal.sampleAttempts(state.router.pendingDeliveries)
                       journal.sampleLinkKeys(state.endpoint.linkPlane.links)
                       journal.sampleSenderTransfers(state.endpoint.linkPlane.links)
                   })
        } withDependencies: {
            wiring.apply(&$0)
            if let generator = stampGenerator {
                $0.lxmfStampGenerator = WorldActivity.counting(generator, wiring.activity)
            }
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
    ///
    /// `configure` edits the node's state before its store is made (its limits, for one).
    func propagationHost(_ name: String, on media: Set<Medium> = [.hub],
                         reconnectingUplinks: Bool = false,
                         reenablesNodeModeOnReconnect: Bool = false,
                         ignoresClientLimit: Bool = false,
                         configure: (inout LXMFServiceNode.State) -> Void = { _ in }) -> PropagationHost {
        let port = makePort(name, media, linkLocal: newLinkLocal(), reconnectOnDrop: reconnectingUplinks)
        let identity = Identity()
        var state = LXMFServiceNode.State(identity: identity, endpoint: endpoint(port), targetStampCost: 1)
        configure(&state)
        let stored = LockIsolated(0)
        let served = LockIsolated(0)
        let connected = LockIsolated<[InterfaceID]>([])
        let wiring = port.wiring
        let store = TestStore(initialState: state) {
            Tapped(base: NodeIgnoringClientLimit(ignoresClientLimit: ignoresClientLimit)) { action in
                wiring.activity.note()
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
            // Every action is activity the world sees (WorldQuiet.swift).
            Tapped(base: TransportEndpoint()) { _ in wiring.activity.note() }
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
        // A radio paces what it sends, so the announces take virtual time to cross: run until every
        // node knows a path to every other it shares a paced medium with, or the cap.
        let cap = nodes.map { Self.introductionCap($0.port.media) }.max() ?? 0
        guard cap > 0 else { return }
        let pairs = nodes.flatMap { a in
            nodes.filter { b in a !== b && !a.port.media.intersection(b.port.media).filter(\.isPaced).isEmpty }
                .map { (a, $0) }
        }
        await advance(upTo: cap, until: { pairs.allSatisfy { $0.0.hasPath(to: $0.1) } })
    }

    /// The most virtual seconds a node's launch and introduction announces (up to four, queued back
    /// to back) can take to cross its slowest paced medium, each announce taken at the largest
    /// packet (500 bytes) so a ratchet and a long name cannot outgrow it: zero on TCP and the LAN.
    static func introductionCap(_ media: Set<Medium>) -> Int {
        let announces = 4, largest = 500
        return media.map { medium -> Int in
            switch medium {
            case .hub, .uplink, .lan, .tcpServer: return 0
            case .ble: return 5
            case let .meshtastic(preset):
                let fragments = (largest + 199) / 200
                return announces * fragments * MeshtasticModemPreset.fragmentDelayMilliseconds(preset.rawValue) / 1000 + 2
            case .meshCore:
                let fragments = (largest + 147) / 148
                let delay = MeshCoreLinkPacing.fragmentDelaySeconds(WorldRadio.meshCoreParams)
                return Int((Double(announces * fragments) * delay).rounded(.up)) + 2
            case .rnode:
                let airtime = WorldRadio.rnodeAirtime(largest).components
                return Int((Double(announces) * (Double(airtime.seconds) + Double(airtime.attoseconds) / 1e18)).rounded(.up)) + 2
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
        let fresh = makeMessenger(old.name, identity: old.identity, media: old.port.media, uplinkTo: old.port.uplinkTo,
                                  dialing: old.port.dialsListener, linkLocal: old.port.wiring.linkLocal, ratchets: old.ratchets,
                                  reconnects: old.reconnects, announcesOnReconnect: old.announcesOnReconnect,
                                  quietAnnounces: old.quietAnnounces, configure: old.configure)
        // The same device: a source-address fault it had, it still has.
        fresh.port.lanSourceOverride = old.port.lanSourceOverride
        return fresh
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
        for socket in port.wiring.socketsInOrder where socket.role == .uplink {
            socket.down.setValue(true)
            socket.up.setValue(false)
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
            if carryDeaths(of: sender) { moved = true }
            if carryDials(of: sender) { moved = true }
            for socket in sender.wiring.socketsInOrder {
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
                        // To the listener, on this socket's connection, if both its ends are open.
                        guard let current = socketConns[ObjectIdentifier(socket)],
                              serverConns[name]?[current.conn] != nil,
                              let target = ports.first(where: { $0.name == name && $0.listens }),
                              target.onAir(.tcpServer) else { continue }
                        if target.wiring.listener.deliver(.data(TCPConnID(current.conn), frame)) {
                            target.noteHeard(on: .tcpServer, from: sender.name)
                        }
                        await activity.quiet()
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
                    trace("tcp \(sender.name)>\(receivers.map(\.port.name)) \(carriedFrame.count)B")
                    await activity.quiet()
                }
            }
            let datagrams = sender.wiring.lanOut.value
            while sender.lanCarried < datagrams.count {
                let datagram = datagrams[sender.lanCarried]
                sender.lanCarried += 1
                moved = true
                guard sender.reachable, !sender.offLAN else { continue }
                let source = sender.lanSourceOverride ?? sender.wiring.linkLocal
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
                switch datagram {
                case .multicast: trace("lan \(sender.name) multicast")
                case let .unicast(addr, port, payload):
                    trace("lan \(sender.name)>\(addr):\(port) \(payload.count)B")
                }
                await activity.quiet()
            }
            if await carryListener(of: sender) { moved = true }
            if await carryRadios(of: sender) { moved = true }
            if await carryBLE(of: sender) { moved = true }
        }
        if carryPendingDials() { moved = true }
        if carryBLEDiscovery() { moved = true }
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
            // `T8_SILENT_HOST` set (harness mutation) makes every host silent, as
            // `announcesOnReconnect: false` does for one.
            let connected = node.takeConnectedInterfaces()
            guard node.announcesOnReconnect, ProcessInfo.processInfo.environment["T8_SILENT_HOST"] == nil,
                  node.port.online,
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

    /// Diagnosis: with `WORLD_TRACE` set, every frame, datagram and radio frame the world carries and
    /// every action a messenger reduces is printed, with its virtual time (TRACE lines).
    nonisolated static let tracing = ProcessInfo.processInfo.environment["WORLD_TRACE"] != nil

    /// What the world carried, in order, with when: printed under `WORLD_TRACE`, recorded while a
    /// `WorldRecording` is on (`WorldDeterminismTests` compares two runs' records).
    func trace(_ line: @autoclosure () -> String) {
        guard Self.tracing || recording != nil else { return }
        let entry = "\(elapsed) \(line())"
        recording?.withValue { $0.append(entry) }
        if Self.tracing { print("TRACE \(entry)") }
    }

    /// Run the network until it is quiet (`WorldActivity.quiet()`, WorldQuiet.swift): nothing the
    /// nodes are doing is still going, nothing written is left to carry, and no host has anything
    /// left to do. Virtual time does not pass. A stamp search, work a node does in real time, is
    /// waited for, so it takes no virtual time. Before Task 11e a step ended after four idle passes
    /// 300 µs apart in real time, and what was still in flight then ran after the clock had moved
    /// on (review F-1).
    ///
    /// With `stopWhen`, stops as soon as it holds after a pass of carrying, instead of running to
    /// quiet: the way to act in the middle of an exchange that would otherwise finish in one go.
    func settle(stopWhen: (() -> Bool)? = nil) async {
        while true {
            await activity.quiet()
            var moved = await carry()
            if await drain() { moved = true }
            if let stopWhen, stopWhen() { return }
            if !moved { return }
        }
    }

    /// Run the network, without virtual time passing, until it is quiet; whether `done` then holds.
    /// A quiet network does nothing more until time passes, so one settle decides it. `timeout` is
    /// no longer used (it bounded a real-time wait before Task 11e).
    @discardableResult
    func run(until done: () -> Bool, timeout: Duration = .seconds(20), promptly: Bool = false) async -> Bool {
        if promptly {
            await withoutActuallyEscaping(done) { await settle(stopWhen: $0) }
            if done() { return true }
        }
        await settle()
        return done()
    }

    /// Let virtual time pass, `step` seconds at a time, running the network after each step.
    /// Timers still fire in order inside a step, and all that one wakes runs to quiet before time
    /// moves on to the next (`WorldClock.advance`); only the carrying of what they send waits for
    /// the step's end. Use a larger step for a long wait in which nothing has to arrive promptly (waiting out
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
            await worldClock.advance(by: .seconds(now))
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

    /// Let up to `seconds` of virtual time pass, 1 s at a time, stopping as soon as `done` holds.
    /// After each second the network runs to quiet (`settle`), work done off the main actor included.
    ///
    /// With `promptly`, `done` is also checked between passes of carrying frames, so it can be
    /// caught part-way through an exchange that finishes within one second of virtual time.
    @discardableResult
    func advance(upTo seconds: Int, promptly: Bool = false, until done: () -> Bool) async -> Bool {
        if await run(until: done, promptly: promptly) { return true }
        for _ in 0..<seconds {
            await worldClock.advance(by: .seconds(1))
            if await run(until: done, promptly: promptly) { return true }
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

    /// Stop every node, then check how close a chain of work came to being cut by a quiet
    /// (`WorldActivity.reportLongChain`, WorldQuiet.swift).
    func shutDown() async {
        for node in messengers where node.port.online { await node.store.send(.endpoint(.stop)) }
        for host in propagationHosts where host.port.online { await host.store.send(.client(.endpoint(.stop))) }
        for relay in relays where relay.port.online { await relay.store.send(.stop) }
        await settle()
        activity.reportLongChain()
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

    func connect(_ port: NetworkPort) {
        port.online = true
        // A dial to a listener is answered when the world carries it (`carryDials`).
        for socket in port.wiring.socketsInOrder {
            if case .listener = socket.role { continue }
            socket.up.setValue(true)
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
    /// What the host app was told, and what it would have written to disk as it went. Internal (not
    /// fileprivate) so MessengerJournalTests can feed its samplers synthetic states.
    final class Journal: Sendable {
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
        /// Every announce and path request this client's Transport handed an interface, in order,
        /// one entry per interface (`Messenger.controlMark`).
        let controlOut = LockIsolated<[ControlPacket]>([])
        /// Every PROOF packet that reached this client's Transport (context, destination, interface).
        let proofsIn = LockIsolated<[String]>([])
        /// Every LINKREQUEST this client's Transport handed an interface: its destination and packet
        /// hash (one request on three interfaces is one hash), in order (`Messenger.linkRequestMark`).
        let linkRequestsOut = LockIsolated<[(destination: Data, hash: Data)]>([])
        /// Propagated copies the router started uploading to a node (as a Resource or a packet), in order.
        /// (true: as a Resource.)
        let propagatedUploads = LockIsolated<[Bool]>([])
        /// Every link the router asked for (`.requestLink`), by destination, in order.
        let routerLinkAsks = LockIsolated<[Data]>([])
        /// This client's outbound Resources that failed while still ADVERTISED with every
        /// advertisement spent (the first and `ResourceTransfer.Const.maxAdvRetries` resends, reference
        /// Resource.py:132, :590-600): the receiver never asked for a part. A Resource failing any
        /// other way (a mid-transfer timeout, a lost proof, a rejection) is not counted.
        let advertisementsExhausted = LockIsolated(0)
        /// Each outbound transfer's last state seen while it was not failed: whether it was still
        /// advertised with no advertisement left. Read when it fails or disappears.
        let lastAdvertisedSpent = LockIsolated<[UUID: Bool]>([:])

        func sampleSenderTransfers(_ links: IdentifiedArrayOf<LinkSession.State>) {
            // Per outbound transfer: (failed, advertised with no advertisement left).
            var seenNow: [UUID: (failed: Bool, spent: Bool)] = [:]
            for link in links {
                for transfer in link.transfers where transfer.role == .sender {
                    seenNow[transfer.id] = (transfer.status == .failed,
                                            transfer.status == .advertised && transfer.advRetriesLeft == 0)
                }
            }
            let seen = seenNow
            let exhausted = lastAdvertisedSpent.withValue { last -> Int in
                var count = 0
                for (id, spent) in last where seen[id] == nil || seen[id]?.failed == true {
                    if spent { count += 1 }
                    last[id] = nil
                }
                for (id, now) in seen where !now.failed { last[id] = now.spent }
                return count
            }
            if exhausted > 0 { advertisementsExhausted.withValue { $0 += exhausted } }
        }

        /// An announce (`fullAnnounceOf`: its destination, when not a path response) or a path request
        /// (`requested` and `tag`) handed to `interface`.
        struct ControlPacket: Sendable {
            var interface: InterfaceID
            var fullAnnounceOf: Data?
            var requested: Data?
            var tag: Data?
            /// A path request the router asked for as a rediscovery (`.rediscoverPath`: reference's
            /// direct `RNS.Transport.request_path`, LXMRouter.py:3133), not through its debounced
            /// `request_path`.
            var rediscovery = false
        }
        /// Whether the router's most recent path delegate was a rediscovery: the Transport request
        /// it leads to is reduced right after it (`LXMFNode`, `.rediscoverPath` / `.requestPath`).
        let lastPathAskWasRediscovery = LockIsolated(false)

        func sampleAttempts(_ pending: [LXMFRouter.DeliveryKey: LXMFRouter.PendingDelivery]) {
            var seen: [Data: Int] = [:]
            for (key, delivery) in pending where key.leg == .delivery { seen[key.messageHash] = delivery.attempts }
            guard !seen.isEmpty else { return }
            let now = seen
            mostAttempts.withValue { most in
                for (hash, attempts) in now { most[hash] = max(most[hash] ?? 0, attempts) }
            }
        }

        /// Every link's destination and session key, by link id, sampled after every action, so a
        /// link that opens and closes inside one step of the world is still known (`LinkKeys`).
        let linkKeys = LockIsolated<[Data: (destination: Data, key: Data)]>([:])

        func sampleLinkKeys(_ links: IdentifiedArrayOf<LinkSession.State>) {
            let fresh = links.filter { !$0.sessionKey.isEmpty }.map { ($0.linkID, $0.destinationHash, $0.sessionKey) }
            guard !fresh.isEmpty else { return }
            linkKeys.withValue { keys in
                for (id, destination, key) in fresh where keys[id] == nil { keys[id] = (destination, key) }
            }
        }

        func record(_ action: LXMFNode.Action) {
            switch action {
            case let .endpoint(.transport(.received(id, raw))):
                if let packet = Packet(raw: raw), packet.packetType == .proof {
                    let line = "\(packet.context) \(packet.destinationHash.prefix(4).hexString) on \(id.rawValue)"
                    proofsIn.withValue { $0.append(line) }
                }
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
            case .router(.delegate(.rediscoverPath)):
                lastPathAskWasRediscovery.setValue(true)
            case .router(.delegate(.requestPath)):
                lastPathAskWasRediscovery.setValue(false)
            case let .endpoint(.delegate(.ratchetsChanged(_, ring))):
                ratchetRing.setValue(ring)
            case let .endpoint(.linkPlane(.delegate(.transmit(_, raw)))):
                // Link packets leave through the link plane, not Transport's transmit.
                guard let packet = Packet(raw: raw), packet.packetType == .linkRequest else { break }
                let entry = (destination: packet.destinationHash, hash: packet.packetHash)
                linkRequestsOut.withValue { $0.append(entry) }
            case let .router(.delegate(.requestLink(dest))):
                routerLinkAsks.withValue { $0.append(dest) }
            case .router(.delegate(.sendPropagated)):
                propagatedUploads.withValue { $0.append(true) }
            case .router(.delegate(.sendPropagatedPacket)):
                propagatedUploads.withValue { $0.append(false) }
            case let .endpoint(.transport(.delegate(.transmit(id, raw)))):
                guard let packet = Packet(raw: raw) else { break }
                if packet.packetType == .linkRequest {
                    let entry = (destination: packet.destinationHash, hash: packet.packetHash)
                    linkRequestsOut.withValue { $0.append(entry) }
                }
                if packet.packetType == .announce {
                    let full = packet.context != .pathResponse ? packet.destinationHash : nil
                    controlOut.withValue { $0.append(ControlPacket(interface: id, fullAnnounceOf: full)) }
                } else if packet.destinationHash == Transport.pathRequestDestinationHash {
                    let payload = packet.payload
                    let tag = payload.count == Transport.pathRequestLegacyLength
                        ? Data(payload.dropFirst(16).prefix(16)) : Data(payload.dropFirst(32).prefix(16))
                    let rediscovery = lastPathAskWasRediscovery.value
                    controlOut.withValue {
                        $0.append(ControlPacket(interface: id, requested: Data(payload.prefix(16)), tag: tag,
                                                rediscovery: rediscovery))
                    }
                }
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
    let reconnects: Bool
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

    /// How many announces and path requests this client's Transport has handed an interface so far:
    /// a mark for `fullAnnouncesSent(since:)` and `pathRequestsSent(for:since:)`.
    var controlMark: Int { journal.controlOut.value.count }

    /// Full announces (context NONE) of this client's delivery destination its Transport handed an
    /// interface after `mark`, one per interface it went on (whatever the medium).
    func fullAnnouncesSent(since mark: Int) -> Int {
        journal.controlOut.value.dropFirst(mark).filter { $0.fullAnnounceOf == address }.count
    }

    /// Distinct path requests (by their tag) for `destination` this client's Transport sent after
    /// `mark`: one request on three interfaces counts once (reference debounces requests, not copies).
    func pathRequestsSent(for destination: Data, since mark: Int) -> Int {
        Set(journal.controlOut.value.dropFirst(mark).filter { $0.requested == destination }.compactMap(\.tag)).count
    }

    /// The distinct path requests (by tag) for `destination` after `mark`, in the order first sent,
    /// each with whether the router asked for it as a rediscovery (`ControlPacket.rediscovery`).
    func pathRequestKinds(for destination: Data, since mark: Int) -> [Bool] {
        var seen: Set<Data> = []
        var kinds: [Bool] = []
        for entry in journal.controlOut.value.dropFirst(mark) where entry.requested == destination {
            guard let tag = entry.tag, seen.insert(tag).inserted else { continue }
            kinds.append(entry.rediscovery)
        }
        return kinds
    }

    /// The announces and path requests after `mark`, one line each (for diagnosing a run).
    func controlLog(since mark: Int) -> [String] {
        journal.controlOut.value.dropFirst(mark).map { entry in
            if let dest = entry.fullAnnounceOf { return "full announce \(dest.prefix(4).hexString) on \(entry.interface.rawValue)" }
            if let requested = entry.requested { return "path request \(requested.prefix(4).hexString) on \(entry.interface.rawValue)" }
            return "quiet announce on \(entry.interface.rawValue)"
        }
    }

    /// Every PROOF packet that reached this client's Transport, one line each (for diagnosing a run).
    var proofsReceived: [String] { journal.proofsIn.value }

    /// How many LINKREQUESTs this client's Transport has sent so far: a mark for `linkRequestsSent`.
    var linkRequestMark: Int { journal.linkRequestsOut.value.count }

    /// How many links the router has asked for so far: a mark for `routerLinkAsks`.
    var routerLinkAskMark: Int { journal.routerLinkAsks.value.count }

    /// Links the router asked for after `mark`, to `destination` or to any.
    func routerLinkAsks(to destination: Data? = nil, since mark: Int) -> Int {
        journal.routerLinkAsks.value.dropFirst(mark).filter { destination == nil || $0 == destination }.count
    }

    /// Distinct link requests (by packet hash) sent after `mark`, to `destination` or to any.
    func linkRequestsSent(to destination: Data? = nil, since mark: Int) -> Int {
        Set(journal.linkRequestsOut.value.dropFirst(mark)
            .filter { destination == nil || $0.destination == destination }.map(\.hash)).count
    }

    /// Announces of any kind (full, quiet, path responses) this client's Transport handed an
    /// interface after a `controlMark`, one per interface.
    func announcesSent(since mark: Int) -> Int {
        journal.controlOut.value.dropFirst(mark).filter { $0.requested == nil }.count
    }

    /// How many of this client's outbound Resources have failed with every advertisement spent and
    /// no part asked for (`Journal.advertisementsExhausted`).
    var resourcesFailedUnanswered: Int { journal.advertisementsExhausted.value }

    /// Propagated copies the router started uploading to a node so far (`.resource` ones only when
    /// `resources`): a duplicate upload shows as a second.
    func propagatedUploads(resources: Bool) -> Int {
        journal.propagatedUploads.value.filter { !resources || $0 }.count
    }

    /// How many times any interface of this client came up, so far.
    var interfaceUps: Int { journal.ups.value.values.reduce(0, +) }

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

    /// Every link this client held a session key for, by link id, even one that opened and closed
    /// inside one step of the world.
    var sampledLinkKeys: [Data: (destination: Data, key: Data)] { journal.linkKeys.value }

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

/// What a payload is made of, where compression can move a size edge: one byte repeated (bz2 takes
/// it to almost nothing) or seeded random bytes (bz2 cannot shrink it, so a Resource carries every
/// byte).
enum Payload: String, Sendable, CaseIterable, CustomTestStringConvertible {
    case compressible, incompressible
    var testDescription: String { rawValue }
}

extension Messenger {
    /// Content whose message from this client to `recipient`, sent now with no stamp, packs to
    /// exactly `packed` bytes (`LXMessage.packed.count`). `.compressible` is `fill` repeated;
    /// `.incompressible` is random bytes from `seed` (SplitMix64), so the same seed gives the same
    /// bytes in every run. A distinct `fill` or `seed` gives a distinct message at the same size.
    /// Sized like `text(_:to:)`: pack a probe and adjust by the difference (the content's length
    /// prefix can change width on the way).
    func content(packing packed: Int, _ payload: Payload, to recipient: Messenger,
                 fill: UInt8 = UInt8(ascii: "x"), seed: UInt64 = 1) -> Data {
        func make(_ length: Int) -> Data {
            switch payload {
            case .compressible: return Data(repeating: fill, count: length)
            case .incompressible: return SeededBytes.make(length, seed: seed)
            }
        }
        func packedCount(_ length: Int) -> Int {
            LXMessage.create(source: identity, destinationHash: recipient.address,
                             timestamp: world.now.timeIntervalSince1970, title: Data(),
                             content: make(length)).packed.count
        }
        var length = max(0, packed - 120)
        for _ in 0..<6 {
            let count = packedCount(length)
            if count == packed { break }
            length = max(0, length + packed - count)
        }
        precondition(packedCount(length) == packed, "no content packs to \(packed) bytes")
        return make(length)
    }

    /// Send `content` as the app does (`sendMessage`). Returns the message hash the outcomes name.
    @discardableResult
    func send(content: Data, to recipient: Messenger, fallbackToPropagation: Bool = false) async -> Data {
        let message = LXMessage.create(source: identity, destinationHash: recipient.address,
                                       timestamp: world.now.timeIntervalSince1970,
                                       title: Data(), content: content)
        await store.send(.sendMessage(message: message, fallbackToPropagation: fallbackToPropagation))
        await world.settle()
        return message.hash
    }

    /// Send `content` to `recipient` over a link even if it would fit one packet (`.send(…, method:
    /// .direct)`). Returns the hash of the message the node builds (as `sendViaPropagation`).
    @discardableResult
    func sendDirect(content: Data, to recipient: Messenger) async -> Data {
        let hash = LXMessage.create(source: identity, destinationHash: recipient.address,
                                    timestamp: world.now.timeIntervalSince1970,
                                    title: Data(), content: content).hash
        await store.send(.send(destinationHash: recipient.address, title: Data(), content: content, method: .direct))
        await world.settle()
        return hash
    }

    /// Send `content` to `recipient` by its propagation node only (`.sendViaPropagation`, the
    /// explicit propagated send). Returns the hash of the message the node builds: it creates it at
    /// the same virtual time from the same parts, and the hash covers no signature or randomness.
    @discardableResult
    func sendViaPropagation(content: Data, to recipient: Messenger) async -> Data {
        let hash = LXMessage.create(source: identity, destinationHash: recipient.address,
                                    timestamp: world.now.timeIntervalSince1970,
                                    title: Data(), content: content).hash
        await store.send(.sendViaPropagation(destinationHash: recipient.address, title: Data(), content: content))
        await world.settle()
        return hash
    }
}

/// Seeded random bytes (SplitMix64): the same seed gives the same bytes in every run.
enum SeededBytes {
    static func make(_ count: Int, seed: UInt64) -> Data {
        var state = seed &+ 0x9E37_79B9_7F4A_7C15
        var out = Data(capacity: count + 8)
        while out.count < count {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            z ^= z >> 31
            withUnsafeBytes(of: z.littleEndian) { out.append(contentsOf: $0) }
        }
        return out.prefix(count)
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

    /// The push notification service extension of `client`'s phone proves what was pushed to it, before
    /// the app runs, and the push hub routes each proof back through the client's dormant interface
    /// (ReTiCAMsgrCore AppFeature.swift:1698-1708; rns_push/interface.py:283-297, read): for every DATA
    /// packet in `packets` addressed to the client, a packet proof (the packet hash signed with the
    /// client's identity, as `Transport.proveSingle` builds it) arrives at its relay on the relay's
    /// slot for it, and the relay forwards it as Transport does (its reverse table). Returns how
    /// many proofs were handed in. `T8_NO_EXTENSION_PROOF` set (harness mutation) proves nothing.
    ///
    /// What this does not model: the extension's own constraints (time budget, the keys it can read),
    /// a proof that the extension makes but that never reaches the hub, and a ratchet the extension
    /// cannot decrypt with: every DATA packet for the client is proved, decryptable or not.
    @discardableResult
    func extensionProves(_ client: Messenger, _ packets: [Data]) async -> Int {
        guard ProcessInfo.processInfo.environment["T8_NO_EXTENSION_PROOF"] == nil,
              let relay = relays.first(where: { $0.name == client.port.uplinkTo }) else { return 0 }
        var proved = 0
        for raw in packets {
            guard let packet = Packet(raw: raw), packet.packetType == .data,
                  packet.destinationHash == client.address else { continue }
            let hash = packet.packetHash
            let proof = Packet(headerType: .header1, packetType: .proof, transportType: .broadcast,
                               destinationType: .single, context: .none, contextFlag: false, hops: 0,
                               destinationHash: Data(hash.prefix(Packet.addressLength)),
                               transportId: nil, payload: client.identity.sign(hash))
            guard let proofRaw = try? proof.packed() else { continue }
            await relay.store.send(.transport(.received(client.slotAtRelay, proofRaw)))
            proved += 1
        }
        await settle()
        return proved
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
