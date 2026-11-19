import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCATransport
@testable import ReTiCA

// LIVE INTEROP: the premise of quiet announces, against the reference implementation. Off by default:
//
//   RETICA_LIVE_QUIET_PYTHON=/Users/ell/opt/anaconda3/envs/rns-latest/bin/python \
//     swift test --no-parallel --filter QuietAnnounceLiveTests
//
// or every live suite at once: `Scripts/run-live-tests.sh <python>`.
//
// A QUIET announce is our ordinary signed announce sent with context PATH_RESPONSE. The hub is
// Scripts/msgprobe/quiet_announce.py in `serve` mode: an RNS 1.6 transport hub whose server interface
// is rns-push's PushTCPServerInterface (unmodified; APNs replaced by a recorder; rns-push from
// RNS_PUSH_PATH, default /Users/ell/development/python/rns-push), plus a reference observer O on a
// second hub interface, which records every announce frame its interface delivers. We connect, announce
// fully, disconnect, reconnect, and send one quiet announce. We are not registered for push, so
// rns-push never binds us and its path maintenance leaves our path alone.
//
// Until the library sends quiet announces itself (Task 1 of the announce rate limiting plan), the quiet
// announce is built here from the library's own announce code (`Announce.buildPayload`,
// `Packet.announce(pathResponse: true)`, as `Transport.announceBytes` builds a path response) and
// handed to the endpoint as a transmit on the TCP interface.

private let pythonPath = ProcessInfo.processInfo.environment["RETICA_LIVE_QUIET_PYTHON"]
private let hubScript = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Scripts/msgprobe/quiet_announce.py").path
private let logDirectory = "/tmp/ReTiCA"

@MainActor
private func poll<T>(seconds: Double, _ value: () async -> T?) async -> T? {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if let found = await value() { return found }
        try? await Task.sleep(for: .milliseconds(200))
    }
    return await value()
}

private struct HubDidNotStart: Error, CustomStringConvertible { let description: String }

/// quiet_announce.py in `serve` mode: one JSON line per command.
@MainActor
private final class QuietHub {
    let port = Int.random(in: 42000..<48000)
    let workdir: String
    let stderrPath: String
    private let process = Process()
    private let input = Pipe()
    private let output = LockIsolated(Data())
    private var linesRead = 0

