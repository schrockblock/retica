import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCAInterfaces
@testable import ReTiCATransport

// The harness's count of IS-26 Resources (review N-2, fix round 2 of Task 11c).
//
// `Messenger.resourcesFailedUnanswered` grants IS-26's 247 s allowance in the transition matrix
// (`TransitionKnownIssues.halfOpenHappened`). It must count an outbound Resource only when it failed,
// or vanished with its link, while still ADVERTISED with every advertisement spent: the receiver
// never asked for a part (Resource.py:132, :590-600). The matrix exercises only that positive side
// (mutation MJ). These rows feed `Journal.sampleSenderTransfers` synthetic link states, sampled the
// way the world samples them (after every action), and pin the negative side: a mid-transfer failure,
// a lost proof, a part request after advertising, an advertisement with retries left and a receiver's
// transfer all leave it at zero. The positive rows sample twice after the end, so "counted once" is
// part of what they assert.

struct MessengerJournalTests {
    private static let linkID = UUID()
    private static let transferID = UUID()
    private static let interface = InterfaceID("tcp:test")

    /// One outbound transfer of a small Resource, as `ResourceTransfer` builds it.
    private static func sending() -> ResourceTransfer.State {
        ResourceTransfer.State(
            sending: Data(repeating: 0x41, count: 600), linkID: Data(repeating: 0x02, count: 16),
            sessionKey: Data(repeating: 0x03, count: 64), interfaceID: interface, prefix: Data(),
            randomHash: Data(repeating: 0x04, count: 4), sdu: ResourceTransfer.Const.defaultSDU, id: transferID)
    }

    private static func receiving() -> ResourceTransfer.State {
        ResourceTransfer.State(receivingOn: Data(repeating: 0x02, count: 16), sessionKey: Data(repeating: 0x03, count: 64),
                               interfaceID: interface, id: transferID)
    }

    /// A sample: the transfer in `status` with `advLeft` advertisements left.
    enum Sample: Sendable {
        case sender(ResourceTransfer.Status, advLeft: Int)
        case receiver(ResourceTransfer.Status, advLeft: Int)
        /// The transfer (and its link) is gone.
        case gone
    }

    private static func links(_ sample: Sample) -> IdentifiedArrayOf<LinkSession.State> {
        var transfer: ResourceTransfer.State
        switch sample {
        case .gone: return []
        case let .sender(status, advLeft):
            transfer = sending()
            transfer.status = status
            transfer.advRetriesLeft = advLeft
        case let .receiver(status, advLeft):
            transfer = receiving()
            transfer.status = status
            transfer.advRetriesLeft = advLeft
        }
        var link = LinkSession.State(id: linkID, initiatorTo: Identity(), destinationHash: Data(repeating: 0x01, count: 16),
                                     interfaceID: interface)
        link.transfers = [transfer]
        return [link]
    }

    struct Row: Sendable, CustomTestStringConvertible {
        let name: String
        let samples: [Sample]
        let counted: Int
        var testDescription: String { name }
    }

    /// No advertisement left (the first and all `maxAdvRetries` resends sent), and all of them left.
    static let spent = 0
    static let full = ResourceTransfer.Const.maxAdvRetries

    static let rows: [Row] = [
        // Positive: the five advertisements spent, no part asked for. Sampled twice after the end.
        Row(name: "advertised and spent, then vanished: 1",
            samples: [.sender(.advertised, advLeft: full), .sender(.advertised, advLeft: spent), .gone, .gone],
            counted: 1),
        Row(name: "advertised and spent, then failed: 1",
            samples: [.sender(.advertised, advLeft: spent), .sender(.failed, advLeft: spent),
                      .sender(.failed, advLeft: spent), .gone],
            counted: 1),
        // Negative: a part was asked for after the advertisements, or they were not all spent.
        Row(name: "a part request after advertising, then a mid-transfer failure: 0",
            samples: [.sender(.advertised, advLeft: spent), .sender(.transferring, advLeft: spent),
                      .sender(.failed, advLeft: spent), .gone],
            counted: 0),
        Row(name: "every part sent, the proof lost: 0",
            samples: [.sender(.advertised, advLeft: spent), .sender(.transferring, advLeft: spent),
                      .sender(.awaitingProof, advLeft: spent), .sender(.failed, advLeft: spent), .gone],
            counted: 0),
        Row(name: "a part request after advertising, then the link vanished: 0",
            samples: [.sender(.advertised, advLeft: spent), .sender(.transferring, advLeft: spent), .gone, .gone],
            counted: 0),
        Row(name: "advertised with advertisements left, then vanished: 0",
            samples: [.sender(.advertised, advLeft: full), .sender(.advertised, advLeft: 1), .gone, .gone],
            counted: 0),
        Row(name: "a receiver's transfer, advertised with none left, then failed: 0",
            samples: [.receiver(.advertised, advLeft: spent), .receiver(.failed, advLeft: spent), .gone],
            counted: 0),
    ]

    @Test(arguments: rows)
    func resourcesFailedUnansweredCountsOnlyASpentAdvertisement(_ row: Row) {
        let journal = Messenger.Journal()
        for sample in row.samples { journal.sampleSenderTransfers(Self.links(sample)) }
        #expect(journal.advertisementsExhausted.value == row.counted,
                "\(row.name): counted \(journal.advertisementsExhausted.value)")
    }
}
