import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCATransport

private func key(_ first: UInt8, _ second: UInt8 = 0) -> Data { Data([first, second]) }
private func randomKey() -> Data { Data((0..<16).map { _ in UInt8.random(in: 0...255) }) }
private func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

@Test func splitTableSubscriptReadsWritesAndRemoves() {
    var t = SplitDictionary<Data, Int>()
    t[key(1)] = 10; t[key(1, 1)] = 11; t[key(200)] = 20          // two keys share a first byte
    #expect(t[key(1)] == 10); #expect(t[key(1, 1)] == 11); #expect(t[key(200)] == 20)
    #expect(t[key(2)] == nil)
    t[key(1)] = nil
    #expect(t[key(1)] == nil); #expect(t[key(1, 1)] == 11)
}

@Test func splitTableCountAndIsEmptySpanEveryPiece() {
    var t = SplitDictionary<Data, Int>()
    #expect(t.isEmpty); #expect(t.count == 0)
    t[key(0)] = 1; t[key(7)] = 2; t[key(255)] = 3
    #expect(!t.isEmpty); #expect(t.count == 3)
    t[key(0)] = nil; t[key(7)] = nil; t[key(255)] = nil          // the last row of each piece goes
    #expect(t.isEmpty); #expect(t.count == 0)
}

@Test func splitTableInPlaceChangeThroughOptionalChaining() {
    var t: SplitDictionary<Data, [Int]> = [key(3): [1]]
    t[key(3)]?.append(2)
    t[key(4)]?.append(9)                                         // missing key: nothing is created
    #expect(t[key(3)] == [1, 2]); #expect(t[key(4)] == nil); #expect(t.count == 1)
}

@Test func splitTableIterationKeysAndValuesCoverEveryRowOnce() {
    let flat: [Data: Int] = [key(0): 1, key(0, 1): 2, key(9): 3, key(255): 4]
    let t = SplitDictionary(flat)
    #expect(Dictionary(uniqueKeysWithValues: t.map { ($0.key, $0.value) }) == flat)
    #expect(t.keys.count == 4); #expect(Set(t.keys) == Set(flat.keys))
    #expect(t.values.sorted() == [1, 2, 3, 4])
    #expect(t.flatDictionary == flat)
    #expect(Set(t.filter { _, value in value > 2 }.map(\.key)) == [key(9), key(255)])
}

@Test func splitTableEqualityIgnoresHistory() {
    var a = SplitDictionary<Data, Int>(); a[key(1)] = 1; a[key(2)] = 2
    var b = SplitDictionary<Data, Int>(); b[key(2)] = 2; b[key(1)] = 1; b[key(3)] = 3; b[key(3)] = nil
    #expect(a == b)
    var c = a; c[key(2)] = 99
    #expect(a != c)
    #expect(a == [key(1): 1, key(2): 2])
}

@Test func splitTableOddKeysBehaveLikeAnyOtherKey() {
    var t = SplitDictionary<Data, Int>()
    t[Data()] = 1                                                // empty key
    t[Data([5, 6])] = 2
    let slice = Data([9, 5, 6]).dropFirst()                      // equal bytes, startIndex 1
    #expect(t[Data()] == 1); #expect(t[slice] == 2)
    t[slice] = 3
    #expect(t[Data([5, 6])] == 3); #expect(t.count == 2)
    var s = SplitSet<String>(); s.insert(""); s.insert("not hex")
    #expect(s.contains("")); #expect(s.contains("not hex")); #expect(s.count == 2)
}

@Test func splitTableSetSurface() {
    var s: SplitSet<Data> = [key(1), key(1, 1)]
    #expect(SplitSet<Data>().isEmpty); #expect(!s.isEmpty)
    #expect(s.insert(key(2)).inserted); #expect(!s.insert(key(2)).inserted)
    #expect(s.contains(key(1))); #expect(!s.contains(key(3))); #expect(s.count == 3)
    #expect(s.remove(key(1)) == key(1)); #expect(s.remove(key(1)) == nil); #expect(!s.contains(key(1)))
    #expect(Set(s) == [key(1, 1), key(2)]); #expect(s.flatSet == [key(1, 1), key(2)])
    #expect(s == SplitSet([key(2), key(1, 1)])); #expect(s != [key(2), key(4)])
}

@Test func splitTableDumpsAsOneFlatCollection() {
    var split = "", flat = ""
    customDump(SplitDictionary([key(1): 1, key(2): 2]), to: &split)
    customDump([key(1): 1, key(2): 2], to: &flat)
    #expect(split == flat)
    split = ""; flat = ""
    customDump(SplitSet([key(1), key(2)]), to: &split)
    customDump(Set([key(1), key(2)]), to: &flat)
    #expect(split == flat)
}

/// What `@ObservableState` does on every keyed write: the old value is alive while the new one
/// is written, so copy-on-write copies. A flat table copies everything; a split one, one piece.
@Test func splitTableKeepOldWriteIntoADictionaryCopiesOnePiece() {
    let rows = 40_000, writes = 200
    var flat: [Data: Int] = [:]
    for i in 0..<rows { flat[randomKey()] = i }
    var split = SplitDictionary(flat)
    let keys = (0..<writes).map { _ in randomKey() }
    let clock = ContinuousClock()
    let flatTook = clock.measure { for k in keys { let old = flat; flat[k] = 1; withExtendedLifetime(old) {} } }
    let splitTook = clock.measure { for k in keys { let old = split; split[k] = 1; withExtendedLifetime(old) {} } }
    #expect(split.count == rows + writes)
    #expect(splitTook * 10 < flatTook, "split \(splitTook), flat \(flatTook)")
}

@Test func splitTableKeepOldInsertIntoASetOfStringsCopiesOnePiece() {
    let rows = 40_000, writes = 200
    var flat = Set((0..<rows).map { _ in hex(randomKey()) })
    var split = SplitSet(flat)
    let members = (0..<writes).map { _ in hex(randomKey()) }
    let clock = ContinuousClock()
    let flatTook = clock.measure { for m in members { let old = flat; flat.insert(m); withExtendedLifetime(old) {} } }
    let splitTook = clock.measure { for m in members { let old = split; split.insert(m); withExtendedLifetime(old) {} } }
    #expect(split.count == rows + writes)
    #expect(splitTook * 10 < flatTook, "split \(splitTook), flat \(flatTook)")
}
