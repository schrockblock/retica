import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCAInterfaces

// Two `.listen`s reduced back to back. The listen effect's Task start order is not the reduce
// order, so a LATE OLDER effect can run after the newer one. With `cancelInFlight` it registered
// its cancel id then and cancelled the newer listen (whose stream termination now stops the live
// listener): the node ends up listening on the older port, or not at all. The newer listen must
// be the one left standing however the Tasks are scheduled.

@Reducer
private struct Host {
    struct State: Equatable { var server = TCPServerInterface.State(port: 0) }
    enum Action: Equatable {
        case setPort(UInt16)
        case server(TCPServerInterface.Action)
    }
    var body: some ReducerOf<Self> {
        Reduce { state, action in
            if case let .setPort(port) = action { state.server.port = port }
            return .none
        }
        Scope(state: \.server, action: \.server) { TCPServerInterface() }
    }
}

private final class Streams: @unchecked Sendable {
    private let lock = NSLock()
    private var terminated: Set<UInt16> = []
    private var started: [UInt16] = []
    func listen(_ port: UInt16) -> AsyncStream<TCPListenerEvent> {
        lock.lock(); started.append(port); lock.unlock()
        return AsyncStream { continuation in
            continuation.onTermination = { [self] _ in
                lock.lock(); terminated.insert(port); lock.unlock()
            }
        }
    }
    /// Ports whose stream is still being consumed.
    func live() -> Set<UInt16> {
        lock.lock(); defer { lock.unlock() }
        return Set(started).subtracting(terminated)
    }
}

@MainActor
@Test func theNewerListenSurvivesALateOlderOne() async throws {
    for round in 0..<200 {
        let streams = Streams()
        let store = Store(initialState: Host.State()) {
            Host()
        } withDependencies: {
            $0.tcpListener = TCPListener(listen: { streams.listen($0) },
                                         send: { _, _ in }, close: { _ in }, stop: { })
        }
        store.send(.setPort(1))
        store.send(.server(.listen))
        store.send(.setPort(2))
        store.send(.server(.listen))
        try await Task.sleep(for: .milliseconds(20))
        #expect(streams.live() == [2], "round \(round): live listens \(streams.live())")
        store.send(.server(.stop))
        try await Task.sleep(for: .milliseconds(5))
        #expect(streams.live().isEmpty, "round \(round): a stop must end every listen")
    }
}