    init() throws {
        signal(SIGPIPE, SIG_IGN)
        let id = UUID().uuidString.prefix(8)
        workdir = "\(logDirectory)/live-quiet-\(id)"
        stderrPath = "\(logDirectory)/live-quiet-\(id).stderr"
        try FileManager.default.createDirectory(atPath: logDirectory, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: stderrPath, contents: nil)
        let stdout = Pipe()
        let buffer = output
        stdout.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { buffer.withValue { $0.append(data) } }
        }
        process.executableURL = URL(fileURLWithPath: pythonPath!)
        process.arguments = ["-u", hubScript, "serve", "\(port)", workdir]
        process.standardInput = input
        process.standardOutput = stdout
        process.standardError = FileHandle(forWritingAtPath: stderrPath)
        try process.run()
    }

    static func start() async throws -> QuietHub {
        let hub = try QuietHub()
        guard let ready = await hub.nextLine(within: 90), ready["ready"] as? Bool == true else {
            let text = hub.diagnosis
            hub.stop()
            throw HubDidNotStart(description: "quiet_announce.py serve did not come up. \(text)")
        }
        return hub
    }

    var diagnosis: String {
        let stderr = (try? String(contentsOfFile: stderrPath, encoding: .utf8)) ?? ""
        return "Workdir \(workdir) (observer.log there); hub stderr \(stderrPath), ending:\n"
            + stderr.split(separator: "\n").suffix(8).joined(separator: "\n")
    }

    private func nextLine(within seconds: Double) async -> [String: Any]? {
        let line = await poll(seconds: seconds) { () -> String? in
            let lines = String(decoding: output.value, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
            if lines.count - 1 > linesRead {
                defer { linesRead += 1 }
                return String(lines[linesRead])
            }
            return process.isRunning ? nil : ""
        }
        guard let line, !line.isEmpty else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
    }

    func command(_ command: String, within seconds: Double = 30) async -> [String: Any]? {
        do { try input.fileHandleForWriting.write(contentsOf: Data((command + "\n").utf8)) } catch { return nil }
        return await nextLine(within: seconds)
    }

    /// The hub's path table entry for `destination`: the serial of the interface it points at and
    /// whether that interface is live, or nil when there is no entry.
    func path(to destination: Data) async -> (iface: Int, online: Bool, hops: Int)? {
        guard let answer = await command("path \(destination.hexString)"), answer["present"] as? Bool == true,
              let interface = answer["interface"] as? [String: Any], let iface = interface["iface"] as? Int
        else { return nil }
        return (iface, interface["online"] as? Bool == true && interface["in_transport"] as? Bool == true,
                answer["hops"] as? Int ?? -1)
    }

    /// Serials of the Push Hub's spawned client interfaces that are live now.
    func liveClients() async -> [Int] {
        guard let answer = await command("ifaces"), let ifaces = answer["ifaces"] as? [[String: Any]] else { return [] }
        return ifaces.filter { $0["online"] as? Bool == true && $0["dormant"] as? Bool == false }
            .compactMap { $0["iface"] as? Int }
    }

    /// What O heard for `destination`: distinct announces (by random blob), frames with context
    /// PATH_RESPONSE, and calls of its `receive_path_responses = True` handler.
    func observerHeard(_ destination: Data) async -> (distinct: Int, pathResponses: Int, handlerCalls: Int)? {
        guard let answer = await command("observer-announces \(destination.hexString)"),
              let distinct = answer["distinct_announces"] as? Int,
              let pathResponses = answer["path_response_frames"] as? Int,
              let calls = answer["handler_calls"] as? [Any]
        else { return nil }
        return (distinct, pathResponses, calls.count)
    }

    /// O sends one packet to `destination`; returns its plaintext.
    func observerSend(to destination: Data) async -> String? {
        guard let answer = await command("observer-send \(destination.hexString)"), answer["sent"] as? Bool == true
        else { return nil }
        return answer["data"] as? String
    }

    func stop() {
        try? input.fileHandleForWriting.close()
        let end = Date().addingTimeInterval(15)
        while process.isRunning && Date() < end { usleep(100_000) }
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
    }
}

@Reducer
private struct QuietHarness {
    @ObservableState
    struct State: Equatable { var node: LXMFNode.State }
    enum Action { case node(LXMFNode.Action) }
    /// Plaintexts of single packets that reached our delivery destination.
    let received: LockIsolated<[String]>
    /// A host like ReTiCAMsgr with quiet announces allowed on the uplink: it announces on every
    /// reconnect, and the library's governor picks full or quiet.
    var governed = false

    var body: some ReducerOf<Self> {
        Scope(state: \.node, action: \.node) { LXMFNode() }
        Reduce { state, action in
            guard case let .node(a) = action else { return .none }
            if case let .endpoint(.transport(.interfaceConnected(id, _))) = a {
                if state.node.deliveryDestinationHash == nil {
                    return .concatenate(governed ? .send(.node(.setQuietAnnouncesAllowed(id, true))) : .none,
                                        .send(.node(.setDisplayName("ReTiCA", stampCost: nil))),
                                        .send(.node(.registerDelivery)))
                }
                if governed { return .send(.node(.announceDeliveryOnInterface(id))) }
            }
            if case let .endpoint(.delegate(.messageReceived(destination, plaintext, _, _))) = a,
               destination == state.node.deliveryDestinationHash {
                received.withValue { $0.append(String(decoding: plaintext, as: UTF8.self)) }
            }
            return .none
        }
    }
}

@Suite(.serialized, .enabled(if: pythonPath != nil), .timeLimit(.minutes(5)))
@MainActor struct QuietAnnounceLiveTests {

