import Testing
import Foundation
import CryptoKit
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCATransport

// Stage 3 (working set), Task 6: decide after the load. In normal mode a send, link or path request
// to a destination whose rows have not loaded waits in `heldForLoad` until the load lands, and then
// runs with the loaded ratchet, stamp cost and path.

private let pnHash = Data(repeating: 0xBC, count: 16)

/// A stored record for a propagation node at `pnHash` that advertises a propagation stamp cost of 2.
private func wsPropagationNodeRecord() -> DestinationStore.Record {
    let node = Identity()
    let appData = PNAnnounce(timebase: 0, nodeState: true, perTransferLimit: 0, perSyncLimit: 0,
                             targetStampCost: 2, stampCostFlexibility: 0, peeringCost: 0).packed
    return DestinationStore.Record(
        hash: pnHash,
        known: KnownDestination(identity: node, appData: appData, lastHeard: wsT0),
        learned: LearnedDestination(identity: node, appData: appData, interfaceID: wsIface, hops: 1,
                                    nextHop: pnHash, announceEmitted: UInt64(wsT0.timeIntervalSince1970),
                                    learnedAt: wsT0),
        peer: nil)
}

@MainActor
private func send(_ store: TestStoreOf<LXMFNode>, to hash: Data, _ text: String) async {
    await store.send(.send(destinationHash: hash, title: Data(), content: Data(text.utf8), method: .opportunistic))
}

@Suite @MainActor struct LoadGateTests {

