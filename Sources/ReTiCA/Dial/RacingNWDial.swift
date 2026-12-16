#if canImport(Network)
import Foundation
import Network

/// Runs a `DialRace` over real `NWConnection`s: starts the primary leg, races a leg kept off Wi-Fi
/// after `fallbackDelay` (or as soon as the primary fails over Wi-Fi), and hands the caller the
/// first connection to reach `.ready`.
///
/// All state lives on `queue`. Every leg is started on `queue`, so its state handler, which carries
/// its leg, runs there and is handled at once, with no further hop that could reorder it. Once a
/// leg has won, the dial has failed or `cancel()` was called, every later callback is ignored.
/// `onWon` and `onFailed` run on `queue`, at most one of them, at most once, and never after
/// `cancel()` has returned unless the race was decided before `cancel()` was called. The winner
/// keeps running on `queue` with its state handler cleared, so the caller installs its own; a
/// loser is cancelled. `onOffWiFiStarted` also runs on `queue`, at most once, before either of
/// them (see `start` for its race with `cancel()`).
///
/// A leg reporting `.waiting` (connection refused, no route: NWConnection would keep retrying)
/// counts as failed, as `.failed` does, and is cancelled and forgotten at once.
///
/// The cost: a winning off-Wi-Fi leg prohibits Wi-Fi, so that connection stays on cellular for
/// its life, with no return to Wi-Fi until it drops. On a good Wi-Fi network a connect slower than
/// `fallbackDelay` can start a cellular leg that wins.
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
    private var onOffWiFiStarted: (@Sendable () -> Void)?

    /// Whether the outcome is still open, read and written from any thread under `lock`.
    /// `cancel()` closes it synchronously, so a `.ready` already queued when `cancel()` is called
    /// cannot hand over its connection afterwards; delivering an outcome closes it too, so
    /// a `cancel()` after that does nothing.
    private enum Outcome { case open, cancelled, delivered }
    private let lock = NSLock()
    private var outcome = Outcome.open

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
    ///
    /// - Parameters:
    ///   - onWon: the first leg to connect, with its state handler cleared, still running on
    ///     `queue`. The caller installs its own `stateUpdateHandler` and must then check
    ///     `connection.state`: a change that happened before its handler was installed (for
    ///     instance if it installs it after hopping off `queue`) reaches no handler.
    ///   - onFailed: every started leg failed; the reason names each leg's failure.
    ///   - onOffWiFiStarted: the off-Wi-Fi leg has just been started. On `queue`, at most once,
    ///     before `onWon` or `onFailed`, and not once `cancel()` has returned, unless `cancel()`
    ///     raced the leg's start (it can return between the open check and the call): the caller
    ///     must tolerate one late call.
    public func start(
        onWon: @escaping @Sendable (NWConnection, DialLeg) -> Void,
        onFailed: @escaping @Sendable (String) -> Void,
        onOffWiFiStarted: (@Sendable () -> Void)? = nil
    ) {
        queue.async { [self] in
            guard !started, !done, isOpen else { return }
            started = true
            self.onWon = onWon
            self.onFailed = onFailed
            self.onOffWiFiStarted = onOffWiFiStarted
            startLeg(.primary)
            queue.asyncAfter(deadline: .now() + Self.dispatchInterval(fallbackDelay)) { [self] in
                guard !done else { return }
                let overWiFi = connections[.primary].map(isOverWiFi) ?? true
                apply(race.handle(.fallbackTimerFired(primaryOverWiFi: overWiFi)))
            }
        }
    }

    /// Cancels every started leg. Once this returns neither callback runs, unless a leg had
    /// already won or the dial had already failed before the call: then this does nothing, and
    /// the winner belongs to the caller.
    public func cancel() {
        let closed: Bool = lock.withLock {
            guard outcome == .open else { return false }
            outcome = .cancelled
            return true
        }
        guard closed else { return }
        queue.async { [self] in
            guard !done else { return }
            finish()
        }
    }

    /// True when the connection's path uses Wi-Fi, or when it has no path yet (it may come to).
    public static func pathMayBeWiFi(_ c: NWConnection) -> Bool {
        c.currentPath?.usesInterfaceType(.wifi) ?? true
    }

    private var isOpen: Bool { lock.withLock { outcome == .open } }

    /// Claims the right to deliver the outcome; false once `cancel()` has been called.
    private func claimDelivery() -> Bool {
        lock.withLock {
            guard outcome == .open else { return false }
            outcome = .delivered
            return true
        }
    }

    private func startLeg(_ leg: DialLeg) {
        let connection = makeConnection(leg)
        connections[leg] = connection
        // The connection runs on `queue`, so this handler does too: handle the state now. A
        // second hop would let the caller's handler, installed in `onWon`, run before a state
        // change this one had already seen, and lose it.
        connection.stateUpdateHandler = { [self] state in
            dispatchPrecondition(condition: .onQueue(queue))
            handle(state, of: leg)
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
        // Stop NWConnection retrying a `.waiting` leg, and forget it: the race has given up on it,
        // so nothing it reports later (a `.ready` after a retry) may win.
        connection.stateUpdateHandler = nil
        connection.cancel()
        connections[leg] = nil
        apply(race.handle(.failed(leg, reason: reason, overWiFi: overWiFi)))
    }

    private func apply(_ commands: [DialRace.Command]) {
        for command in commands {
            switch command {
            case .startOffWiFi:
                // `cancel()` closes the outcome at once but finishes the race in a block queued
                // after it; a fallback timer or a `.waiting` already queued ahead of that block
                // still sees the race not done. Build no leg once the outcome is closed.
                guard isOpen else { continue }
                startLeg(.offWiFi)
                onOffWiFiStarted?()
            case let .cancel(leg):
                connections[leg]?.stateUpdateHandler = nil
                connections[leg]?.cancel()
                connections[leg] = nil
            case let .won(leg):
                guard let winner = connections.removeValue(forKey: leg) else { continue }
                winner.stateUpdateHandler = nil
                let onWon = self.onWon
                finish()
                guard claimDelivery() else {
                    winner.cancel()   // cancelled while this leg's `.ready` was in flight
                    continue
                }
                onWon?(winner, leg)
            case let .failed(reason):
                let onFailed = self.onFailed
                finish()
                guard claimDelivery() else { continue }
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
        onOffWiFiStarted = nil
    }

    private static func dispatchInterval(_ duration: Duration) -> DispatchTimeInterval {
        let (seconds, attoseconds) = duration.components
        return .nanoseconds(Int(seconds) * 1_000_000_000 + Int(attoseconds / 1_000_000_000))
    }
}
#endif
