import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCAInterfaces
@testable import ReTiCATransport

// IS-31: a mailbox of more than 1 MiB, collected from a propagation node, arrives.
//
// A node answers a `/get` with every wanted message that fits the client's stated limit, in ONE
// response (LXMF 1.3.0 LXMRouter.py:1743-1768). Reference RNS sends a response over the link MDU as a
// Resource (RNS 1.6.0 Link.py:933-939) and splits any Resource whose data is over
// MAX_EFFICIENT_SIZE = 1,048,575 B into segments (Resource.py:117, :278-312), carrying the request id
// and the response flag into each (:787-797). ReTiCA's receiver dispatched a response Resource before
// its split accumulator, so each segment, a fragment of the msgpack array, failed to decode and was
// dropped: nothing arrived, and the next sync asked for the same messages again.
//
// The world's node is ReTiCA's `LXMFServiceNode`, whose sender now splits a response as reference
// does, so it produces the shape a reference node does. The cells: bob, at the app's delivery limit
// (65,536 KB), collects what alice left with the node while he was off. The response's data size `d`
// sits on each side of the split, exactly: 1,048,575 (one Resource) and 1,048,576 (two segments, the
// second of one byte); and a bundle of two 800 KB messages (two segments). The response is
// `[request_id, [message, ...]]`: 20 B of array and id, then each message with its stamp stripped
// (stored − 32 = 112 + 16·⌊(packed − 16)/16⌋ B) behind a 2, 3 or 5 B bin header, so the exact edges
// are reached with one large message and three small ones (see `SplitEdge.all`).
//
// The cost guard: one link from bob to the node, one advertisement per segment, and no part sent
// twice (the parts written equal the parts the advertisements declare).

//
// The whole suite is comprehensive (docs/comprehensive-tests.md): each cell costs about 225 s, over
// the main run's budget. The main-run guard for IS-31 is the unit
// `LinkSessionSplitRequestResponseTests`, which fails with the receiver's reassembly or the sender's
// split undone.

@Suite(.comprehensive, .tags(.comprehensive), .worldExclusive(minutes: 30)) @MainActor
struct SplitResponseScenarioTests {

    @Test(arguments: SplitEdge.all)
    func aMailboxAroundTheSplitArrivesOnceAndWhole(_ edge: SplitEdge) async {
        let world = MessagingWorld()
        let net = await world.sizeProduction(recipientStampCost: nil, recipientDeliveryLimitKB: edge.clientLimitKB,
                                             nodeIgnoresClientLimit: edge.nodeIgnoresClientLimit)
        let (alice, bob, node) = (net.alice, net.bob, net.node)

        world.unplug(bob.port)
        var contents: [Data] = []
        for (n, packed) in edge.messages.enumerated() {
            let content = alice.content(packing: packed, .compressible, to: bob, fill: UInt8(ascii: "a") + UInt8(n))
            let sent = await alice.sendViaPropagation(content: content, to: bob)
            let left = await world.advance(upTo: 900, until: { !alice.outcomes(of: sent).isEmpty })
            #expect(left && alice.outcomes(of: sent) == [.acceptedByPropagationNode(sent)], "message \(n) left with the node")
            contents.append(content)
        }
        #expect(node.storedCount == edge.messages.count)

        world.plug(bob.port)
        let keys = LinkKeys()
        let start = world.elapsed
        let reports = bob.syncReports.count
        await bob.sync()
        let synced = await world.advance(upTo: 1200, until: {
            keys.harvest([bob])
            return bob.inbox.count == edge.messages.count
                || bob.syncReports.dropFirst(reports).contains { !$0.state.isInProgress && $0.state != .idle }
        })
        keys.harvest([bob])
        let expected = contents.map {
            Received(content: String(decoding: $0, as: UTF8.self), from: alice.address, validated: true, method: .propagated)
        }
        #expect(synced, "the sync ended")
        #expect(bob.inbox.count == expected.count, "every waiting message arrives: \(bob.inbox.count) of \(expected.count)")
        #expect(Set(bob.inbox.map(\.content)) == Set(expected.map(\.content)), "the waiting messages, whole")

        // What the node answered: one response, `d` as derived, in reference's segments.
        let answer = world.wire(from: node.port, to: node.address, since: start, keys: keys)
        let response = answer.advertisements.filter(\.isResponse)
        #expect(response.count == edge.segments, "\(edge.segments) segment(s): \(response.map(\.segmentIndex))")
        #expect(response.allSatisfy { $0.dataSize == UInt64(edge.dataSize) },
                "d = \(edge.dataSize): \(response.map(\.dataSize))")
        #expect(response.allSatisfy { $0.totalSegments == UInt64(edge.segments) }, "l = \(edge.segments)")
        #expect(response.map(\.segmentIndex) == (1...edge.segments).map { UInt64($0) }, "in order, once each")
        #expect(response.allSatisfy { $0.isSplit == (edge.segments > 1) })
        let declared = answer.advertisements.reduce(0) { $0 + Int($1.numberOfParts) }
        #expect(answer.parts == declared, "no part sent twice: \(answer.parts) of \(declared)")
        let toNode = world.wire(from: bob.port, to: node.address, since: start, keys: keys)
        #expect(toNode.linkRequests == 1, "one link to the node: \(toNode)")

