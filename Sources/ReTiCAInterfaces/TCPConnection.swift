import Foundation
import ComposableArchitecture
import ReTiCA
#if canImport(Network)
import Network
#endif

/// Events emitted by a TCP connection.
public enum TCPEvent: Sendable, Equatable {
    case connected
    /// Where the connection came up. The live value yields it right after `.connected`.
    case path(TCPPath)
    case data(Data)
    case disconnected(reason: String?)
    /// This dial is now trying a connection kept off Wi-Fi: the race started its off-Wi-Fi leg, or
    /// the dial itself started off Wi-Fi after a Wi-Fi dial failed (`DialRoute.avoidWiFi`). At most
    /// once per dial, before that dial's `.connected` or `.disconnected`.
    case dialingOffWiFi
}

/// The network a connected socket uses.
public struct TCPPath: Sendable, Equatable {
    /// `"wifi"`, `"cellular"`, `"wired"`, `"loopback"` or `"other"`, from the connection's path.
    public var interface: String
    /// True when the dial kept off Wi-Fi won the race (`RacingNWDial`): the Wi-Fi dial had not
    /// connected within its head start.
    public var viaFallback: Bool

    public init(interface: String, viaFallback: Bool) {
        self.interface = interface
        self.viaFallback = viaFallback
    }
}

/// TCP socket dependency. The live value wraps `NWConnection`; tests inject a mock, with ONE
/// deliberate exception — `TCPConnectionReconnectTests` drives the live value over loopback,
/// because the stale-callback class of defect it pins lives in `NWConnectionActor`'s handling of
/// Network.framework callbacks, which is precisely the layer a mock replaces.
public struct TCPConnection: Sendable {
    public var open: @Sendable (_ host: String, _ port: UInt16) -> AsyncStream<TCPEvent>
    public var send: @Sendable (Data) async -> Void
    public var close: @Sendable () async -> Void

    public init(
        open: @escaping @Sendable (String, UInt16) -> AsyncStream<TCPEvent>,
        send: @escaping @Sendable (Data) async -> Void,
        close: @escaping @Sendable () async -> Void
    ) {
        self.open = open
        self.send = send
        self.close = close
    }
}

extension TCPConnection: DependencyKey {
    public static var liveValue: TCPConnection {
        #if canImport(Network)
        let actor = NWConnectionActor()
        return TCPConnection(
            open: { host, port in
                AsyncStream { continuation in
                    Task { await actor.start(host: host, port: port, continuation: continuation) }
                }
            },
            send: { await actor.send($0) },
            close: { await actor.close() }
        )
        #else
        return TCPConnection(open: { _, _ in .finished }, send: { _ in }, close: {})
        #endif
    }

    public static let testValue = TCPConnection(
        open: unimplemented("TCPConnection.open", placeholder: AsyncStream { $0.finish() }),
        send: unimplemented("TCPConnection.send"),
        close: unimplemented("TCPConnection.close")
    )
}

extension DependencyValues {
    public var tcpConnection: TCPConnection {
        get { self[TCPConnection.self] }
        set { self[TCPConnection.self] = newValue }
    }
}

/// Which network a client dial may use.
///
/// A Wi-Fi network that blocks the hub's port (common on work, school and guest networks) still
/// passes Apple push notifications, so a phone on it shows the alert and never connects (field
/// report 2026-11-18; Qphone again 2026-11-19, three dials on Wi-Fi, none reached the hub). After a
/// dial over Wi-Fi fails before connecting, the next dial keeps off Wi-Fi, which on a phone means
/// cellular; the dial after that may use Wi-Fi again, so a network that comes good is used again.
/// iOS's own Wi-Fi Assist does not cover this: it reacts to a weak signal, not a blocked port.
///
/// Except toward a LAN address (a private, link-local or loopback literal, `isLocalAddress`): a
/// cellular path cannot reach one, so avoiding Wi-Fi there only waits out the connect timeout
/// (15 s) before the next Wi-Fi dial, where reference redials the same route after 5 s (RNS
/// TCPInterface.py:80). A refused dial of a phone's LAN listener whose app had quit cost an iPhone
/// 25 s instead of 5 (IS-33, ruling S42). A hostname that is not a literal address, and a public
/// address, keep the avoidance: the blocked-port case above is a public hub's.
public enum DialRoute: Sendable, Equatable {
    case any
    case avoidWiFi

