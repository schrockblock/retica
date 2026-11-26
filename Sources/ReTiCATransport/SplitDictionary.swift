import Foundation
import ComposableArchitecture

/// A key that says which of a split table's 256 pieces holds it.
///
/// Why split at all: a table on `@ObservableState` state is copied in full by every keyed write
/// (the macro's accessors keep the old value alive while the property is mutated, so
/// copy-on-write never finds the storage unique). A table of tens of thousands of rows makes
/// that milliseconds of main thread per write. Split into 256 small tables, the same write
/// copies an array of 256 references and one piece.
public protocol SplitTableKey: Hashable {
    /// Which of the 256 pieces holds this key. A pure function of the key's value.
    var splitTableByte: UInt8 { get }
}

extension Data: SplitTableKey {
    /// The first byte, 0 for an empty value. Hashes are uniform, so their first byte spreads the
    /// rows evenly. `first` reads from `startIndex`, so a slice lands where its equal copy does.
    public var splitTableByte: UInt8 { first ?? 0 }
}

extension String: SplitTableKey {
    /// A hex string carries no byte without parsing, and a hash spreads any string. `hashValue`
    /// is seeded per process, so the piece a string lands in is stable only within one run,
    /// which is all a table in memory needs.
    public var splitTableByte: UInt8 { UInt8(truncatingIfNeeded: hashValue) }
}

/// A dictionary held as 256 smaller dictionaries, chosen by `SplitTableKey.splitTableByte`.
///
/// A value type with the parts of `Dictionary`'s surface the routing tables use. It is not a
/// `Collection` and does not compare against a plain `Dictionary`; `flatDictionary` gives one.
public struct SplitDictionary<Key: SplitTableKey, Value> {
    /// Always 256 pieces. A key lives in `shards[Int(key.splitTableByte)]`.
    var shards: [[Key: Value]]

    public init() {
        shards = Array(repeating: [:], count: 256)
    }

    public init(_ dictionary: [Key: Value]) {
        self.init()
        for (key, value) in dictionary {
            shards[Int(key.splitTableByte)][key] = value
        }
    }

    public subscript(key: Key) -> Value? {
        get { shards[Int(key.splitTableByte)][key] }
        set { shards[Int(key.splitTableByte)][key] = newValue }
        _modify { yield &shards[Int(key.splitTableByte)][key] }
    }

    public var count: Int {
        shards.reduce(0) { $0 + $1.count }
    }

    public var isEmpty: Bool {
        shards.allSatisfy(\.isEmpty)
    }

    /// Every key, piece by piece, without building a collection.
    public var keys: some Collection<Key> {
        shards.lazy.map(\.keys).joined()
    }

    /// Every value, piece by piece, without building a collection.
    public var values: some Collection<Value> {
        shards.lazy.map(\.values).joined()
    }

    /// The rows of `count` pieces from piece `start` on, wrapping past the last piece to the first
    /// (at most all 256, each once). A key lives in the same piece of every split table, so the same
    /// range visits the same keys in each. Holds references to the pieces, not copies of the rows.
    func rows(inPieces start: Int, count: Int) -> FlattenSequence<[[Key: Value]]> {
        let pieces = shards.count
        return (0..<Swift.min(Swift.max(count, 0), pieces)).map { shards[(start + $0) % pieces] }.joined()
    }

    /// The same rows as one plain dictionary. Builds it, so this costs the whole table.
    public var flatDictionary: [Key: Value] {
        var flat: [Key: Value] = [:]
        flat.reserveCapacity(count)
        for shard in shards {
            for (key, value) in shard { flat[key] = value }
        }
        return flat
    }
}

extension SplitDictionary: Sequence {
    public typealias Element = (key: Key, value: Value)

    public func makeIterator() -> FlattenSequence<[[Key: Value]]>.Iterator {
        shards.joined().makeIterator()
    }
}

extension SplitDictionary: ExpressibleByDictionaryLiteral {
    public init(dictionaryLiteral elements: (Key, Value)...) {
        self.init()
        for (key, value) in elements {
            shards[Int(key.splitTableByte)][key] = value
        }
    }
}

/// Synthesized over `shards`. `Array` and `Dictionary` compare storage identity first, so two
/// tables that share pieces compare cheaply, which `TestStore` relies on after every action.
extension SplitDictionary: Equatable where Value: Equatable {}

extension SplitDictionary: Sendable where Key: Sendable, Value: Sendable {}

extension SplitDictionary: CustomDumpRepresentable {
    /// Dumps and test failure diffs show one flat dictionary, not 256 pieces.
    public var customDumpValue: Any { flatDictionary }
}
