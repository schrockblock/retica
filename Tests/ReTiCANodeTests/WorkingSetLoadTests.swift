import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCATransport

// Stage 3 (working set), Task 5: a destination load (`Transport.destinationsLoaded`) fills the LXMF
// layer in the same reduce: learned peers, the router's known paths and sender identities. It
// releases sends waiting on a path, and the LXMF tables follow the working set when the mode switches
// or a hash leaves it.

private let day: TimeInterval = 24 * 60 * 60

@Suite @MainActor struct WorkingSetLoadTests {

    @Test func nodeLoadALoadedDeliveryPeerFillsEveryTable() async {
        let destinations = DestinationStore.inMemory()
        let peer = Identity()
        let h = wsHash(peer)
        await destinations.save([wsDeliveryRecord(of: peer)])
        let store = await wsNode(destinations)

        await store.send(.endpoint(.transport(.addToWorkingSet([h]))))
        await store.receive(\.delegate.destinationsLoaded)
        #expect(store.state.learnedPeers[h]?.stampCost == 8)
        #expect(store.state.learnedPeers[h]?.displayName == "Alice")
        #expect(store.state.router.knownPaths.contains(h))
        #expect(store.state.router.knownIdentities[h]?.publicKey == peer.publicKey)
    }

    @Test func nodeLoadAKnownRowWithoutAPathStillRestoresTheSenderIdentity() async {
        let destinations = DestinationStore.inMemory()
        let peer = Identity()
        let h = wsHash(peer)
        await destinations.save([wsDeliveryRecord(of: peer, path: false)])
        let store = await wsNode(destinations)

        await store.send(.endpoint(.transport(.addToWorkingSet([h]))))
        await store.receive(\.delegate.destinationsLoaded)
        #expect(store.state.router.knownIdentities[h]?.publicKey == peer.publicKey)
        #expect(!store.state.router.knownPaths.contains(h))
    }

    @Test func nodeLoadAnUnknownHashStillReportsTheLoad() async {
        let loads = LockIsolated<[Set<Data>]>([])
        let store = await wsNode(DestinationStore.inMemory(), recordingLoadsIn: loads)
        let h = wsHash(Identity())

        await store.send(.endpoint(.transport(.addToWorkingSet([h]))))
        await store.receive(\.delegate.destinationsLoaded)
        #expect(loads.value == [[h]])
        #expect(store.state.learnedPeers.count == 0)
        #expect(store.state.router.knownPaths.isEmpty)
        #expect(store.state.router.knownIdentities.count == 0)
    }

    @Test func nodeLoadAnExpiredPeerRowIsNotRestored() async {
        let destinations = DestinationStore.inMemory()
        let peer = Identity()
        let h = wsHash(peer)
        let fresh = Identity()
        var record = wsDeliveryRecord(of: peer)
        record.peer?.learnedAt = wsT0 - 46 * day
        await destinations.save([record, wsDeliveryRecord(of: fresh)])
        let store = await wsNode(destinations)

        await store.send(.endpoint(.transport(.addToWorkingSet([h, wsHash(fresh)]))))
        await store.receive(\.delegate.destinationsLoaded)
        #expect(store.state.router.knownPaths.contains(h))     // the rest of the record was applied
        #expect(store.state.learnedPeers[wsHash(fresh)] != nil) // and a peer row in date was
        #expect(store.state.learnedPeers[h] == nil)
    }

    @Test func nodeLoadAPeerHeardDuringTheLoadIsNotOverwritten() async {
        let (destinations, release) = wsGatedStore()
        let peer = Identity()
        let h = wsHash(peer)
        let other = Identity()       // loaded with it and not heard live: its stored peer row is applied
        await destinations.save([wsDeliveryRecord(of: peer, stampCost: 8, at: wsT0 - 60),
                                 wsDeliveryRecord(of: other, stampCost: 8, at: wsT0 - 60)])
        let store = await wsNode(destinations)

        await store.send(.endpoint(.transport(.addToWorkingSet([h, wsHash(other)]))))
        await store.send(.endpoint(.transport(.received(wsIface, wsDeliveryAnnounce(of: peer, stampCost: 4,
                                                                                   emitted: 1_700_000_000)))))
        await store.receive({ action in
            if case .endpoint(.delegate(.pathLearned)) = action { return true }
            return false
        }, timeout: .seconds(5))
        #expect(store.state.learnedPeers[h]?.stampCost == 4)
        await release()
        await store.receive(\.delegate.destinationsLoaded, timeout: .seconds(5))
        #expect(store.state.learnedPeers[wsHash(other)]?.stampCost == 8)
        #expect(store.state.learnedPeers[h]?.stampCost == 4)
    }

