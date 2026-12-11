import Testing
import Foundation
import Darwin
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCAInterfaces
@testable import ReTiCATransport

// "An instance that has been up for days handles a packet as cheaply as one that just started, and
// does not keep growing."
//
// THE REGRESSION. On a Mac instance up for nine days, 80% of main-thread samples were array
// appends inside the store, and the process held 5 GB. TCA 1.26.2 (`Core.swift`, `RootCore._send`)
// keeps one list of child tasks per effect: every action a still-running effect sends, whose
// handling starts another effect, appends that effect's task to the list. Nothing took a finished
// task out again, and each append copied the list. So an effect that lives as long as the process
// (a socket's receive loop, a timer) made every one of its actions dearer than the one before, and
// kept every task it had ever started. The fix is in the TCA copy this package depends on
// (`Package.swift`: `../swift-composable-architecture`, upstream PR #3972), not in this repo: these
// scenarios are what fails if the package is built against a TCA without it.
//
// THE DIMENSION: which long-lived effect sends the actions. Every `.run` in `Sources` that loops
// for the life of a session and calls `await send(…)`:
//
// | Long-lived effect (source)                                  | Does a sent action start an effect?            | Scenario |
// |-------------------------------------------------------------|------------------------------------------------|----------|
// | TCP client receive loop (TCPClientInterface `.connect`)     | yes: a relayed frame starts the outbound writer | `aRelayedFrameCostsTheSameAfterManyFrames` |
// | AutoInterface announce timer (`timer(.announceTick)`)       | yes: every tick starts the multicast sends      | `anAnnounceTickCostsTheSameAfterManyTicks` |
// | AutoInterface peer-job timer (`timer(.peerJobTick)`)        | only when a peer is due a reverse announce or a NIC changed | runs inside the announce scenario (one tick per 4.0 s), not asserted on its own: none. Reason: with no peer and no NIC change its ticks start nothing, so they add nothing to measure; the mechanism is the announce timer's. |
// | AutoInterface socket loop (`startSession` stream)           | yes when a datagram is relayed out another interface; an echo starts nothing | the echoes of the announce scenario pass through it; relay through it: none. Reason: same list, same append as the TCP receive loop, and the transmit side (one datagram task per `.send`) has no writer to wait for, so a scenario would measure the same thing with a weaker signal. |
// | TCP server listener loop (TCPServerInterface)               | yes, per relayed frame of each spawned client   | none. Reason: the per-connection receive path is the TCP client's reducer code shape behind another fake; the growth is in the store, not in the interface. |
// | BLE driver events and keepalive (BLEInterface)              | yes, per relayed fragment                       | none. Reason: needs the CoreBluetooth mock (140 s suite, serialized); same store mechanism. |
// | RNode / MeshCore / Meshtastic driver-event loops            | yes, per relayed frame                          | none. Reason: radio links carry a few frames a minute; nine days is under 10^5 actions, where the stock cost was still below a millisecond. |
// | Transport maintenance tick, announce-queue timers           | yes, when a sweep persists or retransmits       | none. Reason: one tick every few seconds, the announce timer's rate or lower; same mechanism. |
// | Link keepalive (LinkSession), LXMF timers (peer sync, node announce, quiet refresh) | yes, each tick transmits      | none. Reason: minutes apart; a link's timer dies with the link. |
//
// WHAT IS ASSERTED. Per scenario, in chunks after a warm-up:
// 1. The outcome: every frame came out of the other socket, once, with its hop count raised; every
//    tick's announces went out and the echo watchdog never reported a lost carrier.
// 2. Retained heap per event: the median over chunks of the settled growth of the process's malloc
//    bytes in use, divided by the chunk's events. A kept task is about a kilobyte; a store that
//    releases them keeps nothing.
// 3. Work per event, late chunks over early chunks, as instructions the process retired (the
//    machine's load does not move it; main-thread CPU time is printed beside it and not asserted,
//    because under load it moved by a factor of two with nothing changed). At this size the bound
//    catches a cost that grows steeply with uptime. The stock list copy is a memory copy, few
//    instructions for its time: with stock TCA the ratio was 1.03 (relay) and 1.10 (announce) here,
//    rising chunk by chunk, against 0.96 to 1.01 with the fix, and in time it reached 1.9 times
//    the early cost only at 40,000 events. So it is assertion 2 that fails with stock TCA.
//
// WHAT THIS DOES NOT MODEL. No socket, no kernel, no real clock: the wire and the timers are fakes,
// so nothing here says what a frame costs in the real app, only that the cost does not depend on
// how many came before. One store, one process: the heap and instruction figures count everything
// in the process, which is why the suite runs alone in the main run's serial tier
// (`Scripts/main-run/mainrun.py`, `SERIAL_UNITS`); beside other tests the medians still hold unless
// more than half the chunks are disturbed. Frames arrive one at a time, each after the previous
// was written, which is the case that grows: frames arriving while the writer is busy are batched
// and start no effect. Nine days of an instance is some 10^6 frames; the size here is 10^4, where
// the stock store already keeps 24 MB it should not, and no larger size is run: the retained bytes
// per event were the same at 40,000 events as at 10,000.

