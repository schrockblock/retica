import Foundation
import ComposableArchitecture
import ReTiCA

/// Where a host keeps the destination tables (`Transport.State.knownDestinations`,
/// `Transport.State.learned`, `LXMFNode.State.learnedPeers`) between launches.
///
/// `Transport` and `LXMFNode` call `save` after an announce changes a destination's rows in state,
/// with those rows as state holds them. The host supplies a store that writes them to disk; the
/// library's default (and test value) is `inMemory()`, which holds them in memory only.
///
/// Contract: `save` must return promptly (a buffering store queues and returns). `flush` returns
/// once everything saved before it is written. `load` sees everything saved before it.
public struct DestinationStore: Sendable {
    /// A learned LXMF peer's advertised parameters (`LXMFNode.LearnedPeer`, which this module cannot
    /// see; `ReTiCANode` converts).
    public struct Peer: Equatable, Sendable {
        public var displayName: String?
        public var stampCost: Double?
        public var supportsCompression: Bool
        public var learnedAt: Date

        public init(displayName: String?, stampCost: Double?, supportsCompression: Bool, learnedAt: Date) {
            self.displayName = displayName
            self.stampCost = stampCost
            self.supportsCompression = supportsCompression
            self.learnedAt = learnedAt
        }
    }

    /// One destination's rows as they stand in state after a change.
    /// A nil part means "not changed by this save", never a delete.
    public struct Record: Equatable, Sendable {
        public var hash: Data
        public var known: KnownDestination?
        public var learned: LearnedDestination?
        public var peer: Peer?

        public init(hash: Data, known: KnownDestination? = nil,
                    learned: LearnedDestination? = nil, peer: Peer? = nil) {
            self.hash = hash
            self.known = known
            self.learned = learned
            self.peer = peer
        }

        /// True when the record carries no part at all.
        public var isEmpty: Bool { known == nil && learned == nil && peer == nil }

        /// Merges a later save for the same destination into this one, part by part. A part of
        /// `other` replaces the held one unless it is older (ties take `other`'s): two saves can
        /// arrive out of order, and the row heard later must win. A nil part in `other` leaves the
        /// held part as it is. `hash` is not compared; callers key by it.
        ///
        /// The known part's ratchet is merged on its own terms, as `Transport.restoreKnown` merges it:
        /// when an incoming known part replaces the held one but carries no ratchet, or a ratchet
        /// received earlier than the held one, the held ratchet and its receive time are kept. An
        /// announce without a ratchet does not clear one, so a save made while a destination's rows
        /// were still loading (state not yet holding the stored ratchet) must not wipe it here.
        public mutating func absorb(_ other: Record) {
            if var part = other.known, known.map({ part.lastHeard >= $0.lastHeard }) ?? true {
                if let held = known, let heldRatchet = held.ratchet, let heldReceived = held.ratchetReceived,
                   part.ratchet == nil || (part.ratchetReceived ?? .distantPast) < heldReceived {
                    part.ratchet = heldRatchet
                    part.ratchetReceived = heldReceived
                }
                known = part
            }
            if let part = other.learned, learned.map({ part.learnedAt >= $0.learnedAt }) ?? true {
                learned = part
            }
            if let part = other.peer, peer.map({ part.learnedAt >= $0.learnedAt }) ?? true {
                peer = part
            }
        }

        /// Drops each part older than its own cut-off. A part exactly at its cut-off is kept.
        public mutating func expire(_ cutoffs: Cutoffs) {
            if let learned, learned.learnedAt < cutoffs.learnedBefore { self.learned = nil }
            if let known, known.lastHeard < cutoffs.knownBefore { self.known = nil }
            if let peer, peer.learnedAt < cutoffs.peersBefore { self.peer = nil }
        }
    }

    /// The times before which each table's rows are dropped: learned by `learnedAt`, known by
    /// `lastHeard`, peers by `learnedAt`.
    public struct Cutoffs: Equatable, Sendable {
        public var learnedBefore: Date
        public var knownBefore: Date
        public var peersBefore: Date

        public init(learnedBefore: Date, knownBefore: Date, peersBefore: Date) {
            self.learnedBefore = learnedBefore
            self.knownBefore = knownBefore
            self.peersBefore = peersBefore
        }
    }

