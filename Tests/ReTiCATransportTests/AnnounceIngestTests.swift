import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCATransport
@testable import ReTiCA

// Stage 3 of human-scale state: an announce for a destination outside the working set is checked and
// merged by `AnnounceIngest.rows` off the main thread, and the store applies it.

@Test func announceIngestAValidAnnounceForAnUnknownDestinationWritesKnownAndLearned() {
    let peer = Identity()
    let a = wsAnnounce(identity: peer, hops: 2, emitted: 100)
    let r = AnnounceIngest.rows(for: wsIngest(a.raw), stored: nil)
    #expect(r?.hash == a.hash)
    #expect(r?.known?.identity.publicKey == peer.publicKey)
    #expect(r?.known?.lastHeard == wsT0)
    #expect(r?.learned?.hops == 2)
    #expect(r?.learned?.interfaceID == InterfaceID("i1"))
    #expect(r?.learned?.announceEmitted == 100)
    #expect(r?.learned?.learnedAt == wsT0)
    #expect(r?.peer == nil)
}

@Test func announceIngestADeliveryAnnounceWritesThePeerRow() {
    let a = wsAnnounce(identity: Identity(), deliveryName: "Alice", stampCost: 8)
    let r = AnnounceIngest.rows(for: wsIngest(a.raw), stored: nil)
    #expect(r?.peer?.displayName == "Alice")
    #expect(r?.peer?.stampCost == 8)
    #expect(r?.peer?.learnedAt == wsT0)
}

@Test func announceIngestABadSignatureWritesNothing() {
    var raw = wsAnnounce(identity: Identity()).raw
    raw[raw.count - 1] ^= 0xFF      // the last byte is app data, which the signature covers
    #expect(AnnounceIngest.rows(for: wsIngest(raw), stored: nil) == nil)
}

@Test func announceIngestAnUnstampedAnnounceIsRejectedOnlyWhenStampsAreEnforced() {
    let raw = wsAnnounce(identity: Identity()).raw
    #expect(AnnounceIngest.rows(for: wsIngest(raw, required: 8, enforce: true), stored: nil) == nil)
    #expect(AnnounceIngest.rows(for: wsIngest(raw, required: 8, enforce: false), stored: nil) != nil)
}

@Test func announceIngestAnOlderAnnounceMovesNeitherThePathNorTheRatchet() {
    let peer = Identity()
    let (r1, r2) = (wsRatchet(), wsRatchet())
    let a = wsAnnounce(identity: peer, hops: 2, emitted: 100, ratchet: r1)
    let stored = wsStored(identity: peer, hash: a.hash, emitted: 200, hops: 2,
                          ratchet: r2, ratchetReceived: wsT0)
    let r = AnnounceIngest.rows(for: wsIngest(a.raw, at: wsT0.addingTimeInterval(60)), stored: stored)
    #expect(r != nil)
    #expect(r?.learned == nil)
    #expect(r?.peer == nil)
    #expect(r?.known?.ratchet == r2)
    #expect(r?.known?.ratchetReceived == wsT0)
    #expect(r?.known?.lastHeard == wsT0.addingTimeInterval(60))
}

@Test func announceIngestANewerAnnounceWithANewRatchetReplacesIt() {
    let peer = Identity()
    let (r1, r2) = (wsRatchet(), wsRatchet())
    let a = wsAnnounce(identity: peer, hops: 2, emitted: 300, ratchet: r2)
    let stored = wsStored(identity: peer, hash: a.hash, emitted: 200, hops: 2,
                          ratchet: r1, ratchetReceived: wsT0)
    let r = AnnounceIngest.rows(for: wsIngest(a.raw, at: wsT0.addingTimeInterval(60)), stored: stored)
    #expect(r?.known?.ratchet == r2)
    #expect(r?.known?.ratchetReceived == wsT0.addingTimeInterval(60))
    #expect(r?.learned?.announceEmitted == 300)
}

@Test func announceIngestARepeatOfTheSameRatchetKeepsItsReceiveTime() {
    let peer = Identity()
    let r1 = wsRatchet()
    let a = wsAnnounce(identity: peer, hops: 2, emitted: 300, ratchet: r1)
    let stored = wsStored(identity: peer, hash: a.hash, emitted: 200, hops: 2,
                          ratchet: r1, ratchetReceived: wsT0)
    let r = AnnounceIngest.rows(for: wsIngest(a.raw, at: wsT0.addingTimeInterval(60)), stored: stored)
    #expect(r?.learned != nil)
    #expect(r?.known?.ratchet == r1)
    #expect(r?.known?.ratchetReceived == wsT0)
}

@Test func announceIngestAnAnnounceWithoutARatchetKeepsTheStoredOne() {
    let peer = Identity()
    let r1 = wsRatchet()
    let a = wsAnnounce(identity: peer, hops: 2, emitted: 300, ratchet: nil)
    let stored = wsStored(identity: peer, hash: a.hash, emitted: 200, hops: 2,
                          ratchet: r1, ratchetReceived: wsT0)
    let r = AnnounceIngest.rows(for: wsIngest(a.raw, at: wsT0.addingTimeInterval(60)), stored: stored)
    #expect(r?.learned != nil)
    #expect(r?.known?.ratchet == r1)
    #expect(r?.known?.ratchetReceived == wsT0)
}

@Test func announceIngestTheSameEmissionOverFewerHopsWins() {
    let peer = Identity()
    let a = wsAnnounce(identity: peer, hops: 2, emitted: 200)
    let stored = wsStored(identity: peer, hash: a.hash, emitted: 200, hops: 4)
    let r = AnnounceIngest.rows(for: wsIngest(a.raw, at: wsT0.addingTimeInterval(60)), stored: stored)
    #expect(r?.learned?.hops == 2)
}

@Test func announceIngestTheInMemoryStoreAppliesAnIngestAndLoadsIt() async {
    let store = DestinationStore.inMemory()
    let a = wsAnnounce(identity: Identity(), hops: 2, emitted: 100)
    await store.ingest(wsIngest(a.raw))
    let loaded = await store.load([a.hash])
    #expect(loaded.first?.learned?.announceEmitted == 100)
    #expect(loaded.first?.known?.lastHeard == wsT0)
}

@Test func announceIngestLoadPageWalksEveryRecordInHashOrder() async {
    let store = DestinationStore.inMemory()
    let peer = Identity()
    let hashes = (0..<5).map { _ in Data((0..<16).map { _ in UInt8.random(in: 0...255) }) }
    await store.save(hashes.map { wsStored(identity: peer, hash: $0, emitted: 1, hops: 1) })

    var pages: [[DestinationStore.Record]] = []
    var after: Data? = nil
    for _ in 0..<4 {
        let page = await store.loadPage(after, 2)
        pages.append(page)
        after = page.last?.hash ?? after
    }
    #expect(pages.map(\.count) == [2, 2, 1, 0])
    let walked = pages.flatMap { $0.map(\.hash) }
    #expect(walked == hashes.sorted { $0.lexicographicallyPrecedes($1) })
}

@Test func announceIngestTheFourClosureInitStillBuildsAStore() async {
    let store = DestinationStore(save: { _ in }, load: { _ in [] }, expire: { _ in }, flush: {})
    await store.ingest(wsIngest(wsAnnounce(identity: Identity()).raw))
    let page = await store.loadPage(nil, 10)
    #expect(page == [])
}