// MARK: - Measuring

/// The process's malloc bytes in use, right now.
private func mallocBytesInUse() -> Int {
    var statistics = malloc_statistics_t()
    malloc_zone_statistics(nil, &statistics)
    return Int(statistics.size_in_use)
}

/// The same once it stops moving: finished effect tasks are released a moment after they end.
private func settledMallocBytesInUse() async -> Int {
    var previous = mallocBytesInUse()
    for _ in 0..<40 {
        try? await Task.sleep(for: .milliseconds(50))
        let current = mallocBytesInUse()
        if abs(current - previous) < 64 * 1024 { return current }
        previous = current
    }
    return previous
}

/// CPU seconds the calling thread has used. Called on the main actor it is the main thread's, where
/// the store reduces. Reported only: on a loaded machine the same work costs two or three times as
/// much from one chunk to the next (measured at a load of 57), so no bound is put on it.
private func threadCPUSeconds() -> Double {
    Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e9
}

/// Instructions this process has retired, on every thread. The work done, whatever the machine's
/// load or the core it ran on; it counts everything in the process, so it means something only when
/// the scenario runs alone in its process.
private func processInstructions() -> UInt64 {
    var info = rusage_info_v4()
    let status = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
        }
    }
    return status == 0 ? info.ri_instructions : 0
}

private func median(_ values: [Double]) -> Double {
    let sorted = values.sorted()
    guard !sorted.isEmpty else { return 0 }
    let mid = sorted.count / 2
    return sorted.count % 2 == 1 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2
}

/// What one long run measured, chunk by chunk.
private struct UptimeMeasure: CustomStringConvertible {
    let eventsPerChunk: Int
    /// Main-thread CPU seconds of each chunk.
    var cpu: [Double] = []
    /// Instructions the process retired in each chunk.
    var instructions: [Double] = []
    /// Settled malloc bytes in use before the first chunk and after each.
    var heap: [Int] = []

    /// The median chunk's settled heap growth per event, in bytes.
    var retainedBytesPerEvent: Double {
        let deltas = zip(heap.dropFirst(), heap).map { Double($0 - $1) }
        return median(deltas) / Double(eventsPerChunk)
    }
    /// Instructions per event over the last third of the chunks, over the first third's.
    var lateOverEarlyInstructions: Double {
        let third = max(1, instructions.count / 3)
        return median(Array(instructions.suffix(third))) / median(Array(instructions.prefix(third)))
    }
    var description: String {
        let micros = cpu.map { String(format: "%.0f", $0 / Double(eventsPerChunk) * 1e6) }.joined(separator: " ")
        let work = instructions.map { String(format: "%.0f", $0 / Double(eventsPerChunk) / 1e3) }.joined(separator: " ")
        let growth = zip(heap.dropFirst(), heap).map { String(($0 - $1) / 1024) }.joined(separator: " ")
        return "\(eventsPerChunk) events per chunk; by chunk: thousand instructions per event \(work); "
            + "main-thread µs per event \(micros); settled heap growth, KB \(growth); "
            + String(format: "retained %.0f B per event; late/early instructions %.3f",
                     retainedBytesPerEvent, lateOverEarlyInstructions)
    }

