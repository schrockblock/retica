import Testing
import Foundation
@testable import ReTiCA

// `PropagationStore.offerCandidates`: reference `LXMPeer.sync`'s offer selection (LXMPeer.py:339-384,
// LXMRouter.get_weight :1188-1199). The same rule against a real LXMPeer is in
// PNOfferLimitsCrossValidationTests; the per-peer handled set around it is in PNNodeOfferLimitsTests.

private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
private let day: TimeInterval = 60 * 60 * 24

/// A store holding entries of exactly `sizes[i]` bytes, received `ages[i]` seconds before `t0`, in
/// that order, all valued 16. Returns the store and the ids in the same order.
private func store(sizes: [Int], ages: [TimeInterval]? = nil) -> (PropagationStore, [Data]) {
    var store = PropagationStore(targetStampCost: 0)
    var ids: [Data] = []
    for (i, size) in sizes.enumerated() {
        let tag = Data("entry-\(i)-".utf8)
        let data = Data(repeating: 0xAB, count: 16) + tag + Data(repeating: 0x5A, count: size - 16 - tag.count)
        let added = store.ingest(container: LXMFPropagation.container(timestamp: 0, entries: [data]),
                                 now: t0.addingTimeInterval(-(ages?[i] ?? 0))).added
        precondition(added.count == 1 && data.count == size)
        store.setStampValue(16, forTransientId: added[0])
        ids.append(added[0])
    }
    return (store, ids)
}

private func select(_ store: PropagationStore, transferKB: Int? = nil, syncKB: Int? = nil,
                    minimum: Double = 0, excluding: Set<Data> = [])
    -> (offer: [Data], oversized: [Data], lowValue: [Data]) {
    store.offerCandidates(acceptedAt: minimum, transferLimitKB: transferKB, syncLimitKB: syncKB,
                          excluding: excluding, now: t0)
}

@Test func ingestRecordsReceivedAtFromNow() {
    let (s, ids) = store(sizes: [100, 100], ages: [0, 3 * day])
    #expect(s.entries(forTransientIds: ids).map(\.receivedAt) == [t0, t0.addingTimeInterval(-3 * day)])
}

/// Review Focus 1: a peer announcing 256 KB is never offered an entry whose transfer size (size + 16)
/// exceeds 256 * 1000: 255984 bytes is offered, 255985 is reported oversized.
@Test func offerSkipsAndReportsEntriesOverThePeerTransferLimit() {
    let (s, ids) = store(sizes: [255_985, 255_984, 300_000])
    let got = select(s, transferKB: 256, syncKB: 10240)
    #expect(got.offer == [ids[1]])
    #expect(got.oversized == [ids[0], ids[2]])
    #expect(got.lowValue.isEmpty)
}

/// Review Focus 2: a sync limit smaller than the first entry (in weight order) skips that entry and
/// still offers the later, smaller ones that fit — skip, not stop. The skipped one is NOT oversized:
/// it fits the transfer limit and may go in a later sync.
@Test func offerSkipsAnEntryOverTheSyncLimitAndKeepsGoing() {
    // 3000 B new (weight 3000), 900 B 30 days old (6750), 1000 B 40 days old (10000).
    let (s, ids) = store(sizes: [3000, 1000, 900], ages: [0, 40 * day, 30 * day])
    // The premise, without a sync limit: the 3000 B entry is first in weight order.
    #expect(select(s, transferKB: 256).offer == [ids[0], ids[2], ids[1]])
    let got = select(s, transferKB: 256, syncKB: 2)
    #expect(got.offer == [ids[2], ids[1]])          // 24 + 916 = 940, then 940 + 1016 = 1956 < 2000
    #expect(got.oversized.isEmpty)
}

/// The sync limit refuses a running total EQUAL to it (`>=`), and the starting total is 24.
@Test func offerSyncLimitRefusesATotalEqualToTheLimit() {
    let (exact, _) = store(sizes: [960])                        // 24 + 976 = 1000
    #expect(select(exact, syncKB: 1).offer.isEmpty)
    let (under, ids) = store(sizes: [959])                      // 24 + 975 = 999
    #expect(select(under, syncKB: 1).offer == ids)
}

/// Weight = max(1, age/4 days) * size, ascending: of equal size, an older entry (past 4 days) sorts
/// after a newer one; a smaller entry sorts first; equal weights go in the store's order, which is
/// received time and then ingest order. (Reference's stable sort leaves ties in its entry table's
/// order: ingest order while it runs, directory order after a restart. On a running node received
/// time and ingest order agree; this fixture ingests an older entry after a newer one, which only a
/// restore's late-joining entries do, `PropagationStore.restore`.)
@Test func offerIsInReferenceWeightOrder() {
    // Ingest order: 100 B 10 days (250), 200 B new (200), 100 B 5 days (125), 150 B new (150),
    // 100 B new (100), 100 B 2 days (100: under 4 days the factor is 1), 100 B new (100).
    let (s, ids) = store(sizes: [100, 200, 100, 150, 100, 100, 100],
                         ages: [10 * day, 0, 5 * day, 0, 0, 2 * day, 0])
    #expect(select(s).offer == [ids[5], ids[4], ids[6], ids[2], ids[3], ids[1], ids[0]])
}

@Test func offerLeavesOutHandledIdsAndReportsLowValueOnes() {
    let (base, ids) = store(sizes: [100, 101, 102, 5000])
    var s = base
    s.setStampValue(12.99609375, forTransientId: ids[1])
    let got = select(s, transferKB: 1, minimum: 13, excluding: [ids[0], ids[3]])
    #expect(got.offer == [ids[2]])
    #expect(got.lowValue == [ids[1]])
    #expect(got.oversized.isEmpty)                  // the 5000 B one is handled, so not even reported
}

