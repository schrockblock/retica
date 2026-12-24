import Testing
import Foundation
@testable import ReTiCA

// `PropagationIntake.make` and `PropagationStore.insert(admitted:)`: the two halves a node uses in
// place of `PropagationStore.ingest` so that the stamp validation can run away from its reducer.
// What a node does with them (the queue, the gap between asking and applying, the peers, the wire)
// is in `Tests/ReTiCANodeTests/IncomingValidationOffMainTests.swift`, with the scenario matrix.
// Here: the two halves give what the one step gives, for the same number of workblocks, and each
// kind of item gets the outcome its doc says.

private let cost: Double = 4
private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

private struct Stamped: Sendable {
    var bytes: Data
    var core: Data
    var tid: Data
    /// The stamp's value at the PN workblock.
    var value: Double
}

private let fixtures = LockedBox<[String: Stamped]>([:])

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withValue<T>(_ body: (inout Value) -> T) -> T { lock.lock(); defer { lock.unlock() }; return body(&value) }
}

/// An entry whose stamp is worth at least `cost` (`valid`) or less, found by counting up from zero,
/// so a label always gives the same bytes; `other` takes the second such stamp (the same message
/// under another stamp). Derives a workblock: make the entries before counting.
private func stamped(_ label: String, valid: Bool = true, other: Bool = false) -> Stamped {
    let key = "\(label)|\(valid)|\(other)"
    if let made = fixtures.withValue({ $0[key] }) { return made }
    var core = Data(repeating: 0xC4, count: LXMessage.destinationLength) + Data(label.utf8)
    core += Data(repeating: 0x5E, count: max(0, 160 - core.count))
    let tid = LXMFPropagation.transientId(lxmfData: core)
    let workblock = LXStamper.stampWorkblock(material: tid, expandRounds: LXStamper.workblockExpandRoundsPN)
    var n: UInt64 = 0, toSkip = other ? 1 : 0
    while true {
        var stamp = Data(repeating: 0, count: LXStamper.stampSize - 8)
        withUnsafeBytes(of: n.bigEndian) { stamp.append(contentsOf: $0) }
        n += 1
        guard LXStamper.stampValid(stamp: stamp, targetCost: cost, workblock: workblock) == valid else { continue }
        // LXMF 1.3.2's order checks the stamp over the transient ID itself first, which takes no
        // workblock, and reports a short stamp at the higher of the two values. So a valid stamp here
        // must fail that check (it passes through its workblock only, one workblock each), and an
        // invalid one must be worth no more there than at its workblock (its `value` is what is reported).
        let plain = NetworkStamp.value(stamp: stamp, material: tid)
        guard valid ? plain < cost : plain <= LXStamper.stampValue(workblock: workblock, stamp: stamp) else { continue }
        if toSkip > 0 { toSkip -= 1; continue }
        let made = Stamped(bytes: core + stamp, core: core, tid: tid,
                           value: LXStamper.stampValue(workblock: workblock, stamp: stamp))
        fixtures.withValue { $0[key] = made }
        return made
    }
}

private func workblocks<T>(_ body: () -> T) -> (T, Int) {
    let counter = LXStamper.WorkblockCounter()
    let value = LXStamper.$workblockCounter.withValue(counter) { body() }
    return (value, counter.count)
}

private func request(_ items: [PropagationIntake.Item], cost: Double = cost) -> PropagationIntake.Request {
    PropagationIntake.Request(items: items, targetStampCost: cost, receivedAt: t0)
}

