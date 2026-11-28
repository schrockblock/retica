import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCAInterfaces
@testable import ReTiCATransport

// The world's drivers for the media beyond TCP and the LAN (see the header of
// MessagingWorld.swift), and the carrying that moves what they were handed.

/// One node's radio of one kind, as its driver sees it: the sessions the interface started, and
/// what it put on the air.
final class RadioLink<Event: Sendable>: Sendable {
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
enum BLECall: Sendable {
    case readIdentity(BLEPeerHandle)
    case openChannel(BLEPeerHandle)
    case send(BLEChannelID, [Data])
    case close(BLEChannelID)
    case stop
}

/// One node's BLE adapter, as its driver sees it.
final class BLELink: Sendable {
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
final class ListenerLink: Sendable {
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
    /// How long after a peer falls silent CoreBluetooth reports `didDisconnect` (the link
    /// supervision timeout), after which the adapter closes the channel (FCBDriverAdapter.swift:359-368)
    /// and the endpoint reports the peer offline. AN ASSUMPTION: no value appears in the code or its
    /// docs; 6 s is the longest supervision timeout Apple's accessory guidelines allow (2-6 s).
    static let bleSupervisionTimeout: Duration = .seconds(6)

    /// How long an RNode takes to put `bytes` on the air at `rnodeParams`.
    static func rnodeAirtime(_ bytes: Int) -> Duration {
        .nanoseconds(Int64(bytes) * 8 * 1_000_000_000 / Int64(rnodeParams.bitrate))
    }
}

/// How the world breaks a tie between two frames one node wrote on two of its radios at the same
/// virtual instant (`MessagingWorld.carryRadios`). The real world leaves that order open (two radios
/// transmit at once; either copy can arrive first), so a scenario whose result depends on it asserts
/// each order (InterfaceTransitionMatrixTests, `TransitionTieCells`). The two orders reverse each
/// other, so every pair of radios is seen both ways.
enum RadioTieOrder: String, CaseIterable, Sendable, CustomTestStringConvertible {
    /// Meshtastic, then MeshCore, then RNode. The default.
    case meshtasticMeshCoreRNode
    /// RNode, then MeshCore, then Meshtastic.
    case rnodeMeshCoreMeshtastic

    /// The order every world of this process starts with: `T8_RADIO_TIE_ORDER` names one (a whole
    /// matrix run under the other order: `T8_RADIO_TIE_ORDER=rnodeMeshCoreMeshtastic`), else the default.
    static var processDefault: RadioTieOrder {
        ProcessInfo.processInfo.environment["T8_RADIO_TIE_ORDER"].flatMap(RadioTieOrder.init(rawValue:))
            ?? .meshtasticMeshCoreRNode
    }

    /// Where `medium` comes in this order (lower first). Not a radio: after every radio.
    func rank(_ medium: Medium) -> Int {
        let forward: Int = switch medium {
        case .meshtastic: 0
        case .meshCore: 1
        case .rnode: 2
        case .hub, .uplink, .lan, .tcpServer, .ble: 3
        }
        guard forward < 3 else { return 3 }
        return self == .meshtasticMeshCoreRNode ? forward : 2 - forward
    }

    var testDescription: String { rawValue }
}

/// The TCP timing every live socket uses (`TCPSocketOptions`, TCPConnection.swift:93-114).
enum WorldTCP {
    /// An idle connection whose peer is silent fails after the first probe (5 s idle) and 12
    /// unanswered probes 2 s apart.
    static let keepaliveGivesUp = 5 + 12 * 2
    /// One with unacknowledged data fails after this (`TCP_USER_TIMEOUT`).
    static let userTimeout = 24
    /// A client dial that gets no answer fails after this.
    static let connectTimeout = 15
}

// MARK: Carrying the media

extension MessagingWorld {
    // MARK: TCP connections that stop carrying
    //
    // Every live socket, client and listener alike, runs TCP keepalive and a user timeout
    // (`TCPSocketOptions`, TCPConnection.swift:93-106): an idle connection whose peer has gone
    // silent fails after the first probe (5 s idle) and 12 unanswered probes 2 s apart, 29 s; one
    // with data written and unacknowledged fails after 24 s. Each END of a connection judges for
    // itself, from what IT wrote since the connection stopped carrying.

    private func listenerPort(_ name: String) -> NetworkPort? { ports.first { $0.name == name && $0.listens } }

