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

    var made: [DialLeg] { lock.withLock { _made } }
    var won: [DialLeg] { lock.withLock { _won } }
    var failed: [String] { lock.withLock { _failed } }

    func make(_ leg: DialLeg, port: UInt16) -> NWConnection {
        lock.withLock { _made.append(leg) }
        return NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
    }

    func onWon(_ connection: NWConnection, _ leg: DialLeg) {
        lock.withLock { _won.append(leg); winners.append(connection) }
    }

    func onFailed(_ reason: String) {
        lock.withLock { _failed.append(reason) }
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
        dial.start(onWon: recorder.onWon, onFailed: recorder.onFailed)
        try await waitUntil { !recorder.won.isEmpty }
        #expect(recorder.won == [.primary])
        try await Task.sleep(for: .milliseconds(2_500))   // past RacingNWDial.fallbackDelay (2 s)
        #expect(recorder.won == [.primary])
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
    /// fires afterwards starts nothing (the off-Wi-Fi leg would reach a live listener).
    @Test func cancelBeforeReadyFiresNothing() async throws {
        let refused = try await closedPort()
        let live = try CountingListener()
        let livePort = try await live.port()
        let recorder = Recorder()
        let dial = RacingNWDial(
            makeConnection: { recorder.make($0, port: $0 == .primary ? refused : livePort) },
            fallbackAllowed: true,
            fallbackDelay: .milliseconds(200),
            isOverWiFi: { _ in true },
            queue: DispatchQueue(label: "dial")
        )
        dial.start(onWon: recorder.onWon, onFailed: recorder.onFailed)
        dial.cancel()
        try await Task.sleep(for: .seconds(1))
        #expect(recorder.won.isEmpty)
        #expect(recorder.failed.isEmpty)
        #expect(recorder.made == [.primary])
        #expect(live.acceptedCount == 0)
        recorder.cancelWinners()
        live.stop()
    }
}
#endif
