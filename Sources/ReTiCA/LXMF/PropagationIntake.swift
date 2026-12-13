import Foundation

/// The heavy part of taking in a propagation batch (a sync container from a peer, or a client's
/// upload): validating each entry's proof-of-work stamp.
///
/// One validation derives a 256 KB workblock (`LXStamper.validatePnStamp`, 1000 HKDF rounds): about
/// 17 ms in a Release build and 66 to 99 ms in Debug, per entry, whether the entry is then accepted
/// or refused. A peer's sync carries up to its per-sync limit of entries, so a batch of thousands is
/// minutes of it. It is therefore a pure function of a `Request` (`make`), which a node runs away
/// from the main thread (`makeOffMain`) and whose `Result` it then applies to its store
/// (`PropagationStore.insert(admitted:)`).
///
/// The rules are the ones `PropagationStore.ingest` and `LXMFServiceNode` applied in one step before:
/// `make` calls `PropagationStore.assess` for an entry to store and `LXStamper.assessPnStamp` for
/// the others: the functions `PropagationStore.admit` and `LXStamper.validatePnStamp` are defined
/// by, which also say why an entry is refused. So which entries are accepted and which refused is
/// decided by the same two rules.
/// Everything that needs the store (is the id already held, is the entry byte-identical to a stored
/// one, has the message been delivered here before) is decided by the node before it builds the
/// request and again when it applies the result; `make` sees no store.
public enum PropagationIntake {
    /// One container entry (`lxmf_data ‖ stamp`) to judge.
    public struct Item: Equatable, Sendable {
        public var entry: Data
        /// Addressed to this device: validated to be delivered here, never stored.
        public var own: Bool
        /// The entry's result is wanted: the admitted entry for the store, or the stampless core to
        /// deliver. False when only the verdict is (a packet's entry the store already holds under
        /// another stamp, or one already delivered here): then the outcome is `.valid` or `.refused`.
        public var wanted: Bool
        /// A refusal of this entry refuses the whole batch (`Result.rejected`), and nothing after the
        /// first such refusal is judged. A client's packet: it is proved only when every entry it
        /// carries is valid, and answered with an error otherwise.
        public var decisive: Bool

        public init(entry: Data, own: Bool = false, wanted: Bool = true, decisive: Bool = false) {
            self.entry = entry
            self.own = own
            self.wanted = wanted
            self.decisive = decisive
        }
    }

    /// What one batch is judged from. A value, so it can cross to another thread.
    public struct Request: Equatable, Sendable {
        public var items: [Item]
        /// The store's `targetStampCost` and `stampCostFlexibility` as it holds them. 0 turns
        /// validation off, as in the store.
        public var targetStampCost: Double
        public var stampCostFlexibility: Double
        /// The `receivedAt` of every entry admitted for the store.
        public var receivedAt: Date

        public init(items: [Item], targetStampCost: Double, stampCostFlexibility: Double = 0, receivedAt: Date) {
            self.items = items
            self.targetStampCost = targetStampCost
            self.stampCostFlexibility = stampCostFlexibility
            self.receivedAt = receivedAt
        }
    }

    public enum Outcome: Equatable, Sendable {
        /// An entry for the store, admitted (`PropagationStore.admit`).
        case admitted(PropagationStore.Entry)
        /// An entry for this device, accepted: its stampless core, to decrypt and deliver.
        /// `stampedHash` is `Crypto.fullHash(entry)` when its stamp was validated (nil at cost 0,
        /// where nothing is).
        case own(core: Data, stampedHash: Data?)
        /// The entry's stamp is valid; nothing else was asked (`Item.wanted` false).
        case valid
        /// An entry for the store whose transient id an earlier entry of the same batch was admitted
        /// with. At a cost above 0 it is recognised before any workblock is derived, as `ingest`
        /// skips an id it has just stored.
        case repeated
        /// Refused, and why: too short, or its stamp is under the acceptance cost, with the value it
        /// does have (at cost 0, `.tooShort` only: no destination hash, or an entry for this device
        /// shorter than a message).
        case refused(PropagationStore.Refusal)
        /// Not judged: a decisive entry before it refused the batch.
        case unjudged

        public var isRefused: Bool {
            if case .refused = self { return true }
            return false
        }
    }

    public struct Result: Equatable, Sendable {
        /// One per request item, in the request's order.
        public var outcomes: [Outcome]
        /// A decisive item was refused. Nothing in `outcomes` is then to be stored or delivered.
        public var rejected: Bool
        /// The stamp workblocks derived for the request: one per item validated, whatever the
        /// verdict. None for an item too short, repeated or not judged, and none at cost 0.
        public var validated: Int

        public init(outcomes: [Outcome], rejected: Bool, validated: Int = 0) {
            self.outcomes = outcomes
            self.rejected = rejected
            self.validated = validated
        }
    }