    /// The route for the next dial, given how the last one (on `route`, to `host`) ended. `host`
    /// nil: not known, treated as a hostname.
    static func next(after route: DialRoute, connected: Bool, overWiFi: Bool, host: String? = nil) -> DialRoute {
        guard route == .any, !connected, overWiFi else { return .any }
        if let host, isLocalAddress(host) { return .any }
        return .avoidWiFi
    }

    /// `host` is a literal IP address only a local network reaches. Kept under this name because
    /// the app's tests cite it; the body lives in `DialRace.isLocalAddress`.
    static func isLocalAddress(_ host: String) -> Bool {
        DialRace.isLocalAddress(host)
    }
}

#if canImport(Network)
/// The TCP settings every live socket uses, client and listener alike: reference's keepalive and
/// user timeout (RNS 1.4.2 Interfaces/TCPInterface.py:84-87, applied at :181-207).
///
/// Without them a connection whose far end vanished silently (the hub dropped it, or a NAT
/// forgot it, while iOS had the app suspended) stayed `.ready` for ever on resume: no probe ever
/// asked, so receive waited on nothing, sends queued without error, and the app showed a
/// connected node that delivered nothing until a fresh launch. With them the dead socket fails
/// within about 30 s and `TCPClientInterface` redials.
enum TCPSocketOptions {
    static let probeAfter = 5       // TCP_PROBE_AFTER: seconds idle before the first probe
    static let probeInterval = 2    // TCP_PROBE_INTERVAL
    static let probes = 12          // TCP_PROBES
    static let userTimeout = 24     // TCP_USER_TIMEOUT: seconds unacknowledged data may wait

    static func parameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = probeAfter
        tcp.keepaliveInterval = probeInterval
        tcp.keepaliveCount = probes
        tcp.connectionDropTime = userTimeout
        return NWParameters(tls: nil, tcp: tcp)
    }

    /// Seconds a client dial may take to connect. Without it a network that silently drops the SYN
    /// kept NWConnection in `.preparing` with no event at all, so the interface sat "connecting"
    /// and never redialled. Reference bounds the first connect too, more tightly
    /// (`INITIAL_CONNECT_TIMEOUT = 5`, RNS 1.4.1 TCPInterface.py:89); a phone's first connect over
    /// cellular can take several seconds, so this allows more.
    static let connectTimeout = 15

    /// A client dial's settings: `parameters()` plus the connect timeout, kept off Wi-Fi when the
    /// route says so.
    static func clientParameters(route: DialRoute) -> NWParameters {
        let parameters = self.parameters()
        if let tcp = parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.connectionTimeout = connectTimeout
        }
        if route == .avoidWiFi { parameters.prohibitedInterfaceTypes = [.wifi] }
        return parameters
    }
}