    public var save: @Sendable (_ records: [Record]) async -> Void
    public var load: @Sendable (_ hashes: [Data]) async -> [Record]
    public var expire: @Sendable (_ cutoffs: Cutoffs) async -> Void
    public var flush: @Sendable () async -> Void
    /// Takes one announce for a destination outside the working set: checks it and writes its rows
    /// (`AnnounceIngest.rows(for:stored:)`). Must return promptly; a buffering store queues.
    public var ingest: @Sendable (_ announce: AnnounceIngest) async -> Void
    /// Records whose hash sorts after `after` (nil: from the start), ascending by hash, at most `limit`.
    public var loadPage: @Sendable (_ after: Data?, _ limit: Int) async -> [Record]
    /// Deletes path (learned) rows, leaving the known and peer rows. Each record names a destination
    /// and, in `learned`, the route `Transport` removed from state (an interface's cull or removal,
    /// an expiry, a `.dropPath`), so a later load does not bring it back. Must return promptly.
    ///
    /// Order-independent against `save`: Transport's save of a route and its later removal run in
    /// separate effects, so the save can land after the removal. The store must end without the
    /// removed row either way, and must still take a different row saved later:
    ///  - the stored path equals the removed row: delete it;
    ///  - otherwise (none stored, or another row): delete the stored path only if it is older than
    ///    the removed row, and remember the removed row; the next save whose path equals it has
    ///    that part dropped (once), as the late save it is. A remembered row is forgotten when
    ///    `expire` passes its learned cutoff (a save landing after that is expired by the next
    ///    sweep), so the set is bounded by the rows removed within the learned expiry. It is not
    ///    forgotten on a newer save: were that newer row removed in turn, the old late save would
    ///    bring the old route back. Per destination it holds at most one row: the last removed
    ///    row that did not match the stored path. A removal that matches the stored path deletes
    ///    it and leaves any remembered row as it was (newer row B removed while A is remembered:
    ///    A stays).
    /// A store that does not implement it keeps the row until its expiry.
    public var removePaths: @Sendable (_ removed: [Record]) async -> Void
    /// The coarsest precision, in seconds, at which this store keeps a date: a date it reads back may
    /// be up to this much earlier than the one saved (a store keeping milliseconds truncates up to
    /// 1 ms; one keeping whole seconds up to 1 s). `Transport` compares a restored route's
    /// `learnedAt` with its interface's connect time at this precision (`restoredRouteUsable`), so a
    /// route learned just after the connect is not taken for one of an earlier connection. Declare
    /// it no finer than the store keeps: too fine drops live routes on a reload; coarser keeps, for
    /// that long after a connect, a route of an earlier incarnation of the same id. Default 1 ms
    /// (`defaultDatePrecision`, ReTiCAMsgr's GRDB columns). A negative or non-finite value is taken
    /// as the default.
    public var datePrecision: TimeInterval = DestinationStore.defaultDatePrecision
    public static let defaultDatePrecision: TimeInterval = 0.001

    /// `datePrecision` as `Transport` uses it: the declared value, or the default when it is not a
    /// finite non-negative number.
    public var effectiveDatePrecision: TimeInterval {
        datePrecision.isFinite && datePrecision >= 0 ? datePrecision : DestinationStore.defaultDatePrecision
    }

    public init(save: @escaping @Sendable (_ records: [Record]) async -> Void,
                load: @escaping @Sendable (_ hashes: [Data]) async -> [Record],
                expire: @escaping @Sendable (_ cutoffs: Cutoffs) async -> Void,
                flush: @escaping @Sendable () async -> Void,
                ingest: @escaping @Sendable (_ announce: AnnounceIngest) async -> Void,
                loadPage: @escaping @Sendable (_ after: Data?, _ limit: Int) async -> [Record],
                removePaths: @escaping @Sendable (_ removed: [Record]) async -> Void = { _ in },
                datePrecision: TimeInterval = DestinationStore.defaultDatePrecision) {
        self.save = save
        self.load = load
        self.expire = expire
        self.flush = flush
        self.ingest = ingest
        self.loadPage = loadPage
        self.removePaths = removePaths
        self.datePrecision = datePrecision
    }

    /// A store without the ingest and page closures: `ingest` drops the announce and `loadPage`
    /// answers empty. What a host written before normal mode supplies.
    public init(save: @escaping @Sendable (_ records: [Record]) async -> Void,
                load: @escaping @Sendable (_ hashes: [Data]) async -> [Record],
                expire: @escaping @Sendable (_ cutoffs: Cutoffs) async -> Void,
                flush: @escaping @Sendable () async -> Void,
                datePrecision: TimeInterval = DestinationStore.defaultDatePrecision) {
        self.init(save: save, load: load, expire: expire, flush: flush,
                  ingest: { _ in }, loadPage: { _, _ in [] }, datePrecision: datePrecision)
    }