@Suite struct PropagationIntakeTests {
    /// A container with every kind of entry (too short for a stamp, valid, the same one again, a
    /// refused one twice, the same message under another valid stamp, another valid one) judged by
    /// `make` and stored by `insert(admitted:)` leaves the store `ingest` leaves in one step, with
    /// the same added and evicted ids, for the same number of workblocks; with and without a
    /// storage limit that evicts, and at cost 0, where nothing is validated.
    @Test(arguments: [4.0, 0.0], [nil, 400] as [Int?])
    func judgedThenInsertedIsWhatOneStepIngests(cost: Double, limit: Int?) {
        let a = stamped("a"), b = stamped("b"), c = stamped("c")
        let r = stamped("r", valid: false), refused = r.bytes
        let entries = [Data(repeating: 0x33, count: 100), a.bytes, a.bytes, refused, refused,
                       stamped("a", other: true).bytes, b.bytes, c.bytes]
        let empty = PropagationStore(storageLimitBytes: limit ?? 1_000_000, targetStampCost: cost)

        var one = empty
        let (expected, inOneStep) = workblocks {
            one.ingest(container: LXMFPropagation.container(timestamp: 1_700_000_000, entries: entries), now: t0)
        }
        #expect(inOneStep == (cost > 0 ? 5 : 0), "a, the refused one twice, b, c")

        var two = empty
        let (result, judged) = workblocks { PropagationIntake.make(request(entries.map { .init(entry: $0) }, cost: cost)) }
        let (got, inserting) = workblocks {
            two.insert(admitted: result.outcomes.compactMap { outcome -> PropagationStore.Entry? in
                if case let .admitted(entry) = outcome { return entry }
                return nil
            })
        }
        #expect(judged == inOneStep, "one workblock per entry judged, as in one step")
        #expect(inserting == 0, "inserting validates nothing")
        #expect(two == one, "the same entries, times and order")
        #expect(got.added == expected.added && got.evicted == expected.evicted)
        #expect(!result.rejected && result.outcomes.count == entries.count)
        #expect(result.validated == inOneStep, "and the result says how many")
        if cost > 0 {
            #expect(result.outcomes[0] == .refused(.tooShort))
            #expect(result.outcomes[2] == .repeated && result.outcomes[5] == .repeated)
            let underCost = PropagationIntake.Outcome.refused(.underCost(value: r.value))
            #expect(result.outcomes[3] == underCost && result.outcomes[4] == underCost, "refused, with what it is worth")
        }
        #expect((limit != nil) == !expected.evicted.isEmpty, "the limit is the one that evicts")
    }

    /// `insert(admitted:)` does not store an id the store holds by now (it came by another route
    /// after the entry was judged): the stored entry stays as it was and the id is not reported
    /// added.
    @Test func insertingSkipsAnIdTheStoreHoldsByNow() throws {
        let a = stamped("a"), b = stamped("b")
        let earlier = t0.addingTimeInterval(-3600)
        var store = PropagationStore(targetStampCost: cost)
        #expect(store.ingest(container: LXMFPropagation.container(timestamp: 1, entries: [a.bytes]), now: earlier).added == [a.tid])
        let admitted = try [a, b].map {
            try #require(PropagationStore.admit(lxmfData: $0.bytes, receivedAt: t0, targetStampCost: cost))
        }
        let (added, evicted) = store.insert(admitted: admitted)
        #expect(added == [b.tid] && evicted.isEmpty)
        #expect(store.transientIds == [a.tid, b.tid])
        #expect(store.entries(forTransientIds: [a.tid, b.tid]).map(\.receivedAt) == [earlier, t0])
        #expect(store.insert(admitted: admitted).added.isEmpty, "a second time, nothing")
    }

