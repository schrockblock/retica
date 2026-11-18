import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCATransport
@testable import ReTiCA

// LIVE INTEROP: the message size ladder against the reference implementation. Off by default:
//
//   RETICA_LIVE_MSG_PYTHON=/Users/ell/opt/anaconda3/envs/rns-latest/bin/python \
//     swift test --no-parallel --filter LiveMessagingLadderTests
//
// or every live suite at once: `Scripts/run-live-tests.sh <python>`.
//
// One real `LXMFNode` over a real loopback socket to a reference network (Scripts/msgprobe/network.py):
// an RNS 1.6 transport hub, a reference LXMF propagation node, and a reference LXMF peer that echoes
// every message back to its sender. Everything reaches the peer THROUGH the hub, so a single packet
// gains the hub's transport header on the way, as it does behind any real relay.
//
// When a case fails, read the peer's records, not ours: `<workdir>/peer/received.log` (what its router
// delivered to it) and `<workdir>/peer/echo.log` (its echoes, and whether its router was told they
// were delivered). The workdir and the hub's stderr are under /tmp/ReTiCA and named in every failure.

private let pythonPath = ProcessInfo.processInfo.environment["RETICA_LIVE_MSG_PYTHON"]
private let networkScript = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Scripts/msgprobe/network.py").path
private let logDirectory = "/tmp/ReTiCA"

@MainActor
private func poll<T>(seconds: Double, _ value: () -> T?) async -> T? {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if let found = value() { return found }
        try? await Task.sleep(for: .milliseconds(200))
    }
    return value()
}

private struct NetworkDidNotStart: Error, CustomStringConvertible { let description: String }

/// The reference network: hub, propagation node and echo peer, run by network.py.
@MainActor
private final class ReferenceNetwork {
    let port = Int.random(in: 42000..<48000)
    let workdir: String
    let stderrPath: String
    private let process = Process()
    private let input = Pipe()
    private let output = LockIsolated(Data())
    private var linesRead = 0
    private(set) var peer = Data()
    private(set) var node = Data()

