import Foundation
import ComposableArchitecture
import ReTiCA

/// How `LXMFServiceNode` has an incoming propagation batch's stamps validated: the effect that ends
/// by handing the reducer the finished `PropagationIntake.Result`.
///
/// Live (`offMain`) it is `PropagationIntake.makeOffMain` at utility priority (the priority the
/// host's launch back-fill validates at): the work leaves the main thread and the result comes back
/// in a later action. In a test (`inPlace`) the result is made where the effect is asked for and
/// comes back before the same `store.send` returns, so a test's order of events does not depend on a
/// thread or on how long a workblock takes; the reducer still goes through the same arrival, then
/// validated steps. A test that is about the wait replaces it with an effect it holds open
/// (`IntakeGate` in the tests), and a test that is about where the work runs names `offMain`.
///
/// Contract: the effect sends `PropagationIntake.make(request)`'s value exactly once, or nothing if
/// its task is cancelled first (the store went away).
public struct PropagationIntakeValidator: Sendable {
    public var validate: @Sendable (_ request: PropagationIntake.Request) -> Effect<PropagationIntake.Result>

    public init(validate: @escaping @Sendable (_ request: PropagationIntake.Request) -> Effect<PropagationIntake.Result>) {
        self.validate = validate
    }

    /// Validates on the concurrent executor at utility priority; nothing is derived until the
    /// effect runs.
    public static let offMain = PropagationIntakeValidator { request in
        .run(priority: .utility) { send in
            guard let result = await PropagationIntake.makeOffMain(request) else { return }
            await send(result)
        }
    }

    /// Validates at once, on the caller's thread, and delivers within the same `store.send`.
    public static let inPlace = PropagationIntakeValidator { request in
        .send(PropagationIntake.make(request))
    }
}

extension PropagationIntakeValidator: DependencyKey {
    public static let liveValue = offMain
    public static let testValue = inPlace
    public static let previewValue = offMain
}

extension DependencyValues {
    /// Where an incoming propagation batch's stamps are validated (see `PropagationIntakeValidator`).
    public var propagationIntakeValidator: PropagationIntakeValidator {
        get { self[PropagationIntakeValidator.self] }
        set { self[PropagationIntakeValidator.self] = newValue }
    }
}

extension LXMFServiceNode {
    /// The incoming propagation batches this node has in hand and has not yet judged: a queue, in
    /// arrival order. The first is being validated away from the reducer; the others wait for it,
    /// so one batch is validated at a time and each is judged against the store the batches before
    /// it left (an entry two peers send is validated once, as when each arrival was one step).
    ///
    /// Bound: one batch per container received while another is being validated. A container is at
    /// most the sync limit this node announces (`effectivePropagationSyncLimitKB`), or one packet.
    /// Nothing drops a batch: there is no limit on how many wait (see the type's users for what
    /// that means under a flood). Not persisted: a batch in hand when the process ends is gone.
    public struct Intake: Equatable, Sendable {
        public struct Batch: Equatable, Sendable, Identifiable {
            /// How the batch arrived, and so how it is answered.
            public enum Route: Equatable, Sendable {
                /// A Resource (a peer's sync or a client's upload): the transfer was proved when it
                /// completed, and nothing more is sent.
                case resource
                /// One packet on `linkID`: proved when every entry it carries is valid, answered
                /// with `ERROR_INVALID_STAMP` and a teardown of the link otherwise.
                case packet(linkID: Data, packetHash: Data)
            }

            /// What the store and the router said about one entry when its batch was started.
            enum Step: Equatable, Sendable {
                /// Addressed to this device and already delivered here: its id is marked handled
                /// again and nothing else happens.
                case ownKnown(Data)
                /// The store holds this transient id. `duplicate` is the id when the entry is
                /// byte-identical to the stored one and came from a peer: marked handled for it.
                case held(duplicate: Data?)
                /// Judged by the validator: the request's item at this index.
                case judged(Int)
            }

            public let id: UInt64
            public var route: Route
            /// The sending peer's propagation hash, when that peer is in the table.
            public var source: Data?
            /// When the container arrived: the `receivedAt` of every entry stored from it.
            public var arrivedAt: Date
            /// The container's size, and how many entries it carries (for the batch's report).
            public var bytes: Int
            public var entryCount: Int
            /// The transient id each entry would be stored under if it is accepted, for `holds`.
            /// Not the entries addressed to this device, which are delivered and never stored.
            public var transientIds: Set<Data>
            /// The container's entries and the id each would be stored or delivered under (nil for
            /// one too short to carry a stamp), until the batch is started.
            var entries: [Data]
            var ids: [Data?]
            /// One per entry once the batch is started (its request is with the validator), and
            /// how many items that request has.
            var steps: [Step]?
            var asked = 0
            /// When the batch was started, and the stamp cost it is validated at
            /// (`max(0, cost - flexibility)`): for its report.
            var startedAt: Date?
            var acceptedCost = 0.0

            public var isValidating: Bool { steps != nil }
        }

        public internal(set) var batches: [Batch] = []
        var nextID: UInt64 = 0

        public init() {}

        public var isEmpty: Bool { batches.isEmpty }
        public var count: Int { batches.count }

        /// An entry with this transient id is in a batch in hand: arrived and not yet judged. It
        /// may still be refused.
        public func holds(_ transientId: Data) -> Bool {
            batches.contains { $0.transientIds.contains(transientId) }
        }
    }
}