    /// When the connection `socket` (of `node`) stopped carrying, if it is dying of it: either end
    /// silenced on its medium without `keepingConnections`.
    private func cutSince(of socket: Socket, at node: NetworkPort) -> Duration? {
        let mine = node.cutSince(on: socket.medium)
        guard case let .listener(name) = socket.role else { return mine }
        let theirs = listenerPort(name)?.cutSince(on: .tcpServer)
        return [mine, theirs].compactMap { $0 }.min()
    }

    /// The end that has written since `cut` dies at the user timeout, an idle one at the keepalive's.
    private func deathTime(cut: Duration, wroteSince: Bool) -> Duration {
        cut + .seconds(wroteSince ? WorldTCP.userTimeout : WorldTCP.keepaliveGivesUp)
    }

    /// Ends of `sender`'s connections that have stopped carrying long enough die, and the node is
    /// told; a BLE link of a silenced node drops at the supervision timeout.
    func carryDeaths(of sender: NetworkPort) -> Bool {
        var moved = false
        if !sender.isRelay {
            for socket in sender.wiring.socketsInOrder where socket.up.value {
                guard let cut = cutSince(of: socket, at: sender) else { continue }
                let wrote = socket.out.value.contains { $0.at >= cut }
                guard elapsed >= deathTime(cut: cut, wroteSince: wrote) else { continue }
                moved = true
                socket.up.setValue(false)
                socket.down.setValue(true)
                // This end only: the listener's end of a dial dies by its own clock (below).
                socketConns[ObjectIdentifier(socket)] = nil
                socket.input.yield(.disconnected(reason: "keepalive gave up"))
                let medium = socket.medium
                if sender.silenceEndsWhenSocketDies.remove(medium) != nil {
                    sender.silenced.remove(medium)
                    sender.silencedAt[medium] = nil
                }
            }
        }
        if sender.listens {
            for (conn, entry) in (serverConns[sender.name] ?? [:]).sorted(by: { $0.key < $1.key }) {
                let cuts = [sender.cutSince(on: .tcpServer), entry.dialer.cutSince(on: .tcpServer)].compactMap { $0 }
                guard let cut = cuts.min() else { continue }
                let wrote = sender.wiring.listener.sends.value.contains { $0.conn.rawValue == conn && $0.at >= cut }
                guard elapsed >= deathTime(cut: cut, wroteSince: wrote) else { continue }
                moved = true
                serverConns[sender.name]?[conn] = nil
                sender.wiring.listener.deliver(.closed(TCPConnID(conn), reason: "keepalive gave up"))
            }
        }
        if sender.media.contains(.ble), let cut = sender.cutSince(on: .ble),
           elapsed >= cut + WorldRadio.bleSupervisionTimeout {
            let mine = bleChannelEnds(of: sender)
            if !mine.isEmpty { moved = true }
            for id in mine { closeBLEChannel(id, reason: "supervision timeout") }
        }
        return moved
    }

    // MARK: Dials

    private enum DialAnswer { case connect, refuse, wait }

    /// How a dial of `socket` by `node` goes now. Into a silent network (the dialer, or the listener
    /// it dials, silenced; or the dialer taken off the medium) it waits: the SYN is lost and is
    /// retried until the connect timeout. A dial to a listener that is reachable but not listening is
    /// refused at once. Segment and uplink dials otherwise connect (the hub always answers).
    private func dialAnswer(_ socket: Socket, of node: NetworkPort) -> DialAnswer {
        let medium = socket.medium
        if node.silenced.contains(medium) || node.taken.contains(medium) { return .wait }
        guard case let .listener(name) = socket.role else { return .connect }
        guard let target = listenerPort(name) else { return .refuse }
        if target.silenced.contains(.tcpServer) { return .wait }
        if target.wiring.listener.live.value, target.onAir(.tcpServer), node.onAir(.tcpServer) { return .connect }
        return .refuse
    }

    private func connectDial(_ socket: Socket, of node: NetworkPort) {
        if case let .listener(name) = socket.role, let target = listenerPort(name) {
            connsIssued += 1
            serverConns[name, default: [:]][connsIssued] = (node, socket)
            socketConns[ObjectIdentifier(socket)] = (name, connsIssued)
            target.wiring.listener.deliver(.accepted(TCPConnID(connsIssued)))
        }
        socket.down.setValue(false)
        socket.up.setValue(true)
        socket.input.yield(.connected)
    }

