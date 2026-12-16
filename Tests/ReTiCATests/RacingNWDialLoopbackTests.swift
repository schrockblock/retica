#if canImport(Network)
import Testing
import Foundation
import Network
import ReTiCA

/// A loopback listener that counts the connections it accepts.
private final class CountingListener: @unchecked Sendable {
    let listener: NWListener
    private let queue = DispatchQueue(label: "racing-dial-listener")
    private let lock = NSLock()
    private var accepted: [NWConnection] = []

    init() throws {
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [self] connection in
            lock.withLock { accepted.append(connection) }
            connection.start(queue: queue)
        }
        listener.start(queue: queue)
    }

    var acceptedCount: Int { lock.withLock { accepted.count } }

    func port() async throws -> UInt16 {
        for _ in 0..<100 {
            if let p = listener.port?.rawValue, p != 0 { return p }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("listener never got a port")
        return 0
    }

    func stop() {
        listener.cancel()
        lock.withLock { accepted.forEach { $0.cancel() } }
    }
}

/// A loopback port nothing listens on: bind a listener, read its port, cancel it.
private func closedPort() async throws -> UInt16 {
    let listener = try CountingListener()
    let port = try await listener.port()
    listener.stop()
    try await Task.sleep(for: .milliseconds(50))
    return port
}

/// What the race did: which legs it built, and which callbacks fired.
private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _made: [DialLeg] = []
    private var _won: [DialLeg] = []
    private var _failed: [String] = []
    private var winners: [NWConnection] = []
    private var _events: [String] = []

    /// Every callback in the order it ran: "offWiFiStarted", "won", "failed".
    var events: [String] { lock.withLock { _events } }
    var offWiFiStartedCount: Int { lock.withLock { _events.filter { $0 == "offWiFiStarted" }.count } }

    func onOffWiFiStarted() {
        lock.withLock { _events.append("offWiFiStarted") }
    }

    var made: [DialLeg] { lock.withLock { _made } }
    var won: [DialLeg] { lock.withLock { _won } }
    var failed: [String] { lock.withLock { _failed } }

    func make(_ leg: DialLeg, port: UInt16) -> NWConnection {
        lock.withLock { _made.append(leg) }
        return NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
    }

    func onWon(_ connection: NWConnection, _ leg: DialLeg) {
        lock.withLock { _won.append(leg); winners.append(connection); _events.append("won") }
    }

    func onFailed(_ reason: String) {
        lock.withLock { _failed.append(reason); _events.append("failed") }
    }

    func cancelWinners() {
        lock.withLock { winners.forEach { $0.cancel() } }
    }
}

private func waitUntil(_ timeout: Duration = .seconds(5), _ condition: () -> Bool) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while !condition(), clock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
}

@Suite("RacingNWDial over loopback")
struct RacingNWDialLoopbackTests {
    /// The cost guard: a primary that connects never starts the off-Wi-Fi leg, even after the
    /// fallback delay has passed.
    @Test func primaryConnectsWithoutStartingFallback() async throws {
        let live = try CountingListener()
        let port = try await live.port()
        let recorder = Recorder()
        let dial = RacingNWDial(
            makeConnection: { recorder.make($0, port: port) },
            fallbackAllowed: true,
            isOverWiFi: { _ in true },
            queue: DispatchQueue(label: "dial")
        )
        dial.start(onWon: recorder.onWon, onFailed: recorder.onFailed,
                   onOffWiFiStarted: recorder.onOffWiFiStarted)
        try await waitUntil { !recorder.won.isEmpty }
        #expect(recorder.won == [.primary])
        try await Task.sleep(for: .milliseconds(2_500))   // past RacingNWDial.fallbackDelay (2 s)
        #expect(recorder.won == [.primary])
        #expect(recorder.offWiFiStartedCount == 0)
        #expect(recorder.failed.isEmpty)
        #expect(recorder.made == [.primary])
        #expect(live.acceptedCount == 1)
        recorder.cancelWinners()
        live.stop()
    }

    @Test func refusedPrimaryOverWiFiFallsToOffWiFiLeg() async throws {
        let refused = try await closedPort()
        let live = try CountingListener()
        let livePort = try await live.port()
        let recorder = Recorder()
        let dial = RacingNWDial(
            makeConnection: { recorder.make($0, port: $0 == .primary ? refused : livePort) },
            fallbackAllowed: true,
            isOverWiFi: { _ in true },
            queue: DispatchQueue(label: "dial")
        )
        dial.start(onWon: recorder.onWon, onFailed: recorder.onFailed)
        try await waitUntil { !recorder.won.isEmpty || !recorder.failed.isEmpty }
        #expect(recorder.won == [.offWiFi])
        #expect(recorder.failed.isEmpty)
        #expect(recorder.made == [.primary, .offWiFi])
        try await waitUntil(.seconds(1)) { live.acceptedCount > 0 }
        #expect(live.acceptedCount == 1)
        recorder.cancelWinners()
        live.stop()
    }

