import Testing
import Foundation
@testable import ReTiCA

// A relaunch puts stored entries back with `PropagationStore.restore`, which validates nothing, and a
// host admits entries it persisted without a stamp value with `PropagationStore.admit`, away from the
// reducer. The seam for "no stamp work" is `LXStamper.workblockCounter`: a validation derives one
// workblock, and nothing else here does.
//
// Scenario matrix (store level; the service node's is in LXMFServiceNodePeeringTests, the app's in
// NodeLaunchRestoreTests):
//
// | entries handed back            | store before | expected                                             | test |
// |--------------------------------|--------------|------------------------------------------------------|------|
// | with value and time            | empty        | all stored, same values, times, order, offer; 0 workblocks | restoringStoredEntriesDerivesNoStampWorkblock |
// | with value, cost raised since  | empty        | kept; an offer still filters on the recorded value   | restoreKeepsAnEntryStoredUnderALowerCost |
// | none                           | empty / not  | nothing changes                                      | anEmptyRestorationChangesNothing |
// | an id already stored           | holds it     | the stored one stays                                 | restoreSkipsAnIdAlreadyStored |
// | one id twice                   | empty        | the first is kept                                    | restoreSkipsAnIdAlreadyStored |
// | older than what is stored      | newer entries| sorts by received time; eviction takes the oldest    | aLateJoiningEntrySortsAndEvictsByReceivedTime |
// | more than the limit            | empty        | oldest evicted and reported                          | restoreOverTheLimitEvictsTheOldestAndReportsThem |
// | without value: valid stamp     | n/a (admit)  | the entry `ingest` stores; 1 workblock               | admitReturnsWhatIngestStores |
// | without value: invalid stamp   | n/a (admit)  | nil                                                  | admitRefusesWhatIngestRefuses |
// | without value: too short       | n/a (admit)  | nil                                                  | admitRefusesWhatIngestRefuses |
// | without value, cost 0          | n/a (admit)  | accepted, nil value, 0 workblocks                    | admitReturnsWhatIngestStores |

private let day0 = Date(timeIntervalSince1970: 1_700_000_000)

/// A stamped propagation entry (`lxmf_data ‖ stamp`) worth at least `cost`, long enough for the
/// length rule.
private func stamped(_ label: String, dest: UInt8 = 0xAA, cost: Double = 4, padding: Int = 0) async -> Data {
    let core = Data(repeating: dest, count: 16) + Data(label.utf8)
        + Data(repeating: 0x5E, count: LXMessage.lxmfOverhead + padding)
    // Valid through its workblock only: the tests here count workblocks (`legacyOnlyPnStamp`).
    let stamp = await legacyOnlyPnStamp(transientId: LXMFPropagation.transientId(lxmfData: core),
                                        targetCost: cost)
    return core + stamp
}

private func container(_ entries: [Data]) -> Data {
    LXMFPropagation.container(timestamp: 1_700_000_000, entries: entries)
}

/// What a host keeps of each stored entry, oldest first: all that `restore` is given back.
private func persisted(_ store: PropagationStore) -> [PropagationStore.Entry] {
    store.entries(forTransientIds: store.transientIds).map {
        PropagationStore.Entry(transientId: $0.transientId, destinationHash: $0.destinationHash,
                               lxmfData: $0.lxmfData, stampValue: $0.stampValue, receivedAt: $0.receivedAt)
    }
}

/// An entry as a caller sees it, without the store's internal sequence.
private struct Seen: Equatable {
    var id: Data, dest: Data, bytes: Data, value: Double?, received: Date
    init(_ e: PropagationStore.Entry) {
        id = e.transientId; dest = e.destinationHash; bytes = e.lxmfData; value = e.stampValue; received = e.receivedAt
    }
}
private func seen(_ store: PropagationStore) -> [Seen] {
    store.entries(forTransientIds: store.transientIds).map(Seen.init)
}

private func workblocks(_ body: () -> Void) -> Int {
    let counter = LXStamper.WorkblockCounter()
    LXStamper.$workblockCounter.withValue(counter) { body() }
    return counter.count
}

