import Foundation

/// A propagation node's store-and-forward message store (LXMF-4d-3). Ingests propagation containers
/// (msgpack([timestamp, [lxmf_data…]])), dedups entries by transient_id, evicts oldest under an optional
/// storage limit, and serves entries by recipient destination. Pure value type — a propagation node (or
/// its future reducer) holds one. Mirrors lxmf 1.1.0 LXMRouter message storage (propagation_resource_
/// concluded / clean_message_store); peering, stamps, and persistence are out of scope.
public struct PropagationStore: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public var transientId: Data
        public var destinationHash: Data
        public var lxmfData: Data
        /// The entry's propagation stamp value, on the 1/256 grid, recorded when `ingest` validated it
        /// (reference stores `quantize_cost` of the validated value, LXMRouter.py:2582/2768, and reads
        /// it back with `get_stamp_value` when filtering a peer offer, LXMPeer.py:345). nil when the
        /// store accepted the entry without validation (`targetStampCost == 0`); an offer counts nil as
        /// 0. A host persists it with the entry and hands it back through `restore`, as reference
        /// keeps it in the stored file's name and reads it back without validating again
        /// (LXMRouter.py:2876-2877, :656).
        public internal(set) var stampValue: Double?
        /// When `ingest` accepted the entry: its `now` argument. A peer offer weights entries by age
        /// from this (reference `lxm_rcvd`, `propagation_entries[tid][2]`, LXMRouter.py:1190, set at
        /// :2881), and the store's oldest-first order is by it. A host persists it with the entry and
        /// hands it back through `restore`, as reference keeps `lxm_rcvd` in the stored file's name
        /// (:2877, read back at :655).
        public internal(set) var receivedAt: Date
        var sequence: Int

        /// Public construction for hosts mirroring the store (persistence, tests). `sequence` is the
        /// store's internal ordering and is not part of a host's contract, so it defaults to 0 —
        /// entries built this way are values to persist/compare, not to insert into a store.
        /// `receivedAt` defaults to the 1970 epoch for the same reason.
        public init(transientId: Data, destinationHash: Data, lxmfData: Data,
                    receivedAt: Date = Date(timeIntervalSince1970: 0)) {
            self.transientId = transientId
            self.destinationHash = destinationHash
            self.lxmfData = lxmfData
            self.stampValue = nil
            self.receivedAt = receivedAt
            self.sequence = 0
        }

        /// A stored entry as a host persisted it (from `Delegate.messagesStored`), to hand back through
        /// `PropagationStore.Restoration`: `stampValue` and `receivedAt` are the ones the store
        /// reported then. Nothing is validated here or in `restore`.
        public init(transientId: Data, destinationHash: Data, lxmfData: Data, stampValue: Double?,
                    receivedAt: Date) {
            self.init(transientId: transientId, destinationHash: destinationHash, lxmfData: lxmfData,
                      stampValue: stampValue, receivedAt: receivedAt, sequence: 0)
        }

        /// Internal construction used by the store itself, preserving the insertion-order sequence.
        init(transientId: Data, destinationHash: Data, lxmfData: Data, stampValue: Double?,
             receivedAt: Date, sequence: Int) {
            self.transientId = transientId
            self.destinationHash = destinationHash
            self.lxmfData = lxmfData
            self.stampValue = stampValue
            self.receivedAt = receivedAt
            self.sequence = sequence
        }
    }

    private var stored: [Data: Entry] = [:]
    private var nextSequence: Int = 0
    /// Total-storage cap in bytes; nil = unbounded (RNS default). Sum of stored lxmf_data sizes.
    public var storageLimitBytes: Int?
    /// The propagation stamp cost this node asks for and advertises (LXMF 1.3.0
    /// `propagation_stamp_cost`, default 16.0). Entries are validated at `minAcceptedStampCost`, which
    /// subtracts `stampCostFlexibility` from this.
    ///
    /// 0 turns stamp validation off entirely: entries are accepted unstamped (tests using synthetic
    /// entries). Reference has no such switch; it floors a configured cost at
    /// `PROPAGATION_COST_MIN = 13` (LXMRouter.py:165), which we do not, so tests can use cheap costs.
    ///
    /// **Sanitized on every write**, because `PNAnnounce.packed` and `LXStamper` both read it: a value
    /// that is not in 0..<100 (negative, 100 or more, NaN, an infinity) is refused and the previous
    /// value kept, as reference's `set_inbound_stamp_cost` keeps its cost on a refused one
    /// (LXMRouter.py:454). At `init` a refused value falls back to the default.
    public var targetStampCost: Double {
        didSet { targetStampCost = Self.sanitizedTarget(targetStampCost, otherwise: oldValue) }
    }

    /// How far below `targetStampCost` an entry's stamp may fall and still be accepted (LXMF 1.3.0
    /// `propagation_stamp_cost_flexibility`; reference's default is 3.0, ours 0, which keeps the
    /// acceptance cost equal to the advertised one unless a host opts in).
    ///
    /// Sanitized on every write: a negative value becomes 0, as lxmd clamps it (lxmd.py:195-196); NaN,
    /// +infinity and 100 or more are refused and the previous value kept (0 at `init`).
    public var stampCostFlexibility: Double {
        didSet { stampCostFlexibility = Self.sanitizedNonNegative(stampCostFlexibility, otherwise: oldValue) }
    }

    /// The cost each inbound entry's stamp is validated at: `max(0, cost - flex)`, reference's
    /// `min_accepted_cost` (LXMRouter.py:2577, :2740). Fractional.
    public var minAcceptedStampCost: Double { max(0, targetStampCost - stampCostFlexibility) }

    public init(storageLimitBytes: Int? = nil,
                targetStampCost: Double = LXMFPropagation.defaultPropagationStampCost,
                stampCostFlexibility: Double = 0) {
        self.storageLimitBytes = storageLimitBytes
        self.targetStampCost = Self.sanitizedTarget(targetStampCost,
                                                    otherwise: LXMFPropagation.defaultPropagationStampCost)
        self.stampCostFlexibility = Self.sanitizedNonNegative(stampCostFlexibility, otherwise: 0)
    }

    /// `value` when it is in 0..<100, else `otherwise`. False comparisons make NaN fall through.
    static func sanitizedTarget(_ value: Double, otherwise: Double) -> Double {
        value >= 0 && value < Double(NetworkStamp.stampCostCap) ? value : otherwise
    }

    /// `value` in 0..<100; a negative value (including -infinity) is 0; NaN, +infinity and 100 or
    /// more give `otherwise`. The rule for a configured flexibility or peering cost.
    public static func sanitizedNonNegative(_ value: Double, otherwise: Double) -> Double {
        if value < 0 { return 0 }
        return value < Double(NetworkStamp.stampCostCap) ? value : otherwise
    }

    public var count: Int { stored.count }
    public var sizeBytes: Int { stored.values.reduce(0) { $0 + $1.lxmfData.count } }

    public func contains(transientId: Data) -> Bool { stored[transientId] != nil }

    /// The dedup key a stamped container entry (`lxmf_data ‖ stamp[32]`) would get, computed WITHOUT
    /// deriving a stamp workblock — the cheap half of `ingest`'s admission test. nil when the entry is
    /// too short for `validatePnStamp`, which refuses 144 bytes or fewer
    /// (`LXStamper.minimumStampedEntryLength`, reference LXStamper.py:33) — the same rule, so the
    /// dedup key exists exactly when validation can run.
    ///
    /// Public because a caller that pre-screens a container before handing it to `ingest`
    /// (`LXMFServiceNode`'s packet path) has to apply the SAME rule, and a second hand-written copy of
    /// "strip the trailing 32 bytes, hash the rest" is the thing that drifts.
    public func preflightTransientId(ofStampedEntry transientData: Data) -> Data? {
        guard transientData.count >= LXStamper.minimumStampedEntryLength else { return nil }
        return LXMFPropagation.transientId(lxmfData: Data(transientData.dropLast(LXStamper.stampSize)))
    }

    /// True iff this exact stamped entry — core AND stamp bytes — is already stored: a byte-identical
    /// replay of something this store already accepted, and therefore already validated.
    ///
    /// Strict on purpose. The looser test (stampless-core transient_id alone, which is what `ingest`
    /// uses) also matches an entry pairing a stored core with a DIFFERENT 32-byte tail — a genuinely
    /// invalid stamp. A caller whose observable behaviour depends on stamp validity (ERROR_INVALID_STAMP
    /// plus link teardown) must still validate that one. `ingest` can use the looser test because there
    /// the only consequence is skipping work on an entry it was going to skip anyway.
    public func containsIdenticalStampedEntry(_ transientData: Data) -> Bool {
        guard let tid = preflightTransientId(ofStampedEntry: transientData) else { return false }
        return stored[tid]?.lxmfData == transientData
    }

    /// Ingest a propagation container. Returns `(added, evicted)` where:
    /// - `added` are transient_ids newly accepted and retained after eviction,
    /// - `evicted` are transient_ids accepted then immediately evicted to stay under `storageLimitBytes`.
    ///
    /// Entries whose stamp is absent or below `minAcceptedStampCost` are silently skipped (not counted).
    /// A **duplicate** entry (already-stored transient_id) is also silently skipped — it contributes
    /// nothing to `added`.
    ///
    /// The host must persist `added` AND delete `evicted` so its mirror stays in sync with the in-memory store.
    ///
    /// `now` becomes each added entry's `receivedAt` (reference stamps `time.time()`, LXMRouter.py:2881).
    @discardableResult
    public mutating func ingest(container: Data, now: Date) -> (added: [Data], evicted: [Data]) {
        guard let (_, lxmfDatas) = LXMFPropagation.parseContainer(container) else { return ([], []) }
        var added: [Data] = []
        for lxmfData in lxmfDatas {
            if targetStampCost > 0 {
                // Cheap pre-filter: compute transient_id without PoW and reject duplicates before
                // spending any effort. Entries of 144 bytes or fewer are skipped here — they
                // would be rejected by validatePnStamp regardless.
                //
                // WHAT THIS CLOSES, AND WHAT IT DOES NOT. It closes a REPLAY flood: re-offering
                // entries we already hold no longer costs a workblock each. It does NOT close the
                // junk flood the task was originally scoped to, and cannot: the check skips only
                // when `stored[preflightTid] != nil`, which requires a previously ACCEPTED — hence
                // validly stamped — entry. An attacker who never produces a valid stamp is never
                // stored, never deduped, and pays the full workblock every time. Measured 21.98 ms
                // per entry, on 33-byte entries; entries of 144 bytes or fewer are now refused on
                // length first, so the cheapest such entry is 145 bytes (~6.4 KiB/s of container
                // bytes, by the same measurement, still saturates one core). That
                // residue is filed for admission control (docs/wire-narrowing-inventory.md,
                // "Task 5, precisely: a replay flood is closed, the junk flood is not");
                // reference's defence is not a cheaper check but a THROTTLE — an offer is postponed
                // while a stamp batch is validating (LXMF 1.1.0 LXMRouter.py:2274, :2398) — which we
                // do not have. Note reference dedups AFTER validating too (LXMRouter.py:2496), so
                // this preflight is an addition to reference, not parity with it.
                //
                // NOT detectable by Scripts/check-wire-narrowing.swift — a work-ordering issue, not a
                // narrowing conversion. Guarded by PropagationStoreTests.duplicateIngestDerivesNoStamp-
                // Workblock, which counts workblock derivations because every OUTCOME here is
                // identical with and without this preflight; and, for the packet path that reaches
                // ingest through LXMFServiceNode, by
                // LXMFServiceNodeTests.serviceNodeDoesNotRederiveWorkblockForStoredPacketOfferReplay.
                guard let preflightTid = preflightTransientId(ofStampedEntry: lxmfData) else { continue }
                if stored[preflightTid] != nil { continue }   // duplicate: skip before PoW
            }
            guard var entry = Self.admit(lxmfData: lxmfData, receivedAt: now, targetStampCost: targetStampCost,
                                         stampCostFlexibility: stampCostFlexibility) else { continue }
            if stored[entry.transientId] != nil { continue }   // dedup by transient_id
            entry.sequence = nextSequence
            stored[entry.transientId] = entry
            nextSequence += 1
            added.append(entry.transientId)
        }
        let evicted = evictOverLimit()
        let evictedSet = Set(evicted)
        return (added: added.filter { !evictedSet.contains($0) }, evicted: evicted)
    }

    /// What `ingest` stores for one container entry (`lxmf_data ‖ stamp`) at these costs, or nil when
    /// it refuses the entry. It is `ingest`'s own admission rule, without a store: no dedup, nothing
    /// stored. For a host that has to admit entries away from the reducer holding the store (a
    /// one-time back-fill of entries it persisted without their stamp value), which then hands the
    /// results to `restore`.
    ///
    /// With `targetStampCost` above 0 this derives one stamp workblock (about 17 ms): the entry needs
    /// a valid PN stamp at `max(0, cost - flex)` (reference's `min_accepted_cost`, LXMRouter.py:2577),
    /// and its value is recorded. `validatePnStamp` strips the trailing 32-byte stamp and returns
    /// transient_id = full_hash(stampless_entry), the canonical dedup key matching the sender
    /// (LXMFPropagation.pack) and peer re-sync. With flexibility at least the target the acceptance
    /// cost is 0: every stamp is valid, but the length rule still applies, as in reference. At cost 0
    /// the entry is accepted unvalidated with no value (tests using synthetic entries).
    ///
    /// The costs are sanitized as the store's own are, so a host passes `store.targetStampCost` and
    /// `store.stampCostFlexibility` as it read them.
    public static func admit(lxmfData: Data, receivedAt: Date, targetStampCost: Double,
                             stampCostFlexibility: Double = 0) -> Entry? {
        guard case let .admitted(entry) = assess(lxmfData: lxmfData, receivedAt: receivedAt,
                                                 targetStampCost: targetStampCost,
                                                 stampCostFlexibility: stampCostFlexibility) else { return nil }
        return entry
    }

    /// Why `admit` refuses an entry.
    public enum Refusal: Equatable, Sendable {
        /// Too short to carry a stamp (144 bytes or fewer); at cost 0, too short to carry a
        /// destination hash. No workblock was derived.
        case tooShort
        /// The stamp was validated and is worth `value`, less than the acceptance cost.
        case underCost(value: Double)
    }

    /// `admit`'s verdict with its reason.
    public enum Admission: Equatable, Sendable {
        case admitted(Entry)
        case refused(Refusal)
    }

    /// `admit`, saying why when it refuses: the same rule (`admit` is defined by this), the same one
    /// workblock at a cost above 0, and for a stamp under the cost the value it does have, from the
    /// hash that decided it. For a holder that reports what became of a batch
    /// (`LXMFServiceNode.IntakeReport`).
    public static func assess(lxmfData: Data, receivedAt: Date, targetStampCost: Double,
                              stampCostFlexibility: Double = 0) -> Admission {
        let target = sanitizedTarget(targetStampCost, otherwise: LXMFPropagation.defaultPropagationStampCost)
        let flexibility = sanitizedNonNegative(stampCostFlexibility, otherwise: 0)
        if target > 0 {
            switch LXStamper.assessPnStamp(transientData: lxmfData, targetCost: max(0, target - flexibility)) {
            case .tooShort:
                return .refused(.tooShort)
            case let .underCost(value):
                return .refused(.underCost(value: value))
            case let .valid(transientId, stampless, value, _):
                // An entry long enough to carry a stamp is long enough to carry a destination hash.
                guard let dest = LXMFPropagation.destinationHash(lxmfData: stampless) else { return .refused(.tooShort) }
                // The full stamped bytes are kept, so PN→PN sync re-delivers the stamped entry and the
                // receiving PN validates it and arrives at the same transient_id.
                return .admitted(Entry(transientId: transientId, destinationHash: dest, lxmfData: lxmfData,
                                       stampValue: value, receivedAt: receivedAt, sequence: 0))
            }
        }
        // targetStampCost == 0: accept without stamp validation (backward-compat / test helper path).
        // Strip the trailing stamp if present (> destHash(16) + stamp(32) bytes), otherwise use as-is.
        guard let dest = LXMFPropagation.destinationHash(lxmfData: lxmfData) else { return .refused(.tooShort) }
        let core = LXMFPropagation.strippedCore(lxmfData: lxmfData)
        return .admitted(Entry(transientId: LXMFPropagation.transientId(lxmfData: core), destinationHash: dest,
                               lxmfData: lxmfData, stampValue: nil, receivedAt: receivedAt, sequence: 0))
    }

    /// Stores entries that were admitted away from the store (`PropagationIntake.make`, which runs
    /// `admit` on each), in the order given: the second half of `ingest`, for a holder that has the
    /// stamps validated off its own thread. An entry whose transient id is stored by now (it arrived
    /// by another route while this one was being validated, or twice in `entries`) is skipped, each
    /// other entry takes the next place in the store's order, and the store then evicts down to
    /// `storageLimitBytes`. Returns what `ingest` returns: `added` are the ids stored and still held
    /// after the eviction, `evicted` the ids evicted.
    ///
    /// **Nothing is validated here.** The entries are trusted as given, as `restore` trusts a
    /// host's: the caller admitted each with this store's costs. Each keeps the `receivedAt` it was
    /// admitted with.
    ///
    /// `ingest(container:now:)` and `insert(admitted:)` over what `PropagationIntake.make` admits
    /// from the same container leave equal stores (`PropagationIntakeTests`).
    @discardableResult
    public mutating func insert(admitted entries: [Entry]) -> (added: [Data], evicted: [Data]) {
        var added: [Data] = []
        for var entry in entries where stored[entry.transientId] == nil {
            entry.sequence = nextSequence
            stored[entry.transientId] = entry
            nextSequence += 1
            added.append(entry.transientId)
        }
        let evicted = evictOverLimit()
        let evictedSet = Set(evicted)
        return (added: added.filter { !evictedSet.contains($0) }, evicted: evicted)
    }

    /// Stored entries a host persisted, ready for `restore`: built away from the reducer (the table
    /// is made here, once), so applying it to an empty store is a single assignment whatever the
    /// count. Entries are trusted as given (their ids, values and times are the ones the store
    /// reported when it accepted them); of two with one transient id the first is kept.
    public struct Restoration: Equatable, Sendable {
        var table: [Data: Entry]

        public init(_ entries: [Entry]) {
            var table: [Data: Entry] = [:]
            table.reserveCapacity(entries.count)
            var sequence = 0
            for var entry in entries where table[entry.transientId] == nil {
                entry.sequence = sequence
                sequence += 1
                table[entry.transientId] = entry
            }
            self.table = table
        }

        public var count: Int { table.count }
        public var isEmpty: Bool { table.isEmpty }
        public var transientIds: Dictionary<Data, Entry>.Keys { table.keys }
    }

    /// Puts back entries a previous run stored, as reference's restart does from its stored files
    /// (LXMRouter.py:648-671): each keeps the stamp value and received time it had, and **nothing is
    /// validated** (no stamp workblock is derived), whatever the store's current cost. An entry whose
    /// transient id is already stored is skipped. Returns the transient ids evicted to stay under
    /// `storageLimitBytes` (oldest first, restored or not), for the host to delete.
    ///
    /// An entry accepted under a lower cost than the current one stays, as in reference, whose restart
    /// does not compare a stored value with the configured cost; the value still keeps it out of an
    /// offer to a peer that asks for more (`offerCandidates`).
    @discardableResult
    public mutating func restore(_ restoration: Restoration) -> [Data] {
        if stored.isEmpty {
            stored = restoration.table
            nextSequence = max(nextSequence, restoration.table.count)
        } else {
            let base = nextSequence
            for var entry in restoration.table.values where stored[entry.transientId] == nil {
                entry.sequence += base
                stored[entry.transientId] = entry
            }
            nextSequence = base + restoration.table.count
        }
        return evictOverLimit()
    }

    /// Oldest first: by received time, then by the order the store took them in. Restored entries
    /// carry the time they were first received, so an entry that joins late (a back-filled one) still
    /// sorts where it belongs; within one run times never decrease, so this is ingest order.
    private static func older(_ a: Entry, _ b: Entry) -> Bool {
        a.receivedAt != b.receivedAt ? a.receivedAt < b.receivedAt : a.sequence < b.sequence
    }

    public func entries(forDestination destinationHash: Data) -> [Entry] {
        stored.values.filter { $0.destinationHash == destinationHash }.sorted(by: Self.older)
    }

    /// The entries this store holds for a set of transient_ids — used to build a peer-sync transfer of the
    /// messages a peer requested (`/offer` wanted list). Preserves the requested order; silently skips ids
    /// not present (a peer may want an id we have since evicted).
    public func entries(forTransientIds ids: [Data]) -> [Entry] {
        ids.compactMap { stored[$0] }
    }

    public mutating func remove(transientId: Data) {
        stored[transientId] = nil
    }

    /// Test seam: overwrite a stored entry's `stampValue`. Offer-filter tests need entries worth 13 to
    /// 25, which no test can afford to mine for real (each step of 1 doubles the work over a 256 KB
    /// workblock); the real values `ingest` records are tested separately.
    mutating func setStampValue(_ value: Double?, forTransientId transientId: Data) {
        stored[transientId]?.stampValue = value
    }

    /// All stored transient_ids, oldest-first. NOT an offer set: a peer refuses entries below its own
    /// acceptance cost and above its limits, so an offer goes through `offerCandidates`.
    public var transientIds: [Data] {
        stored.values.sorted(by: Self.older).map { $0.transientId }
    }

    /// The offer a sync sends a peer: reference's `LXMPeer.sync` selection (LXMPeer.py:339-384), over
    /// the stored entries not in `handled` (the peer's handled set; everything else stands in for
    /// reference's per-peer unhandled list).
    ///
    /// - `lowValue`: entries whose `stampValue` (nil as 0) is below `minimum`, the peer's
    ///   `max(0, cost - flex)`. Reference removes these from the peer's unhandled list
    ///   (LXMPeer.py:345, :359-361), so it never offers them to that peer again; a caller matches that
    ///   by adding them to the peer's handled set. Offering one would be worse than useless: a
    ///   receiving reference node tears the link down and throttles the sender on any entry it finds
    ///   invalid (LXMRouter.py:2786-2793). `minimum` comes from
    ///   `LXMFPropagation.peerMinimumAcceptedCost`; +infinity keeps nothing.
    /// - The rest are sorted by weight ascending (LXMPeer.py:363), ties oldest first (received time,
    ///   then ingest order: the same thing on a running node, and what Python's stable sort over
    ///   `propagation_entries` order leaves). Weight is reference's `get_weight`
    ///   (LXMRouter.py:1188-1199): `priority_weight * max(1, age_seconds/60/60/24/4) * size`.
    ///   `priority_weight` is always 1.0 here: reference uses 0.1 for destinations on its
    ///   `prioritised_list`, and ReTiCA has no such list. `size` is the stored stamped bytes, as
    ///   reference's `propagation_entries[tid][3]` is `len(stamped_data)` (LXMRouter.py:2875, :2881).
    /// - Then, in that order, with `per_message_overhead = 16` and `cumulative_size` starting at 24
    ///   (LXMPeer.py:364-365): an entry whose `size + 16` exceeds `transferLimitKB * 1000` is
    ///   `oversized` (reference removes it from unhandled AND marks it handled, :375-378); one that
    ///   would bring the running total to `syncLimitKB * 1000` or more is skipped for this sync only,
    ///   and the loop goes on to the next, smaller ones (`continue`, :380-381); every other entry is
    ///   offered and counted. nil limit = no limit (reference's `!= None` tests).
    ///
    /// A limit whose `* 1000` overflows Int saturates (a huge limit is no limit) instead of trapping.
    ///
    /// `candidates`, when given, is the peer's explicit unhandled set (`PNPeerTable.Peer.unhandled`,
    /// reference's per-peer list): only stored entries in it are considered, and ids in it that the
    /// store no longer holds are simply absent (reference drops those as purged, LXMPeer.py:353-357).
    /// nil considers every stored entry, which is `PNNode`'s whole-store-minus-handled behaviour.
    public func offerCandidates(acceptedAt minimum: Double, transferLimitKB: Int?, syncLimitKB: Int?,
                                among candidates: Set<Data>? = nil,
                                excluding handled: Set<Data>,
                                now: Date) -> (offer: [Data], oversized: [Data], lowValue: [Data]) {
        // The peer's ids are looked up, so an offer to a peer with little left to get costs what
        // those ids cost and not a pass over the store. Neither list depends on the order the
        // entries are met in: each is sorted below, and `older` never ties (a sequence is unique).
        var low: [Entry] = []
        var weighted: [(entry: Entry, weight: Double)] = []
        func consider(_ entry: Entry) {
            guard !handled.contains(entry.transientId) else { return }
            if (entry.stampValue ?? 0) < minimum { low.append(entry); return }
            weighted.append((entry, Self.offerWeight(entry, now: now)))
        }
        if let candidates {
            for id in candidates { if let entry = stored[id] { consider(entry) } }
        } else {
            for entry in stored.values { consider(entry) }
        }
        let lowValue = low.sorted(by: Self.older).map(\.transientId)
        // Ascending; equal weights stay oldest first, as Python's stable sort leaves them.
        weighted.sort { $0.weight != $1.weight ? $0.weight < $1.weight : Self.older($0.entry, $1.entry) }

        let perMessageOverhead = 16                 // LXMPeer.py:364
        var cumulativeSize = 24                     // LXMPeer.py:365
        let transferLimit = transferLimitKB.map(Self.kilobytesAsBytes)
        let syncLimit = syncLimitKB.map(Self.kilobytesAsBytes)
        var offer: [Data] = []
        var oversized: [Data] = []
        for (entry, _) in weighted {
            let transferSize = entry.lxmfData.count + perMessageOverhead
            let nextSize = cumulativeSize + transferSize
            if let transferLimit, transferSize > transferLimit {         // LXMPeer.py:375-378
                oversized.append(entry.transientId)
                continue
            }
            if let syncLimit, nextSize >= syncLimit { continue }         // LXMPeer.py:380-381: skip, not stop
            cumulativeSize = nextSize
            offer.append(entry.transientId)
        }
        return (offer, oversized, lowValue)
    }

    /// Reference `get_weight` (LXMRouter.py:1188-1199) with `priority_weight` 1.0 (no prioritised
    /// list here): `max(1, age_seconds/60/60/24/4) * size`, divided in reference's order. An entry
    /// "received" in the future (clock moved back) has a negative age, so its factor is 1.
    static func offerWeight(_ entry: Entry, now: Date) -> Double {
        let priorityWeight = 1.0
        let ageWeight = max(1, now.timeIntervalSince(entry.receivedAt) / 60 / 60 / 24 / 4)
        return priorityWeight * ageWeight * Double(entry.lxmfData.count)
    }

    /// `kb * 1000`, saturating instead of trapping: a peer's announced limit is any non-negative Int
    /// (`PNAnnounce.parse`), and past Int.max / 1000 it limits nothing anyway.
    static func kilobytesAsBytes(_ kb: Int) -> Int {
        let (bytes, overflow) = kb.multipliedReportingOverflow(by: 1000)
        return overflow ? (kb < 0 ? Int.min : Int.max) : bytes
    }

    /// Of a peer's offered transient_ids, the ones this store is missing (and would pull). Preserves the
    /// offered order and de-duplicates repeated ids within the offer. Mirrors LXMRouter.offer_request
    /// wanted_ids — the dedup heart of PN↔PN gossip (convergence rests on transient_id, LXMF-4d-1).
    public func wanted(fromOffered offered: [Data]) -> [Data] {
        var seen = Set<Data>()
        return offered.filter { !contains(transientId: $0) && seen.insert($0).inserted }
    }

    /// Evicts oldest entries until `sizeBytes <= storageLimitBytes`. Returns the evicted transient_ids
    /// so the caller can surface them for host-mirror cleanup.
    ///
    /// The sizes are summed once and the oldest entries found in one pass: a full store evicts about as
    /// many entries as it has just taken (a sync container's worth), and a sum and a search of the
    /// whole store for each of them was most of what an eviction cost. Only when more than
    /// `evictionBatch` have to go (a restore well over the limit) is the store sorted, once.
    @discardableResult
    private mutating func evictOverLimit() -> [Data] {
        guard let limit = storageLimitBytes else { return [] }
        var size = sizeBytes
        guard size > limit else { return [] }
        var evicted: [Data] = []
        /// Takes `entries`, oldest first, out of the store while it is over its limit.
        func evict(_ entries: [Entry]) {
            for entry in entries {
                guard size > limit else { return }
                stored[entry.transientId] = nil
                size -= entry.lxmfData.count
                evicted.append(entry.transientId)
            }
        }
        evict(oldest(Self.evictionBatch))
        if size > limit { evict(stored.values.sorted(by: Self.older)) }
        return evicted
    }

    /// How many of the oldest entries an eviction picks out before it falls back to sorting the store.
    static let evictionBatch = 32

    /// The `count` oldest entries, oldest first, from one pass over the store: the oldest seen so far
    /// are kept in order, and an entry no older than the last of them is passed over.
    private func oldest(_ count: Int) -> [Entry] {
        var kept: [Entry] = []
        kept.reserveCapacity(count + 1)
        for entry in stored.values {
            if kept.count == count, let last = kept.last, !Self.older(entry, last) { continue }
            var index = kept.count
            kept.append(entry)
            while index > 0, Self.older(entry, kept[index - 1]) {
                kept[index] = kept[index - 1]
                index -= 1
            }
            kept[index] = entry
            if kept.count > count { kept.removeLast() }
        }
        return kept
    }
}