    /// The app is told the dial is trying a connection kept off Wi-Fi: once, and before the outcome.
    @Test func offWiFiStartedFiresWhenTheFallbackLegStarts() async throws {
        let refused = try await closedPort()
        let live = try CountingListener()
        let livePort = try await live.port()
        let recorder = Recorder()
        let dial = RacingNWDial(
            makeConnection: { recorder.make($0, port: $0 == .primary ? refused : livePort) },
            fallbackAllowed: true,
            isOverWiFi: { _ in true },
            queue: DispatchQueue(label: "dial")
        )
        dial.start(onWon: recorder.onWon, onFailed: recorder.onFailed,
                   onOffWiFiStarted: recorder.onOffWiFiStarted)
        try await waitUntil { !recorder.won.isEmpty || !recorder.failed.isEmpty }
        try await Task.sleep(for: .milliseconds(300))   // room for a second callback
        #expect(recorder.events == ["offWiFiStarted", "won"])
        recorder.cancelWinners()
        live.stop()
    }

    /// Fallback disallowed (a LAN host): the app is never told of an off-Wi-Fi leg.
    @Test func offWiFiStartedNeverFiresWithoutFallback() async throws {
        let refused = try await closedPort()
        let recorder = Recorder()
        let dial = RacingNWDial(
            makeConnection: { recorder.make($0, port: refused) },
            fallbackAllowed: false,
            fallbackDelay: .zero,
            isOverWiFi: { _ in true },
            queue: DispatchQueue(label: "dial")
        )
        dial.start(onWon: recorder.onWon, onFailed: recorder.onFailed,
                   onOffWiFiStarted: recorder.onOffWiFiStarted)
        try await waitUntil { !recorder.failed.isEmpty }
        try await Task.sleep(for: .milliseconds(300))
        #expect(recorder.events == ["failed"])
        #expect(recorder.offWiFiStartedCount == 0)
    }

    /// Fallback disallowed (a LAN host): neither the timer, which fires at once here, nor the
    /// refusal over Wi-Fi starts the off-Wi-Fi leg, though it would reach a live listener.
    @Test func refusedPrimaryWithoutFallbackFailsOnce() async throws {
        let refused = try await closedPort()
        let live = try CountingListener()
        let livePort = try await live.port()
        let recorder = Recorder()
        let dial = RacingNWDial(
            makeConnection: { recorder.make($0, port: $0 == .primary ? refused : livePort) },
            fallbackAllowed: false,
            fallbackDelay: .zero,
            isOverWiFi: { _ in true },
            queue: DispatchQueue(label: "dial")
        )
        dial.start(onWon: recorder.onWon, onFailed: recorder.onFailed)
        try await waitUntil { !recorder.failed.isEmpty || !recorder.won.isEmpty }
        try await Task.sleep(for: .milliseconds(300))   // room for a second callback
        #expect(recorder.failed.count == 1)
        #expect(recorder.won.isEmpty)
        #expect(recorder.made == [.primary])
        #expect(live.acceptedCount == 0)
        recorder.cancelWinners()
        live.stop()
    }

    /// Cancelling before any leg connects fires neither callback, and the fallback timer that
    /// fires afterwards starts nothing (the off-Wi-Fi leg would reach a live listener). The cancel
    /// is made from `makeConnection(.primary)`, so the start is under way and the timer armed.
    @Test func cancelBeforeReadyFiresNothing() async throws {
        let refused = try await closedPort()
        let live = try CountingListener()
        let livePort = try await live.port()
        let recorder = Recorder()
        let box = DialBox()
        let dial = RacingNWDial(
            makeConnection: { leg in
                let connection = recorder.make(leg, port: leg == .primary ? refused : livePort)
                if leg == .primary { box.dial?.cancel() }
                return connection
            },
            fallbackAllowed: true,
            fallbackDelay: .milliseconds(200),
            isOverWiFi: { _ in true },
            queue: DispatchQueue(label: "dial")
        )
        box.dial = dial
        dial.start(onWon: recorder.onWon, onFailed: recorder.onFailed)
        try await Task.sleep(for: .seconds(1))
        #expect(recorder.won.isEmpty)
        #expect(recorder.failed.isEmpty)
        #expect(recorder.made == [.primary])
        #expect(live.acceptedCount == 0)
        recorder.cancelWinners()
        box.dial = nil
        live.stop()
    }