/// The regression: a relaunch re-validated every stored entry's stamp (one workblock each, 16.7 ms on
/// the owner's Mac, 39,807 entries, on the main thread). Entries handed back with the value and time
/// the store recorded go back without any stamp work, and the store is the one that was persisted:
/// same entries, values, received times, order, and the same offer to a peer.
@Test func restoringStoredEntriesDerivesNoStampWorkblock() async {
    let entries = [await stamped("one"), await stamped("two", dest: 0xBB), await stamped("three")]
    var before = PropagationStore(targetStampCost: 4)
    for (i, entry) in entries.enumerated() {
        before.ingest(container: container([entry]), now: day0.addingTimeInterval(Double(i) * 86_400 * 5))
    }
    #expect(before.count == 3)
    let rows = persisted(before)
    #expect(rows.allSatisfy { ($0.stampValue ?? 0) >= 4 })

    // The seam is live: putting the same bytes back through `ingest` validates each one.
    var reingested = PropagationStore(targetStampCost: 4)
    #expect(workblocks { reingested.ingest(container: container(entries), now: day0) } == 3)

    var after = PropagationStore(targetStampCost: 4)
    var evicted: [Data] = ["sentinel".data(using: .utf8)!]
    let restoration = PropagationStore.Restoration(rows)       // built where the host reads its rows
    #expect(workblocks { evicted = after.restore(restoration) } == 0)
    #expect(evicted.isEmpty)
    #expect(seen(after) == seen(before))
    #expect(after.transientIds == before.transientIds)
    #expect(after.entries(forDestination: Data(repeating: 0xAA, count: 16)).map(Seen.init)
            == before.entries(forDestination: Data(repeating: 0xAA, count: 16)).map(Seen.init))

    // A peer that accepts cost 4 is offered the same ids in the same order as before the restart.
    // Ten days on, the entries' ages differ in weight, so the order depends on the received times.
    let now = day0.addingTimeInterval(86_400 * 20)
    func offer(_ store: PropagationStore) -> [Data] {
        let o = store.offerCandidates(acceptedAt: 4, transferLimitKB: 256, syncLimitKB: 10_240, excluding: [], now: now)
        #expect(o.lowValue.isEmpty)
        return o.offer
    }
    #expect(offer(after) == offer(before))
    #expect(offer(after).count == 3)
    #expect(offer(after) != after.transientIds, "the offer is weighted by age, so it is not ingest order")

    // And the next entry ingested after a restore is the newest, not a collision with a restored one.
    let fresh = await stamped("four")
    after.ingest(container: container([fresh]), now: now)
    #expect(after.count == 4)
    #expect(after.transientIds.last == LXMFPropagation.transientId(lxmfData: Data(fresh.dropLast(LXStamper.stampSize))))
}

/// Reference's restart reads each entry's value from its file name and does not compare it with the
/// configured cost (LXMRouter.py:648-671): an entry accepted at cost 4 stays in a store that now asks
/// 12, where `ingest` would refuse it. Its recorded value still keeps it out of an offer to a peer
/// that asks for more.
@Test func restoreKeepsAnEntryStoredUnderALowerCost() async {
    let entry = await stamped("cheap")
    var old = PropagationStore(targetStampCost: 4)
    old.ingest(container: container([entry]), now: day0)
    let rows = persisted(old)
    let value = rows[0].stampValue!
    // The fixture must sit below the new cost for the test to mean anything.
    guard value < 12 else { return }

    var raised = PropagationStore(targetStampCost: 12)
    #expect(raised.ingest(container: container([entry]), now: day0).added.isEmpty, "control: ingest refuses it")
    raised.restore(.init(rows))
    #expect(seen(raised) == seen(old))
    let high = raised.offerCandidates(acceptedAt: value + 1, transferLimitKB: nil, syncLimitKB: nil, excluding: [], now: day0)
    #expect(high.offer.isEmpty && high.lowValue == [rows[0].transientId])
    let low = raised.offerCandidates(acceptedAt: value, transferLimitKB: nil, syncLimitKB: nil, excluding: [], now: day0)
    #expect(low.offer == [rows[0].transientId])
}

@Test func anEmptyRestorationChangesNothing() async {
    var empty = PropagationStore(targetStampCost: 4)
    #expect(empty.restore(.init([])).isEmpty)
    #expect(empty.count == 0)

    var holding = PropagationStore(targetStampCost: 0)
    holding.ingest(container: container([Data(repeating: 1, count: 120)]), now: day0)
    let was = holding
    #expect(holding.restore(.init([])).isEmpty)
    #expect(holding == was)
    #expect(PropagationStore.Restoration([]).isEmpty && PropagationStore.Restoration([]).count == 0)
}