    /// A store that holds the rows in memory only. Guarded by a lock, not an actor, so `save`
    /// never suspends and an exhaustive `TestStore` never sees its effect still running.
    public static func inMemory() -> DestinationStore {
        let table = LockIsolated<[Data: Record]>([:])
        // Removed path rows whose save may still land (see `removePaths`). Locked inside `table`'s
        // lock only, so the two never deadlock.
        let removedPaths = LockIsolated<[Data: LearnedDestination]>([:])
        return DestinationStore(
            save: { records in
                // One `withValue` per table per call: each copies the whole dictionary out and back.
                // `removedPaths` is only touched under `table`'s lock, so it is read and written back
                // once per call here.
                table.withValue { table in
                    var removed = removedPaths.value
                    let before = removed.count
                    for var record in records {
                        if let learned = record.learned, removed[record.hash] == learned {
                            removed[record.hash] = nil
                            record.learned = nil
                            if record.isEmpty { continue }
                        }
                        if var held = table[record.hash] {
                            held.absorb(record)
                            table[record.hash] = held
                        } else {
                            table[record.hash] = record
                        }
                    }
                    if removed.count != before {
                        let kept = removed
                        removedPaths.setValue(kept)
                    }
                }
            },
            load: { hashes in
                let held = table.value
                return hashes.compactMap { hash in held[hash].flatMap { $0.isEmpty ? nil : $0 } }
            },
            expire: { cutoffs in
                table.withValue { table in
                    var kept: [Data: Record] = [:]
                    for (hash, record) in table {
                        var record = record
                        record.expire(cutoffs)
                        if !record.isEmpty { kept[hash] = record }
                    }
                    table = kept
                    // A removed row past the learned cutoff no longer waits for its save: one that
                    // lands now is expired by the next sweep. This bounds the set for destinations
                    // whose save never comes and that are never learned again.
                    let pending = removedPaths.value
                    let live = pending.filter { $0.value.learnedAt >= cutoffs.learnedBefore }
                    if live.count != pending.count { removedPaths.setValue(live) }
                }
            },
            flush: {},
            ingest: { announce in
                table.withValue { table in
                    // rows(for:) is nil for a rejected announce, so a bad one never reaches the table.
                    guard let hash = Packet(raw: announce.raw)?.destinationHash,
                          let rows = AnnounceIngest.rows(for: announce, stored: table[hash])
                    else { return }
                    if var held = table[hash] {
                        held.absorb(rows)
                        table[hash] = held
                    } else {
                        table[hash] = rows
                    }
                }
            },
            loadPage: { after, limit in
                let held = table.value
                let sorted = held.values.filter { !$0.isEmpty }
                    .sorted { $0.hash.lexicographicallyPrecedes($1.hash) }
                let rest = after.map { after in sorted.filter { after.lexicographicallyPrecedes($0.hash) } } ?? sorted
                return Array(rest.prefix(max(0, limit)))
            },
            removePaths: { removed in
                table.withValue { table in
                    var pending = removedPaths.value
                    for record in removed {
                        guard let gone = record.learned else { continue }
                        let stored = table[record.hash]?.learned
                        if stored != gone { pending[record.hash] = gone }
                        if let stored, stored == gone || stored.learnedAt < gone.learnedAt,
                           var held = table[record.hash] {
                            held.learned = nil
                            table[record.hash] = held.isEmpty ? nil : held
                        }
                    }
                    let kept = pending
                    removedPaths.setValue(kept)
                }
            }
        )
    }
}

extension DestinationStore: DependencyKey {
    /// One in-memory store for the process. A host that keeps the rows supplies its own.
    public static let liveValue = DestinationStore.inMemory()
    /// A fresh in-memory store each time a test asks.
    public static var testValue: DestinationStore { .inMemory() }
}

extension DependencyValues {
    /// Where `Transport` and `LXMFNode` save changed destination rows (see `DestinationStore`).
    public var destinationStore: DestinationStore {
        get { self[DestinationStore.self] }
        set { self[DestinationStore.self] = newValue }
    }
}
