import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCATransport

private let stretched = 80        // LXMFDelivery.retryWait(nextHopBitrate: 202)
private let linkID = Data(repeating: 0x5C, count: 16)

private func message(_ content: Data = Data("small".utf8)) -> LXMessage {
    LXMessage.create(source: Identity(), destinationHash: LXMessage.deliveryHash(identityHash: Identity().hash),
                     timestamp: 1700000000.5, title: Data("t".utf8), content: content)
}
private let bigContent = Data((0..<800).map { UInt8($0 & 0xff) })   // > Link.mdu → sent as a Resource

@MainActor
private func makeRouter(_ initial: LXMFRouter.State, _ clock: TestClock<Duration>) -> TestStoreOf<LXMFRouter> {
    let store = TestStore(initialState: initial) { LXMFRouter() } withDependencies: { $0.continuousClock = clock }
    store.exhaustivity = .off
    return store
}

@MainActor
private func advance(_ store: TestStoreOf<LXMFRouter>, _ clock: TestClock<Duration>, _ seconds: Int) async {
    await clock.advance(by: .seconds(seconds))
    await store.skipReceivedActions(strict: false)
}

@Suite @MainActor struct LXMFSlowLinkRetryTests {
    // --- the formula: max(10, ⌈4 · 500·8 / b⌉) ---

    @Test func fastLinksKeepTheTenSecondRetry() {
        #expect(LXMFDelivery.retryWait(nextHopBitrate: InterfaceProfile.tcp.bitrate) == 10)
        #expect(LXMFDelivery.retryWait(nextHopBitrate: InterfaceProfile.ble.bitrate) == 10)
        #expect(LXMFDelivery.retryWait(nextHopBitrate: InterfaceProfile.default.bitrate) == 10)
        #expect(LXMFDelivery.retryWait(nextHopBitrate: 1600) == 10)            // exactly 10.0
    }

    @Test func slowLinksStretchTheRetryToFourPacketAirtimesRoundedUp() {
        #expect(LXMFDelivery.retryWait(nextHopBitrate: 202) == 80)             // 79.2
        #expect(LXMFDelivery.retryWait(nextHopBitrate: 538) == 30)             // 29.7
        #expect(LXMFDelivery.retryWait(nextHopBitrate: 107) == 150)            // 149.5
        #expect(LXMFDelivery.retryWait(nextHopBitrate: 1599) == 11)            // 10.006
    }

    @Test func anUnknownBitrateKeepsTheTenSecondRetry() {
        #expect(LXMFDelivery.retryWait(nextHopBitrate: nil) == 10)
        #expect(LXMFDelivery.retryWait(nextHopBitrate: 0) == 10)
        #expect(LXMFDelivery.retryWait(nextHopBitrate: -5) == 10)
    }

