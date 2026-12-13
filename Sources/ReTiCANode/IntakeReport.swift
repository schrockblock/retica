import Foundation
import ReTiCA

extension LXMFServiceNode {
    /// What became of one incoming propagation batch, in counts: no entry, no id and no content of
    /// any message. Sent to the host once per batch, when the batch is applied
    /// (`Action.Delegate.incomingBatchHandled`); a host that does not trace ignores it.
    ///
    /// It exists to explain refusals. A propagation node validated a peer's sync of some 19,000
    /// entries and stored 348 of them (2026-12-13), and nothing recorded why the others went: a
    /// refused entry leaves no trace in the store, so only the batch itself can say.
    ///
    /// Every entry of the container is in exactly one of `held`, `own`, `stored`, `tooShort`,
    /// `underCost`, `repeated`, `unjudged` and `discarded`, with two exceptions that are stated
    /// here rather than hidden: an entry stored and evicted again by the same batch (a batch larger
    /// than the store's limit) is in `evicted` and in none of the eight; and in a packet that is
    /// refused whole (`rejected`) because of an entry whose message the store holds, or this device
    /// was delivered, under another stamp, that entry is in `held` (or `own`) and in `underCost`
    /// both.
    public struct IntakeReport: Equatable, Sendable {
        public enum Path: String, Equatable, Sendable {
            /// A Resource: a peer's sync, or a client's upload too large for a packet.
            case resource
            /// One packet from a client.
            case packet
        }

        /// The stamps that were refused for their value: how far under the accepted cost they were.
        ///
        /// The bands are fixed, so lines from different nodes compare. 13 is what a node running
        /// reference's defaults accepts (cost 16, flexibility 3), so `atLeast13` counts the stamps
        /// such a node takes and this one, at flexibility 0, does not; 8 separates a stamp somebody
        /// worked for from bytes that were never a stamp (a random 32 bytes is worth 8 or more once
        /// in 256).
        public struct UnderCost: Equatable, Sendable {
            public static let upperBand = 13.0
            public static let lowerBand = 8.0

            /// Worth 13 or more.
            public var atLeast13: Int
            /// Worth 8 or more and less than 13.
            public var from8To13: Int
            /// Worth less than 8.
            public var below8: Int
            /// The highest value among them; nil when there is none.
            public var highest: Double?

            public init(atLeast13: Int = 0, from8To13: Int = 0, below8: Int = 0, highest: Double? = nil) {
                self.atLeast13 = atLeast13
                self.from8To13 = from8To13
                self.below8 = below8
                self.highest = highest
            }

            public var count: Int { atLeast13 + from8To13 + below8 }

            /// Counts one refused stamp of this value.
            public mutating func note(_ value: Double) {
                if value >= Self.upperBand {
                    atLeast13 += 1
                } else if value >= Self.lowerBand {
                    from8To13 += 1
                } else {
                    below8 += 1
                }
                highest = max(highest ?? value, value)
            }
        }

        public var path: Path
        /// The sending peer's propagation hash when that peer is in this node's table; nil for a
        /// client, and for a peer the table does not know.
        public var source: Data?
        /// The container's size.
        public var bytes: Int
        /// Entries in the container.
        public var entries: Int
        /// For the store, and the store already held the id: when the batch was started, or by the
        /// time it was applied. Not stored again.
        public var held: Int
        /// Addressed to this device: delivered here now, or already delivered before. Never stored.
        public var own: Int
        /// Stamp workblocks derived for the batch: one per entry validated, accepted or not.
        public var validated: Int
        /// Stored and still held after the batch's own eviction.
        public var stored: Int
        /// Evicted from the store to make room, oldest first: normally entries of earlier batches.
        public var evicted: Int
        /// Refused: too short to carry a stamp (at cost 0: to carry a destination hash, or, for
        /// this device, a message). No workblock.
        public var tooShort: Int
        /// Refused: validated, and the stamp is worth less than `acceptedCost`.
        public var underCost: UnderCost
        /// The same id a second time in one container. In a Resource it is skipped before any
        /// workblock; in a packet every entry is validated first.
        public var repeated: Int
        /// Not looked at: a packet's entries behind the one that refused it.
        public var unjudged: Int
        /// Valid, and neither stored nor delivered: the other entries of a packet refused whole.
        public var discarded: Int
        /// A packet refused whole (answered with ERROR_INVALID_STAMP): nothing of it was stored.
        public var rejected: Bool
        /// The stamp cost this node accepted the batch at: `max(0, cost - flexibility)`, 0 when it
        /// validates nothing.
        public var acceptedCost: Double
        /// From the container's arrival until its batch reached the validator: the batches ahead
        /// of it.
        public var waited: TimeInterval
        /// From then until the result was applied: the validation, and whatever the validator's
        /// thread was doing besides.
        public var validating: TimeInterval
        /// Batches still in hand once this one was applied.
        public var stillInHand: Int

        /// Every refusal: `tooShort` and `underCost`.
        public var refused: Int { tooShort + underCost.count }

        public init(path: Path, source: Data? = nil, bytes: Int = 0, entries: Int = 0, held: Int = 0, own: Int = 0,
                    validated: Int = 0, stored: Int = 0, evicted: Int = 0, tooShort: Int = 0,
                    underCost: UnderCost = UnderCost(), repeated: Int = 0, unjudged: Int = 0, discarded: Int = 0,
                    rejected: Bool = false, acceptedCost: Double = 0, waited: TimeInterval = 0,
                    validating: TimeInterval = 0, stillInHand: Int = 0) {
            self.path = path
            self.source = source
            self.bytes = bytes
            self.entries = entries
            self.held = held
            self.own = own
            self.validated = validated
            self.stored = stored
            self.evicted = evicted
            self.tooShort = tooShort
            self.underCost = underCost
            self.repeated = repeated
            self.unjudged = unjudged
            self.discarded = discarded
            self.rejected = rejected
            self.acceptedCost = acceptedCost
            self.waited = waited
            self.validating = validating
            self.stillInHand = stillInHand
        }
    }
}