    /// Counts `make` calls within a task-local scope (`$counter`), and how many of them ran on the
    /// main thread.
    ///
    /// **Why this seam is in production code.** Where a batch is validated is invisible in every
    /// outcome: the same entries are stored whether the reducer validated them or was handed the
    /// result. The only difference is which thread did the work, and a wall-clock assertion on that
    /// would flake. `LXStamper.workblockCounter` counts the derivations; this says where they ran
    /// (the same seam as `ResourcePreparation.Counter`).
    public final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var made = 0
        private var madeOnMain = 0
        public init() {}
        /// Batches judged within the scope.
        public var count: Int { lock.lock(); defer { lock.unlock() }; return made }
        /// Those of them that ran on the main thread.
        public var onMainThread: Int { lock.lock(); defer { lock.unlock() }; return madeOnMain }
        fileprivate func record() {
            let main = Thread.isMainThread
            lock.lock()
            made += 1
            if main { madeOnMain += 1 }
            lock.unlock()
        }
    }

    /// Unbound (nil) in production: one task-local read per batch.
    @TaskLocal public static var counter: Counter?

    /// Judge every item. Pure, and safe to call from any thread.
    ///
    /// Work, at a cost above 0: one workblock per item judged, and none for an item that is too
    /// short or `.repeated`. No verdict is remembered from one item to the next: two copies of a
    /// refused entry are each validated, as `ingest` validates them.
    ///
    /// With decisive items (a packet) those are judged first, in order, up to the first refusal;
    /// only when none is refused are the remaining wanted items judged. That is the order the
    /// packet path had (a pre-scan of the whole packet, then the ingest), so a refused packet costs
    /// what it cost before and an accepted entry is validated once instead of twice.
    public static func make(_ request: Request) -> Result {
        make(request, stop: { false }) ?? Result(outcomes: [], rejected: false)
    }

    /// `make`, on the concurrent executor: never on the caller's actor, so never on the main thread.
    /// nil when the enclosing task was cancelled before the last item (the node went away): checked
    /// before each item, so a cancelled batch of thousands stops within one validation.
    @concurrent
    public static func makeOffMain(_ request: Request) async -> Result? {
        make(request, stop: { Task.isCancelled })
    }

    private static func make(_ request: Request, stop: () -> Bool) -> Result? {
        counter?.record()
        let target = PropagationStore.sanitizedTarget(request.targetStampCost,
                                                      otherwise: LXMFPropagation.defaultPropagationStampCost)
        let flexibility = PropagationStore.sanitizedNonNegative(request.stampCostFlexibility, otherwise: 0)
        let accepted = max(0, target - flexibility)
        let stamped = target > 0

        /// `PropagationStore.admit`'s verdict for an entry to store, with its reason.
        func admission(_ item: Item) -> Outcome {
            switch PropagationStore.assess(lxmfData: item.entry, receivedAt: request.receivedAt,
                                           targetStampCost: target, stampCostFlexibility: flexibility) {
            case let .admitted(entry): return .admitted(entry)
            case let .refused(why): return .refused(why)
            }
        }

        func judge(_ item: Item) -> Outcome {
            if !stamped {
                // Cost 0: nothing is validated (`admit`'s rule for an entry to store).
                if item.own {
                    let core = LXMFPropagation.strippedCore(lxmfData: item.entry)
                    // Reference handles only `len(lxmf_data) >= LXMF_OVERHEAD` (LXMRouter.py:2832).
                    return core.count >= LXMessage.lxmfOverhead ? .own(core: core, stampedHash: nil) : .refused(.tooShort)
                }
                guard item.wanted else { return .valid }
                return admission(item)
            }
            if !item.own, item.wanted { return admission(item) }
            switch LXStamper.assessPnStamp(transientData: item.entry, targetCost: accepted) {
            case .tooShort:
                return .refused(.tooShort)
            case let .underCost(value):
                return .refused(.underCost(value: value))
            case let .valid(_, core, _, _):
                guard item.own, item.wanted else { return .valid }
                return .own(core: core, stampedHash: Crypto.fullHash(item.entry))
            }
        }

        /// The workblocks derived so far: at a cost above 0 every judged item but one refused on
        /// its length cost one.
        var validated = 0
        func judged(_ item: Item) -> Outcome {
            let outcome = judge(item)
            if stamped, outcome != .refused(.tooShort) { validated += 1 }
            return outcome
        }

        var outcomes = [Outcome?](repeating: nil, count: request.items.count)
        // A packet's entries that decide its answer: all of them before anything else, and nothing
        // after the first refusal.
        for (index, item) in request.items.enumerated() where item.decisive {
            if stop() { return nil }
            let outcome = judged(item)
            outcomes[index] = outcome
            if outcome.isRefused {
                return Result(outcomes: outcomes.map { $0 ?? .unjudged }, rejected: true, validated: validated)
            }
        }
        var admitted = Set<Data>()
        for (index, item) in request.items.enumerated() {
            if stop() { return nil }
            if outcomes[index] == nil {
                guard item.wanted else {
                    outcomes[index] = .unjudged
                    continue
                }
                // The id an earlier entry of this batch was admitted with: recognised before the
                // workblock, as `ingest` skips an id it has just stored.
                if stamped, !item.own, item.entry.count >= LXStamper.minimumStampedEntryLength,
                   admitted.contains(LXMFPropagation.transientId(
                       lxmfData: Data(item.entry.dropLast(LXStamper.stampSize)))) {
                    outcomes[index] = .repeated
                    continue
                }
                outcomes[index] = judged(item)
            }
            if case let .admitted(entry)? = outcomes[index], !admitted.insert(entry.transientId).inserted {
                outcomes[index] = .repeated
            }
        }
        return Result(outcomes: outcomes.map { $0 ?? .unjudged }, rejected: false, validated: validated)
    }
}