/// An id the store already holds (an entry ingested live while the host was still admitting its old
/// rows) keeps the stored entry; of two rows with one id the first is kept.
@Test func restoreSkipsAnIdAlreadyStored() async {
    var store = PropagationStore(targetStampCost: 0)
    let bytes = Data(repeating: 7, count: 120)
    store.ingest(container: container([bytes]), now: day0.addingTimeInterval(50))
    let id = store.transientIds[0]
    let dest = Data(repeating: 7, count: 16)
    let stale = PropagationStore.Entry(transientId: id, destinationHash: dest, lxmfData: bytes, stampValue: 9, receivedAt: day0)
    let other = PropagationStore.Entry(transientId: Data(repeating: 2, count: 32), destinationHash: dest,
                                       lxmfData: Data(repeating: 8, count: 120), stampValue: 5, receivedAt: day0)
    var twice = other
    twice.lxmfData = Data(repeating: 9, count: 120)

    let restoration = PropagationStore.Restoration([stale, other, twice])
    #expect(restoration.count == 2)
    #expect(Set(restoration.transientIds) == [id, other.transientId])
    store.restore(restoration)
    #expect(store.count == 2)
    let kept = store.entries(forTransientIds: [id, other.transientId])
    #expect(kept[0].receivedAt == day0.addingTimeInterval(50) && kept[0].stampValue == nil, "the stored entry stays")
    #expect(kept[1].lxmfData == other.lxmfData, "the first of two rows with one id")
}

/// A back-filled entry joins a store that already holds entries received after it. Oldest-first is by
/// received time, so it sorts ahead of them, and when the store is over its limit it is the one
/// evicted, not whatever joined first.
@Test func aLateJoiningEntrySortsAndEvictsByReceivedTime() async {
    func entry(_ byte: UInt8, at seconds: Double) -> PropagationStore.Entry {
        PropagationStore.admit(lxmfData: Data(repeating: byte, count: 100),
                               receivedAt: day0.addingTimeInterval(seconds), targetStampCost: 0)!
    }
    let old = entry(1, at: 0), middle = entry(2, at: 100), new = entry(3, at: 200)

    var store = PropagationStore(storageLimitBytes: 300, targetStampCost: 0)
    store.restore(.init([middle, new]))           // the rows that had a value
    #expect(store.restore(.init([old])).isEmpty)  // a back-filled one joins
    #expect(store.transientIds == [old, middle, new].map(\.transientId))
    #expect(store.entries(forDestination: old.destinationHash).map(\.transientId) == [old.transientId])

    // One more live entry takes the store over 300 bytes: the oldest RECEIVED leaves.
    let live = Data(repeating: 4, count: 100)
    let result = store.ingest(container: container([live]), now: day0.addingTimeInterval(300))
    #expect(result.evicted == [old.transientId])
    #expect(store.transientIds.first == middle.transientId)

    // An entry received at the same instant as another keeps the order it was taken in.
    var ties = PropagationStore(targetStampCost: 0)
    ties.ingest(container: container([Data(repeating: 9, count: 100), Data(repeating: 8, count: 100)]), now: day0)
    #expect(ties.transientIds == [9, 8].map {
        LXMFPropagation.transientId(lxmfData: LXMFPropagation.strippedCore(lxmfData: Data(repeating: UInt8($0), count: 100)))
    })
}

@Test func restoreOverTheLimitEvictsTheOldestAndReportsThem() async {
    let rows = (0..<5).map { i in
        PropagationStore.admit(lxmfData: Data(repeating: UInt8(i + 1), count: 100),
                               receivedAt: day0.addingTimeInterval(Double(i)), targetStampCost: 0)!
    }
    var store = PropagationStore(storageLimitBytes: 300, targetStampCost: 0)
    let evicted = store.restore(.init(rows.reversed()))      // not in age order: the times decide
    #expect(evicted == rows[0..<2].map(\.transientId))
    #expect(store.transientIds == rows[2...].map(\.transientId))
}

