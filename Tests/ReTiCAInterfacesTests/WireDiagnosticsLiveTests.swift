import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCAInterfaces

#if canImport(Network)
import Network

// The wire counters live in `NWConnectionActor`, the layer a mocked `TCPConnection` replaces, so
// these drive the live actor over loopback (as `TCPConnectionReconnectTests` does). They pin what a
// field diagnosis reads: per connection, the bytes handed to the socket and taken by the stack, the
// bytes received, and the local address the hub's log names (field failure 2026-12-19).
//
// The sink is process-wide, so every test keeps only the lines naming its own listener's port.
@Suite(.serialized)
struct WireDiagnosticsLiveTests {

    private final class Loopback: @unchecked Sendable {
        let listener: NWListener
        private let accepted = LockIsolated<[NWConnection]>([])

        init() throws {
            listener = try NWListener(using: .tcp, on: .any)
            listener.newConnectionHandler = { [accepted] conn in
                conn.start(queue: .global(qos: .userInitiated))
                accepted.withValue { $0.append(conn) }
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

        func acceptedCount() -> Int { accepted.value.count }

        func sendToLatest(_ data: Data) {
            accepted.value.last?.send(content: data, completion: .contentProcessed { _ in })
        }

        func cancel() {
            listener.cancel()
            accepted.withValue { for c in $0 { c.cancel() }; $0 = [] }
        }
    }

    /// Collects the sink's lines that name `127.0.0.1:<port>`, and removes the sink when done.
    private final class Lines: @unchecked Sendable {
        private let lines = LockIsolated<[String]>([])
        init(port: UInt16) {
            let target = "to=127.0.0.1:\(port) "
            WireDiagnostics.setSink { [lines] line in
                if line.contains(target) { lines.withValue { $0.append(line) } }
            }
        }
        var all: [String] { lines.value }
        func starting(_ prefix: String) -> [String] { all.filter { $0.hasPrefix(prefix) } }
        func stop() { WireDiagnostics.setSink(nil) }
    }

    private func next(_ stream: AsyncStream<TCPEvent>, timeout: Duration = .seconds(3)) async -> TCPEvent? {
        await withTaskGroup(of: TCPEvent?.self) { group in
            group.addTask {
                for await event in stream { return event }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private func waitUntil(_ condition: @Sendable () async -> Bool) async throws {
        for _ in 0..<300 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    // One connection's whole life: `tcp.up` names both ends, the first read is reported with its
    // size, and the close writes the counters out: one send of 10 bytes taken by the stack, 4 bytes
    // received in one read, nothing dropped, no errors.
    @Test func aConnectionReportsItsAddressesAndCountsBytesBothWays() async throws {
        let loopback = try Loopback()
        defer { loopback.cancel() }
        let port = try await loopback.port()
        let lines = Lines(port: port)
        defer { lines.stop() }
        let actor = NWConnectionActor()
        let (stream, continuation) = AsyncStream<TCPEvent>.makeStream()

        await actor.start(host: "127.0.0.1", port: port, continuation: continuation)
        #expect(await next(stream) == .connected)
        #expect(await next(stream) == .path(TCPPath(interface: "loopback", viaFallback: false)))

        await actor.send(Data(repeating: 0xAB, count: 10))
        try await waitUntil { await actor.stats?.bytesProcessed == 10 }

        try await waitUntil { loopback.acceptedCount() >= 1 }
        let payload = Data([0x01, 0x02, 0x03, 0x04])
        loopback.sendToLatest(payload)
        #expect(await next(stream) == .data(payload))

        await actor.close()

        let up = lines.starting("tcp.up ")
        #expect(up.count == 1)
        #expect(up.first?.contains("remote=127.0.0.1:\(port)") == true, "\(up)")
        #expect(up.first?.contains("local=127.0.0.1:") == true, "\(up)")
        let firstRx = lines.starting("tcp.firstRx ")
        #expect(firstRx.count == 1)
        #expect(firstRx.first?.contains("bytes=4 ") == true, "\(firstRx)")
        let end = lines.starting("tcp.end ")
        #expect(end.count == 1)
        #expect(end.first?.contains("why=closed ") == true, "\(end)")
        #expect(end.first?.contains("sendCalls=1 queued=10 processed=10 sendErrors=0 dropped=0/0 rx=4 reads=1")
                == true, "\(end)")
    }

    // A new dial on the same actor writes the old connection out as superseded, once: the old
    // NWConnection's late `.cancelled` callback belongs to a past generation and adds no second
    // line. The new connection's own counters start from zero.
    @Test func aSupersededConnectionIsWrittenOutOnce() async throws {
        let loopback = try Loopback()
        defer { loopback.cancel() }
        let port = try await loopback.port()
        let lines = Lines(port: port)
        defer { lines.stop() }
        let actor = NWConnectionActor()

        let (first, firstContinuation) = AsyncStream<TCPEvent>.makeStream()
        await actor.start(host: "127.0.0.1", port: port, continuation: firstContinuation)
        #expect(await next(first) == .connected)
        await actor.send(Data(repeating: 0x01, count: 7))
        try await waitUntil { await actor.stats?.bytesProcessed == 7 }

        let (second, secondContinuation) = AsyncStream<TCPEvent>.makeStream()
        await actor.start(host: "127.0.0.1", port: port, continuation: secondContinuation)
        #expect(await next(second) == .connected)
        // Time for the first connection's `.cancelled` to hop onto the actor.
        try await Task.sleep(for: .milliseconds(200))
        await actor.close()

        let ends = lines.starting("tcp.end ")
        #expect(ends.count == 2, "\(ends)")
        #expect(ends.first?.contains("why=superseded ") == true, "\(ends)")
        #expect(ends.first?.contains("queued=7 processed=7 ") == true, "\(ends)")
        #expect(ends.last?.contains("why=closed ") == true, "\(ends)")
        #expect(ends.last?.contains("queued=0 processed=0 ") == true, "\(ends)")
    }
}
#endif
