import Foundation
import ComposableArchitecture
#if canImport(Network)
import Network
#endif

/// Events emitted by a TCP connection.
public enum TCPEvent: Sendable, Equatable {
    case connected
    case data(Data)
    case disconnected(reason: String?)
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

    /// `host` is a literal IP address only a local network reaches: IPv4 10/8, 172.16/12, 192.168/16,
    /// 169.254/16 (link-local) and 127/8 (loopback); IPv6 fe80::/10 (link-local), fc00::/7 (unique
    /// local) and ::1. Brackets and an IPv6 zone (`%en0`) are ignored. A hostname is not one.
    static func isLocalAddress(_ host: String) -> Bool {
        var text = host
        if text.hasPrefix("["), text.hasSuffix("]") { text = String(text.dropFirst().dropLast()) }
        if let zone = text.firstIndex(of: "%") { text = String(text[..<zone]) }
        var v4 = in_addr()
        if inet_pton(AF_INET, text, &v4) == 1 {
            let b = withUnsafeBytes(of: v4.s_addr) { Array($0) }   // network byte order
            return b[0] == 10 || (b[0] == 172 && (b[1] & 0xF0) == 16) || (b[0] == 192 && b[1] == 168)
                || (b[0] == 169 && b[1] == 254) || b[0] == 127
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, text, &v6) == 1 {
            let b = withUnsafeBytes(of: v6) { Array($0) }
            let loopback = b[0..<15].allSatisfy { $0 == 0 } && b[15] == 1
            return (b[0] == 0xFE && (b[1] & 0xC0) == 0x80) || (b[0] & 0xFE) == 0xFC || loopback
        }
        return false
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
private actor NWConnectionActor {
    private var connection: NWConnection?
    private var continuation: AsyncStream<TCPEvent>.Continuation?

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

    func start(host: String, port: UInt16, continuation: AsyncStream<TCPEvent>.Continuation) {
        generation &+= 1
        let gen = generation
        self.host = host
        route = nextRoute
        nextRoute = .any
        connected = false
        // Tear down any prior connection/stream so a reused actor never leaks a continuation.
        self.continuation?.finish()
        self.connection?.cancel()
        self.continuation = continuation
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            continuation.yield(.disconnected(reason: "invalid port")); continuation.finish()
            self.continuation = nil
            return
        }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort,
                                using: TCPSocketOptions.clientParameters(route: route))
        self.connection = conn
        conn.stateUpdateHandler = { [weak self] state in
            Task { await self?.handleState(state, generation: gen) }
        }
        conn.start(queue: .global(qos: .userInitiated))
    }

    private func handleState(_ state: NWConnection.State, generation gen: UInt64) {
        // A callback from a superseded connection. Its stream was already finished by `start`;
        // acting on it here would corrupt the CURRENT connection's stream.
        guard gen == generation else { return }
        switch state {
        case .ready:
            connected = true
            continuation?.yield(.connected)
            receiveNext(generation: gen)
        case let .failed(error):
            continuation?.yield(.disconnected(reason: endOfDial(error.localizedDescription)))
            continuation?.finish()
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
            continuation?.yield(.disconnected(reason: endOfDial("waiting: \(error)")))
            continuation?.finish()
        case .cancelled:
            continuation?.finish()
        default:
            break
        }
    }

    /// Sets the next dial's route from how this one ended and says so in the drop's reason, which
    /// the app's dial history records.
    private func endOfDial(_ reason: String) -> String {
        let overWiFi = connection?.currentPath?.usesInterfaceType(.wifi) ?? false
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
        if let data, !data.isEmpty { continuation?.yield(.data(data)) }
        if let error {
            continuation?.yield(.disconnected(reason: error.localizedDescription)); continuation?.finish(); return
        }
        if isComplete {
            continuation?.yield(.disconnected(reason: nil)); continuation?.finish(); return
        }
        receiveNext(generation: gen)
    }

    func send(_ data: Data) {
        connection?.send(content: data, completion: .contentProcessed { _ in })
    }

    func close() {
        // Bump the generation so any callback still in flight for the connection being closed is
        // rejected rather than acting on a later connection's stream.
        generation &+= 1
        connection?.cancel()
        continuation?.finish()
        continuation = nil
        connection = nil
    }
}
#endif
