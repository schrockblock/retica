import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCATransport
@testable import ReTiCA

// Stage 2 of human-scale state: the destination store's merge rule and its in-memory store.

private typealias Record = DestinationStore.Record
private typealias Cutoffs = DestinationStore.Cutoffs

private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
private let storeIdentity = Identity()
private let hash = Data(repeating: 0xA1, count: 16)

private func known(_ at: Date, linkCost: Double? = nil) -> KnownDestination {
    KnownDestination(identity: storeIdentity, appData: nil, lastHeard: at, linkCost: linkCost)
}

private func learned(_ at: Date, hops: UInt8 = 1) -> LearnedDestination {
    LearnedDestination(identity: storeIdentity, appData: nil, interfaceID: InterfaceID("i1"),
                       hops: hops, nextHop: nil, announceEmitted: 1, learnedAt: at)
}

private func peer(_ at: Date, name: String = "Peer") -> DestinationStore.Peer {
    DestinationStore.Peer(displayName: name, stampCost: nil, supportsCompression: true, learnedAt: at)
}

@Test func destinationStoreAbsorbTakesALaterPart() {
    var held = Record(hash: hash, known: known(t0, linkCost: 1), learned: learned(t0, hops: 1),
                      peer: peer(t0, name: "old"))
    held.absorb(Record(hash: hash, known: known(t0 + 5, linkCost: 2), learned: learned(t0 + 5, hops: 3),
                       peer: peer(t0 + 5, name: "new")))
    #expect(held.known?.linkCost == 2)
    #expect(held.learned?.hops == 3)
    #expect(held.peer?.displayName == "new")
}

@Test func destinationStoreAbsorbIgnoresAnOlderPart() {
    var held = Record(hash: hash, known: known(t0 + 5, linkCost: 2), learned: learned(t0 + 5, hops: 3),
                      peer: peer(t0 + 5, name: "new"))
    let before = held
    held.absorb(Record(hash: hash, known: known(t0, linkCost: 1), learned: learned(t0, hops: 1),
                       peer: peer(t0, name: "old")))
    #expect(held == before)
}

@Test func destinationStoreAbsorbTakesATie() {
    var held = Record(hash: hash, known: known(t0, linkCost: 1), learned: learned(t0, hops: 1),
                      peer: peer(t0, name: "old"))
    held.absorb(Record(hash: hash, known: known(t0, linkCost: 2), learned: learned(t0, hops: 3),
                       peer: peer(t0, name: "new")))
    #expect(held.known?.linkCost == 2)
    #expect(held.learned?.hops == 3)
    #expect(held.peer?.displayName == "new")
}

@Test func destinationStoreAbsorbLeavesAPartTheOtherDoesNotCarry() {
    var held = Record(hash: hash, known: known(t0), learned: learned(t0), peer: peer(t0))
    held.absorb(Record(hash: hash, known: known(t0 + 5, linkCost: 2)))
    #expect(held.learned == learned(t0))
    #expect(held.peer == peer(t0))
    #expect(held.known?.linkCost == 2)

    var empty = Record(hash: hash)
    empty.absorb(Record(hash: hash, peer: peer(t0)))
    #expect(empty.peer == peer(t0))
}

@Test func destinationStoreExpireDropsEachPartByItsOwnCutoff() {
    let cutoffs = Cutoffs(learnedBefore: t0, knownBefore: t0 - 100, peersBefore: t0 - 200)

    var record = Record(hash: hash, known: known(t0 - 50), learned: learned(t0 - 1), peer: peer(t0 - 150))
    record.expire(cutoffs)
    #expect(record.learned == nil)
    #expect(record.known != nil)
    #expect(record.peer != nil)

    var atCutoff = Record(hash: hash, learned: learned(t0))
    atCutoff.expire(cutoffs)
    #expect(atCutoff.learned != nil)

    var all = Record(hash: hash, known: known(t0 - 101), learned: learned(t0 - 1), peer: peer(t0 - 201))
    all.expire(cutoffs)
    #expect(all.isEmpty)
}

@Test func destinationStoreInMemorySavesMergeAndLoadReturnsThem() async {
    let store = DestinationStore.inMemory()
    let other = Data(repeating: 0xB2, count: 16)
    let second = Data(repeating: 0xC3, count: 16)
    await store.save([Record(hash: hash, known: known(t0))])
    await store.save([Record(hash: hash, learned: learned(t0))])
    await store.save([Record(hash: hash, peer: peer(t0))])
    #expect(await store.load([hash]) == [Record(hash: hash, known: known(t0), learned: learned(t0), peer: peer(t0))])
    #expect(await store.load([other]) == [])

    await store.save([Record(hash: second, known: known(t0))])
    #expect(await store.load([second, hash]).map(\.hash) == [second, hash])
}

@Test func destinationStoreInMemoryExpireDropsWhatIsPastItsCutoff() async {
    let store = DestinationStore.inMemory()
    let a = Data(repeating: 0x0A, count: 16)
    let b = Data(repeating: 0x0B, count: 16)
    await store.save([Record(hash: a, known: known(t0 - 10), learned: learned(t0 - 10), peer: peer(t0 - 10)),
                      Record(hash: b, known: known(t0), learned: learned(t0), peer: peer(t0))])
    await store.expire(Cutoffs(learnedBefore: t0, knownBefore: t0, peersBefore: t0))
    #expect(await store.load([a, b]).map(\.hash) == [b])
}

@Test func destinationStoreInMemoryStoresAreSeparate() async {
    let first = DestinationStore.inMemory()
    await first.save([Record(hash: hash, known: known(t0))])
    let second = DestinationStore.inMemory()
    #expect(await second.load([hash]) == [])

    let loaded = await withDependencies {
        $0.destinationStore = first
    } operation: {
        @Dependency(\.destinationStore) var store
        return await store.load([hash])
    }
    #expect(loaded == [Record(hash: hash, known: known(t0))])
}