    /// Decisive items (a packet's) are judged first and in order, and the first refusal refuses the
    /// batch: nothing after it is judged, and it costs the workblocks up to and including the
    /// refused one. With none refused each is judged once.
    @Test func aDecisiveRefusalStopsTheBatch() {
        let good = stamped("a"), bad = stamped("r", valid: false), later = stamped("b")
        func decisive(_ entry: Stamped) -> PropagationIntake.Item { .init(entry: entry.bytes, decisive: true) }

        let (second, costOfSecond) = workblocks { PropagationIntake.make(request([decisive(good), decisive(bad), decisive(later)])) }
        let underCost = PropagationIntake.Outcome.refused(.underCost(value: bad.value))
        #expect(second.rejected && costOfSecond == 2 && second.validated == 2)
        #expect(second.outcomes.count == 3 && second.outcomes[1] == underCost && second.outcomes[2] == .unjudged)

        let (first, costOfFirst) = workblocks { PropagationIntake.make(request([decisive(bad), decisive(good)])) }
        #expect(first.rejected && costOfFirst == 1 && first.validated == 1)
        #expect(first.outcomes == [underCost, .unjudged])

        let (none, costOfNone) = workblocks { PropagationIntake.make(request([decisive(good), decisive(later)])) }
        #expect(!none.rejected && costOfNone == 2 && none.validated == 2, "an accepted entry is validated once")
        let admitted = none.outcomes.compactMap { outcome -> Data? in
            if case let .admitted(entry) = outcome { return entry.transientId }
            return nil
        }
        #expect(admitted == [good.tid, later.tid])

        // A refusal that is not decisive (a peer's sync) refuses that entry alone.
        let (sync, _) = workblocks { PropagationIntake.make(request([.init(entry: bad.bytes), .init(entry: good.bytes)])) }
        #expect(!sync.rejected && sync.outcomes.first == underCost)
        if case .admitted? = sync.outcomes.last {} else { Issue.record("the valid entry beside it is admitted") }
    }

    /// An item wanted for its verdict alone is validated (one workblock) and nothing is admitted.
    @Test func aVerdictOnlyItemIsJudgedAndNotAdmitted() {
        let good = stamped("a"), bad = stamped("r", valid: false)
        let (valid, one) = workblocks { PropagationIntake.make(request([.init(entry: good.bytes, wanted: false, decisive: true)])) }
        #expect(valid == .init(outcomes: [.valid], rejected: false, validated: 1) && one == 1)
        let (invalid, other) = workblocks { PropagationIntake.make(request([.init(entry: bad.bytes, wanted: false, decisive: true)])) }
        #expect(invalid == .init(outcomes: [.refused(.underCost(value: bad.value))], rejected: true, validated: 1) && other == 1)
        let atZero = PropagationIntake.make(request([.init(entry: bad.bytes, wanted: false, decisive: true)], cost: 0))
        #expect(atZero == .init(outcomes: [.valid], rejected: false), "at cost 0 nothing is refused for its stamp")
    }