    /// Runs `chunk` and records what it cost.
    @MainActor
    mutating func record(_ chunk: () async throws -> Void) async rethrows {
        if heap.isEmpty { heap.append(await settledMallocBytesInUse()) }
        let cpuBefore = threadCPUSeconds()
        let instructionsBefore = processInstructions()
        try await chunk()
        instructions.append(Double(processInstructions() &- instructionsBefore))
        cpu.append(threadCPUSeconds() - cpuBefore)
        heap.append(await settledMallocBytesInUse())
    }
}

/// Signals in the order they were sent, for one reader. No end: a signal that never comes is caught
/// by the scenario's time limit.
private final class SignalQueue<Signal: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: [Signal] = []
    private var head = 0
    private var waiter: CheckedContinuation<Signal, Never>?

    func yield(_ signal: Signal) {
        let waiting = lock.withLock { () -> CheckedContinuation<Signal, Never>? in
            if let waiting = waiter {
                waiter = nil
                return waiting
            }
            buffer.append(signal)
            return nil
        }
        waiting?.resume(returning: signal)
    }

    func next() async -> Signal {
        await withCheckedContinuation { (continuation: CheckedContinuation<Signal, Never>) in
            let ready = lock.withLock { () -> Signal? in
                guard head < buffer.count else {
                    waiter = continuation
                    return nil
                }
                let signal = buffer[head]
                head += 1
                if head == buffer.count {
                    buffer.removeAll(keepingCapacity: true)
                    head = 0
                }
                return signal
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }
}

/// `wrapped`, then a signal for each action `signal` names: how a scenario waits for the store to
/// have handled what it fed in, without guessing with yields.
private struct Signalling<Wrapped: Reducer, Signal: Sendable>: Reducer {
    let wrapped: Wrapped
    let signal: @Sendable (Wrapped.Action) -> Signal?
    let queue: SignalQueue<Signal>

    func reduce(into state: inout Wrapped.State, action: Wrapped.Action) -> Effect<Wrapped.Action> {
        let effect = wrapped.reduce(into: &state, action: action)
        if let signal = signal(action) { queue.yield(signal) }
        return effect
    }
}

/// A clock that moves only when told, one deadline at a time, and knows how many tasks are asleep
/// on it: a scenario waits until every timer sleeps again before time moves on, so no tick is
/// late or lost however slowly the tasks are scheduled.
private final class StepClock: Clock, @unchecked Sendable {
    struct Instant: InstantProtocol {
        var offset: Duration = .zero
        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
    }

    private struct Sleeper {
        let id: Int
        let deadline: Instant
        let continuation: CheckedContinuation<Void, any Error>
    }

    private let lock = NSLock()
    private var current = Instant()
    private var sleepers: [Sleeper] = []
    private var nextID = 0
    /// Sleeps cancelled before they parked.
    private var cancelled: Set<Int> = []
    private var parkWaiter: (count: Int, continuation: CheckedContinuation<Void, Never>)?

    var now: Instant { lock.withLock { current } }
    var minimumResolution: Duration { .zero }
    /// Seconds since the clock began.
    var seconds: Double {
        let parts = now.offset.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        let id = lock.withLock { () -> Int in
            nextID += 1
            return nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                var outcome: Result<Void, any Error>?
                var waiter: CheckedContinuation<Void, Never>?
                lock.withLock {
                    if cancelled.remove(id) != nil {
                        outcome = .failure(CancellationError())
                    } else if deadline <= current {
                        outcome = .success(())
                    } else {
                        sleepers.append(Sleeper(id: id, deadline: deadline, continuation: continuation))
                        if let parked = parkWaiter, sleepers.count >= parked.count {
                            waiter = parked.continuation
                            parkWaiter = nil
                        }
                    }
                }
                if let outcome { continuation.resume(with: outcome) }
                waiter?.resume()
            }
        } onCancel: {
            let parked = lock.withLock { () -> CheckedContinuation<Void, any Error>? in
                if let index = sleepers.firstIndex(where: { $0.id == id }) {
                    return sleepers.remove(at: index).continuation
                }
                cancelled.insert(id)
                return nil
            }
            parked?.resume(throwing: CancellationError())
        }
    }

    /// Returns once at least `count` tasks sleep on the clock.
    func parked(_ count: Int) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let ready = lock.withLock { () -> Bool in
                if sleepers.count >= count { return true }
                parkWaiter = (count, continuation)
                return false
            }
            if ready { continuation.resume() }
        }
    }

    /// Moves time to the earliest deadline and wakes every task due then. Returns how many woke.
    func advanceToNextDeadline() -> Int {
        let due = lock.withLock { () -> [Sleeper] in
            guard let next = sleepers.map(\.deadline).min() else { return [] }
            current = next
            let due = sleepers.filter { $0.deadline <= next }
            sleepers.removeAll { $0.deadline <= next }
            return due
        }
        for sleeper in due.sorted(by: { $0.id < $1.id }) { sleeper.continuation.resume() }
        return due.count
    }
}