    /// Answer each dial and close a node made, in order. A dial or close ends the connection the
    /// socket had: a listener on the other end is told at once if the FIN can reach it, else its end
    /// lingers until its keepalive gives up.
    func carryDials(of sender: NetworkPort) -> Bool {
        var moved = false
        for socket in sender.wiring.socketsInOrder {
            let dials = socket.dials.value
            var index = sender.dialsCarried[socket.key, default: 0]
            while index < dials.count {
                let opening = dials[index]
                index += 1
                moved = true
                if let current = socketConns.removeValue(forKey: ObjectIdentifier(socket)),
                   let target = listenerPort(current.listener),
                   sender.reachable, !sender.silenced.contains(.tcpServer), target.onAir(.tcpServer),
                   serverConns[current.listener]?.removeValue(forKey: current.conn) != nil {
                    target.wiring.listener.deliver(.closed(TCPConnID(current.conn), reason: nil))
                }
                guard opening else { continue }
                switch dialAnswer(socket, of: sender) {
                case .connect: connectDial(socket, of: sender)
                case .refuse: socket.input.yield(.disconnected(reason: "connection refused"))
                case .wait: pendingDials.append((socket, sender, index - 1, elapsed))
                }
            }
            sender.dialsCarried[socket.key] = index
        }
        return moved
    }

    /// A waiting dial connects once the network carries again (a retried SYN gets through), and
    /// fails `WorldTCP.connectTimeout` after it was made. One superseded by a later dial or close of
    /// its socket is forgotten.
    func carryPendingDials() -> Bool {
        var moved = false
        var still: [(socket: Socket, node: NetworkPort, dial: Int, dialedAt: Duration)] = []
        for pending in pendingDials {
            guard pending.socket.dials.value.count == pending.dial + 1, ports.contains(where: { $0 === pending.node })
            else { moved = true; continue }
            switch dialAnswer(pending.socket, of: pending.node) {
            case .connect:
                moved = true
                connectDial(pending.socket, of: pending.node)
            case .refuse:
                moved = true
                pending.socket.input.yield(.disconnected(reason: "connection refused"))
            case .wait:
                if elapsed >= pending.dialedAt + .seconds(WorldTCP.connectTimeout) {
                    moved = true
                    pending.node.timedOutDials.append((pending.dialedAt, elapsed))
                    pending.socket.input.yield(.disconnected(reason: "connect timed out"))
                } else {
                    still.append(pending)
                }
            }
        }
        pendingDials = still
        return moved
    }

    /// What a listening node wrote to its accepted connections, and the connections it closed or
    /// lost with a stop.
    func carryListener(of sender: NetworkPort) async -> Bool {
        guard sender.listens else { return false }
        var moved = false
        let link = sender.wiring.listener
        let sends = link.sends.value
        while sender.listenerSendsCarried < sends.count {
            let (conn, frame, _) = sends[sender.listenerSendsCarried]
            sender.listenerSendsCarried += 1
            moved = true
            guard sender.onAir(.tcpServer), let entry = serverConns[sender.name]?[conn.rawValue],
                  socketConns[ObjectIdentifier(entry.socket)]?.conn == conn.rawValue,
                  entry.dialer.onAir(.tcpServer) else { continue }
            entry.socket.input.yield(.data(frame))
            entry.dialer.noteHeard(on: .tcpServer, from: sender.name)
            await activity.quiet()
        }
        let closes = link.closes.value
        while sender.listenerClosesCarried < closes.count {
            let conn = closes[sender.listenerClosesCarried]
            sender.listenerClosesCarried += 1
            moved = true
            guard let entry = serverConns[sender.name]?.removeValue(forKey: conn.rawValue) else { continue }
            endDialerSide(entry.socket, conn: conn.rawValue, listener: sender, dialer: entry.dialer,
                          reason: "closed by the server")
        }
        let stops = link.stops.value
        if sender.listenerStopsCarried < stops {
            sender.listenerStopsCarried = stops
            moved = true
            // A stopped listener drops every accepted connection.
            for (conn, entry) in (serverConns.removeValue(forKey: sender.name) ?? [:]).sorted(by: { $0.key < $1.key }) {
                endDialerSide(entry.socket, conn: conn, listener: sender, dialer: entry.dialer,
                              reason: "listener stopped")
            }
        }
        return moved
    }

    /// The listener ended a connection: the dialer is told if the FIN reaches it; otherwise its end
    /// lingers until its own keepalive gives up.
    private func endDialerSide(_ socket: Socket, conn: UInt64, listener: NetworkPort, dialer: NetworkPort,
                               reason: String) {
        guard socketConns[ObjectIdentifier(socket)]?.conn == conn, listener.reachable,
              !listener.silenced.contains(.tcpServer), dialer.onAir(.tcpServer) else { return }
        socketConns[ObjectIdentifier(socket)] = nil
        socket.up.setValue(false)
        socket.input.yield(.disconnected(reason: reason))
    }