        // Never shown twice, and the node was told: a second sync brings nothing.
        await world.advance(seconds: 60, step: 5)
        await bob.sync()
        await world.advance(seconds: 120, step: 5)
        #expect(bob.inbox.count == expected.count, "never shown twice")
        await world.shutDown()
    }
}

/// One mailbox: the packed sizes left with the node, the response's data size and its segments.
struct SplitEdge: Sendable, CustomTestStringConvertible {
    let name: String
    let messages: [Int]
    let dataSize: Int
    let segments: Int
    /// bob's delivery limit, the one his `/get` states.
    var clientLimitKB: UInt64 = 65_536
    /// The node serves as if no limit were stated (`MessagingWorld.propagationHost(ignoresClientLimit:)`).
    var nodeIgnoresClientLimit = false

    var testDescription: String {
        "\(name): d \(dataSize), \(segments) segment(s)"
            + (nodeIgnoresClientLimit ? ", node ignores bob's \(clientLimitKB) KB" : "")
    }

    /// A message's bytes in the response: stored − 32 (the stamp stripped, LXMRouter.py:1767),
    /// stored = 144 + 16·⌊(packed − 16)/16⌋, behind its msgpack bin header.
    static func entry(_ packed: Int) -> Int {
        let blob = 112 + 16 * ((packed - 16) / 16)
        return blob + (blob <= 0xFF ? 2 : blob <= 0xFFFF ? 3 : 5)
    }

    /// `[bin(16) request_id, [entries]]`: 1 + 18 + 1 B (fixarrays, up to 15 messages) + the entries.
    static func dataSize(_ messages: [Int]) -> Int { 20 + messages.reduce(0) { $0 + entry($1) } }

    init(_ name: String, _ messages: [Int], segments: Int, clientLimitKB: UInt64 = 65_536,
         nodeIgnoresClientLimit: Bool = false) {
        self.clientLimitKB = clientLimitKB
        self.nodeIgnoresClientLimit = nodeIgnoresClientLimit
        self.name = name
        self.messages = messages
        self.dataSize = SplitEdge.dataSize(messages)
        self.segments = segments
    }

    static let all: [SplitEdge] = [
        // 20 + (5 + 112 + 16·65,485) + 3·(2 + 224) = 1,048,575 = MAX_EFFICIENT_SIZE: one Resource.
        .init("at the split", [1_047_776, 130, 130, 130], segments: 1),
        // 20 + (5 + 112 + 16·65,482) + 2·(2 + 224) + (3 + 272) = 1,048,576: two segments.
        .init("one over the split", [1_047_728, 130, 130, 176], segments: 2),
        // Two 800 KB messages: 20 + 2·(5 + 112 + 16·49,999) = 1,600,222 B, two segments.
        .init("2 × 800 KB", [800_000, 800_000], segments: 2),
        // Ruling S40: a node that ignores the client's stated limit (bob's 1000 KB) answers with both
        // 750 KB messages, 20 + 2·(5 + 112 + 16·46,874) = 1,500,222 B, two segments. Reference's
        // client sets no `max_response_size` (LXMRouter.py:591, :1808-1813, :1850-1856) and takes it;
        // so must ReTiCA. With the /get bounded by bob's limit it was refused and nothing arrived.
        .init("over the client's limit, from a node that ignores it", [750_000, 750_000], segments: 2,
              clientLimitKB: 1000, nodeIgnoresClientLimit: true),
    ]
}
