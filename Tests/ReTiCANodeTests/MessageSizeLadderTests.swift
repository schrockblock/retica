import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCAInterfaces
@testable import ReTiCATransport

// A message of every size around the points where delivery changes shape: one packet that fits
// any relay header, one packet that fits only the reference header, one packet over a link, and a
// Resource. Each goes between two clients on a shared segment, through a relay and over a LAN, and
// the sender's app is told it arrived, once, with no retry.

@Suite(.timeLimit(.minutes(10))) @MainActor struct MessageSizeLadderTests {

    @Test(arguments: MessageSize.allCases, Topology.allCases)
    func aMessageOfThisSizeArrivesOnceAndIsConfirmed(size: MessageSize, topology: Topology) async {
        let world = MessagingWorld()
        let (alice, bob, _) = await world.pair(on: topology)

        let text = alice.text(size, to: bob)
        let sent = await alice.send(text, to: bob)
        await world.advance(upTo: 120, until: { !alice.outcomes(of: sent).isEmpty })

        #expect(bob.inbox == [Received(content: text, from: alice.address, validated: true,
                                       method: size.expectedMethod)])
        let outcomes = alice.outcomes(of: sent)
        let elapsed = world.elapsed
        // A message that fits one link packet but not one packet to the recipient's address goes over
        // the link as a single packet, which carries no receipt: the recipient has it, and the sender
        // is told it failed after its retries.
        let sentAsOneLinkPacket = size.rawValue > MessageSize.fitsAnyHeader.rawValue
            && size.rawValue <= MessageSize.fillsALinkPacket.rawValue
        if sentAsOneLinkPacket {
            withKnownIssue("a direct message sent as one link packet is delivered but never confirmed; the sender is told it failed") {
                #expect(outcomes == [.confirmed(sent)])
            }
            withKnownIssue("a direct message sent as one link packet is never confirmed, so the sender retries") {
                #expect(elapsed < .seconds(LXMFDelivery.retryWaitSeconds), "no retry was needed")
            }
        } else {
            #expect(outcomes == [.confirmed(sent)])
            #expect(elapsed < .seconds(LXMFDelivery.retryWaitSeconds), "no retry was needed")
        }

        await world.advance(seconds: 90, step: 5)
        #expect(bob.inbox.count == 1)
        #expect(alice.outcomes(of: sent) == outcomes, "nothing more was reported")
        await world.shutDown()
    }

    /// Two long messages handed over together, before the network has run, are two transfers at once.
    @Test(arguments: Topology.allCases)
    func twoLongMessagesSentTogetherBothArrive(topology: Topology) async {
        let world = MessagingWorld()
        let (alice, bob, _) = await world.pair(on: topology)

        let first = alice.text(.resource, to: bob)
        let second = "B" + first.dropFirst()
        let sentFirst = await alice.send(first, to: bob)
        let sentSecond = await alice.send(second, to: bob)
        await world.advance(upTo: 120, until: {
            !alice.outcomes(of: sentFirst).isEmpty && !alice.outcomes(of: sentSecond).isEmpty
        })

        #expect(alice.outcomes(of: sentFirst) == [.confirmed(sentFirst)])
        #expect(alice.outcomes(of: sentSecond) == [.confirmed(sentSecond)])
        #expect(bob.inbox.count == 2)
        #expect(Set(bob.inbox.map(\.content)) == [first, second])

        await world.advance(seconds: 90, step: 5)
        #expect(bob.inbox.count == 2)
        #expect(alice.outcomes(of: sentFirst) == [.confirmed(sentFirst)])
        #expect(alice.outcomes(of: sentSecond) == [.confirmed(sentSecond)])
        await world.shutDown()
    }

    /// Each side sends the other a long message before either has arrived.
    @Test(arguments: Topology.allCases)
    func longMessagesCrossingInBothDirectionsBothArrive(topology: Topology) async {
        let world = MessagingWorld()
        let (alice, bob, _) = await world.pair(on: topology)

        let toBob = alice.text(.resource, to: bob)
        let toAlice = "B" + bob.text(.resource, to: alice).dropFirst()
        let sentByAlice = await alice.send(toBob, to: bob)
        let sentByBob = await bob.send(toAlice, to: alice)
        await world.advance(upTo: 120, until: {
            !alice.outcomes(of: sentByAlice).isEmpty && !bob.outcomes(of: sentByBob).isEmpty
        })

        #expect(alice.outcomes(of: sentByAlice) == [.confirmed(sentByAlice)])
        #expect(bob.outcomes(of: sentByBob) == [.confirmed(sentByBob)])
        #expect(bob.inbox.map(\.content) == [toBob])
        #expect(alice.inbox.map(\.content) == [toAlice])

        await world.advance(seconds: 90, step: 5)
        #expect(bob.inbox.count == 1)
        #expect(alice.inbox.count == 1)
        #expect(alice.outcomes(of: sentByAlice) == [.confirmed(sentByAlice)])
        #expect(bob.outcomes(of: sentByBob) == [.confirmed(sentByBob)])
        await world.shutDown()
    }

    @Test func theLadderSizesAreWhatTheyClaim() async {
        let world = MessagingWorld()
        let alice = world.messenger("alice"), bob = world.messenger("bob")
        for size in MessageSize.allCases where size != .tiny {
            let text = alice.text(size, to: bob)
            let message = LXMessage.create(source: alice.identity, destinationHash: bob.address,
                                           timestamp: world.now.timeIntervalSince1970,
                                           title: Data(), content: Data(text.utf8))
            #expect(message.packed.count == size.rawValue, "\(size)")
        }
        #expect(MessageSize.fitsAnyHeader.rawValue - 16 == Packet.encryptedMDU)
        #expect(MessageSize.referenceOnePacket.rawValue - 16 == LXMessage.encryptedPacketMDU)
        #expect(MessageSize.fillsALinkPacket.rawValue == Link.mdu)
    }
}
