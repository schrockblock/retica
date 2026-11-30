import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCAInterfaces
@testable import ReTiCATransport

// The size edges for a phone that is asleep: the hub pushes the packets it would have written to
// the phone (only DATA ever carries a message), batched as rns-push batches them
// (`PushHubModel`, MODELLED). The matrix is in MessageSizeBoundaryTests.swift.
//
// Comprehensive (docs/comprehensive-tests.md): the size family for an asleep recipient; no fixed
// regression has its one scenario here.

@Suite(.comprehensive, .tags(.comprehensive), .worldExclusive(minutes: 20)) @MainActor struct MessageSizeBoundaryPushTests {

    /// 399 B goes as one packet, so it is pushed and shown from the push; 400 B needs a link, so
    /// nothing that carries it is pushed and it reaches the phone from the node.
    @Test(arguments: PushEdge.all)
    func eachSideOfThePushEdgeIsShownOnce(_ edge: PushEdge) async {
        let world = MessagingWorld()
        let net = await world.sizeProduction(recipientStampCost: edge.stamped ? 1 : nil)
        let (alice, bob) = (net.alice, net.bob)

        world.unplug(bob.port)
        let content = alice.content(packing: edge.packed, .compressible, to: bob)
        let text = String(decoding: content, as: UTF8.self)
        let sent = await alice.send(content: content, to: bob, fallbackToPropagation: true)
        if edge.pushed {
            // A stamped send is stamped off the main actor first.
            await world.advance(upTo: 5, until: { !world.pushedPackets(for: bob).isEmpty })
        } else {
            await world.advance(upTo: 600, until: { !alice.outcomes(of: sent).isEmpty })
            #expect(alice.outcomes(of: sent) == [.acceptedByPropagationNode(sent)])
        }
        let pushed = world.pushedPackets(for: bob)
        #expect(pushed.count == (edge.pushed ? 1 : 0), "DATA packets the hub would push")
        #expect(PushHubModel.batches(pushed).count == (edge.pushed ? 1 : 0), "pushes")

        let woken = await world.wake(bob, restoring: bob.saved())
        await woken.drainPushInbox(pushed)
        #expect(woken.inbox == (edge.pushed
            ? [Received(content: text, from: alice.address, validated: true, method: .opportunistic)] : []))

        if edge.pushed {
            await world.connect(woken)
            await world.advance(upTo: 120, until: { alice.outcomes(of: sent).contains(.confirmed(sent)) })
            #expect(alice.outcomes(of: sent).contains(.confirmed(sent)), "the retry over the socket is proved")
            #expect(!alice.outcomes(of: sent).contains(.failed(sent)))
        } else {
            await woken.usePropagationNode(net.node)
            world.unplug(alice.port)
            await world.connect(woken)
            await woken.sync()
            await world.advance(upTo: 300, until: { !woken.inbox.isEmpty })
            #expect(woken.inbox == [Received(content: text, from: alice.address, validated: true, method: .propagated)])
        }
        let outcomes = alice.outcomes(of: sent)

        await world.advance(seconds: 90, step: 5)
        #expect(woken.inbox.count == 1, "shown once")
        #expect(alice.outcomes(of: sent) == outcomes, "nothing more was reported")
        await world.shutDown()
    }

    /// Several messages sent together to a sleeping phone: the hub batches their packets into as
    /// many pushes as its limits need, and every message is shown once.
    @Test(arguments: PushBurst.all)
    func aBurstToASleepingPhoneIsShownOnceEach(_ burst: PushBurst) async {
        let world = MessagingWorld()
        let net = await world.production(ratchets: true)
        let (alice, bob) = (net.alice, net.bob)

        world.unplug(bob.port)
        var sent: [Data] = []
        var texts: [String] = []
        for i in 0..<burst.messages {
            let content = alice.content(packing: burst.packed, .compressible, to: bob, fill: UInt8(ascii: "A") + UInt8(i))
            texts.append(String(decoding: content, as: UTF8.self))
            sent.append(await alice.send(content: content, to: bob))
        }
        let pushed = world.pushedPackets(for: bob)
        #expect(pushed.count == burst.messages, "one DATA packet per message, no retry yet")
        #expect(pushed.allSatisfy { $0.count == burst.packetBytes }, "\(pushed.map(\.count))")
        let pushes = PushHubModel.batches(pushed)
        #expect(pushes.map(\.count) == burst.pushes, "packets per push")

        let woken = await world.wake(bob, restoring: bob.saved())
        for push in pushes { await woken.drainPushInbox(push) }
        #expect(woken.inbox.count == burst.messages)
        #expect(Set(woken.inbox.map(\.content)) == Set(texts))

        await world.connect(woken)
        await world.advance(upTo: 120, until: { sent.allSatisfy { !alice.outcomes(of: $0).isEmpty } })
        #expect(sent.allSatisfy { alice.outcomes(of: $0) == [.confirmed($0)] }, "every retry is proved")

        await world.advance(seconds: 90, step: 5)
        #expect(woken.inbox.count == burst.messages, "each shown once")
        #expect(Set(woken.inbox.map(\.content)) == Set(texts))
        await world.shutDown()
    }
}

struct PushEdge: Sendable, CustomTestStringConvertible {
    let packed: Int
    let pushed: Bool
    /// The phone demands a delivery stamp (cost 1): the edge moves down 34 B.
    var stamped = false
    var testDescription: String { "\(packed)\(stamped ? "+34" : "")" }
    var row: String {
        "| push | \(packed)\(stamped ? " + stamp" : "") | compressible | asleep | "
            + (pushed ? "pushed (1 DATA, 1 push), shown from the push" : "not pushed; from the node") + " |"
    }

    static let all: [PushEdge] = [
        .init(packed: 399, pushed: true), .init(packed: 400, pushed: false),
        .init(packed: 365, pushed: true, stamped: true), .init(packed: 366, pushed: false, stamped: true),
    ]
}

struct PushBurst: Sendable, CustomTestStringConvertible {
    let packed: Int
    let messages: Int
    /// Each message's packet as the hub writes it to the phone (header 1, last hop).
    let packetBytes: Int
    let pushes: [Int]
    var testDescription: String { "\(messages) × \(packed)" }
    var row: String {
        "| push batch | \(messages) × \(packed) (\(packetBytes) B packets) | compressible | asleep | "
            + "pushes \(pushes.map(String.init).joined(separator: " + ")) |"
    }

    /// A full packet base64s to 644 characters: 5 fit MAX_B64 3500 (3,220), 6 do not (3,864). A
    /// small packet (211 B, 284 characters) hits MAX_PACKETS 8 first.
    static let all: [PushBurst] = [
        .init(packed: 399, messages: 5, packetBytes: 483, pushes: [5]),
        .init(packed: 399, messages: 6, packetBytes: 483, pushes: [5, 1]),
        .init(packed: 120, messages: 8, packetBytes: 211, pushes: [8]),
        .init(packed: 120, messages: 9, packetBytes: 211, pushes: [8, 1]),
    ]
}
