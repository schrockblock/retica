import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCAInterfaces
@testable import ReTiCATransport

// The size edges below RNS: how many fragments a packet takes on each paced medium. A message's
// packet grows in 16-byte steps (AES-CBC padding: 99 + 16·⌊packed/16⌋ B for an opportunistic
// packet), so message rows sit on the nearest packet each side of an edge; an announce's size is
// set byte by byte by its display name, so announce rows sit exactly on the edge. The matrix is in
// MessageSizeBoundaryTests.swift.
//
// Comprehensive (docs/comprehensive-tests.md): the size family on the paced media; no fixed
// regression has its one scenario here.

@Suite(.comprehensive, .tags(.comprehensive), .worldExclusive(minutes: 20)) @MainActor struct MessageSizeBoundaryRadioTests {

    @Test(arguments: FragmentEdge.messages)
    func aMessageGoesInTheFragmentsItsPacketNeeds(_ edge: FragmentEdge) async {
        let world = MessagingWorld()
        let (alice, bob, _) = await world.pair(onlyOn: edge.medium)
        // MeshCore's announce limiter can leave one side without the other's announce; a path
        // request is answered past it.
        for (a, b) in [(alice, bob), (bob, alice)] where !a.hasPath(to: b) {
            await a.lookUp(b)
            await world.advance(upTo: 120, until: { a.hasPath(to: b) })
        }
        let content = alice.content(packing: edge.bytes, .compressible, to: bob)
        let since = world.elapsed
        let sent = edge.direct
            ? await alice.sendDirect(content: content, to: bob)
            : await alice.send(content: content, to: bob)
        await world.advance(upTo: 300, until: { !alice.outcomes(of: sent).isEmpty })

        #expect(alice.outcomes(of: sent) == [.confirmed(sent)])
        #expect(bob.inbox == [Received(content: String(decoding: content, as: UTF8.self), from: alice.address,
                                       validated: true, method: edge.direct ? .direct : .opportunistic)])
        // The message's packet: DATA to bob's destination, or (direct) the one link packet with no
        // context, the only such packet alice puts on the air for this send.
        func messagePackets() -> [AiredPacket] {
            world.airedPackets(by: alice, on: edge.medium, since: since).filter {
                guard let packet = $0.packet, packet.packetType == .data else { return false }
                return edge.direct
                    ? packet.destinationType == .link && packet.context == .none
                    : packet.destinationHash == bob.address
            }
        }
        let aired = messagePackets()
        #expect(aired.count == 1, "one packet, no retry")
        #expect(aired.first?.raw.count == edge.packetBytes, "the packet")
        #expect(aired.first?.fragments == edge.fragments, "its fragments")

        await world.advance(seconds: 90, step: 5)
        #expect(bob.inbox.count == 1)
        #expect(messagePackets().count == 1, "nothing more was sent")
        await world.shutDown()
    }

    @Test(arguments: FragmentEdge.announces)
    func anAnnounceOfThisSizeGoesInItsFragments(_ edge: FragmentEdge) async {
        let world = MessagingWorld()
        let name = FragmentEdge.displayName(announcing: edge.packetBytes)
        let alice = world.messenger("alice", on: [edge.medium], configure: { $0.displayName = name })
        let bob = world.messenger("bob", on: [edge.medium])
        await world.bringOnline(bob, alice)
        await world.advance(upTo: 120, until: { bob.nameKnown(for: alice) != nil })

        let announces = world.airedPackets(by: alice, on: edge.medium).filter {
            $0.packet?.packetType == .announce && $0.packet?.destinationHash == alice.address
        }
        #expect(!announces.isEmpty)
        #expect(announces.allSatisfy { $0.raw.count == edge.packetBytes }, "\(announces.map(\.raw.count))")
        #expect(announces.allSatisfy { $0.fragments == edge.fragments }, "\(announces.map(\.fragments))")
        #expect(bob.nameKnown(for: alice) == name, "bob heard it whole")
        await world.shutDown()
    }
}