    init() throws {
        signal(SIGPIPE, SIG_IGN)
        let id = UUID().uuidString.prefix(8)
        workdir = "\(logDirectory)/live-msg-\(id)"
        stderrPath = "\(logDirectory)/live-msg-\(id).stderr"
        try FileManager.default.createDirectory(atPath: logDirectory, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: stderrPath, contents: nil)
        let stdout = Pipe()
        let buffer = output
        stdout.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { buffer.withValue { $0.append(data) } }
        }
        process.executableURL = URL(fileURLWithPath: pythonPath!)
        process.arguments = ["-u", networkScript, "\(port)", workdir]
        process.standardInput = input
        process.standardOutput = stdout
        process.standardError = FileHandle(forWritingAtPath: stderrPath)
        try process.run()
    }

    /// Starts the network and waits for its ready line. A network.py that exits instead
    /// (`NETWORK-FAILED`) ends the wait at once.
    static func start() async throws -> ReferenceNetwork {
        let network = try ReferenceNetwork()
        guard let ready = await network.nextLine(within: 150),
              let json = try? JSONSerialization.jsonObject(with: Data(ready.utf8)) as? [String: String],
              let peer = json["peer"].flatMap({ Data(hexString: $0) }),
              let node = json["node"].flatMap({ Data(hexString: $0) })
        else {
            let state = network.process.isRunning ? "still running, no ready line" : "exited \(network.process.terminationStatus)"
            let text = network.diagnosis
            network.stop()
            throw NetworkDidNotStart(description: "network.py did not come up (\(state)). \(text)")
        }
        network.peer = peer
        network.node = node
        return network
    }

    var isRunning: Bool { process.isRunning }

    /// Where to look when something fails, with the tail of the hub's stderr.
    var diagnosis: String {
        let stderr = (try? String(contentsOfFile: stderrPath, encoding: .utf8)) ?? ""
        return "Peer records: \(workdir)/peer/received.log, \(workdir)/peer/echo.log; peer log \(workdir)/peer.log; "
            + "node log \(workdir)/pn.log; hub stderr \(stderrPath), ending:\n"
            + stderr.split(separator: "\n").suffix(8).joined(separator: "\n")
    }

    private func nextLine(within seconds: Double) async -> String? {
        await poll(seconds: seconds) { () -> String? in
            let lines = String(decoding: output.value, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
            // The last element is an unfinished line (or empty after a newline).
            if lines.count - 1 > linesRead {
                defer { linesRead += 1 }
                return String(lines[linesRead])
            }
            return process.isRunning ? nil : ""
        }.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Sends one control command and returns network.py's answer (`ok <command>` on success).
    func command(_ command: String, within seconds: Double = 90) async -> String? {
        do { try input.fileHandleForWriting.write(contentsOf: Data((command + "\n").utf8)) } catch { return nil }
        return await nextLine(within: seconds)
    }

    private func records(_ file: String) -> [String] {
        ((try? String(contentsOfFile: "\(workdir)/peer/\(file)", encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }

    /// The peer's record of the message with this hash, written when its router delivered it.
    func peerReceived(_ hash: Data) -> String? { peerReceivedAll(hash).first }

    /// Every record of the message with this hash in the peer's received.log.
    func peerReceivedAll(_ hash: Data) -> [String] { records("received.log").filter { $0.contains("hash=\(hash.hexString)") } }

    /// How the peer's echo of the message with this hash concluded: "delivered" or "failed", nil while
    /// it is still going.
    func echoOutcome(of hash: Data) -> String? {
        let lines = records("echo.log").filter { $0.contains("echo-of=\(hash.hexString)") }
        if lines.contains(where: { $0.contains("state=delivered") }) { return "delivered" }
        if lines.contains(where: { $0.contains("state=failed") }) { return "failed" }
        return nil
    }

    /// The peer's echo record lines for the message with this hash.
    func echoRecords(of hash: Data) -> [String] { records("echo.log").filter { $0.contains("echo-of=\(hash.hexString)") } }

    /// How many links the peer tore down at its last `drop-links`.
    func linksDropped() -> Int? {
        records("control.log").last.flatMap { $0.split(separator: "=").last.flatMap { Int($0) } }
    }

    /// How many inbound links to its delivery destination the peer has seen open, ever.
    func peerLinksSeen() -> Int { records("links.log").count }

    /// How many messages the reference propagation node's router holds, by its own record.
    func nodeStored() async -> Int? {
        guard let answer = await command("node-stored"), answer.hasPrefix("ok node-stored ") else { return nil }
        return Int(answer.dropFirst("ok node-stored ".count))
    }

    /// Whether the hub's own path table holds `destination`, by the hub's own record.
    func hubHasPath(to destination: Data) async -> Bool? {
        let command = "hub-path \(destination.hexString)"
        guard let answer = await self.command(command), answer.hasPrefix("ok \(command) ") else { return nil }
        return answer.hasSuffix(" none") ? false : true
    }

    func stop() {
        try? input.fileHandleForWriting.close()
        let end = Date().addingTimeInterval(15)
        while process.isRunning && Date() < end { usleep(100_000) }
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
    }
}

private extension MessagingEvent {
    init?(live delegate: LXMFNode.Action.Delegate) {
        switch delegate {
        case let .messageReceived(message, validated, method):
            self = .received(Received(content: String(decoding: message.content, as: UTF8.self),
                                      from: message.sourceHash, validated: validated, method: method))
        case let .deliveryConfirmed(hash): self = .confirmed(hash)
        case let .propagationAccepted(hash): self = .acceptedByPropagationNode(hash)
        case let .deliveryFailed(hash): self = .failed(hash)
        case let .deliveryRejected(hash): self = .rejected(hash)
        case let .deliveryCancelled(hash): self = .cancelled(hash)
        default: return nil
        }
    }
}

@Reducer
private struct Harness {
    @ObservableState
    struct State: Equatable { var node: LXMFNode.State }
    enum Action { case node(LXMFNode.Action) }
    let events: LockIsolated<[MessagingEvent]>
    /// Interfaces a path response carrying our own announce came back on.
    let echoes: LockIsolated<[InterfaceID]>

    var body: some ReducerOf<Self> {
        Scope(state: \.node, action: \.node) { LXMFNode() }
        Reduce { state, action in
            guard case let .node(a) = action else { return .none }
            if case let .endpoint(.transport(.delegate(.ownAnnounceEchoed(_, id)))) = a {
                echoes.withValue { $0.append(id) }
            }
            if case .endpoint(.transport(.interfaceConnected)) = a, state.node.deliveryDestinationHash == nil {
                return .concatenate(.send(.node(.setDisplayName("ReTiCA", stampCost: nil))),
                                    .send(.node(.registerDelivery)))
            }
            if case let .delegate(delegate) = a, let event = MessagingEvent(live: delegate) {
                events.withValue { $0.append(event) }
            }
            return .none
        }
    }
}

/// A messaging client over a real TCP socket to the hub, driven as the host app drives it.
@MainActor
private final class LiveMessenger {
    let identity = Identity()
    let events = LockIsolated<[MessagingEvent]>([])
    let echoes = LockIsolated<[InterfaceID]>([])
    let store: StoreOf<Harness>

    init(port: Int) async throws {
        let events = self.events
        let echoes = self.echoes
        store = Store(initialState: Harness.State(node: LXMFNode.State(
            identity: identity, endpoint: TCPEndpoint.State(host: "127.0.0.1", port: UInt16(port), reconnectOnDrop: true)))) {
            Harness(events: events, echoes: echoes)
        } withDependencies: { $0.context = .live }
        store.send(.node(.endpoint(.start)))
        let registered = await poll(seconds: 30) { self.store.state.node.deliveryDestinationHash }
        _ = try #require(registered, "the node never registered its delivery destination")
    }

    func stop() { store.send(.node(.endpoint(.stop))) }

    var address: Data { LXMessage.deliveryHash(identityHash: identity.hash) }
    var inbox: [Received] { events.value.compactMap { if case let .received(r) = $0 { r } else { nil } } }
    func outcomes(of hash: Data) -> [MessagingEvent] { events.value.filter { $0.outboundHash == hash } }

    /// Asks for a route, as the app's contact lookup does, and waits until we hold one (and, for a
    /// person, their announce, which names their stamp cost).
    func lookUp(_ destination: Data, person: Bool, within seconds: Double = 60) async -> Bool {
        store.send(.node(.endpoint(.requestPath(destinationHash: destination))))
        return await poll(seconds: seconds) { () -> Bool? in
            let route = self.store.state.node.endpoint.learned[destination] != nil
            let announce = !person || self.store.state.node.learnedPeers[destination] != nil
            return route && announce ? true : nil
        } == true
    }

    func usePropagationNode(_ node: Data) { store.send(.node(.setPropagationNode(destinationHash: node))) }

    @discardableResult
    func send(_ text: String, to destination: Data, fallbackToPropagation: Bool = false) -> Data {
        let message = LXMessage.create(source: identity, destinationHash: destination,
                                       timestamp: Date().timeIntervalSince1970, title: Data(), content: Data(text.utf8))
        store.send(.node(.sendMessage(message: message, fallbackToPropagation: fallbackToPropagation)))
        return message.hash
    }

    /// The first terminal outcome for `hash`, waiting up to `seconds`.
    func firstOutcome(of hash: Data, within seconds: Double) async -> [MessagingEvent] {
        await poll(seconds: seconds) { () -> [MessagingEvent]? in
            let found = self.outcomes(of: hash)
            return found.isEmpty ? nil : found
        } ?? []
    }

    /// Text whose message from us to `destination` packs to exactly `size.rawValue` bytes, starting
    /// with `tag` so each size is told apart (`.tiny`: "hi"). As `Messenger.text(_:to:)`.
    func text(_ size: MessageSize, to destination: Data, tag: String) -> String {
        if size == .tiny { return "hi" }
        func content(_ length: Int) -> String { tag + String(repeating: "x", count: max(0, length - tag.count)) }
        func packedCount(_ length: Int) -> Int {
            LXMessage.create(source: identity, destinationHash: destination, timestamp: Date().timeIntervalSince1970,
                             title: Data(), content: Data(content(length).utf8)).packed.count
        }
        var length = 300
        for _ in 0..<4 {
            let count = packedCount(length)
            if count == size.rawValue { break }
            length += size.rawValue - count
        }
        precondition(packedCount(length) == size.rawValue, "no text packs to \(size.rawValue) bytes")
        return content(length)
    }
}

/// One network and one node shared by every size of the ladder, started by the first size to run
/// and stopped by the last. (A run of only some sizes leaves them to the end of the test process:
/// network.py stops when its stdin closes.)
@MainActor
private enum Ladder {
    static var started: Task<(ReferenceNetwork, LiveMessenger), any Error>?
    static var finished = 0

    static func shared() async throws -> (ReferenceNetwork, LiveMessenger) {
        if started == nil {
            started = Task { @MainActor in
                let network = try await ReferenceNetwork.start()
                let node = try await LiveMessenger(port: network.port)
                return (network, node)
            }
        }
        return try await started!.value
    }

    static func done() async {
        finished += 1
        guard finished == MessageSize.allCases.count, let pair = try? await started?.value else { return }
        pair.1.stop()
        pair.0.stop()
    }
}

@Suite(.serialized, .enabled(if: pythonPath != nil), .timeLimit(.minutes(10)))
@MainActor struct LiveMessagingLadderTests {

    /// A message of each size goes from us through the reference hub to the reference peer, our app is
    /// told it was delivered, and the peer's echo comes back to us once, word for word, signed by the
    /// peer. The peer's router is also told its echo was delivered, which means we proved it.
    @Test(arguments: MessageSize.allCases)
    func aMessageOfThisSizeReachesAReferencePeerAndItsEchoComesBack(size: MessageSize) async throws {
        // Counted however this case ends, a failed start included, so the last case always stops them.
        defer { Task { @MainActor in await Ladder.done() } }
        let (network, node) = try await Ladder.shared()
        try #require(network.isRunning, "the reference network has stopped. \(network.diagnosis)")
        let ready = await node.lookUp(network.peer, person: true)
        try #require(ready, "no route to the reference peer. \(network.diagnosis)")

        let text = node.text(size, to: network.peer, tag: "L\(size.rawValue)-")
        let sent = node.send(text, to: network.peer)
        let outcomes = await node.firstOutcome(of: sent, within: 120)
        let echo = await poll(seconds: 60) { node.inbox.first { $0.content == text } }
        let peerHas = await poll(seconds: 5) { network.peerReceived(sent) }
        let echoOutcome = await poll(seconds: 30) { network.echoOutcome(of: sent) }
        print("LADDER \(size): ours=\(outcomes) peer=\(peerHas ?? "nothing") echo=\(echo.map { "\($0.method)" } ?? "none") "
              + "peerEcho=\(network.echoRecords(of: sent))")

        #expect(peerHas != nil, "the reference peer never received it. \(network.diagnosis)")
        #expect(outcomes == [.confirmed(sent)], "\(network.diagnosis)")
        #expect(echo == Received(content: text, from: network.peer, validated: true, method: size.expectedMethod),
                "\(network.diagnosis)")
        #expect(echoOutcome == "delivered", "the peer's router must be told its echo arrived. \(network.diagnosis)")

        try await Task.sleep(for: .seconds(10))
        #expect(node.inbox.filter { $0.content == text }.count == 1, "the echo arrives once")
        #expect(node.outcomes(of: sent) == outcomes, "nothing more was reported")
    }

    /// The peer drops every link it holds, as a phone does when it moves network. Our next long message
    /// still gets through: we notice the link is gone and open a new one.
    @Test func afterTheReferencePeerDropsItsLinksTheNextLongMessageStillArrives() async throws {
        let network = try await ReferenceNetwork.start()
        defer { network.stop() }
        let node = try await LiveMessenger(port: network.port)
        defer { node.stop() }
        let ready = await node.lookUp(network.peer, person: true)
        try #require(ready, "no route to the reference peer. \(network.diagnosis)")

        let first = node.text(.resource, to: network.peer, tag: "first-")
        let sentFirst = node.send(first, to: network.peer)
        #expect(await node.firstOutcome(of: sentFirst, within: 90) == [.confirmed(sentFirst)], "\(network.diagnosis)")
        #expect(network.peerLinksSeen() == 1, "the first message came over one link")

        #expect(await network.command("drop-links") == "ok drop-links")
        #expect((network.linksDropped() ?? 0) >= 1, "the peer must have had our link to drop")
        try await Task.sleep(for: .seconds(5))

        let second = node.text(.resource, to: network.peer, tag: "second-")
        let sentSecond = node.send(second, to: network.peer)
        let outcomes = await node.firstOutcome(of: sentSecond, within: 120)
        #expect(outcomes == [.confirmed(sentSecond)], "\(network.diagnosis)")
        #expect(network.peerReceived(sentSecond) != nil, "the reference peer never received it. \(network.diagnosis)")
        #expect(network.peerLinksSeen() == 2, "the second message came over a new link")

        try await Task.sleep(for: .seconds(10))
        #expect(node.outcomes(of: sentSecond) == outcomes, "nothing more was reported")
    }

    /// The peer's phone is off. Our message, with fallback on, is stored by the reference propagation
    /// node (by the node's own record, not only what we are told). The app then withdraws its direct
    /// copy, so only the node can deliver it: when the peer comes back it collects the message from
    /// the node (method PROPAGATED, signature valid, once), and its echo reaches us.
    @Test func aMessageToAReferencePeerThatIsOffIsAcceptedByTheReferenceNodeAndDeliveredWhenItReturns() async throws {
        let network = try await ReferenceNetwork.start()
        defer { network.stop() }
        let node = try await LiveMessenger(port: network.port)
        defer { node.stop() }
        let peerKnown = await node.lookUp(network.peer, person: true)
        try #require(peerKnown, "no route to the reference peer. \(network.diagnosis)")
        let nodeKnown = await node.lookUp(network.node, person: false)
        try #require(nodeKnown, "no route to the reference propagation node. \(network.diagnosis)")
        node.usePropagationNode(network.node)
        #expect(await network.nodeStored() == 0, "the reference node holds nothing yet")

        #expect(await network.command("peer-off") == "ok peer-off")
        let text = node.text(.oneOverAnyHeader, to: network.peer, tag: "offline-")
        let sent = node.send(text, to: network.peer, fallbackToPropagation: true)
        let outcomes = await node.firstOutcome(of: sent, within: 240)
        #expect(outcomes == [.acceptedByPropagationNode(sent)], "\(network.diagnosis)")
        var stored = await network.nodeStored()
        for _ in 0..<20 where stored != 1 {
            try await Task.sleep(for: .milliseconds(500))
            stored = await network.nodeStored()
        }
        #expect(stored == 1, "the reference node's own router must hold the message. \(network.diagnosis)")

        // The app gives up on reaching the peer directly. The node already has it, so nothing more
        // is reported (`.cancelOutbound` after a copy succeeded is silent, LXMFNode.swift:1145-1149).
        node.store.send(.node(.cancelOutbound(messageHash: sent)))
        try await Task.sleep(for: .seconds(2))
        #expect(node.outcomes(of: sent) == [.acceptedByPropagationNode(sent)], "cancelling after acceptance reports nothing")

        #expect(await network.command("peer-on") == "ok peer-on")
        let collected = await poll(seconds: 180) { network.peerReceived(sent) }
        print("LIVE offline: ours=\(node.outcomes(of: sent)) peer=\(collected ?? "nothing")")
        #expect(collected?.contains("method=3") == true,
                "the peer must collect it from the node within 3 minutes; 3 is LXMessage.PROPAGATED. \(network.diagnosis)")
        #expect(collected?.contains("signature=True") == true, "the peer must verify our signature")
        let echo = await poll(seconds: 60) { node.inbox.first { $0.content == text } }
        #expect(echo?.validated == true, "the echo must reach us. \(network.diagnosis)")

        try await Task.sleep(for: .seconds(15))
        #expect(network.peerReceivedAll(sent).count == 1, "the peer's router delivered it once. \(network.diagnosis)")
        #expect(node.inbox.filter { $0.content == text }.count == 1, "the echo arrives once")
        #expect(node.outcomes(of: sent) == [.acceptedByPropagationNode(sent)], "nothing more was reported")
    }

    /// The premise of `LXMFNode.AnnounceProbe`: a reference hub that holds a path to us answers our
    /// path request for our own delivery destination, on our connection, with its cached copy of our
    /// announce (RNS 1.6 Transport.py:3809-3871), and Transport reports it as an echo on that interface.
    @Test func aHubThatHeardOurAnnounceEchoesItWhenAsked() async throws {
        let network = try await ReferenceNetwork.start()
        defer { network.stop() }
        let node = try await LiveMessenger(port: network.port)
        defer { node.stop() }
        // The hub must hold our path, by its own record: the registration announce, or one more.
        var known = await network.hubHasPath(to: node.address)
        for attempt in 0..<10 where known != true {
            if attempt == 5 { node.store.send(.node(.announceDelivery)) }
            try await Task.sleep(for: .seconds(1))
            known = await network.hubHasPath(to: node.address)
        }
        try #require(known == true, "the hub never learned our announce. \(network.diagnosis)")
        #expect(node.echoes.value.isEmpty, "nothing has asked yet")

        let uplink = InterfaceID("tcp")       // TCPEndpoint.State's default interface id
        let asked = Date()
        node.store.send(.node(.endpoint(.requestPathOn(interface: uplink, destinationHash: node.address))))
        let echoed = await poll(seconds: 15) { node.echoes.value.isEmpty ? nil : node.echoes.value }
        print("LIVE echo: \(echoed.map { "\($0) after \(String(format: "%.2f", Date().timeIntervalSince(asked))) s" } ?? "none")")
        #expect(echoed == [uplink], "the reference hub must answer within reference's 15 s path request timeout. \(network.diagnosis)")
    }
}