    /// An item for this device gives the stampless core to deliver, and the hash of the stamped
    /// bytes it was validated as; refused when its stamp is under the cost. At cost 0 the core is
    /// what the entry is, with no hash, and one shorter than a message is refused.
    @Test func anItemForThisDeviceGivesItsCoreAndTheHashOfItsStampedBytes() {
        let good = stamped("a"), bad = stamped("r", valid: false)
        let (result, derived) = workblocks {
            PropagationIntake.make(request([.init(entry: good.bytes, own: true), .init(entry: bad.bytes, own: true)]))
        }
        #expect(derived == 2 && !result.rejected && result.validated == 2)
        #expect(result.outcomes == [.own(core: good.core, stampedHash: Crypto.fullHash(good.bytes)),
                                    .refused(.underCost(value: bad.value))])

        let short = Data(repeating: 0x11, count: 20)
        let (atZero, none) = workblocks {
            PropagationIntake.make(request([.init(entry: good.bytes, own: true), .init(entry: short, own: true)], cost: 0))
        }
        #expect(none == 0 && atZero.validated == 0)
        #expect(atZero.outcomes == [.own(core: LXMFPropagation.strippedCore(lxmfData: good.bytes), stampedHash: nil),
                                    .refused(.tooShort)])
    }

    // MARK: Why an entry is refused (for the batch report)

    /// `assessPnStamp` is `validatePnStamp` with the reason: valid for the same entries with the same
    /// result, and for the others "too short" (144 bytes, no workblock) or "under the cost" with the
    /// value the stamp does have, which is `stampValue`'s. One workblock each, as before, at 145
    /// bytes too. Both sides of the cost: the same stamp is valid at the cost it is worth and under
    /// the cost one grid step above.
    @Test func theAssessmentIsTheVerdictWithItsReason() throws {
        let good = stamped("a"), bad = stamped("r", valid: false)
        let short = Data(repeating: 0x33, count: LXStamper.minimumStampedEntryLength - 1)
        let shortest = Data(repeating: 0x33, count: LXStamper.minimumStampedEntryLength)

        let (valid, forValid) = workblocks { LXStamper.assessPnStamp(transientData: good.bytes, targetCost: cost) }
        let verdict = try #require(LXStamper.validatePnStamp(transientData: good.bytes, targetCost: cost))
        #expect(valid == .valid(transientId: verdict.transientId, lxmfData: verdict.lxmfData, value: verdict.value,
                                stamp: verdict.stamp))
        #expect(verdict.transientId == good.tid && verdict.value == good.value && good.value >= cost && forValid == 1)

        let (under, forUnder) = workblocks { LXStamper.assessPnStamp(transientData: bad.bytes, targetCost: cost) }
        #expect(under == .underCost(value: bad.value) && bad.value < cost && forUnder == 1)
        #expect(LXStamper.validatePnStamp(transientData: bad.bytes, targetCost: cost) == nil)

        let (tooShort, forShort) = workblocks { LXStamper.assessPnStamp(transientData: short, targetCost: cost) }
        #expect(tooShort == .tooShort && forShort == 0, "refused on its length, before any workblock")
        #expect(LXStamper.validatePnStamp(transientData: short, targetCost: cost) == nil)
        let (longEnough, forLongEnough) = workblocks { LXStamper.assessPnStamp(transientData: shortest, targetCost: 0) }
        // At cost 0 the check over the transient ID itself, which LXMF 1.3.2 makes first and which
        // takes no workblock, accepts any stamp: validated, with none derived.
        #expect(forLongEnough == 0, "145 bytes is validated, by the check that takes no workblock")
        if case .valid = longEnough {} else { Issue.record("at cost 0 every stamp is valid") }

        // The cost's two sides, with one stamp.
        if case .valid = LXStamper.assessPnStamp(transientData: bad.bytes, targetCost: bad.value) {} else {
            Issue.record("a stamp meets the cost it is worth")
        }
        #expect(LXStamper.assessPnStamp(transientData: bad.bytes, targetCost: bad.value + 1.0 / 256)
                == .underCost(value: bad.value))
        #expect(LXStamper.validatePnStamp(transientData: bad.bytes, targetCost: bad.value) != nil)
        #expect(LXStamper.validatePnStamp(transientData: bad.bytes, targetCost: bad.value + 1.0 / 256) == nil)
    }

    /// `PropagationStore.assess` is `admit` with the reason: the same entry admitted, the same
    /// workblock, and a refusal named. The flexibility lowers the cost for both alike.
    @Test func theStoresAssessmentIsItsAdmissionWithTheReason() throws {
        let good = stamped("a"), bad = stamped("r", valid: false)
        let short = Data(repeating: 0x33, count: 100)
        func assess(_ entry: Data, cost: Double = cost, flexibility: Double = 0) -> (PropagationStore.Admission, Int) {
            workblocks { PropagationStore.assess(lxmfData: entry, receivedAt: t0, targetStampCost: cost,
                                                 stampCostFlexibility: flexibility) }
        }
        func admit(_ entry: Data, cost: Double = cost, flexibility: Double = 0) -> PropagationStore.Entry? {
            PropagationStore.admit(lxmfData: entry, receivedAt: t0, targetStampCost: cost, stampCostFlexibility: flexibility)
        }

        let admitted = try #require(admit(good.bytes))
        #expect(assess(good.bytes) == (.admitted(admitted), 1) && admitted.stampValue == good.value)
        #expect(assess(bad.bytes) == (.refused(.underCost(value: bad.value)), 1) && admit(bad.bytes) == nil)
        #expect(assess(short) == (.refused(.tooShort), 0) && admit(short) == nil)

        // The flexibility that just lets the refused one in, and the one a grid step short of it.
        let enough = cost - bad.value
        let lenient = try #require(admit(bad.bytes, flexibility: enough))
        #expect(assess(bad.bytes, flexibility: enough).0 == .admitted(lenient))
        #expect(assess(bad.bytes, flexibility: enough - 1.0 / 256).0 == .refused(.underCost(value: bad.value)))
        #expect(admit(bad.bytes, flexibility: enough - 1.0 / 256) == nil)

        // Cost 0: nothing is validated; only an entry with no destination hash is refused.
        let atZero = try #require(admit(bad.bytes, cost: 0))
        #expect(assess(bad.bytes, cost: 0) == (.admitted(atZero), 0) && atZero.stampValue == nil)
        let noDestination = Data(repeating: 0x33, count: LXMessage.destinationLength - 1)
        #expect(assess(noDestination, cost: 0) == (.refused(.tooShort), 0) && admit(noDestination, cost: 0) == nil)
    }

    /// `Result.validated` is the number of workblocks the request cost, for every kind of item
    /// together: too short (none), valid, the same id again (none), under the cost, for this device,
    /// wanted for its verdict only, and behind a decisive refusal (none). At cost 0 it is 0.
    @Test func theResultCountsTheWorkblocksItCost() {
        let a = stamped("a"), b = stamped("b"), bad = stamped("r", valid: false)
        let short = Data(repeating: 0x33, count: 100)
        let sync: [PropagationIntake.Item] = [
            .init(entry: short), .init(entry: a.bytes), .init(entry: a.bytes), .init(entry: bad.bytes),
            .init(entry: bad.bytes), .init(entry: b.bytes, own: true), .init(entry: bad.bytes, own: true),
            .init(entry: short, own: true),
        ]
        let (whole, forSync) = workblocks { PropagationIntake.make(request(sync)) }
        #expect(forSync == 5 && whole.validated == 5, "a, the refused one twice, and the two for this device")

        let packet: [PropagationIntake.Item] = [
            .init(entry: a.bytes, decisive: true), .init(entry: b.bytes, wanted: false, decisive: true),
            .init(entry: short, decisive: true), .init(entry: bad.bytes, decisive: true),
        ]
        let (refusedOnLength, forPacket) = workblocks { PropagationIntake.make(request(packet)) }
        #expect(refusedOnLength.rejected && forPacket == 2 && refusedOnLength.validated == 2,
                "the two before the short one; the short one costs none and nothing behind it is judged")
        #expect(refusedOnLength.outcomes[2] == .refused(.tooShort) && refusedOnLength.outcomes[3] == .unjudged)

        let (atZero, none) = workblocks { PropagationIntake.make(request(sync + packet, cost: 0)) }
        #expect(none == 0 && atZero.validated == 0)
    }

    /// `makeOffMain` gives what `make` gives, and nil (with no workblock derived) when its task is
    /// cancelled: the node that asked is gone.
    @Test func offMainGivesTheSameAndNothingOnceCancelled() async {
        let asked = request([.init(entry: stamped("a").bytes), .init(entry: stamped("r", valid: false).bytes)])
        #expect(await PropagationIntake.makeOffMain(asked) == PropagationIntake.make(asked))

        let counter = LXStamper.WorkblockCounter()
        let cancelled = await LXStamper.$workblockCounter.withValue(counter) {
            await Task { () -> PropagationIntake.Result? in
                withUnsafeCurrentTask { $0?.cancel() }
                return await PropagationIntake.makeOffMain(asked)
            }.value
        }
        #expect(cancelled == nil && counter.count == 0)
    }

    /// The counter records each batch judged in its scope, and that a `make` called on the main
    /// thread ran there.
    @MainActor @Test func theCounterRecordsEachBatchJudgedAndWhere() {
        let asked = request([.init(entry: stamped("a").bytes)])
        let counter = PropagationIntake.Counter()
        PropagationIntake.$counter.withValue(counter) {
            _ = PropagationIntake.make(asked)
            _ = PropagationIntake.make(asked)
        }
        _ = PropagationIntake.make(asked)
        #expect(counter.count == 2 && counter.onMainThread == 2)
    }
}
