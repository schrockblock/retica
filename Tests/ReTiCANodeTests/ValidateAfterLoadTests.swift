import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCATransport

// Stage 3 (working set), Task 6: validate after the load. In normal mode an inbound message from a
// sender whose rows have not loaded waits for them, so a stored contact's identity is known when the
// router checks the signature: the message arrives validated, and a forgery is still rejected.

private let ticket = Data(repeating: 0x7A, count: LXMessage.ticketLength)

/// A message from `sender` to `ownHash`, carrying a ticket for us when `withTicket`.
private func inbound(from sender: Identity, to ownHash: Data, _ text: String = "hello",
                     withTicket: Bool = false) -> LXMessage {
    let fields: [MsgPackValue.IntPair] = withTicket
        ? [.init(LXMessage.fieldTicket, .array([.double(wsT0.timeIntervalSince1970 + 1000), .bin(ticket)]))]
        : []
    return LXMessage.create(source: sender, destinationHash: ownHash, timestamp: wsT0.timeIntervalSince1970,
                            title: Data(), content: Data(text.utf8), fields: fields)
}

@MainActor
private func receive(_ store: TestStoreOf<LXMFNode>, _ message: LXMessage, ownHash: Data) async {
    await store.send(.router(.received(method: .opportunistic, destinationHash: ownHash,
                                       data: message.opportunisticPayload)))
}

/// Waits for the node to deliver `message` to the host and returns whether it was validated.
@MainActor
private func delivered(_ store: TestStoreOf<LXMFNode>, _ message: LXMessage) async -> Bool? {
    let validated = LockIsolated<Bool?>(nil)
    await store.receive({ action in
        guard case let .delegate(.messageReceived(m, v, _)) = action, m.hash == message.hash else { return false }
        validated.setValue(v)
        return true
    }, timeout: .seconds(5))
    return validated.value
}

@MainActor
private func ownHash(_ store: TestStoreOf<LXMFNode>) -> Data {
    LXMessage.deliveryHash(identityHash: store.state.identity.hash)
}

@Suite @MainActor struct ValidateAfterLoadTests {

    @Test func validateAfterLoadAFirstMessageFromAStoredSenderArrivesValidated() async {
        let destinations = DestinationStore.inMemory()
        let sender = Identity()
        await destinations.save([wsDeliveryRecord(of: sender)])
        let store = await wsNode(destinations)
        let message = inbound(from: sender, to: ownHash(store), withTicket: true)

        await receive(store, message, ownHash: ownHash(store))   // sender only in the store
        #expect(await delivered(store, message) == true)
        #expect(store.state.outboundTickets[wsHash(sender)]?.ticket == ticket)
    }

    @Test func validateAfterLoadASenderWithOnlyAKnownRowStillValidates() async {
        let destinations = DestinationStore.inMemory()
        let sender = Identity()
        var record = wsDeliveryRecord(of: sender, path: false)
        record.peer = nil
        await destinations.save([record])
        let store = await wsNode(destinations)
        let message = inbound(from: sender, to: ownHash(store))

        await receive(store, message, ownHash: ownHash(store))
        #expect(await delivered(store, message) == true)
    }

    @Test func validateAfterLoadASenderTheStoreDoesNotKnowArrivesUnvalidatedAsToday() async {
        let store = await wsNode(DestinationStore.inMemory())
        let message = inbound(from: Identity(), to: ownHash(store))

        await receive(store, message, ownHash: ownHash(store))
        #expect(await delivered(store, message) == false)
        #expect(store.state.heldForLoad.isEmpty)
    }

    @Test func validateAfterLoadTwoMessagesFromOneSenderKeepTheirOrder() async {
        let (destinations, release) = wsGatedStore()
        let sender = Identity()
        await destinations.save([wsDeliveryRecord(of: sender)])
        let actions = WSActionLog()
        let store = await wsNode(destinations, recordingActionsIn: actions)
        let first = inbound(from: sender, to: ownHash(store), "first")
        let second = inbound(from: sender, to: ownHash(store), "second")

        await receive(store, first, ownHash: ownHash(store))
        await receive(store, second, ownHash: ownHash(store))
        #expect(store.state.heldForLoad[wsHash(sender)]?.count == 2)
        await release()
        #expect(await delivered(store, second) == true)
        let order = actions.value.compactMap { action -> Data? in
            guard case let .delegate(.messageReceived(m, true, _)) = action else { return nil }
            return m.hash
        }
        #expect(order == [first.hash, second.hash])
    }

    @Test func validateAfterLoadADuplicateHeldBehindTheFirstCopyIsStillCaught() async {
        let (destinations, release) = wsGatedStore()
        let sender = Identity()
        await destinations.save([wsDeliveryRecord(of: sender)])
        let actions = WSActionLog()
        let store = await wsNode(destinations, recordingActionsIn: actions)
        let message = inbound(from: sender, to: ownHash(store))

        await receive(store, message, ownHash: ownHash(store))
        await receive(store, message, ownHash: ownHash(store))
        #expect(store.state.heldForLoad[wsHash(sender)]?.count == 2)
        await release()
        await store.receive({ action in
            if case .router(.delegate(.duplicateDropped(message.hash))) = action { return true }
            return false
        }, timeout: .seconds(5))
        let received = actions.value.filter { action in
            if case .delegate(.messageReceived) = action { return true }
            return false
        }
        #expect(received.count == 1)
    }

    @Test func validateAfterLoadAForgedMessageFromAStoredSenderIsRejected() async {
        let destinations = DestinationStore.inMemory()
        let sender = Identity()
        await destinations.save([wsDeliveryRecord(of: sender)])
        let actions = WSActionLog()
        let store = await wsNode(destinations, recordingActionsIn: actions)
        let message = inbound(from: sender, to: ownHash(store))
        // The signature replaced by other bytes: it still claims the sender and keeps the message hash.
        var forged = message.packed
        let start = 2 * LXMessage.destinationLength
        forged.replaceSubrange(start..<(start + LXMessage.signatureLength),
                               with: Data(repeating: 0x5A, count: LXMessage.signatureLength))

        await store.send(.router(.received(method: .direct, destinationHash: ownHash(store), data: forged)))
        await store.receive({ action in
            guard case let .router(.delegate(.messageRejected(hash, reason))) = action else { return false }
            return hash == message.hash && reason == .badSignature
        }, timeout: .seconds(5))
        #expect(!actions.value.contains { action in
            if case .delegate(.messageReceived) = action { return true }
            return false
        })
    }
}
