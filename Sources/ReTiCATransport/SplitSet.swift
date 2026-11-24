import Foundation
import ComposableArchitecture

/// A set held as 256 smaller sets, chosen by `SplitTableKey.splitTableByte`. See `SplitTableKey`
/// for why: an insert into a set on `@ObservableState` state copies one piece, not the whole set.
///
/// A value type with the parts of `Set`'s surface its users need. It is not a `Collection` and
/// does not compare against a plain `Set`; `flatSet` gives one.
public struct SplitSet<Element: SplitTableKey> {
    /// Always 256 pieces. A member lives in `shards[Int(member.splitTableByte)]`.
    var shards: [Set<Element>]

    public init() {
        shards = Array(repeating: [], count: 256)
    }

    public init<S: Sequence>(_ elements: S) where S.Element == Element {
        self.init()
        for element in elements {
            shards[Int(element.splitTableByte)].insert(element)
        }
    }

    public func contains(_ member: Element) -> Bool {
        shards[Int(member.splitTableByte)].contains(member)
    }

    @discardableResult
    public mutating func insert(_ member: Element) -> (inserted: Bool, memberAfterInsert: Element) {
        shards[Int(member.splitTableByte)].insert(member)
    }

    @discardableResult
    public mutating func remove(_ member: Element) -> Element? {
        shards[Int(member.splitTableByte)].remove(member)
    }

    public var count: Int {
        shards.reduce(0) { $0 + $1.count }
    }

    public var isEmpty: Bool {
        shards.allSatisfy(\.isEmpty)
    }

    /// The same members as one plain set. Builds it, so this costs the whole set.
    public var flatSet: Set<Element> {
        var flat: Set<Element> = []
        flat.reserveCapacity(count)
        for shard in shards { flat.formUnion(shard) }
        return flat
    }
}

extension SplitSet: Sequence {
    public func makeIterator() -> FlattenSequence<[Set<Element>]>.Iterator {
        shards.joined().makeIterator()
    }
}

extension SplitSet: ExpressibleByArrayLiteral {
    public init(arrayLiteral elements: Element...) {
        self.init(elements)
    }
}

/// Synthesized over `shards`; sets that share pieces compare cheaply.
extension SplitSet: Equatable {}

extension SplitSet: Sendable where Element: Sendable {}

extension SplitSet: CustomDumpRepresentable {
    /// Dumps and test failure diffs show one flat set, not 256 pieces.
    public var customDumpValue: Any { flatSet }
}