// MARK: - TCP relay

private let idA = InterfaceID("tcp:a:4242")
private let idB = InterfaceID("tcp:b:4242")
private let keyA = "a:4242"
private let keyB = "b:4242"
private let relayedLinkID = Data(repeating: 0x4C, count: 16)

/// The two fake sockets: A's inbound stream is fed by the scenario, B's sends are counted.
private struct RelaySockets {
    let streams: [String: AsyncStream<TCPEvent>]
    let continuations: [String: AsyncStream<TCPEvent>.Continuation]
    /// Frames written to B, and the last one.
    let written = LockIsolated<(count: Int, last: Data)>((0, Data()))

    init() {
        var streams: [String: AsyncStream<TCPEvent>] = [:]
        var continuations: [String: AsyncStream<TCPEvent>.Continuation] = [:]
        for key in [keyA, keyB] {
            let (stream, continuation) = AsyncStream<TCPEvent>.makeStream()
            streams[key] = stream
            continuations[key] = continuation
        }
        self.streams = streams
        self.continuations = continuations
    }

    var pool: TCPConnectionPool {
        let streams = self.streams
        let written = self.written
        return TCPConnectionPool(
            connection: { key in
                TCPConnection(
                    open: { _, _ in streams[key] ?? .finished },
                    send: { frame in
                        guard key == keyB else { return }
                        written.withValue { $0 = ($0.count + 1, frame) }
                    },
                    close: {})
            },
            evict: { _ in })
    }
}

private enum RelaySignal: Sendable { case connected, written }

/// A link DATA packet of the relayed link, as it arrives from A: `sequence` makes each one distinct.
private func relayedPacket(_ sequence: Int, hops: UInt8) -> Packet {
    var payload = withUnsafeBytes(of: UInt64(sequence).bigEndian) { Data($0) }
    payload.append(Data(repeating: UInt8(truncatingIfNeeded: sequence), count: 192))
    return Packet(headerType: .header1, packetType: .data, transportType: .broadcast,
                  destinationType: .link, context: .none, contextFlag: false, hops: hops,
                  destinationHash: relayedLinkID, transportId: nil, payload: payload)
}

