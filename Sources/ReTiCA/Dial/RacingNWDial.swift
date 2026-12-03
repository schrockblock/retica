#if canImport(Network)
import Foundation
import Network

/// Runs a `DialRace` over real `NWConnection`s: starts the primary leg, races a leg kept off Wi-Fi
/// after `fallbackDelay` (or as soon as the primary fails over Wi-Fi), and hands the caller the
/// first connection to reach `.ready`.
///
/// All state lives on `queue`. Every leg is started on `queue`, and its state handler carries its
/// leg and hops onto `queue`; once a leg has won, the dial has failed or `cancel()` was called,
/// every later callback is ignored. `onWon` and `onFailed` run on `queue`, at most one of them,
/// at most once. The winner keeps running on `queue` with its state handler cleared, so the caller
/// installs its own; a loser is cancelled.
///
/// A leg reporting `.waiting` (connection refused, no route: NWConnection would keep retrying)
/// counts as failed, as `.failed` does, and is cancelled at once.
public final class RacingNWDial: @unchecked Sendable {
    /// How long the primary may stay unconnected over Wi-Fi before the off-Wi-Fi leg starts.
    public static let fallbackDelay: Duration = .seconds(2)

    private let makeConnection: @Sendable (DialLeg) -> NWConnection
    private let fallbackDelay: Duration
    private let isOverWiFi: @Sendable (NWConnection) -> Bool
    private let queue: DispatchQueue

    // Confined to `queue`.
    private var race: DialRace
    private var connections: [DialLeg: NWConnection] = [:]
    private var started = false
    private var done = false
    private var onWon: (@Sendable (NWConnection, DialLeg) -> Void)?
    private var onFailed: (@Sendable (String) -> Void)?

    /// - Parameters:
    ///   - makeConnection: builds a leg's connection, not yet started. For `.offWiFi` it must
    ///     prohibit Wi-Fi (`prohibitedInterfaceTypes = [.wifi]`).
    ///   - fallbackAllowed: false for a host cellular cannot reach (`DialRace.isLocalAddress`).
    ///   - isOverWiFi: whether a leg's path uses, or may use, Wi-Fi.
    ///   - queue: where the legs run and the callbacks are delivered.
    public init(
        makeConnection: @escaping @Sendable (DialLeg) -> NWConnection,
        fallbackAllowed: Bool,
        fallbackDelay: Duration = RacingNWDial.fallbackDelay,
        isOverWiFi: @escaping @Sendable (NWConnection) -> Bool = RacingNWDial.pathMayBeWiFi,
        queue: DispatchQueue
    ) {
        self.makeConnection = makeConnection
        self.race = DialRace(fallbackAllowed: fallbackAllowed)
        self.fallbackDelay = fallbackDelay
        self.isOverWiFi = isOverWiFi
        self.queue = queue
    }

    /// Starts the race. A second call, or one after `cancel()`, does nothing.
    public func start(
        onWon: @escaping @Sendable (NWConnection, DialLeg) -> Void,
        onFailed: @escaping @Sendable (String) -> Void
    ) {
        queue.async { [self] in
            guard !started, !done else { return }
            started = true
            self.onWon = onWon
            self.onFailed = onFailed
            startLeg(.primary)
            queue.asyncAfter(deadline: .now() + Self.dispatchInterval(fallbackDelay)) { [self] in
                guard !done else { return }
                let overWiFi = connections[.primary].map(isOverWiFi) ?? true
                apply(race.handle(.fallbackTimerFired(primaryOverWiFi: overWiFi)))
            }
        }
    }

    /// Cancels every started leg; neither callback runs afterwards. After a leg has won this does
    /// nothing: the winner belongs to the caller.
    public func cancel() {
        queue.async { [self] in
            guard !done else { return }
            finish()
        }
    }

    /// True when the connection's path uses Wi-Fi, or when it has no path yet (it may come to).
    public static func pathMayBeWiFi(_ c: NWConnection) -> Bool {
        c.currentPath?.usesInterfaceType(.wifi) ?? true
    }

    private func startLeg(_ leg: DialLeg) {
        let connection = makeConnection(leg)
        connections[leg] = connection
        connection.stateUpdateHandler = { [self] state in
            queue.async { self.handle(state, of: leg) }
        }
        connection.start(queue: queue)
    }

    private func handle(_ state: NWConnection.State, of leg: DialLeg) {
        guard !done, let connection = connections[leg] else { return }
        switch state {
        case .ready:
            apply(race.handle(.ready(leg)))
        case let .waiting(error):
            legFailed(leg, connection, reason: "waiting: \(error)")
        case let .failed(error):
            legFailed(leg, connection, reason: error.localizedDescription)
        default:
            break
        }
    }

    private func legFailed(_ leg: DialLeg, _ connection: NWConnection, reason: String) {
        let overWiFi = isOverWiFi(connection)
        // Stop NWConnection retrying a `.waiting` leg; the race has given up on it.
        connection.stateUpdateHandler = nil
        connection.cancel()
        apply(race.handle(.failed(leg, reason: reason, overWiFi: overWiFi)))
    }

    private func apply(_ commands: [DialRace.Command]) {
        for command in commands {
            switch command {
            case .startOffWiFi:
                startLeg(.offWiFi)
            case let .cancel(leg):
                connections[leg]?.stateUpdateHandler = nil
                connections[leg]?.cancel()
                connections[leg] = nil
            case let .won(leg):
                guard let winner = connections.removeValue(forKey: leg) else { continue }
                winner.stateUpdateHandler = nil
                let onWon = self.onWon
                finish()
                onWon?(winner, leg)
            case let .failed(reason):
                let onFailed = self.onFailed
                finish()
                onFailed?(reason)
            }
        }
    }

    /// Marks the race done, cancels every leg still held and drops the callbacks, which also
    /// breaks the connection -> handler -> self cycles.
    private func finish() {
        done = true
        for connection in connections.values {
            connection.stateUpdateHandler = nil
            connection.cancel()
        }
        connections = [:]
        onWon = nil
        onFailed = nil
    }

    private static func dispatchInterval(_ duration: Duration) -> DispatchTimeInterval {
        let (seconds, attoseconds) = duration.components
        return .nanoseconds(Int(seconds) * 1_000_000_000 + Int(attoseconds / 1_000_000_000))
    }
}
#endif