    /// What a node put on each of its radios reaches every other node on that channel (the same
    /// medium, so a Meshtastic preset is a channel of its own) that is on the air.
    ///
    /// Across all of the sender's radios, frames are carried in the order they went on the air (by
    /// their virtual write time, `RadioLink.out`), each radio's own frames in the order written. Two
    /// frames written at the same virtual instant on two radios are a tie the real world leaves
    /// open (either can arrive first); the world breaks it by `radioTieOrder`, a fixed, named order,
    /// so a run is reproducible. (Before fix round 2 of Task 11c this iterated `media`, a
    /// `Set<Medium>`, so the tie went by the process's hash seed: review N-1.)
    func carryRadios(of sender: NetworkPort) async -> Bool {
        let radios = sender.media.filter(\.isRadio).sorted { radioTieOrder.rank($0) < radioTieOrder.rank($1) }
        guard !radios.isEmpty else { return false }
        func frames(_ medium: Medium) -> [(frame: Data, at: Duration)] {
            switch medium {
            case .meshtastic: sender.wiring.mesh.out.value
            case .meshCore: sender.wiring.core.out.value
            default: sender.wiring.rnode.out.value
            }
        }
        let written = radios.map(frames)
        var next = radios.map { sender.radioCarried[$0, default: 0] }
        var moved = false
        while true {
            // The radio whose next uncarried frame went on the air first; a tie goes to the radio
            // earlier in `radioTieOrder` (`radios` is sorted by it, and `<` keeps the first).
            var pick: Int?
            for r in radios.indices where next[r] < written[r].count {
                if let p = pick, written[p][next[p]].at <= written[r][next[r]].at { continue }
                pick = r
            }
            guard let r = pick else { break }
            let medium = radios[r]
            let frame = written[r][next[r]].frame
            next[r] += 1
            sender.radioCarried[medium] = next[r]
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
            trace("radio \(medium.testDescription) \(sender.name) \(frame.count)B")
            await activity.quiet()
        }
        return moved
    }

    /// Two nodes' adapters can reach each other: both on the air with BLE running.
    func bleInRange(_ a: NetworkPort, _ b: NetworkPort) -> Bool {
        a !== b && a.onAir(.ble) && b.onAir(.ble) && a.wiring.ble.live.value && b.wiring.ble.live.value
    }

    func blePeer(_ handle: BLEPeerHandle) -> NetworkPort? {
        ports.first { $0.media.contains(.ble) && $0.wiring.ble.handle == handle }
    }

    func newBLEChannel() -> BLEChannelID {
        bleChannelsIssued += 1
        return BLEChannelID(id: UUID(uuidString: String(format: "B1E00000-0000-0000-0000-%012X", bleChannelsIssued))!)
    }

    /// The open channel ends `node` owns, in the order they were issued (`newBLEChannel` numbers
    /// them in a fixed-width hex field, so the UUID strings sort as the numbers do), not in the
    /// Dictionary's hash-seeded order: the order they close in is the order the nodes are told.
    func bleChannelEnds(of node: NetworkPort) -> [BLEChannelID] {
        bleChannels.filter { $0.value.owner === node }.map(\.key).sorted { $0.id.uuidString < $1.id.uuidString }
    }

    /// Both ends of a channel close: each node is told.
    func closeBLEChannel(_ id: BLEChannelID, reason: String? = nil) {
        guard let end = bleChannels.removeValue(forKey: id) else { return }
        if let other = bleChannels.removeValue(forKey: end.twin) {
            other.owner.wiring.ble.deliver(.channelClosed(end.twin, reason: reason ?? "closed by peer"))
        }
        end.owner.wiring.ble.deliver(.channelClosed(id, reason: reason))
    }

    /// Answer the BLE driver calls a node made, in order, as its adapter would: read the peer's
    /// identity, open a GATT channel (the peer sees an inbound channel and our handshake write), send
    /// fragments, close a channel, stop (every channel of the node closes).
    func carryBLE(of sender: NetworkPort) async -> Bool {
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
                var taken = false
                for fragment in fragments where other.owner.wiring.ble.deliver(.channelData(end.twin, fragment)) {
                    taken = true
                }
                if taken { other.owner.noteHeard(on: .ble, from: sender.name) }
            case let .close(channel):
                closeBLEChannel(channel)
            case .stop:
                for id in bleChannelEnds(of: sender) { closeBLEChannel(id) }
            }
            await activity.quiet()
        }
        return moved
    }

    /// Each node's adapter reports every node it can reach, at most once per
    /// `WorldRadio.bleDiscoveryCooldown` per peer, as a scan with duplicates allowed does.
    func carryBLEDiscovery() -> Bool {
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
}