/// With `among` (a peer's unhandled ids) the selection is the whole-store selection narrowed to those
/// ids, each list in the order the whole-store one has: low-value ids oldest first, the offer by
/// weight and then oldest first. Ids the store does not hold are left out.
///
/// 80 entries taken in an order that is not their age order (only a restore's late-joining entries
/// do that), four sizes so that weights tie, every third one low-valued; the peer has every second
/// one still to get and has handled every fifth.
@Test func offerAmongAPeersIdsKeepsTheOrderOfTheWholeStoreSelection() {
    let count = 80
    let hours = (0..<count).map { Double(($0 * 7) % count) }            // a permutation: 7 and 80 share no factor
    let sizes = (0..<count).map { 100 + ($0 % 4) * 10 }
    let (base, ids) = store(sizes: sizes, ages: hours.map { $0 * 3600 })   // all under 4 days: weight = size
    var s = base
    for i in 0..<count where i % 3 == 0 { s.setStampValue(12, forTransientId: ids[i]) }

    let among = Set((0..<count).filter { $0 % 2 == 0 }.map { ids[$0] })
        .union([Data(repeating: 0xEE, count: 32), Data(repeating: 0xEF, count: 32)])   // not stored
    let handled = Set((0..<count).filter { $0 % 5 == 0 }.map { ids[$0] })
    let pool = (0..<count).filter { $0 % 2 == 0 && $0 % 5 != 0 }
    let expectedLow = pool.filter { $0 % 3 == 0 }.sorted { hours[$0] > hours[$1] }.map { ids[$0] }
    let expectedOffer = pool.filter { $0 % 3 != 0 }
        .sorted { sizes[$0] != sizes[$1] ? sizes[$0] < sizes[$1] : hours[$0] > hours[$1] }.map { ids[$0] }
    #expect(expectedLow.count == 11 && expectedOffer.count == 21, "the fixture has both kinds, several of each")

    let got = s.offerCandidates(acceptedAt: 13, transferLimitKB: nil, syncLimitKB: nil,
                                among: among, excluding: handled, now: t0)
    #expect(got.lowValue == expectedLow)
    #expect(got.offer == expectedOffer)
    #expect(got.oversized.isEmpty)

    // The same thing asked of the whole store, with everything the peer does not hold excluded.
    let others = Set(ids).subtracting(among)
    let whole = select(s, minimum: 13, excluding: handled.union(others))
    #expect(whole.lowValue == expectedLow)
    #expect(whole.offer == expectedOffer)
}

/// The cost guard for an offer to a peer that has little left to get. Before, every offer sorted the
/// whole store before looking at the peer's ids, so its cost followed the store (64 times the
/// entries, at least 64 times the work); now it looks the peer's ids up.
///
/// Measured as this thread's CPU time for one selection of 20 ids, the least of twelve for each
/// store, the two stores taking turns. CPU time for the same work moves by two or three times on a
/// loaded machine, so the bound is 8 against a ratio of about 1 now and of 64 or more before.
@Test func anOfferOfAFewIdsCostsTheSameInALargeStoreAsInASmallOne() {
    func filled(_ count: Int) -> (store: PropagationStore, unhandled: Set<Data>, handled: Set<Data>) {
        let rows = (0..<count).map { i -> PropagationStore.Entry in
            var bytes = Data(repeating: 0xE1, count: 120)
            withUnsafeBytes(of: UInt32(i).bigEndian) { bytes.replaceSubrange(16..<20, with: $0) }
            return PropagationStore.admit(lxmfData: bytes, receivedAt: t0.addingTimeInterval(Double(-i)),
                                          targetStampCost: 0)!
        }
        var store = PropagationStore(targetStampCost: 0)
        store.restore(.init(rows))
        precondition(store.count == count)
        return (store, Set(rows.suffix(20).map(\.transientId)), Set(rows.dropLast(20).map(\.transientId)))
    }
    func cpu(_ fixture: (store: PropagationStore, unhandled: Set<Data>, handled: Set<Data>)) -> UInt64 {
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let got = fixture.store.offerCandidates(acceptedAt: 0, transferLimitKB: 256, syncLimitKB: 10240,
                                                among: fixture.unhandled, excluding: fixture.handled, now: t0)
        let spent = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) &- start
        #expect(got.offer.count == 20)
        return spent
    }
    let small = filled(500), large = filled(32_000)
    var smallTimes: [UInt64] = [], largeTimes: [UInt64] = []
    for _ in 0..<12 {
        smallTimes.append(cpu(small))
        largeTimes.append(cpu(large))
    }
    let least = (small: Double(smallTimes.min() ?? 0), large: Double(largeTimes.min() ?? 0))
    print(String(format: "offer of 20 ids, least of 12: %.1f µs with 500 entries, %.1f µs with 32,000; ratio %.2f",
                 least.small / 1e3, least.large / 1e3, least.large / max(least.small, 1)))
    #expect(least.large < least.small * 8, "an offer's cost must not follow the size of the store")
}

/// No limits offers everything; a limit of 0 offers nothing (16 + size > 0); a limit whose * 1000
/// overflows does not trap and limits nothing.
@Test func offerLimitEdges() {
    let (s, ids) = store(sizes: [100, 200])
    #expect(select(s).offer == ids)
    let zero = select(s, transferKB: 0, syncKB: 0)
    #expect(zero.offer.isEmpty && zero.oversized == ids)
    #expect(select(s, transferKB: Int.max, syncKB: Int.max).offer == ids)
}