struct FragmentEdge: Sendable, CustomTestStringConvertible {
    let medium: Medium
    /// For a message row, its packed size; for an announce row, unused (0).
    let bytes: Int
    /// The packet put on the air.
    let packetBytes: Int
    let fragments: Int
    let isAnnounce: Bool
    /// Sent with `method: .direct`: one link packet of 83 + 16·⌊packed/16⌋ B.
    var direct = false

    var testDescription: String {
        isAnnounce ? "\(medium) announce \(packetBytes) B"
            : "\(medium) \(direct ? "direct " : "")\(bytes) → \(packetBytes) B"
    }
    var row: String {
        isAnnounce
            ? "| fragments | announce \(packetBytes) B | n/a | \(medium.testDescription) | \(fragments) fragment\(fragments == 1 ? "" : "s") |"
            : "| fragments | \(bytes) (\(packetBytes) B packet) | compressible | \(medium.testDescription)"
                + (direct ? ", direct" : "") + " | "
                + "\(direct ? "link packet" : "packet"), \(fragments) \(medium == .rnode ? "frame" : "fragment\(fragments == 1 ? "" : "s")") |"
    }

    static func message(_ medium: Medium, _ packed: Int, _ packetBytes: Int, _ fragments: Int) -> FragmentEdge {
        FragmentEdge(medium: medium, bytes: packed, packetBytes: packetBytes, fragments: fragments, isAnnounce: false)
    }
    static func direct(_ medium: Medium, _ packed: Int, _ packetBytes: Int, _ fragments: Int) -> FragmentEdge {
        FragmentEdge(medium: medium, bytes: packed, packetBytes: packetBytes, fragments: fragments, isAnnounce: false,
                     direct: true)
    }
    static func announce(_ medium: Medium, _ packetBytes: Int, _ fragments: Int) -> FragmentEdge {
        FragmentEdge(medium: medium, bytes: 0, packetBytes: packetBytes, fragments: fragments, isAnnounce: true)
    }

    static let meshtastic = Medium.meshtastic(preset: .shortTurbo)

    /// Meshtastic (landandair) splits into `len / 200 + 1` fragments, so ≤ 199 B is one and 200 B
    /// is two (MeshtasticFragmentCodec.swift:46); MeshCore into ⌈len / 148⌉; BLE into
    /// ⌈len / (MTU − 5)⌉ = ⌈len / 180⌉ at MTU 185; an RNode carries a whole packet.
    static let messages: [FragmentEdge] = [
        message(meshtastic, 111, 195, 1),
        message(meshtastic, 112, 211, 2),
        message(meshtastic, 303, 387, 2),
        message(meshtastic, 304, 403, 3),
        message(.meshCore, 207, 291, 2),
        message(.meshCore, 208, 307, 3),
        message(.ble, 271, 355, 2),
        message(.ble, 272, 371, 3),
        message(.rnode, 399, 483, 1),
        // A direct message is one link packet, 16 B smaller than the opportunistic packet of the
        // same message, so it reaches BLE's one-fragment size: 179 B is one, 195 B two.
        direct(.ble, 111, 179, 1),
        direct(.ble, 112, 195, 2),
        direct(meshtastic, 127, 195, 1),
        direct(meshtastic, 128, 211, 2),
    ]

    static let announces: [FragmentEdge] = [
        announce(meshtastic, 199, 1),
        announce(meshtastic, 200, 2),
        announce(.meshCore, 296, 2),
        announce(.meshCore, 297, 3),
        announce(.ble, 180, 1),
        announce(.ble, 181, 2),
    ]

    /// A display name whose delivery announce (no ratchet) is `bytes` long: header 19 + public key
    /// 64 + name hash 10 + random hash 10 + signature 64 = 167, plus the app data.
    static func displayName(announcing bytes: Int) -> String {
        for length in 0...240 {
            let name = String(repeating: "n", count: length)
            if 167 + LXMFAnnounceData.pack(displayName: name, stampCost: nil).count == bytes { return name }
        }
        preconditionFailure("no display name announces \(bytes) B")
    }
}