    /// Claims 1, 2 and 4 of Task 0: after we reconnect, one quiet announce points the reference hub's
    /// path at our NEW connection (2) without the hub passing it on, so the observer, which heard our
    /// full announce, never hears the quiet one (1); and the observer's packet to us then arrives over
    /// the live socket (4).
    @Test func aQuietAnnounceRepointsTheHubAndIsNotFlooded() async throws {
        let hub = try await QuietHub.start()
        defer { hub.stop() }
        let identity = Identity()
        let received = LockIsolated<[String]>([])
        let store = Store(initialState: QuietHarness.State(node: LXMFNode.State(
            identity: identity, endpoint: TCPEndpoint.State(host: "127.0.0.1", port: UInt16(hub.port), reconnectOnDrop: true)))) {
            QuietHarness(received: received)
        } withDependencies: { $0.context = .live }
        let uplink = InterfaceID("tcp")       // TCPEndpoint.State's default interface id
        store.send(.node(.endpoint(.start)))
        defer { store.send(.node(.endpoint(.stop))) }
        let registered = await poll(seconds: 30) { store.state.node.deliveryDestinationHash }
        let address = try #require(registered, "we never registered our delivery destination")

        // The full announce: the hub holds our path on our first connection, and O heard it once.
        let firstPath = await poll(seconds: 20) { await hub.path(to: address) }
        let first = try #require(firstPath, "the hub never learned our full announce. \(hub.diagnosis)")
        let heardFull = await poll(seconds: 20) { () -> Bool? in
            await hub.observerHeard(address)?.distinct == 1 ? true : nil
        }
        try #require(heardFull == true, "the observer never heard our full announce. \(hub.diagnosis)")

        // Disconnect: the hub tears our connection down. Reconnect: a new connection, no announce.
        store.send(.node(.endpoint(.stop)))
        let gone = await poll(seconds: 15) { () -> Bool? in
            guard store.state.node.endpoint.transport.interfaces[uplink] == nil else { return nil }
            let live = await hub.liveClients()
            return live.contains(first.iface) ? nil : true
        }
        try #require(gone == true, "our first connection never went away. \(hub.diagnosis)")
        store.send(.node(.endpoint(.start)))
        let reconnected = await poll(seconds: 20) { () -> Int? in
            guard store.state.node.endpoint.transport.interfaces[uplink] != nil else { return nil }
            return await hub.liveClients().first { $0 != first.iface }
        }
        let second = try #require(reconnected, "we never reconnected. \(hub.diagnosis)")
        // The emission time is in seconds, and must be later than the full announce's.
        try await Task.sleep(for: .seconds(1.5))

        let quiet = try #require(quietAnnounce(of: address, by: identity, in: store.state.node.endpoint.transport),
                                 "the quiet announce could not be built")
        store.send(.node(.endpoint(.transport(.delegate(.transmit(uplink, quiet))))))

