import Testing
import Foundation
import CryptoKit
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCATransport

extension PathRequestStampGenerator {
    /// A search that never finds anything: it returns nil only once its task is cancelled.
    static let neverFinds = PathRequestStampGenerator { _, _ in
        try? await Task.sleep(for: .seconds(86_400))
        return nil
    }
}

extension DestinationStampGenerator {
    /// A search that never finds anything: it returns nil only once its task is cancelled.
    static let neverFinds = DestinationStampGenerator { _, _ in
        try? await Task.sleep(for: .seconds(86_400))
        return nil
    }
}

// Stamp searches a test controls, for tests where the stamp is incidental: what the node does before,
// after or around a search. A real search's duration is random and costs real CPU, so asserting an
// order against one is a race, and a busy machine runs past the test's time limits. Tests where the
// stamp is the subject (it validates, it matches a reference) name `LXMFStampGenerator.liveValue`.

/// The stamp a controlled delivery search hands back: 32 bytes derived from what the search was asked
/// for. A test that expects `controlledStamp(m.hash, cost)` on the wire proves the node asked for this
/// message at this cost and attached what came back unchanged; that a live search's answer validates
/// is proven where the stamp is the subject.
func controlledStamp(_ messageID: Data, cost: Double) -> Data {
    var input = messageID
    withUnsafeBytes(of: cost.bitPattern.bigEndian) { input.append(contentsOf: $0) }
    return Data(SHA256.hash(data: input))
}

/// Holds each search open until the test ends it with `end(_:found:)`, or the search is cancelled.
/// Keyed by message hash (delivery stamps, propagated packs) or by peering id. `started` lists the
/// keys in the order their searches began, `cancelled` the keys of searches that ended by
/// cancellation.
final class StampGate: @unchecked Sendable {
    private let lock = NSLock()
    private var startedKeys: [Data] = []
    private var cancelledKeys: [Data] = []
    private var waiters: [Data: CheckedContinuation<Bool, Never>] = [:]
    private var ended: [Data: Bool] = [:]
    private var costs: [Data: Double] = [:]
    private var openNow = 0
    private var openMax = 0

    /// True when the test ended the search with a stamp; false when it ended it with none, or the
    /// search was cancelled. `cost` is recorded for `cost(of:)`.
    func search(_ key: Data, cost: Double = 0) async -> Bool {
        let found = await hold(key, cost: cost)
        lock.withLock { openNow -= 1 }
        return found
    }