    /// `cancel()` made while the fallback timer's block is already queued ahead of `cancel()`'s
    /// own block builds no off-Wi-Fi leg: the timer block still sees the race not done, but the
    /// outcome is closed. A block queued from `makeConnection(.primary)` holds the dial's queue
    /// until the zero-delay timer has queued behind it, then calls `cancel()` from the queue, so
    /// `cancel()`'s block lands after the timer's. The primary dials a refused port, so its
    /// `.waiting` (which also starts the off-Wi-Fi leg when it arrives first) cannot end the race
    /// by winning; the off-Wi-Fi leg would reach a live listener.
    @Test func cancelWithTheFallbackTimerQueuedBuildsNoOffWiFiLeg() async throws {
        let refused = try await closedPort()
        let live = try CountingListener()
        let livePort = try await live.port()
        let recorder = Recorder()
        let queue = DispatchQueue(label: "dial")
        let box = DialBox()
        let dial = RacingNWDial(
            makeConnection: { leg in
                let connection = recorder.make(leg, port: leg == .primary ? refused : livePort)
                if leg == .primary {
                    queue.async {
                        Thread.sleep(forTimeInterval: 0.1)   // the zero-delay timer queues behind this
                        box.dial?.cancel()
                    }
                }
                return connection
            },
            fallbackAllowed: true,
            fallbackDelay: .zero,
            isOverWiFi: { _ in true },
            queue: queue
        )
        box.dial = dial
        dial.start(onWon: recorder.onWon, onFailed: recorder.onFailed,
                   onOffWiFiStarted: recorder.onOffWiFiStarted)
        try await Task.sleep(for: .milliseconds(600))
        #expect(recorder.offWiFiStartedCount == 0)
        #expect(recorder.made == [.primary])
        #expect(recorder.won.isEmpty)
        #expect(recorder.failed.isEmpty)
        #expect(live.acceptedCount == 0)
        recorder.cancelWinners()
        box.dial = nil   // breaks dial -> makeConnection -> box -> dial
        live.stop()
    }

    /// `cancel()` before the start has run starts nothing at all.
    @Test func cancelRightAfterStartBuildsNoLeg() async throws {
        let live = try CountingListener()
        let port = try await live.port()
        let recorder = Recorder()
        let dial = RacingNWDial(
            makeConnection: { recorder.make($0, port: port) },
            fallbackAllowed: true,
            fallbackDelay: .milliseconds(100),
            isOverWiFi: { _ in true },
            queue: DispatchQueue(label: "dial")
        )
        dial.start(onWon: recorder.onWon, onFailed: recorder.onFailed)
        dial.cancel()
        try await Task.sleep(for: .milliseconds(500))
        #expect(recorder.made.isEmpty)
        #expect(recorder.won.isEmpty)
        #expect(recorder.failed.isEmpty)
        #expect(live.acceptedCount == 0)
        recorder.cancelWinners()
        live.stop()
    }

    /// `cancel()` called while the primary's `.ready` is already on its way hands nothing over:
    /// no callback, and the connection that would have won is cancelled. The dial's queue is held
    /// by a block queued from `makeConnection` (so it runs right after the start) until the
    /// listener has accepted and the `.ready` has had time to queue behind it; that block then
    /// calls `cancel()` from the queue itself.
    @Test func cancelWhileReadyIsQueuedHandsNothingOver() async throws {
        let live = try CountingListener()
        let port = try await live.port()
        let recorder = Recorder()
        let queue = DispatchQueue(label: "dial")
        let box = DialBox()
        let dial = RacingNWDial(
            makeConnection: { leg in
                let connection = recorder.make(leg, port: port)
                box.connection = connection
                queue.async {
                    let deadline = Date().addingTimeInterval(5)
                    while live.acceptedCount == 0, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
                    Thread.sleep(forTimeInterval: 0.2)
                    box.dial?.cancel()
                }
                return connection
            },
            fallbackAllowed: false,
            queue: queue
        )
        box.dial = dial
        dial.start(onWon: recorder.onWon, onFailed: recorder.onFailed)
        try await waitUntil { live.acceptedCount > 0 }
        try await Task.sleep(for: .seconds(1))
        #expect(live.acceptedCount == 1)
        #expect(recorder.won.isEmpty)
        #expect(recorder.failed.isEmpty)
        let state = box.connection?.state
        #expect(state == .cancelled, "would-be winner left \(String(describing: state))")
        recorder.cancelWinners()
        box.connection?.cancel()
        box.dial = nil   // breaks dial -> makeConnection -> box -> dial
        live.stop()
    }
}

/// Lets `makeConnection` reach the dial it belongs to and the connection it made.
private final class DialBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _dial: RacingNWDial?
    private var _connection: NWConnection?
    var dial: RacingNWDial? {
        get { lock.withLock { _dial } }
        set { lock.withLock { _dial = newValue } }
    }
    var connection: NWConnection? {
        get { lock.withLock { _connection } }
        set { lock.withLock { _connection = newValue } }
    }
}

/// A connection that has not started has no path yet; it may come to use Wi-Fi, so it counts as
/// over Wi-Fi.
@Test func pathMayBeWiFiIsTrueBeforeAConnectionHasAPath() {
    let connection = NWConnection(host: "127.0.0.1", port: 9, using: .tcp)
    #expect(connection.currentPath == nil)
    #expect(RacingNWDial.pathMayBeWiFi(connection))
}
#endif