        // Claim 2: the hub's path now points at our new connection.
        let repointed = await poll(seconds: 10) { () -> (iface: Int, online: Bool, hops: Int)? in
            guard let path = await hub.path(to: address), path.iface == second else { return nil }
            return path
        }
        print("QUIET path: first=\(first) second=\(second) after-quiet=\(String(describing: repointed))")
        #expect(repointed?.iface == second && repointed?.online == true && repointed?.hops == 1,
                "the quiet announce must point the hub's path at our new connection. \(hub.diagnosis)")

        // Claim 4: O's packet to us arrives over the live socket.
        let sent = await hub.observerSend(to: address)
        let arrived = await poll(seconds: 10) { () -> Bool? in
            guard let sent else { return false }
            return received.value.contains(sent) ? true : nil
        }
        #expect(sent != nil && arrived == true, "the observer's packet never reached us. \(hub.diagnosis)")

        // Claim 1: give the hub well past its rebroadcast window (Transport.PATHFINDER_RW plus a retry);
        // O still has heard only the full announce, and nothing with context PATH_RESPONSE.
        try await Task.sleep(for: .seconds(12))
        let heard = await hub.observerHeard(address)
        print("QUIET observer: \(String(describing: heard)) received=\(received.value)")
        #expect(heard?.distinct == 1, "the observer must hear our full announce only, not the quiet one. \(hub.diagnosis)")
        #expect(heard?.pathResponses == 0, "no PATH_RESPONSE frame reaches the observer. \(hub.diagnosis)")
        #expect(heard?.handlerCalls == 1, "the observer's path-response-receiving handler ran once. \(hub.diagnosis)")
    }

    /// The same claims through the library's announce governor (`LXMFNode.fullAnnounceMinInterval`):
    /// the host allows quiet announces on the uplink and announces on every reconnect, as ReTiCAMsgr
    /// does. Nothing is built by hand: the reconnect announce the governor sends is quiet, points the
    /// hub's path at the new connection, is not flooded, and the observer's packet arrives.
    @Test func theGovernorsReconnectAnnounceIsQuietRepointsTheHubAndIsNotFlooded() async throws {
        let hub = try await QuietHub.start()
        defer { hub.stop() }
        let received = LockIsolated<[String]>([])
        let store = Store(initialState: QuietHarness.State(node: LXMFNode.State(
            identity: Identity(),
            endpoint: TCPEndpoint.State(host: "127.0.0.1", port: UInt16(hub.port), reconnectOnDrop: true)))) {
            QuietHarness(received: received, governed: true)
        } withDependencies: { $0.context = .live }
        let uplink = InterfaceID("tcp")
        store.send(.node(.endpoint(.start)))
        defer { store.send(.node(.endpoint(.stop))) }
        let registered = await poll(seconds: 30) { store.state.node.deliveryDestinationHash }
        let address = try #require(registered, "we never registered our delivery destination")

        let firstPath = await poll(seconds: 20) { await hub.path(to: address) }
        let first = try #require(firstPath, "the hub never learned our launch announce. \(hub.diagnosis)")
        let heardFull = await poll(seconds: 20) { () -> Bool? in
            await hub.observerHeard(address)?.distinct == 1 ? true : nil
        }
        try #require(heardFull == true, "the observer never heard our launch announce. \(hub.diagnosis)")
        #expect(store.state.node.lastFullAnnounce[uplink] != nil, "the governor saw its full announce go out")

        store.send(.node(.endpoint(.stop)))
        let gone = await poll(seconds: 15) { () -> Bool? in
            guard store.state.node.endpoint.transport.interfaces[uplink] == nil else { return nil }
            let live = await hub.liveClients()
            return live.contains(first.iface) ? nil : true
        }
        try #require(gone == true, "our first connection never went away. \(hub.diagnosis)")
        store.send(.node(.endpoint(.start)))     // the host announces on the new connection itself

        let repointed = await poll(seconds: 20) { () -> (iface: Int, online: Bool, hops: Int)? in
            guard let path = await hub.path(to: address), path.iface != first.iface else { return nil }
            return path
        }
        print("GOVERNED path: first=\(first) after-reconnect=\(String(describing: repointed))")
        #expect(repointed?.online == true && repointed?.hops == 1,
                "the governor's reconnect announce must point the hub's path at our new connection. \(hub.diagnosis)")

        let sent = await hub.observerSend(to: address)
        let arrived = await poll(seconds: 10) { () -> Bool? in
            guard let sent else { return false }
            return received.value.contains(sent) ? true : nil
        }
        #expect(sent != nil && arrived == true, "the observer's packet never reached us. \(hub.diagnosis)")

        try await Task.sleep(for: .seconds(12))
        let heard = await hub.observerHeard(address)
        print("GOVERNED observer: \(String(describing: heard)) received=\(received.value)")
        #expect(heard?.distinct == 1, "the reconnect announce must not be flooded. \(hub.diagnosis)")
        #expect(heard?.pathResponses == 0, "no PATH_RESPONSE frame reaches the observer. \(hub.diagnosis)")
    }
}

/// Our announce of `address` with context PATH_RESPONSE, built as `Transport.announceBytes` builds a
/// path response: the app data last announced, the stamp extension and newest ratchet when there are
/// any, a fresh random hash stamped now.
private func quietAnnounce(of address: Data, by identity: Identity, in transport: Transport.State) -> Data? {
    guard let destination = transport.localDestinations[address] else { return nil }
    var appData = transport.localAppData[address]
    if let stamp = transport.destinationStamps[address] {
        let linkCost = transport.localLinkCosts[address] ?? NetworkStamp.defaultLinkRequestCost
        appData = (appData ?? Data()) + Transport.destinationStampExtension(stamp: stamp, linkCost: linkCost)
    }
    let ratchet = transport.ownRatchets[address]?.ring.first.flatMap { Identity.ratchetPublicKey(privateKey: $0) }
    let randomHash = Announce.randomHash(now: UInt64(Date().timeIntervalSince1970), randomPrefix: SecureRandom.bytes(5))
    let payload = Announce.buildPayload(identity: identity, destinationHash: address, nameHash: destination.nameHash,
                                        randomHash: randomHash, ratchet: ratchet, appData: appData)
    return try? Packet.announce(from: destination, payload: payload, pathResponse: true,
                                ratchetPresent: ratchet != nil).packed()
}
