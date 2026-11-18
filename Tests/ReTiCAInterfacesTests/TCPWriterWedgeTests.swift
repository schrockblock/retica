import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCAInterfaces
@testable import ReTiCA

// The single TCP writer must never be left wedged: `isWriting` true with no writer that will ever
// report back, so every later frame queues in `outbox` and nothing is written again until the
// socket is rebuilt.
//
// It was, after a phone replayed pushed LINK REQUESTs while it was redialing its hub (ReTiCAMsgr's
// foreground): the LRPROOFs were sent while the slot was `.connecting`, so one writer started and
// more frames queued behind it, and `.connected` reset the writer and started the next generation's
// before the first writer's task had run. A `.run` effect registers its cancel id (and performs
// `cancelInFlight`) when its task STARTS, on the cooperative pool, in no guaranteed order; the
// newer writer registered first, the older one's `cancelInFlight` cancelled it, and TCA drops the
// `send` of a cancelled task, so `.writerFinished` of the current generation never came.
//
// These tests force that order: the older writer is created from a low-priority task, the newer
// from a high-priority one, while the cooperative pool is kept busy so the low-priority start waits
// behind the high-priority one. Before the fix every run wedged.

/// A one-shot gate that, unlike an `AsyncStream` wait, is NOT released by task cancellation.
private final class Gate: Sendable {
    private let state = LockIsolated<(open: Bool, waiter: CheckedContinuation<Void, Never>?)>((false, nil))

    func wait() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let openAlready = state.withValue { s -> Bool in
                if s.open { return true }
                s.waiter = c
                return false
            }
            if openAlready { c.resume() }
        }
    }

    func open() {
        let waiter = state.withValue { s -> CheckedContinuation<Void, Never>? in
            s.open = true
            defer { s.waiter = nil }
            return s.waiter
        }
        waiter?.resume()
    }
}

/// What was written, with writes of `held` frames blocked until `release()`.
private final class Wire: Sendable {
    let written = LockIsolated<[Data]>([])
    private let held: Set<Data>
    private let gate = Gate()

    init(holding held: [Data] = []) { self.held = Set(held) }

    func write(_ frame: Data) async {
        if held.contains(frame) { await gate.wait() }
        written.withValue { $0.append(frame) }
    }

    func release() { gate.open() }
}

private func raw(_ n: UInt8) -> Data { Data([0x08, 0x00, n]) }
private func framed(_ n: UInt8) -> Data { HDLC.frame(raw(n)) }

@MainActor
private func makeClient(_ wire: Wire) -> StoreOf<TCPClientInterface> {
    Store(initialState: TCPClientInterface.State(host: "node", port: 4242, reconnectOnDrop: false)) {
        TCPClientInterface()
    } withDependencies: {
        $0.tcpConnection = TCPConnection(open: { _, _ in AsyncStream { _ in } },
                                         send: { await wire.write($0) },
                                         close: {})
    }
}

@MainActor
private func makeServer(_ wire: Wire) -> StoreOf<TCPServerInterface> {
    Store(initialState: TCPServerInterface.State(port: 4242)) {
        TCPServerInterface()
    } withDependencies: {
        $0.tcpListener = TCPListener(listen: { _ in AsyncStream { _ in } },
                                     send: { _, data in await wire.write(data) },
                                     close: { _ in }, stop: {})
    }
}

/// Keep every cooperative-pool thread busy for `duration`, so work enqueued meanwhile starts in
/// priority order once it ends. Spins on a deadline, not a flag: nothing on the pool could clear one.
private func busyPool(for duration: TimeInterval) -> [Task<Void, Never>] {
    let until = Date().addingTimeInterval(duration)
    return (0..<(ProcessInfo.processInfo.activeProcessorCount * 2)).map { _ in
        Task.detached(priority: .medium) { while Date() < until {} }
    }
}

/// Run `older` from a low-priority main-actor task and then `newer` from a high-priority one, with
/// the pool busy, so effects `newer` creates start before effects `older` created.
///
/// Returns whether the order was forced this run: a low-priority probe task is put on the busy pool
/// right after `older`, a high-priority one right after `newer`, and the run counts only if the
/// high-priority probe started first. The scheduler does not promise that order, so a run that did
/// not get it tested nothing, and the callers require a minimum number of forced runs.
@MainActor
private func race(older: @escaping @MainActor () -> Void, newer: @escaping @MainActor () -> Void) async -> Bool {
    let started = LockIsolated<[String]>([])
    let spinners = busyPool(for: 0.15)
    let warmUp = Date().addingTimeInterval(0.02)
    while Date() < warmUp {}
    let probes = LockIsolated<[Task<Void, Never>]>([])
    await Task(priority: .low) { @MainActor in
        older()
        let low = Task.detached(priority: .low) { started.withValue { $0.append("low") } }
        probes.withValue { $0.append(low) }
        await Task(priority: .high) { @MainActor in
            newer()
            let high = Task.detached(priority: .high) { started.withValue { $0.append("high") } }
            probes.withValue { $0.append(high) }
        }.value
    }.value
    for spinner in spinners { await spinner.value }
    for probe in probes.value { await probe.value }
    return started.value.first == "high"
}