    private func hold(_ key: Data, cost: Double) async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                lock.withLock {
                    startedKeys.append(key)
                    costs[key] = cost
                    openNow += 1
                    openMax = max(openMax, openNow)
                    if let found = ended[key] { c.resume(returning: found); return }
                    if Task.isCancelled {
                        cancelledKeys.append(key)
                        c.resume(returning: false)
                        return
                    }
                    waiters[key] = c
                }
            }
        } onCancel: {
            lock.withLock {
                guard let waiter = waiters.removeValue(forKey: key) else { return }
                cancelledKeys.append(key)
                waiter.resume(returning: false)
            }
        }
    }

    /// End `key`'s search, now or (if it has not started) the moment it starts.
    func end(_ key: Data, found: Bool = true) {
        lock.withLock {
            ended[key] = found
            waiters.removeValue(forKey: key)?.resume(returning: found)
        }
    }

    var started: [Data] { lock.withLock { startedKeys } }
    var cancelled: [Data] { lock.withLock { cancelledKeys } }
    /// The most searches this gate has held open at once, over the whole test.
    var maxOpen: Int { lock.withLock { openMax } }
    func cost(of key: Data) -> Double? { lock.withLock { costs[key] } }

    /// Waits (real time, bounded) for something that must happen; records an issue if it never does.
    func waitUntilStarted(_ key: Data, sourceLocation: SourceLocation = #_sourceLocation) async {
        for _ in 0..<2000 {
            if started.contains(key) { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("search for \(key.prefix(4).map { String(format: "%02x", $0) }.joined()) never started",
                     sourceLocation: sourceLocation)
    }

    func waitUntilCancelled(_ key: Data, sourceLocation: SourceLocation = #_sourceLocation) async {
        for _ in 0..<2000 {
            if cancelled.contains(key) { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("search for \(key.prefix(4).map { String(format: "%02x", $0) }.joined()) was never cancelled",
                     sourceLocation: sourceLocation)
    }
}

extension LXMFStampGenerator {
    /// Every delivery search ends at once with `controlledStamp(id, cost)`. A propagated pack or a
    /// peering-key search reports an issue: no test that uses this expects one.
    static let instantDelivery = LXMFStampGenerator(
        deliveryStamp: { messageID, cost in controlledStamp(messageID, cost: cost) },
        propagationPack: { _, _, _, _, _ in
            Issue.record("a propagated pack reached a generator that does not expect one")
            return nil
        },
        peeringKey: { _, _ in
            Issue.record("a peering-key search reached a generator that does not expect one")
            return nil
        })

    /// Every delivery search and propagated pack ends at once: `controlledStamp(id, cost)` and `packed`.
    /// A peering-key search reports an issue: no test that uses this expects one.
    static func instant(packed: Data = Data("packed".utf8)) -> LXMFStampGenerator {
        LXMFStampGenerator(
            deliveryStamp: { messageID, cost in controlledStamp(messageID, cost: cost) },
            propagationPack: { _, _, _, _, _ in packed },
            peeringKey: { _, _ in
                Issue.record("a peering-key search reached a generator that does not expect one")
                return nil
            })
    }

    /// As a real search behaves within a test's time: a delivery search or propagated pack below the
    /// node's ceiling cost (`LXMFNode.maxDeliveryStampCost`, `LXMFPropagation.maxPropagationStampCost`)
    /// ends at once (`controlledStamp(id, cost)`, `packed`); one at the ceiling is held open until
    /// its task is cancelled. A peering-key search reports an issue.
    static func instantBelowTheCeiling(packed: Data = Data("packed".utf8)) -> LXMFStampGenerator {
        let held = LXMFStampGenerator.held
        return LXMFStampGenerator(
            deliveryStamp: { messageID, cost in
                cost < LXMFNode.maxDeliveryStampCost
                    ? controlledStamp(messageID, cost: cost) : await held.deliveryStamp(messageID, cost)
            },
            propagationPack: { message, recipient, ratchet, timestamp, cost in
                cost < LXMFPropagation.maxPropagationStampCost
                    ? packed : await held.propagationPack(message, recipient, ratchet, timestamp, cost)
            },
            peeringKey: held.peeringKey)
    }

    /// Delivery searches held open until cancelled (as one at the ceiling cost would be for the length
    /// of a test); propagated packs end at once with `packed`. A peering-key search reports an issue.
    static func heldDeliveryInstantPack(packed: Data = Data("packed".utf8)) -> LXMFStampGenerator {
        let held = LXMFStampGenerator.held
        return LXMFStampGenerator(deliveryStamp: held.deliveryStamp,
                                  propagationPack: { _, _, _, _, _ in packed },
                                  peeringKey: held.peeringKey)
    }

    /// Every delivery search and propagated pack is held open until its task is cancelled, as a
    /// search at the ceiling cost would be for the length of a test.
    static var held: LXMFStampGenerator { .gated(delivery: StampGate(), propagation: StampGate()) }

    /// Delivery searches held on `delivery` (a found one returns `controlledStamp(id, cost)`), propagated
    /// packs held on `propagation` (a found one returns `packed`). A peering-key search reports an
    /// issue: no test that uses this expects one.
    static func gated(delivery: StampGate, propagation: StampGate = StampGate(),
                      packed: Data = Data("packed".utf8)) -> LXMFStampGenerator {
        LXMFStampGenerator(
            deliveryStamp: { messageID, cost in
                await delivery.search(messageID, cost: cost) ? controlledStamp(messageID, cost: cost) : nil
            },
            propagationPack: { message, _, _, _, cost in
                await propagation.search(message.hash, cost: cost) ? packed : nil
            },
            peeringKey: { _, _ in
                Issue.record("a peering-key search reached a generator that does not expect one")
                return nil
            })
    }
}