    @Test func loadGateASendToAStoredContactGoesOutWithoutAPathRequest() async throws {
        let (destinations, release) = wsGatedStore()
        let x = Identity()
        let xHash = wsHash(x)
        let ratchet = Curve25519.KeyAgreement.PrivateKey()
        await destinations.save([wsDeliveryRecord(of: x, stampCost: 8, ratchet: ratchet.publicKey.rawRepresentation)])
        let actions = WSActionLog()
        // The stamp on the wire is checked at the stored cost: the live search.
        let store = await wsNode(destinations, recordingActionsIn: actions, stamps: .liveValue)

        await send(store, to: xHash, "hello")
        #expect(store.state.heldForLoad[xHash]?.count == 1)
        await release()
        await store.receive(\.delegate.destinationsLoaded, timeout: .seconds(5))
        #expect(store.state.heldForLoad.isEmpty)
        #expect(store.state.endpoint.transport.pathRequests[xHash] == nil)
        #expect(store.state.waitingForPeerCost[xHash] == nil)

        // The packet sent on the interface carries a stamp of value >= 8 and opens with x's ratchet key.
        let arrived = await wsEventually(store, 30) {
            wsTransmitted(actions).contains { $0.packetType == .data && $0.destinationHash == xHash }
        }
        #expect(arrived)
        let packet = try #require(wsTransmitted(actions).first { $0.packetType == .data && $0.destinationHash == xHash })
        let plain = try #require(x.decrypt(packet.payload, ratchets: [ratchet.rawRepresentation], enforceRatchets: true))
        let message = try #require(LXMessage.fromOpportunistic(destinationHash: xHash, payload: plain))
        #expect(message.content == Data("hello".utf8))
        let stamp = try #require(message.stamp)
        #expect(LXStamper.stampValid(stamp: stamp, targetCost: 8,
                                     workblock: LXStamper.stampWorkblock(material: message.hash)))
        #expect(store.state.endpoint.transport.pathRequests[xHash] == nil)
    }

    @Test func loadGateTwoSendsToOneDestinationKeepTheirOrder() async {
        let (destinations, release) = wsGatedStore()
        let x = Identity()
        let xHash = wsHash(x)
        await destinations.save([wsDeliveryRecord(of: x, stampCost: 8)])
        let store = await wsNode(destinations, stamps: wsHangingStamps)

        await send(store, to: xHash, "one")
        await send(store, to: xHash, "two")
        #expect(store.state.heldForLoad[xHash]?.count == 2)
        await release()
        await store.receive(\.delegate.destinationsLoaded, timeout: .seconds(5))
        #expect(store.state.runningStampJob?.message.content == Data("one".utf8))
        #expect(store.state.stampQueue.map(\.message.content) == [Data("two".utf8)])
    }

    @Test func loadGateASendToADestinationTheStoreDoesNotKnowProceedsAsToday() async {
        let (destinations, release) = wsGatedStore()
        let xHash = wsHash(Identity())
        let store = await wsNode(destinations)

        await send(store, to: xHash, "hello")
        #expect(store.state.heldForLoad[xHash]?.count == 1)
        await release()
        await store.receive(\.delegate.destinationsLoaded, timeout: .seconds(5))
        #expect(store.state.heldForLoad.isEmpty)
        #expect(store.state.waitingForPeerCost[xHash]?.count == 1)
        #expect(await wsEventually(store) { store.state.endpoint.transport.pathRequests[xHash] != nil })
    }

    @Test func loadGateAHeldPathRequestIsDroppedWhenTheLoadBringsAPath() async {
        let (destinations, release) = wsGatedStore()
        let x = Identity()
        let xHash = wsHash(x)
        await destinations.save([wsDeliveryRecord(of: x)])
        let store = await wsNode(destinations)

        await store.send(.endpoint(.requestPath(destinationHash: xHash)))
        #expect(store.state.heldForLoad[xHash]?.count == 1)
        await release()
        await store.receive(\.delegate.destinationsLoaded, timeout: .seconds(5))
        await wsSettle(store)
        #expect(store.state.endpoint.transport.pathRequests[xHash] == nil)
        #expect(store.state.heldForLoad.isEmpty)
    }

    @Test func loadGateAHeldPathRequestGoesOutWhenTheStoreHasNoPath() async {
        let (destinations, release) = wsGatedStore()
        let x = Identity()
        let xHash = wsHash(x)
        await destinations.save([wsDeliveryRecord(of: x, path: false)])
        let store = await wsNode(destinations)

        await store.send(.endpoint(.requestPath(destinationHash: xHash)))
        #expect(store.state.heldForLoad[xHash]?.count == 1)
        await release()
        await store.receive(\.delegate.destinationsLoaded, timeout: .seconds(5))
        #expect(store.state.heldForLoad.isEmpty)
        #expect(await wsEventually(store) { store.state.endpoint.transport.pathRequests[xHash] != nil })
    }

    @Test func loadGateAnOpenLinkWaitsForTheLoad() async {
        let (destinations, release) = wsGatedStore()
        let x = Identity()
        let xHash = wsHash(x)
        await destinations.save([wsDeliveryRecord(of: x)])
        let actions = WSActionLog()
        let store = await wsNode(destinations, recordingActionsIn: actions)
        let linkRequests = { wsTransmitted(actions).filter { $0.packetType == .linkRequest && $0.destinationHash == xHash } }

        await store.send(.endpoint(.openLink(destinationHash: xHash)))
        #expect(store.state.heldForLoad[xHash]?.count == 1)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(linkRequests().isEmpty)
        await release()
        await store.receive(\.delegate.destinationsLoaded, timeout: .seconds(5))
        #expect(await wsEventually(store) { linkRequests().count == 1 })
        #expect(store.state.heldForLoad.isEmpty)
    }

    @Test func loadGateAViaPropagationSendToAStoredRecipientIsNotDropped() async {
        let destinations = DestinationStore.inMemory()
        let x = Identity()
        let xHash = wsHash(x)
        await destinations.save([wsDeliveryRecord(of: x), wsPropagationNodeRecord()])
        let store = await wsNode(destinations, stamps: wsHangingStamps)

        await store.send(.setPropagationNode(destinationHash: pnHash))
        #expect(await wsEventually(store) { store.state.router.outboundPropagationNode == pnHash })
        await store.send(.sendViaPropagation(destinationHash: xHash, title: Data(), content: Data("via pn".utf8)))
        #expect(await wsEventually(store) { store.state.runningStampJob?.message.destinationHash == xHash })
        #expect(store.state.heldForLoad.isEmpty)
    }

    @Test func loadGateASyncAfterAHeldPropagationNodeChangeGoesToTheNewNode() async {
        let (destinations, release) = wsGatedStore()
        await destinations.save([wsPropagationNodeRecord()])
        let store = await wsNode(destinations)

        // The app's pair on a node change: the change is held for the node's rows, so the sync,
        // sent right after it, must wait behind it rather than run against no node.
        await store.send(.setPropagationNode(destinationHash: pnHash))
        await store.send(.syncFromPropagationNode)
        #expect(store.state.heldForLoad[pnHash]?.count == 2)
        #expect(!store.state.router.pendingDownloadFromPN)
        await release()
        await store.receive(\.delegate.destinationsLoaded, timeout: .seconds(5))
        #expect(await wsEventually(store) {
            store.state.router.outboundPropagationNode == pnHash && store.state.router.pendingDownloadFromPN
        })
        #expect(store.state.router.propagationTransferState.isInProgress)
        #expect(store.state.heldForLoad.isEmpty)
    }

    @Test func loadGateAPropagatedSendWaitsForAnUnloadedPropagationNode() async {
        // A store that answers at once for every destination but the propagation node, whose load
        // waits for `gate`.
        let base = DestinationStore.inMemory()
        let gate = WSGate()
        var destinations = base
        destinations.load = { hashes in
            let records = await base.load(hashes)
            if hashes.contains(pnHash) { await gate.wait() }
            return records
        }
        let x = Identity()
        let xHash = wsHash(x)
        await base.save([wsDeliveryRecord(of: x), wsPropagationNodeRecord()])
        // The propagation stamp cost each propagated copy is packed at; the pack then hangs.
        let costs = LockIsolated<[Double]>([])
        let stamps = LXMFStampGenerator(
            deliveryStamp: { _, _ in Data(repeating: 0, count: 32) },
            propagationPack: { _, _, _, _, cost in
                costs.withValue { $0.append(cost) }
                while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(20)) }
                return nil
            })
        let store = await wsNode(destinations, stamps: stamps)

        // The recipient is loaded; the node it is sent through is not.
        await store.send(.endpoint(.transport(.addToWorkingSet([xHash]))))
        #expect(await wsEventually(store, 5) { store.state.endpoint.transport.rowsLoaded(for: xHash) })
        await store.send(.setPropagationNode(destinationHash: pnHash))
        await store.send(.sendViaPropagation(destinationHash: xHash, title: Data(), content: Data("via pn".utf8)))
        #expect(store.state.heldForLoad[pnHash]?.count == 2)
        #expect(store.state.runningStampJob == nil)
        #expect(costs.value.isEmpty)

        await gate.open()
        // Not dropped, and stamped at the new node's advertised cost (2), not the default (16).
        #expect(await wsEventually(store) { costs.value == [2] })
        #expect(store.state.router.outboundPropagationNode == pnHash)
        #expect(store.state.runningStampJob?.message.destinationHash == xHash)
        #expect(store.state.heldForLoad.isEmpty)
    }

    @Test func loadGateNothingIsHeldInFullMode() async {
        let (destinations, release) = wsGatedStore()
        let xHash = wsHash(Identity())
        let store = await wsNode(destinations, mode: .full)

        await send(store, to: xHash, "hello")
        #expect(store.state.heldForLoad.isEmpty)
        #expect(store.state.waitingForPeerCost[xHash]?.count == 1)
        await release()
    }

    @Test func loadGateALoadedDestinationIsNotHeldAgain() async {
        let (destinations, release) = wsGatedStore()
        let x = Identity()
        let xHash = wsHash(x)
        await destinations.save([wsDeliveryRecord(of: x, stampCost: 8)])
        let store = await wsNode(destinations, stamps: wsHangingStamps)

        await send(store, to: xHash, "one")
        #expect(store.state.heldForLoad[xHash]?.count == 1)
        await release()
        await store.receive(\.delegate.destinationsLoaded, timeout: .seconds(5))

        await send(store, to: xHash, "two")
        #expect(store.state.heldForLoad.isEmpty)
        #expect(store.state.stampQueue.map(\.message.content) == [Data("two".utf8)])
    }

    @Test func loadGateACancelWhileTheSendIsHeldIsReportedOnce() async {
        let (destinations, release) = wsGatedStore()
        let x = Identity()
        let xHash = wsHash(x)
        await destinations.save([wsDeliveryRecord(of: x, stampCost: 8)])
        let actions = WSActionLog()
        let store = await wsNode(destinations, recordingActionsIn: actions)
        let m = LXMessage.create(source: store.state.identity, destinationHash: xHash,
                                 timestamp: wsT0.timeIntervalSince1970, title: Data(), content: Data("hi".utf8))

        await store.send(.sendMessage(message: m, fallbackToPropagation: false))
        #expect(store.state.heldForLoad[xHash]?.count == 1)
        await store.send(.cancelOutbound(messageHash: m.hash))
        await release()
        await store.receive(\.delegate.destinationsLoaded, timeout: .seconds(5))
        await wsSettle(store, milliseconds: 500)

        let cancels = actions.value.filter { action in
            if case .delegate(.deliveryCancelled(m.hash)) = action { return true }
            return false
        }
        #expect(cancels.count == 1)
        #expect(store.state.runningStampJob == nil)
        #expect(store.state.stampQueue.isEmpty)
        #expect(!actions.value.contains { action in
            if case let .router(.send(sent, _)) = action { return sent.hash == m.hash }
            return false
        })
        #expect(store.state.heldForLoad.isEmpty)
    }

    @Test func loadGateAMessagePastTheHoldLimitIsDeliveredAtOnce() async {
        let (destinations, release) = wsGatedStore()
        let store = await wsNode(destinations)
        let ownHash = LXMessage.deliveryHash(identityHash: store.state.identity.hash)
        let messages = (0...LXMFNode.heldInboundLimit).map { i in
            LXMessage.create(source: Identity(), destinationHash: ownHash, timestamp: wsT0.timeIntervalSince1970,
                             title: Data(), content: Data("m\(i)".utf8))
        }

        for message in messages.dropLast() {
            await store.send(.router(.received(method: .opportunistic, destinationHash: ownHash,
                                               data: message.opportunisticPayload)))
        }
        #expect(store.state.heldForLoad.values.map(\.count).reduce(0, +) == 64)
        let last = messages[LXMFNode.heldInboundLimit]
        await store.send(.router(.received(method: .opportunistic, destinationHash: ownHash,
                                           data: last.opportunisticPayload)))
        await store.receive({ action in
            guard case let .delegate(.messageReceived(m, validated, _)) = action else { return false }
            return m.hash == last.hash && validated == false
        }, timeout: .seconds(5))
        #expect(store.state.heldForLoad.values.map(\.count).reduce(0, +) == 64)
        await release()
    }
}