/// A relay with two TCP clients and one link passing through it, A to B. Feeds `warmUp` frames,
/// then `chunks` chunks of `framesPerChunk`, each frame after the previous was written to B.
@MainActor
private func relayFrames(warmUp: Int, chunks: Int, framesPerChunk: Int) async throws
    -> (measure: UptimeMeasure, written: Int, lastWritten: Data, lastExpected: Data) {
    let sockets = RelaySockets()
    let signals = SignalQueue<RelaySignal>()
    var state = TransportEndpoint.State(tcpClients: [
        TCPEndpoint.State(host: "a", port: 4242, reconnectOnDrop: false, interfaceID: idA),
        TCPEndpoint.State(host: "b", port: 4242, reconnectOnDrop: false, interfaceID: idB),
    ])
    state.transport.transportIdentity = Identity()
    state.transport.linkTable[relayedLinkID] = Transport.State.LinkTableEntry(rcvdIf: idA, nhIf: idB, validated: true)
    let store = Store(initialState: state) {
        Signalling(wrapped: TransportEndpoint(), signal: { action -> RelaySignal? in
            switch action {
            case .transport(.interfaceConnected): return .connected
            case .tcpClients(.element(id: idB, action: .interface(.writerFinished))): return .written
            default: return nil
            }
        }, queue: signals)
    } withDependencies: {
        $0.tcpConnectionPool = sockets.pool
        $0.continuousClock = TestClock()
        $0.date = .constant(Date(timeIntervalSince1970: 0))
        $0.transportDate = DateGenerator { Date(timeIntervalSince1970: 0) }
        $0.uuid = .incrementing
    }

    store.send(.start)
    sockets.continuations[keyA]?.yield(.connected)
    sockets.continuations[keyB]?.yield(.connected)
    var connected = 0
    while connected < 2 {
        if await signals.next() == .connected { connected += 1 }
    }

    var sequence = 0
    func feed(_ count: Int) async throws {
        for _ in 0..<count {
            sequence += 1
            let raw = try relayedPacket(sequence, hops: 1).packed()
            sockets.continuations[keyA]?.yield(.data(HDLC.frame(raw)))
            // The frame is through when B's writer has reported back: the next one starts a new writer.
            while await signals.next() != .written {}
        }
    }

    try await feed(warmUp)
    var measure = UptimeMeasure(eventsPerChunk: framesPerChunk)
    for _ in 0..<chunks {
        try await measure.record { try await feed(framesPerChunk) }
    }

    let written = sockets.written.value
    let expected = HDLC.frame(try relayedPacket(sequence, hops: 2).packed())
    store.send(.stop)
    for key in [keyA, keyB] { sockets.continuations[key]?.finish() }
    return (measure, written.count, written.last, expected)
}

// MARK: - AutoInterface announce timer

private enum AutoSignal: Sendable { case announceTick, otherTick, peeringWaitElapsed, followUp, stopped }

/// An AutoInterface on two NICs whose multicast announces the network echoes back. Runs the
/// announce timer for `warmUp` ticks, then `chunks` chunks of `ticksPerChunk`.
@MainActor
private func announceTicks(warmUp: Int, chunks: Int, ticksPerChunk: Int) async
    -> (measure: UptimeMeasure, announces: Int, multicasts: Int, carrierLost: Int, echoHeard: Bool, virtualSeconds: Double) {
    let nics = [AutoNIC(name: "en0", index: 4, linkLocals: ["fe80::1"]),
                AutoNIC(name: "en1", index: 5, linkLocals: ["fe80::2"])]
    let clock = StepClock()
    let base = Date(timeIntervalSince1970: 1_000_000)
    let session = AsyncStream<AutoSocketEvent>.makeStream()
    let multicasts = LockIsolated(0)
    let carrierLost = LockIsolated(0)
    let signals = SignalQueue<AutoSignal>()
    let store = Store(initialState: AutoInterface.State()) {
        Signalling(wrapped: AutoInterface(), signal: { action -> AutoSignal? in
            switch action {
            case .announceTick: return .announceTick
            case .peerJobTick: return .otherTick
            case .peeringWaitElapsed: return .peeringWaitElapsed
            case .announceReturned, .socketEvent(.datagram): return .followUp
            case .driverStopped: return .stopped
            case .delegate(.carrierLost):
                carrierLost.withValue { $0 += 1 }
                return nil
            default: return nil
            }
        }, queue: signals)
    } withDependencies: {
        $0.autoInterfaceDriver = AutoInterfaceDriver(
            interfaces: { nics },
            run: { bindings in
                for binding in bindings { session.continuation.yield(.bound(nic: binding.nic)) }
                return session.stream
            },
            rebind: { _ in },
            unbind: { _ in },
            sendMulticast: { name, token, _ in
                multicasts.withValue { $0 += 1 }
                // The network loops a multicast back to its sender: the echo the watchdog listens for.
                if let nic = nics.first(where: { $0.name == name }) {
                    session.continuation.yield(.datagram(nic: name, plane: .multicastDiscovery,
                                                         source: nic.linkLocals[0], sourceScope: nic.index,
                                                         payload: token))
                }
                return .sent
            },
            sendUnicast: { _, _, _, _ in .sent },
            stop: { session.continuation.finish() })
        $0.continuousClock = clock
        $0.date = DateGenerator { base.addingTimeInterval(clock.seconds) }
    }

    var announces = 0
    /// Tasks asleep on the clock between ticks: the two timers, and the peering wait until it fires.
    var sleeping = 3
    /// Reads signals until `ticks` timer actions, and everything each announce tick started (one
    /// send and one echo per NIC), have been reduced.
    func drain(ticks: Int) async {
        var pendingTicks = ticks
        var followUps = 0
        while pendingTicks > 0 || followUps > 0 {
            switch await signals.next() {
            case .announceTick:
                pendingTicks -= 1
                followUps += 2 * nics.count
                announces += 1
            case .otherTick:
                pendingTicks -= 1
            case .peeringWaitElapsed:
                pendingTicks -= 1
                sleeping -= 1
            case .followUp:
                followUps -= 1
            case .stopped:
                return
            }
        }
    }
    func run(announces target: Int) async {
        while announces < target {
            await clock.parked(sleeping)
            await drain(ticks: clock.advanceToNextDeadline())
        }
    }

    store.send(.start)
    await drain(ticks: 1)   // the announce the timer sends at once
    await run(announces: warmUp)
    var measure = UptimeMeasure(eventsPerChunk: ticksPerChunk)
    for chunk in 1...chunks {
        await measure.record { await run(announces: warmUp + chunk * ticksPerChunk) }
    }

    let echoHeard = store.withState(\.echoHeard)
    let virtualSeconds = clock.seconds
    store.send(.stop)
    while await signals.next() != .stopped {}
    return (measure, announces, multicasts.value, carrierLost.value, echoHeard, virtualSeconds)
}