    /// Reference's path request wait and debounce (LXMF 1.3.0 LXMRouter.py:1978-1988; RNS 1.6.0
    /// Transport.py:3550-3553), from the slowest interface online, at both sides of each threshold:
    /// the wait leaves 7 s below 8000 bit/s (2·4000/b + 6 > 7), the debounce is 60 s below 2000.
    @Test func thePathRequestWaitAndDebounceFollowTheSlowestInterfaceAsReference() {
        func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 0.05 }
        // Fast or unknown: 7 s both (medium_path_timeout 0 with no bitrate, LXMRouter.py:1967-1969).
        for bitrate in [nil, InterfaceProfile.tcp.bitrate, InterfaceProfile.ble.bitrate, 8000] as [Int?] {
            #expect(LXMFDelivery.pathRequestWait(lowestInterfaceBitrate: bitrate) == 7)
            #expect(LXMFDelivery.pathRequestDebounce(lowestInterfaceBitrate: bitrate) == 7)
            #expect(LXMFDelivery.pathTimingBitrate(bitrate) == nil)
        }
        // 7999 bit/s: the wait just above 7 s; not slow, so the debounce is the wait.
        #expect(LXMFDelivery.pathRequestWait(lowestInterfaceBitrate: 7999) > 7)
        #expect(LXMFDelivery.pathRequestDebounce(lowestInterfaceBitrate: 7999) == LXMFDelivery.pathRequestWait(lowestInterfaceBitrate: 7999))
        #expect(LXMFDelivery.pathTimingBitrate(7999) == 7999)
        // 2000 bit/s is not slow (`bitrate < SLOW_INTERFACE_BITRATE`, :1984); 1999 is.
        #expect(near(LXMFDelivery.pathRequestDebounce(lowestInterfaceBitrate: 2000), 10))
        #expect(LXMFDelivery.pathRequestDebounce(lowestInterfaceBitrate: 1999) == 60)
        // LongFast as paced (202 bit/s) and MeshCore (473): the values the matrix holds them to.
        #expect(near(LXMFDelivery.pathRequestWait(lowestInterfaceBitrate: 202), 45.6))
        #expect(near(LXMFDelivery.pathRequestWait(lowestInterfaceBitrate: 473), 22.9))
        #expect(LXMFDelivery.pathRequestDebounce(lowestInterfaceBitrate: 202) == 60)
        // MINIMUM_BITRATE 5 floors the divisor (Transport.py:3553): 1 bit/s waits as 5 does.
        #expect(LXMFDelivery.pathRequestWait(lowestInterfaceBitrate: 1) == LXMFDelivery.pathRequestWait(lowestInterfaceBitrate: 5))
        #expect(near(LXMFDelivery.pathRequestWait(lowestInterfaceBitrate: 5), 1606))
    }

    // --- every retry-arming arm reads the destination's wait ---

    @Test func opportunisticSendAndResendBothWaitTheStretchedWait() async {
        let msg = message(); let clock = TestClock()
        var initial = LXMFRouter.State()
        initial.knownPaths.insert(msg.destinationHash)
        initial.nextHopRetryWaits[msg.destinationHash] = stretched
        let store = makeRouter(initial, clock)
        let key = LXMFRouter.DeliveryKey.delivery(msg.hash)
        await store.send(.send(message: msg, desiredMethod: .opportunistic))
        await advance(store, clock, 79); #expect(store.state.pendingDeliveries[key]?.attempts == 1)
        await advance(store, clock, 1);  #expect(store.state.pendingDeliveries[key]?.attempts == 2)   // `.send` arm
        await advance(store, clock, 79); #expect(store.state.pendingDeliveries[key]?.attempts == 2)
        await advance(store, clock, 1);  #expect(store.state.pendingDeliveries[key]?.attempts == 3)   // `.retryDue` resend
    }

    @Test func aDirectLinkPacketAndItsResendBothWaitTheStretchedWait() async {
        let msg = message(); let clock = TestClock()
        var initial = LXMFRouter.State()
        initial.directLinks[msg.destinationHash] = .active(linkID: linkID)
        initial.nextHopRetryWaits[msg.destinationHash] = stretched
        let store = makeRouter(initial, clock)
        let key = LXMFRouter.DeliveryKey.delivery(msg.hash)
        await store.send(.send(message: msg, desiredMethod: .direct))
        await advance(store, clock, 79); #expect(store.state.pendingDeliveries[key]?.attempts == 1)
        await advance(store, clock, 1);  #expect(store.state.pendingDeliveries[key]?.attempts == 2)   // `.send` direct arm
        await advance(store, clock, 79); #expect(store.state.pendingDeliveries[key]?.attempts == 2)
        await advance(store, clock, 1);  #expect(store.state.pendingDeliveries[key]?.attempts == 3)   // `.retryDue` direct resend
    }

    @Test func aPacketDrainedOnLinkEstablishedWaitsTheStretchedWait() async {
        let msg = message(); let clock = TestClock()
        var initial = LXMFRouter.State()
        initial.knownPaths.insert(msg.destinationHash)
        initial.nextHopRetryWaits[msg.destinationHash] = stretched
        let store = makeRouter(initial, clock)
        let key = LXMFRouter.DeliveryKey.delivery(msg.hash)
        await store.send(.send(message: msg, desiredMethod: .direct))                 // queued; requestLink
        await store.send(.linkEstablished(destinationHash: msg.destinationHash, linkID: linkID))   // drain
        await advance(store, clock, 79); #expect(store.state.pendingDeliveries[key]?.attempts == 1)
        await advance(store, clock, 1);  #expect(store.state.pendingDeliveries[key]?.attempts == 2)
    }

    // With its link down, a copy whose wait runs out is due (`dueAwaitingLink`) and counts nothing
    // until a request for its link goes out (R55); so these watch it come due.

    @Test func aFailedResourceAndTheWaitAfterItsLinkRequestBothWaitTheStretchedWait() async {
        let msg = message(bigContent); let clock = TestClock()
        var initial = LXMFRouter.State()
        initial.knownPaths.insert(msg.destinationHash)
        initial.directLinks[msg.destinationHash] = .active(linkID: linkID)
        initial.nextHopRetryWaits[msg.destinationHash] = stretched
        let store = makeRouter(initial, clock)
        let key = LXMFRouter.DeliveryKey.delivery(msg.hash)
        await store.send(.send(message: msg, desiredMethod: .direct))                 // Resource in flight
        #expect(store.state.pendingDeliveries[key]?.phase == .transferring)
        await store.send(.resourceFailedOnLink(linkID: linkID, rejected: false))      // link torn down
        await advance(store, clock, 79); #expect(!store.state.dueAwaitingLink.contains(key))
        await advance(store, clock, 1);  #expect(store.state.dueAwaitingLink.contains(key))         // failure arm
        await store.send(.linkClosed(destinationHash: msg.destinationHash))          // a link request: counted
        #expect(store.state.pendingDeliveries[key]?.attempts == 2)
        await advance(store, clock, 79); #expect(!store.state.dueAwaitingLink.contains(key))
        await advance(store, clock, 1);  #expect(store.state.dueAwaitingLink.contains(key))         // charge arm
    }

    @Test func aResourceOrphanedByALostLinkWaitsTheStretchedWait() async {
        let msg = message(bigContent); let clock = TestClock()
        var initial = LXMFRouter.State()
        initial.knownPaths.insert(msg.destinationHash)
        initial.directLinks[msg.destinationHash] = .active(linkID: linkID)
        initial.nextHopRetryWaits[msg.destinationHash] = stretched
        let store = makeRouter(initial, clock)
        let key = LXMFRouter.DeliveryKey.delivery(msg.hash)
        await store.send(.send(message: msg, desiredMethod: .direct))
        await store.send(.linkClosed(destinationHash: msg.destinationHash))          // orphanTransfer
        await advance(store, clock, 79); #expect(!store.state.dueAwaitingLink.contains(key))
        await advance(store, clock, 1);  #expect(store.state.dueAwaitingLink.contains(key))
        #expect(store.state.pendingDeliveries[key]?.attempts == 1)
    }

    @Test func aPropagatedPacketWaitsTheStretchedWaitWithAndWithoutItsLink() async {
        let msg = message()
        let clock = TestClock()
        let pn = Data(repeating: 0x9A, count: 16)
        var initial = LXMFRouter.State()
        initial.outboundPropagationNode = pn
        initial.directLinks[pn] = .active(linkID: linkID)
        initial.nextHopRetryWaits[pn] = stretched
        let store = makeRouter(initial, clock)
        let key = LXMFRouter.DeliveryKey.propagated(msg.hash)
        await store.send(.sendViaPropagation(message: msg, propagationPacked: Data(repeating: 0xAB, count: 100)))
        await advance(store, clock, 79); #expect(store.state.pendingDeliveries[key]?.attempts == 1)
        await advance(store, clock, 1);  #expect(store.state.pendingDeliveries[key]?.attempts == 2)   // `.sendViaPropagation` arm
        await store.send(.linkClosed(destinationHash: pn))                           // the PN link drops
        // The node's link is reopened the stretched wait later, and the copy's re-check is charged
        // nothing while it is being reopened (`propagationLinkRetryWaits`).
        await advance(store, clock, 79); #expect(store.state.directLinks[pn] == nil)
        await advance(store, clock, 1);  #expect(store.state.directLinks[pn] == .awaitingPath)
        #expect(store.state.pendingDeliveries[key]?.attempts == 2)
        // The link coming up sends the copy at once, as its next attempt; its resend is then armed
        // at the stretched wait.
        await store.send(.linkEstablished(destinationHash: pn, linkID: linkID))
        await store.skipReceivedActions(strict: false)
        #expect(store.state.pendingDeliveries[key]?.attempts == 3)
        await advance(store, clock, 79); #expect(store.state.pendingDeliveries[key]?.attempts == 3)
        await advance(store, clock, 1);  #expect(store.state.pendingDeliveries[key]?.attempts == 4)   // resend at the stretched wait
    }

    @Test func aDestinationWithNoEntryKeepsTenSeconds() async {
        let msg = message(); let clock = TestClock()
        var initial = LXMFRouter.State()
        initial.knownPaths.insert(msg.destinationHash)
        let store = makeRouter(initial, clock)
        let key = LXMFRouter.DeliveryKey.delivery(msg.hash)
        await store.send(.send(message: msg, desiredMethod: .opportunistic))
        await advance(store, clock, 9); #expect(store.state.pendingDeliveries[key]?.attempts == 1)
        await advance(store, clock, 1); #expect(store.state.pendingDeliveries[key]?.attempts == 2)
    }
}
