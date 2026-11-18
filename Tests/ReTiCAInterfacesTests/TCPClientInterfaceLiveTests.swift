import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCAInterfaces
@testable import ReTiCA

#if canImport(Network)
import Network

// `TCPClientInterface` over the LIVE `TCPConnection` (NWConnection) on loopback. The writer's
// lifecycle (what is written while the socket is down, while it is being redialed, and on the new
// connection) is exactly the layer a mocked `TCPConnection` replaces, and a mocked socket layer has
// hidden a defect that bricked the app on a device before (see `TCPConnectionReconnectTests`).
// Nothing leaves the machine.
@Suite(.serialized) @MainActor
struct TCPClientInterfaceLiveTests {

    /// A loopback listener that records, per accepted connection, every byte it receives.
    private final class Peer: @unchecked Sendable {
        let listener: NWListener
        private let connections = LockIsolated<[NWConnection]>([])
        private let received = LockIsolated<[Data]>([])

        init() throws {
            listener = try NWListener(using: .tcp, on: .any)
            listener.newConnectionHandler = { [connections, received] conn in
                let index = connections.withValue { $0.append(conn); return $0.count - 1 }
                received.withValue { $0.append(Data()) }
                conn.start(queue: .global(qos: .userInitiated))
                func receive() {
                    conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, done, error in
                        if let data { received.withValue { $0[index].append(data) } }
                        if !done, error == nil { receive() }
                    }
                }
                receive()
            }
            listener.start(queue: .global(qos: .userInitiated))
        }

        func port() async throws -> UInt16 {
            for _ in 0..<200 {
                if let p = listener.port?.rawValue, p != 0 { return p }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw CancellationError()
        }

        /// Bytes received on the `index`th accepted connection (empty if not accepted yet).
        func bytes(_ index: Int) -> Data { received.value.indices.contains(index) ? received.value[index] : Data() }

        /// The peer closes the `index`th connection.
        func close(_ index: Int) { connections.value[index].cancel() }

        func cancel() {
            listener.cancel()
            connections.withValue { for c in $0 { c.cancel() }; $0 = [] }
        }
    }

    private func eventually(_ timeout: Duration = .seconds(5), _ done: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !done() {
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    /// connect, write, the peer closes, write while down, redial and write while connecting,
    /// write once connected: only the frames written while online reach the peer, and the last
    /// one does arrive.
    @Test func afterAPeerCloseAndARedialTheNextFrameArrivesAndNothingSentWhileOfflineDoes() async throws {
        let peer = try Peer()
        defer { peer.cancel() }
        let port = try await peer.port()
        let store = Store(initialState: TCPClientInterface.State(host: "127.0.0.1", port: port,
                                                                  reconnectOnDrop: false)) {
            TCPClientInterface()
        } withDependencies: {
            $0.tcpConnection = .liveValue
        }
        func frame(_ n: UInt8) -> Data { HDLC.frame(Data([0x08, 0x00, n])) }
        func send(_ n: UInt8) { store.send(.send(Data([0x08, 0x00, n]))) }

        store.send(.connect)
        #expect(await eventually { store.withState(\.status) == .online })
        send(1)
        #expect(await eventually { peer.bytes(0) == frame(1) })

        peer.close(0)
        #expect(await eventually { store.withState(\.status) == .disconnected })
        send(2)                                         // while down

        store.send(.connect)
        send(3)                                         // while redialing
        #expect(await eventually { store.withState(\.status) == .online })
        send(4)
        #expect(await eventually { peer.bytes(1).count >= frame(4).count })
        try await Task.sleep(for: .milliseconds(100))   // anything else in flight lands
        #expect(peer.bytes(1) == frame(4))
        #expect(store.withState { !$0.isWriting && $0.outbox.isEmpty })

        store.send(.disconnect)
        try await Task.sleep(for: .milliseconds(50))
    }
}
#endif