// MARK: - Scenarios

/// Measured 2026-12-10, debug, the suite alone in its process. With the TCA copy that releases
/// finished tasks: -3 to 10 B per event in both scenarios, at 10,000 and at 40,000 events. With
/// stock TCA 1.26.2: 2,370 B per relayed frame and 2,386 B per announce tick, the same at both
/// sizes (a kept task and what it holds).
private let retainedBytesBound = 200.0

/// Instructions per event, the last third of the chunks over the first third. Measured with the
/// TCA copy: 0.996 to 0.998. The bound leaves room for a busy process, not for a cost that grows.
private let lateOverEarlyBound = 1.25

@Suite(.serialized)
struct LongUptimeScenarioTests {
    @Test(.timeLimit(.minutes(5))) @MainActor
    func aRelayedFrameCostsTheSameAfterManyFrames() async throws {
        let run = try await relayFrames(warmUp: 500, chunks: 10, framesPerChunk: 1_000)
        print("LONG-UPTIME relay: \(run.measure)")
        #expect(run.written == 10_500, "every frame fed to A comes out of B, once")
        #expect(run.lastWritten == run.lastExpected, "as the frame that went in, one hop further on")
        #expect(run.measure.retainedBytesPerEvent < retainedBytesBound,
                "a relayed frame must leave nothing behind: \(run.measure)")
        #expect(run.measure.lateOverEarlyInstructions < lateOverEarlyBound,
                "the ten-thousandth frame must cost what the thousandth did: \(run.measure)")
    }

    @Test(.timeLimit(.minutes(5))) @MainActor
    func anAnnounceTickCostsTheSameAfterManyTicks() async {
        let run = await announceTicks(warmUp: 100, chunks: 10, ticksPerChunk: 500)
        print("LONG-UPTIME announce: \(run.measure); \(Int(run.virtualSeconds)) s of interface time")
        #expect(run.announces == 5_100)
        #expect(run.multicasts == 2 * run.announces, "every tick announces on both NICs")
        #expect(run.echoHeard, "the echoes reached the interface")
        #expect(run.carrierLost == 0, "the echo watchdog saw every tick's echo")
        #expect(run.measure.retainedBytesPerEvent < retainedBytesBound,
                "an announce tick must leave nothing behind: \(run.measure)")
        #expect(run.measure.lateOverEarlyInstructions < lateOverEarlyBound,
                "the five-thousandth tick must cost what the five-hundredth did: \(run.measure)")
    }
}