/// How many of `raceRuns` runs must have forced the order for a race test to count. Observed on the
/// development Mac (2026-11-18): 13 to 15 of 15. A machine that never forces it fails loudly here
/// instead of passing without testing anything.
private let raceRuns = 15
private let minimumForcedRuns = 3

/// No writer in flight and nothing queued.
@MainActor private func idle(_ store: StoreOf<TCPClientInterface>) -> Bool {
    store.withState { !$0.isWriting && $0.outbox.isEmpty }
}
@MainActor private func idle(_ store: StoreOf<TCPServerInterface>) -> Bool {
    store.withState { !$0.isWriting && $0.outbox.isEmpty }
}

/// Poll (real time) until `done`, up to `timeout`.
@MainActor
private func eventually(_ timeout: Duration = .seconds(2), _ done: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !done() {
        if ContinuousClock.now >= deadline { return false }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return true
}

@Suite(.serialized) @MainActor struct TCPWriterWedgeTests {

    /// The sequence the phone hit: frames sent while redialing, then `.connected` before the first
    /// writer ran. Those frames are not written (reference writes only while online,
    /// TCPInterface.py:314-315) and the next frame is.
    @Test func framesSentWhileConnectingCannotWedgeTheWriter() async {
        var forced = 0
        for run in 0..<raceRuns {
            let wire = Wire(holding: [framed(2)])
            let store = makeClient(wire)
            if await race(older: {
                store.send(.connect)
                store.send(.send(raw(1)))
                store.send(.send(raw(2)))
            }, newer: {
                store.send(.connectionEvent(.connected))
            }) { forced += 1 }
            wire.release()
            try? await Task.sleep(for: .milliseconds(30))
            store.send(.send(raw(3)))
            #expect(await eventually { wire.written.value.contains(framed(3)) }, "run \(run)")
            #expect(await eventually { idle(store) }, "run \(run)")
            #expect(wire.written.value == [framed(3)], "run \(run)")
        }
        print("framesSentWhileConnectingCannotWedgeTheWriter: order forced in \(forced) of \(raceRuns) runs")
        #expect(forced >= minimumForcedRuns, "the scheduler forced the order in only \(forced) of \(raceRuns) runs")
    }

    /// The same race while online: a fresh connection resets the writer while the writer of the
    /// previous one has been created but has not run. The older writer must not cancel the newer.
    @Test func aWriterOfAnEarlierGenerationCannotCancelTheCurrentOne() async {
        var forced = 0
        for run in 0..<raceRuns {
            let wire = Wire(holding: [framed(2)])
            let store = makeClient(wire)
            store.send(.connectionEvent(.connected))
            if await race(older: {
                store.send(.send(raw(1)))
                store.send(.send(raw(2)))
            }, newer: {
                store.send(.connectionEvent(.connected))
            }) { forced += 1 }
            wire.release()
            try? await Task.sleep(for: .milliseconds(30))
            store.send(.send(raw(3)))
            #expect(await eventually { wire.written.value.contains(framed(3)) }, "run \(run)")
            #expect(await eventually { idle(store) }, "run \(run)")
        }
        print("aWriterOfAnEarlierGenerationCannotCancelTheCurrentOne: order forced in \(forced) of \(raceRuns) runs")
        #expect(forced >= minimumForcedRuns, "the scheduler forced the order in only \(forced) of \(raceRuns) runs")
    }

    /// The listener's writer has the same shape; its reset is a listener (re)start.
    @Test func aServerWriterOfAnEarlierGenerationCannotCancelTheCurrentOne() async {
        var forced = 0
        for run in 0..<raceRuns {
            let wire = Wire(holding: [framed(2)])
            let store = makeServer(wire)
            let conn = TCPConnID(1)
            store.send(.listenerEvent(.started))
            if await race(older: {
                store.send(.send(conn: conn, raw(1)))
                store.send(.send(conn: conn, raw(2)))
            }, newer: {
                store.send(.listenerEvent(.started))
            }) { forced += 1 }
            wire.release()
            try? await Task.sleep(for: .milliseconds(30))
            store.send(.send(conn: conn, raw(3)))
            #expect(await eventually { wire.written.value.contains(framed(3)) }, "run \(run)")
            #expect(await eventually { idle(store) }, "run \(run)")
        }
        print("aServerWriterOfAnEarlierGenerationCannotCancelTheCurrentOne: order forced in \(forced) of \(raceRuns) runs")
        #expect(forced >= minimumForcedRuns, "the scheduler forced the order in only \(forced) of \(raceRuns) runs")
    }

    /// Deterministic, no scheduler forcing: a frame sent while online and a reset (a fresh
    /// connection) in the SAME main-actor turn. The writer for the frame has been started by the
    /// store but its task has not run when the reset is reduced. Its cancel id must already be
    /// registered (`TCPClientInterface.registeredAtStart`) so the reset cancels it before it writes:
    /// the frame was for the connection being replaced. With the id registered by the task itself
    /// (`.run { … }.cancellable(id:)`) the reset always misses it and the stale frame is written.
    @Test func aResetInTheSameTurnCancelsAWriterWhoseTaskHasNotRun() async {
        let wire = Wire()
        let store = makeClient(wire)
        store.send(.connectionEvent(.connected))
        store.send(.send(raw(1)))
        store.send(.connectionEvent(.connected))
        try? await Task.sleep(for: .milliseconds(100))
        store.send(.send(raw(2)))
        #expect(await eventually { wire.written.value.contains(framed(2)) })
        try? await Task.sleep(for: .milliseconds(50))
        #expect(wire.written.value == [framed(2)])
        #expect(idle(store))
    }

    /// The same for the listener: a frame and a listener restart in one turn.
    @Test func aServerResetInTheSameTurnCancelsAWriterWhoseTaskHasNotRun() async {
        let wire = Wire()
        let store = makeServer(wire)
        let conn = TCPConnID(1)
        store.send(.listenerEvent(.started))
        store.send(.send(conn: conn, raw(1)))
        store.send(.listenerEvent(.started))
        try? await Task.sleep(for: .milliseconds(100))
        store.send(.send(conn: conn, raw(2)))
        #expect(await eventually { wire.written.value.contains(framed(2)) })
        try? await Task.sleep(for: .milliseconds(50))
        #expect(wire.written.value == [framed(2)])
        #expect(idle(store))
    }

    /// The general property, over every sequence of up to three lifecycle events with a frame sent
    /// after each: whenever the slot is not online nothing is queued or being written, and once it
    /// is (again) online the next frame is written and the writer goes idle. What reaches the wire
    /// is exactly the frames that were sent while online and written before the next reset, each
    /// once, in order.
    ///
    /// `settled: false` runs the whole sequence in one main-actor turn, so every online frame's
    /// writer is superseded before its task runs and only the final frame is written.
    /// `settled: true` lets each online frame reach the wire before the next step.
    @Test(arguments: [false, true])
    func everyLifecycleSequenceEndsWithAWorkingWriter(settled: Bool) async {
        enum Step: CaseIterable { case connect, connected, dropped, disconnect }
        var sequences: [[Step]] = [[]]
        var longest: [[Step]] = [[]]
        for _ in 0..<3 {
            longest = longest.flatMap { prefix in Step.allCases.map { prefix + [$0] } }
            sequences += longest
        }
        var n: UInt8 = 0
        for sequence in sequences {
            let wire = Wire()
            let store = makeClient(wire)
            var expected: [Data] = []
            for step in sequence {
                switch step {
                case .connect: store.send(.connect)
                case .connected: store.send(.connectionEvent(.connected))
                case .dropped: store.send(.connectionEvent(.disconnected(reason: "dropped")))
                case .disconnect: store.send(.disconnect)
                }
                n &+= 1
                store.send(.send(raw(n)))
                if store.withState(\.status) != .online {
                    #expect(idle(store), "\(sequence) at \(step)")
                } else if settled {
                    let frame = framed(n)
                    expected.append(frame)
                    #expect(await eventually { wire.written.value.last == frame }, "\(sequence) at \(step)")
                }
            }
            store.send(.connect)
            store.send(.connectionEvent(.connected))
            n &+= 1
            let last = framed(n)
            expected.append(last)
            store.send(.send(raw(n)))
            #expect(await eventually { wire.written.value.last == last }, "\(sequence)")
            #expect(await eventually { idle(store) }, "\(sequence)")
            try? await Task.sleep(for: .milliseconds(5))
            #expect(wire.written.value == expected, "\(sequence)")
        }
    }
}