/// Holds the current NWConnection so `send`/`close` act on it. One active connection per instance.
///
/// A dial runs through a `RacingNWDial`: the primary leg on the current `route`, and, toward a
/// host that is not a LAN address while the route is `.any`, a leg kept off Wi-Fi that starts if
/// the primary has not connected over Wi-Fi within `RacingNWDial.fallbackDelay`. The winner is
/// adopted here (`won`); `connection` is nil until then. Internal, not private, so
/// `TCPConnectionReconnectTests` can order `start` and `close` and hand it a stale win.
actor NWConnectionActor {
    private var connection: NWConnection?
    private var continuation: AsyncStream<TCPEvent>.Continuation?
    /// The dial in flight, until it is won or fails. `close` and a superseding `start` cancel it.
    private var race: RacingNWDial?
    /// Whether the current dial's primary leg may have been over Wi-Fi, as the race last judged it
    /// (at its fallback delay, and when it failed). Read by `endOfDial` when the race fails. It
    /// cannot be read from the primary then: the race cancels a failed leg before reporting, and a
    /// cancelled NWConnection's `currentPath` is nil. nil: the race never judged it.
    private var primaryOverWiFi: LockIsolated<Bool?>?
    /// Where every leg runs and the race delivers its outcome. The race needs a serial queue.
    private let queue = DispatchQueue(label: "ReTiCA.NWConnectionActor.dial")

    /// Identifies which connection a callback belongs to.
    ///
    /// `liveValue` builds ONE of these actors and captures it in all three closures, so every
    /// reconnect reuses this instance. Network.framework delivers callbacks asynchronously and they
    /// hop onto the actor via `Task {}`, while `start` runs to completion without a suspension
    /// point — so the `cancel()` below cannot be observed until AFTER the new continuation is
    /// installed. Without this generation check the cancelled connection's `.cancelled` callback
    /// ran `continuation?.finish()` on whatever it found, which by then was the NEW stream: the new
    /// socket connected, `.ready` yielded into a finished continuation, every inbound byte was
    /// dropped, and the interface's `for await` loop had already exited so it never saw
    /// `.connected`. `send` kept working (it writes to the new connection), which is what made it
    /// look like a healthy client to the node while the app sat on "Disconnected" for ever.
    ///
    /// Pinned by `TCPConnectionReconnectTests`, which are real-socket tests precisely because a
    /// mocked `TCPConnection` replaces the layer this bug lives in.
    private var generation: UInt64 = 0

    /// The route of the current dial, and the route the next one takes (`DialRoute`). A dial
    /// that fails before connecting sets `nextRoute`; every other ending leaves it `.any`.
    private var route: DialRoute = .any
    private var nextRoute: DialRoute = .any
    private var connected = false
    /// The host the current dial is to: a LAN address never makes the next dial avoid Wi-Fi.
    private var host: String?

    /// What the current dial's connection has carried, for `WireDiagnostics`. From `start` to the
    /// connection's end, which writes it out as one `tcp.end` line.
    struct WireStats: Equatable {
        let generation: UInt64
        let target: String
        let dialedAt: Date
        var connectedAt: Date?
        /// `send` calls that reached a connection, and their bytes.
        var sendCalls = 0
        var bytesQueued = 0
        /// Bytes whose send completed without error: the stack took them (not proof the far end
        /// read them).
        var bytesProcessed = 0
        var sendErrors = 0
        /// `send` calls made while no connection was adopted (the dial still racing): dropped.
        var droppedSends = 0
        var droppedBytes = 0
        var bytesReceived = 0
        var reads = 0
    }
    private(set) var stats: WireStats?

    func start(host: String, port: UInt16, continuation: AsyncStream<TCPEvent>.Continuation) {
        generation &+= 1
        let gen = generation
        endStats("superseded")
        stats = WireStats(generation: gen, target: "\(host):\(port)", dialedAt: Date())
        self.host = host
        route = nextRoute
        nextRoute = .any
        connected = false
        // Tear down any prior dial, connection and stream so a reused actor never leaks a
        // continuation. `race.cancel()` is final: the superseded race reports nothing after it.
        self.continuation?.finish()
        self.race?.cancel()
        self.race = nil
        self.primaryOverWiFi = nil
        self.connection?.cancel()
        self.connection = nil
        self.continuation = continuation
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            continuation.yield(.disconnected(reason: "invalid port")); continuation.finish()
            self.continuation = nil
            endStats("invalid port")
            return
        }
        let endpointHost = NWEndpoint.Host(host)
        let primaryRoute = route
        // The primary is built here, not inside the race, so the race's judgement of whether it
        // is over Wi-Fi can be kept for `endOfDial`.
        let primary = NWConnection(host: endpointHost, port: nwPort,
                                   using: TCPSocketOptions.clientParameters(route: primaryRoute))
        let primaryOverWiFi = LockIsolated<Bool?>(nil)
        self.primaryOverWiFi = primaryOverWiFi
        let race = RacingNWDial(
            makeConnection: { leg in
                switch leg {
                case .primary:
                    primary
                case .offWiFi:
                    NWConnection(host: endpointHost, port: nwPort,
                                 using: TCPSocketOptions.clientParameters(route: .avoidWiFi))
                }
            },
            fallbackAllowed: primaryRoute == .any && !DialRace.isLocalAddress(host),
            isOverWiFi: { connection in
                let overWiFi = RacingNWDial.pathMayBeWiFi(connection)
                if connection === primary { primaryOverWiFi.setValue(overWiFi) }
                return overWiFi
            },
            queue: queue
        )
        self.race = race
        if primaryRoute == .avoidWiFi { continuation.yield(.dialingOffWiFi) }
        race.start(
            onWon: { [weak self] connection, leg in
                Task { await self?.won(connection, leg: leg, generation: gen) }
            },
            onFailed: { [weak self] reason in
                Task { await self?.dialFailed(reason, generation: gen) }
            },
            onOffWiFiStarted: { [weak self] in
                Task { await self?.offWiFiStarted(generation: gen) }
            }
        )
    }

    /// The race started its off-Wi-Fi leg. Said only while this dial is still the current one and
    /// has not connected, so a hop that lands after a later `start`, a `close` or the dial's
    /// outcome is dropped. A dial whose off-Wi-Fi leg fails at once may therefore never report
    /// the event (the next dial is `.avoidWiFi` and reports it up front).
    private func offWiFiStarted(generation gen: UInt64) {
        guard gen == generation, !connected, race != nil else { return }
        continuation?.yield(.dialingOffWiFi)
    }

    /// Adopts the race's winner. `generation` is the dial's: a win that hops onto the actor after
    /// a later `start` or a `close` belongs to a superseded dial and is cancelled, never adopted
    /// (it would announce a second `.connected` on the current stream).
    func won(_ winner: NWConnection, leg: DialLeg, generation gen: UInt64) {
        guard gen == generation else {
            winner.stateUpdateHandler = nil
            winner.cancel()
            return
        }
        race = nil
        primaryOverWiFi = nil
        connection = winner
        winner.stateUpdateHandler = { [weak self] state in
            Task { await self?.handleState(state, generation: gen) }
        }
        connected = true
        // The race cleared its handler on handover, so a state change between then and the line
        // above reached no handler and is not replayed: look for one now.
        switch winner.state {
        case .failed, .cancelled, .waiting:
            handleState(winner.state, generation: gen)
            return
        default:
            break
        }
        let path = Self.path(of: winner, leg: leg)
        noteConnected(winner, leg: leg, path: path, generation: gen)
        continuation?.yield(.connected)
        continuation?.yield(.path(path))
        receiveNext(generation: gen)
    }

    /// Every leg of the dial failed before connecting.
    private func dialFailed(_ reason: String, generation gen: UInt64) {
        guard gen == generation else { return }
        race = nil
        let text = endOfDial(reason)
        continuation?.yield(.disconnected(reason: text))
        continuation?.finish()
        primaryOverWiFi = nil
        endStats("dialFailed(\(text))")
    }

    // MARK: Wire diagnostics

    /// Records the adoption and says where the socket came up: the local address is what the hub's
    /// log names for this connection.
    private func noteConnected(_ winner: NWConnection, leg: DialLeg, path: TCPPath, generation gen: UInt64) {
        guard var current = stats, current.generation == gen else { return }
        let now = Date()
        current.connectedAt = now
        stats = current
        guard WireDiagnostics.isEnabled else { return }
        let local = winner.currentPath?.localEndpoint.map { "\($0)" } ?? "?"
        let remote = winner.currentPath?.remoteEndpoint.map { "\($0)" } ?? "?"
        WireDiagnostics.log("tcp.up gen=\(gen) to=\(current.target) leg=\(leg) via=\(path.interface) "
            + "local=\(local) remote=\(remote) dialMs=\(Self.ms(from: current.dialedAt, to: now))")
    }

    /// Writes the current connection's counters out as one `tcp.end` line and forgets them. Called
    /// once per connection, at whichever end comes first; later calls find nothing.
    private func endStats(_ why: String) {
        guard let ended = stats else { return }
        stats = nil
        guard WireDiagnostics.isEnabled else { return }
        let now = Date()
        let upMs = ended.connectedAt.map { String(Self.ms(from: $0, to: now)) } ?? "-"
        WireDiagnostics.log("tcp.end gen=\(ended.generation) to=\(ended.target) why=\(why) upMs=\(upMs) "
            + "sendCalls=\(ended.sendCalls) queued=\(ended.bytesQueued) processed=\(ended.bytesProcessed) "
            + "sendErrors=\(ended.sendErrors) dropped=\(ended.droppedSends)/\(ended.droppedBytes) "
            + "rx=\(ended.bytesReceived) reads=\(ended.reads)")
    }

    private func sendCompleted(bytes: Int, error: NWError?, generation gen: UInt64) {
        guard gen == generation, var current = stats, current.generation == gen else { return }
        if let error {
            current.sendErrors += 1
            if current.sendErrors <= 3 {
                WireDiagnostics.log("tcp.sendError gen=\(gen) to=\(current.target) bytes=\(bytes) error=\(error)")
            }
        } else {
            current.bytesProcessed += bytes
        }
        stats = current
    }

    private static func ms(from start: Date, to end: Date) -> Int {
        Int((end.timeIntervalSince(start) * 1000).rounded())
    }

    /// Where `connection` came up, for `TCPEvent.path`.
    private static func path(of connection: NWConnection, leg: DialLeg) -> TCPPath {
        let interface: String
        if let path = connection.currentPath {
            if path.usesInterfaceType(.wifi) {
                interface = "wifi"
            } else if path.usesInterfaceType(.cellular) {
                interface = "cellular"
            } else if path.usesInterfaceType(.wiredEthernet) {
                interface = "wired"
            } else if path.usesInterfaceType(.loopback) {
                interface = "loopback"
            } else {
                interface = "other"
            }
        } else {
            interface = "other"
        }
        return TCPPath(interface: interface, viaFallback: leg == .offWiFi)
    }

    /// The adopted connection's state after the dial. `.ready` was handled by `won`.
    private func handleState(_ state: NWConnection.State, generation gen: UInt64) {
        // A callback from a superseded connection. Its stream was already finished by `start`;
        // acting on it here would corrupt the CURRENT connection's stream.
        guard gen == generation else { return }
        switch state {
        case let .failed(error):
            let text = endOfDial(error.localizedDescription)
            continuation?.yield(.disconnected(reason: text))
            continuation?.finish()
            endStats("failed(\(text))")
        case let .waiting(error):
            // `.waiting` means "cannot connect right now, will keep retrying internally" — it is
            // what NWConnection reports for connection-refused and no-route, NOT `.failed`. It was
            // previously swallowed by `default:`, so an unreachable node produced NO event at all:
            // the interface sat in `.connecting` for ever, the UI never updated, and because the
            // reconnect is armed only by `.disconnected` no retry was ever scheduled.
            //
            // Surfacing it as a drop hands retry to `TCPClientInterface`, which bounds it with
            // `reconnectDelay` — so this fail-fast has a rate limiter rather than becoming a spin.
            // Reference RNS bounds the same case with `INITIAL_CONNECT_TIMEOUT` (TCPInterface.py).
            let text = endOfDial("waiting: \(error)")
            continuation?.yield(.disconnected(reason: text))
            continuation?.finish()
            endStats("waiting(\(text))")
        case .cancelled:
            continuation?.finish()
            endStats("cancelled")
        default:
            break
        }
    }

    /// Sets the next dial's route from how this one ended and says so in the drop's reason, which
    /// the app's dial history records.
    ///
    /// Before connecting, `overWiFi` is whether the primary leg's path may have been Wi-Fi, as the
    /// race judged it when the leg failed (`RacingNWDial.pathMayBeWiFi`: no path yet counts as
    /// Wi-Fi); after, it is not read (`DialRoute.next` returns `.any`).
    private func endOfDial(_ reason: String) -> String {
        let overWiFi: Bool
        if connected {
            overWiFi = connection?.currentPath?.usesInterfaceType(.wifi) ?? false
        } else {
            overWiFi = primaryOverWiFi?.value ?? true
        }
        nextRoute = DialRoute.next(after: route, connected: connected, overWiFi: overWiFi, host: host)
        var text = route == .avoidWiFi ? "\(reason) (off Wi-Fi)" : reason
        if nextRoute == .avoidWiFi { text += "; next dial avoids Wi-Fi" }
        return text
    }

    private func receiveNext(generation gen: UInt64) {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            Task { await self?.handleReceive(data: data, isComplete: isComplete, error: error, generation: gen) }
        }
    }

    private func handleReceive(data: Data?, isComplete: Bool, error: NWError?, generation gen: UInt64) {
        // Same staleness rule as `handleState`: a receive completion for a superseded connection
        // must not yield into — or finish — the current connection's stream.
        guard gen == generation else { return }
        if let data, !data.isEmpty {
            if var current = stats, current.generation == gen {
                if current.reads == 0, WireDiagnostics.isEnabled {
                    let upMs = current.connectedAt.map { String(Self.ms(from: $0, to: Date())) } ?? "-"
                    WireDiagnostics.log("tcp.firstRx gen=\(gen) to=\(current.target) bytes=\(data.count) "
                        + "afterUpMs=\(upMs) processedBefore=\(current.bytesProcessed)")
                }
                current.reads += 1
                current.bytesReceived += data.count
                stats = current
            }
            continuation?.yield(.data(data))
        }
        if let error {
            continuation?.yield(.disconnected(reason: error.localizedDescription)); continuation?.finish()
            endStats("rxError(\(error.localizedDescription))")
            return
        }
        if isComplete {
            continuation?.yield(.disconnected(reason: nil)); continuation?.finish()
            endStats("eof")
            return
        }
        receiveNext(generation: gen)
    }

    func send(_ data: Data) {
        guard let connection else {
            // Nothing adopted yet (the dial is racing) or already closed: the bytes go nowhere.
            if var current = stats {
                current.droppedSends += 1
                current.droppedBytes += data.count
                stats = current
            }
            return
        }
        guard WireDiagnostics.isEnabled, var current = stats, current.generation == generation else {
            connection.send(content: data, completion: .contentProcessed { _ in })
            return
        }
        current.sendCalls += 1
        current.bytesQueued += data.count
        stats = current
        let gen = generation, count = data.count
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            Task { await self?.sendCompleted(bytes: count, error: error, generation: gen) }
        })
    }

    func close() {
        endStats("closed")
        // Bump the generation so any callback still in flight for the connection being closed is
        // rejected rather than acting on a later connection's stream.
        generation &+= 1
        race?.cancel()
        race = nil
        primaryOverWiFi = nil
        connection?.cancel()
        continuation?.finish()
        continuation = nil
        connection = nil
        // A route chosen because a dial failed must not outlive a close. Otherwise the first dial
        // after a foreground, hours later on a good network, starts off Wi-Fi, reports
        // `.dialingOffWiFi`, and stays on cellular for the connection's life. On a truly blocking
        // network the cost of starting over is only the 2 s race.
        route = .any
        nextRoute = .any
    }
}
#endif