/// 200 entries of five sizes, handed over in an order that is not their age order, four to each
/// received time (of those, the one handed over first is the older). Returns them oldest first.
private func agedEntries() -> (rows: [PropagationStore.Entry], oldestFirst: [PropagationStore.Entry]) {
    let count = 200
    let times = (0..<count).map { Double((($0 * 37) % count) / 4) }       // 37 and 200 share no factor
    let rows = (0..<count).map { i -> PropagationStore.Entry in
        var bytes = Data(repeating: 0xE1, count: 100 + (i % 5) * 20)
        withUnsafeBytes(of: UInt32(i).bigEndian) { bytes.replaceSubrange(16..<20, with: $0) }
        return PropagationStore.admit(lxmfData: bytes, receivedAt: day0.addingTimeInterval(times[i]),
                                      targetStampCost: 0)!
    }
    let order = (0..<count).sorted { times[$0] != times[$1] ? times[$0] < times[$1] : $0 < $1 }
    return (rows, order.map { rows[$0] })
}

/// However many entries have to go, they go oldest first (received time, then the order the store
/// took them in), no more of them than it takes to be at the limit, and the rest stay. The counts are
/// either side of 32, the number of oldest entries the store picks out before it sorts the rest.
@Test(arguments: [0, 1, 2, 5, 31, 32, 33, 34, 100, 199, 200])
func anEvictionOfAnySizeTakesTheOldestFirst(count: Int) async {
    let (rows, oldestFirst) = agedEntries()
    let total = rows.reduce(0) { $0 + $1.lxmfData.count }
    let leaving = oldestFirst.prefix(count)
    let limit = total - leaving.reduce(0) { $0 + $1.lxmfData.count }

    // At exactly the limit after `count` evictions: the store may be AT its limit, so no more go.
    var store = PropagationStore(storageLimitBytes: limit, targetStampCost: 0)
    #expect(store.restore(.init(rows)) == leaving.map(\.transientId))
    #expect(store.transientIds == oldestFirst.dropFirst(count).map(\.transientId))
    #expect(store.sizeBytes == limit)

    // One byte less room: one more entry goes, the next oldest.
    guard count < rows.count else { return }
    var tighter = PropagationStore(storageLimitBytes: limit - 1, targetStampCost: 0)
    #expect(tighter.restore(.init(rows)) == oldestFirst.prefix(count + 1).map(\.transientId))
    #expect(tighter.transientIds == oldestFirst.dropFirst(count + 1).map(\.transientId))
}

/// The same through `ingest`: a container that takes a full store over its limit pushes out the
/// oldest entries, 40 of them here, and what it reports evicted is what left.
@Test func aContainerThatOverfillsTheStoreEvictsTheOldestInOrder() async {
    let (rows, oldestFirst) = agedEntries()
    let total = rows.reduce(0) { $0 + $1.lxmfData.count }
    var store = PropagationStore(storageLimitBytes: total, targetStampCost: 0)
    #expect(store.restore(.init(rows)).isEmpty)

    let incoming = (0..<40).map { i -> Data in
        var bytes = Data(repeating: 0xD2, count: 140)
        withUnsafeBytes(of: UInt32(i).bigEndian) { bytes.replaceSubrange(16..<20, with: $0) }
        return bytes
    }
    var room = 0, leaving: [Data] = []
    for entry in oldestFirst where room < 40 * 140 {
        room += entry.lxmfData.count
        leaving.append(entry.transientId)
    }
    #expect(leaving.count > 32, "more than the store picks out without sorting")

    let result = store.ingest(container: container(incoming), now: day0.addingTimeInterval(1000))
    #expect(result.evicted == leaving)
    #expect(result.added.count == 40)
    #expect(store.transientIds == oldestFirst.dropFirst(leaving.count).map(\.transientId) + result.added)
    #expect(store.sizeBytes <= total)
}