    @Test func nodeLoadAChunkReleasesAParkedSend() async {
        // Normal mode, empty store: a send to x parks waiting for x's cost, and its path request
        // loads x (nothing found). Then the store learns x and the full tables load.
        let destinations = DestinationStore.inMemory()
        let store = await wsNode(destinations, stamps: .instantDelivery)     // the release is the subject
        let x = Identity()
        let xHash = wsHash(x)
        let m = LXMessage.create(source: store.state.identity, destinationHash: xHash,
                                 timestamp: wsT0.timeIntervalSince1970, title: Data(), content: Data("hi".utf8))
        await store.send(.sendMessage(message: m, fallbackToPropagation: false))
        await store.receive(\.delegate.destinationsLoaded, timeout: .seconds(5))
        #expect(store.state.waitingForPeerCost[xHash] != nil)

        await destinations.save([wsDeliveryRecord(of: x)])
        await store.send(.endpoint(.transport(.setTableMode(.full))))
        await store.receive(\.router.learnedPath, timeout: .seconds(5))
        #expect(store.state.waitingForPeerCost[xHash] == nil)
    }

    @Test func nodeLoadAChunkRecordOutsideTheSetIsAppliedButNotReported() async {
        let destinations = DestinationStore.inMemory()
        let stranger = Identity()
        let strangerHash = wsHash(stranger)
        await destinations.save([wsDeliveryRecord(of: stranger)])
        let loads = LockIsolated<[Set<Data>]>([])
        let store = await wsNode(destinations, recordingLoadsIn: loads)

        await store.send(.endpoint(.transport(.setTableMode(.full))))
        await store.receive(\.endpoint.transport.fullTableLoadFinished, timeout: .seconds(5))
        #expect(store.state.learnedPeers[strangerHash] != nil)
        #expect(!loads.value.contains { $0.contains(strangerHash) })
    }

    @Test func nodeLoadSwitchingToNormalModeKeepsOnlyTheSet() async {
        let destinations = DestinationStore.inMemory()
        let member = Identity(), stranger = Identity()
        let m = wsHash(member)
        await destinations.save([wsDeliveryRecord(of: member), wsDeliveryRecord(of: stranger)])
        let store = await wsNode(destinations)
        await store.send(.endpoint(.transport(.setTableMode(.full))))
        await store.receive(\.endpoint.transport.fullTableLoadFinished, timeout: .seconds(5))
        #expect(store.state.learnedPeers.count == 2)
        #expect(store.state.router.knownPaths.count == 2)
        #expect(store.state.router.knownIdentities.count == 2)

        await store.send(.endpoint(.transport(.addToWorkingSet([m]))))
        await store.send(.endpoint(.transport(.setTableMode(.workingSet))))
        #expect(Set(store.state.learnedPeers.keys) == [m])
        #expect(store.state.router.knownPaths.flatSet == [m])
        #expect(Set(store.state.router.knownIdentities.keys) == [m])
    }

    @Test func nodeLoadRemovingAPeerDropsItFromEveryTable() async {
        let destinations = DestinationStore.inMemory()
        let peer = Identity()
        let h = wsHash(peer)
        await destinations.save([wsDeliveryRecord(of: peer)])
        let store = await wsNode(destinations)
        await store.send(.endpoint(.transport(.addToWorkingSet([h]))))
        await store.receive(\.delegate.destinationsLoaded)
        #expect(store.state.learnedPeers[h] != nil)

        await store.send(.endpoint(.transport(.removeFromWorkingSet(h))))
        #expect(store.state.learnedPeers[h] == nil)
        #expect(!store.state.router.knownPaths.contains(h))
        #expect(store.state.router.knownIdentities[h] == nil)
    }

    @Test func nodeLoadOpeningALinkAddsTheDestinationToTheSet() async {
        let store = await wsNode(DestinationStore.inMemory())
        let h = wsHash(Identity())

        await store.send(.endpoint(.openLink(destinationHash: h)))
        // Normal mode: the load gate (Task 6) holds the open and joins the destination through
        // Transport's own `.addToWorkingSet`, run in the same reduce, which loads it.
        #expect(store.state.endpoint.transport.workingSet.contains(h))
        await store.receive(\.delegate.destinationsLoaded, timeout: .seconds(5))
        #expect(store.state.endpoint.transport.workingSet.contains(h))
    }
}