/// The cost guard for an eviction of many entries. Before, each entry evicted cost a sum of the
/// store's sizes and a search for its oldest entry, so evicting half of a store cost its size
/// squared: a restore of a table well over the limit (a lowered limit, or rows a back-fill adds)
/// would hold the reducer for that long. Now the sizes are summed once and the store is sorted once.
///
/// Measured as this thread's CPU time for one restore that evicts half of what it is given, the least
/// of five for each size, the sizes taking turns. 16 times the entries cost about 23 times the work
/// now (a sort) and 256 times before; CPU time for the same work moves by two or three times on a
/// loaded machine, so the bound is 80.
@Test func evictingHalfAStoreCostsASortNotItsSizeSquared() async {
    func half(_ count: Int) -> (restoration: PropagationStore.Restoration, limit: Int) {
        let rows = (0..<count).map { i -> PropagationStore.Entry in
            var bytes = Data(repeating: 0xE1, count: 120)
            withUnsafeBytes(of: UInt32(i).bigEndian) { bytes.replaceSubrange(16..<20, with: $0) }
            return PropagationStore.admit(lxmfData: bytes, receivedAt: day0.addingTimeInterval(Double((i * 7919) % count)),
                                          targetStampCost: 0)!
        }
        return (.init(rows), count / 2 * 120)
    }
    func cpu(_ fixture: (restoration: PropagationStore.Restoration, limit: Int)) -> UInt64 {
        var store = PropagationStore(storageLimitBytes: fixture.limit, targetStampCost: 0)
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let evicted = store.restore(fixture.restoration)
        let spent = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) &- start
        #expect(evicted.count == fixture.restoration.count / 2)
        return spent
    }
    let small = half(500), large = half(8_000)
    var smallTimes: [UInt64] = [], largeTimes: [UInt64] = []
    for _ in 0..<5 {
        smallTimes.append(cpu(small))
        largeTimes.append(cpu(large))
    }
    let least = (small: Double(smallTimes.min() ?? 0), large: Double(largeTimes.min() ?? 0))
    print(String(format: "eviction of half a store, least of 5: %.1f µs for 500 entries, %.1f µs for 8,000; ratio %.2f",
                 least.small / 1e3, least.large / 1e3, least.large / max(least.small, 1)))
    #expect(least.large < least.small * 80, "evicting many entries must not cost the store's size squared")
}

/// `admit` is `ingest`'s admission rule for one entry: the entry it returns is the one `ingest`
/// stores, and it is where the stamp work is (one workblock at a cost above 0, none at cost 0).
@Test func admitReturnsWhatIngestStores() async {
    let bytes = await stamped("admitted")
    var store = PropagationStore(targetStampCost: 6, stampCostFlexibility: 2)
    store.ingest(container: container([bytes]), now: day0)
    let stored = seen(store)
    #expect(stored.count == 1)

    var admitted: PropagationStore.Entry?
    #expect(workblocks {
        admitted = PropagationStore.admit(lxmfData: bytes, receivedAt: day0, targetStampCost: 6, stampCostFlexibility: 2)
    } == 1)
    #expect(admitted.map(Seen.init) == stored.first)
    #expect((admitted?.stampValue ?? 0) >= 4)

    // Cost 0: accepted unvalidated, no value, no stamp work, as `ingest` at cost 0.
    var open = PropagationStore(targetStampCost: 0)
    open.ingest(container: container([bytes]), now: day0)
    var unvalidated: PropagationStore.Entry?
    #expect(workblocks { unvalidated = PropagationStore.admit(lxmfData: bytes, receivedAt: day0, targetStampCost: 0) } == 0)
    #expect(unvalidated.map(Seen.init) == seen(open).first)
    #expect(unvalidated?.stampValue == nil)

    // A cost the store would refuse falls back to the default (16) as the store's own does; it does
    // not turn validation off. (A cost-4 stamp worth 16 or more is a 1-in-4096 fixture.)
    if (admitted?.stampValue ?? 0) < 16 {
        #expect(PropagationStore.admit(lxmfData: bytes, receivedAt: day0, targetStampCost: -1) == nil)
    }
}

@Test func admitRefusesWhatIngestRefuses() async throws {
    let bytes = await stamped("refused")
    let core = Data(bytes.dropLast(LXStamper.stampSize))
    let badTail = try #require((0...255).lazy.map { Data(repeating: UInt8($0), count: LXStamper.stampSize) }
        .first { LXStamper.validatePnStamp(transientData: core + $0, targetCost: 8) == nil })
    let short = Data(repeating: 0xAA, count: LXStamper.minimumStampedEntryLength - 1)

    for refused in [core + badTail, short] {
        var store = PropagationStore(targetStampCost: 8)
        #expect(store.ingest(container: container([refused]), now: day0).added.isEmpty)
        #expect(PropagationStore.admit(lxmfData: refused, receivedAt: day0, targetStampCost: 8) == nil)
    }
    // Control: the valid stamp is admitted at the cost it was made for.
    #expect(PropagationStore.admit(lxmfData: bytes, receivedAt: day0, targetStampCost: 4) != nil)
    // Too short for a destination hash is refused at cost 0 too.
    #expect(PropagationStore.admit(lxmfData: Data(repeating: 1, count: 8), receivedAt: day0, targetStampCost: 0) == nil)
}
