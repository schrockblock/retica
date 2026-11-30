import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCAInterfaces
@testable import ReTiCATransport

// The link a phone opens to its propagation node to collect mail, as the app's periodic sync uses it:
// closed when a sync completes and nothing else needs it, kept alive by the sync's own traffic, and
// never restarted under a download by a second sync request.
//
// The main run keeps one scenario per fixed regression: an empty sync closes the link (the sync-link
// close), and a sync request during the list phase of a running sync runs when it ends (the
// remembered request). The other scenarios of both fixes are the family, in the comprehensive run
// (docs/comprehensive-tests.md).

@Suite(.worldExclusive(minutes: 10)) @MainActor struct PropagationSyncLinkTests {

    /// The production network, run past every client's announce probe (75 s after it connected), so
    /// the scenario can step coarsely afterwards.
    private func productionPastTheProbe(_ world: MessagingWorld) async -> ProductionNetwork {
        let net = await world.production()
        await world.advance(seconds: 240, step: 5)
        return net
    }

    /// An empty sync: the phone's link to the node is gone at both ends within a few seconds, not
    /// `linkMaxInactivitySeconds` (600 s) later, and no keepalive goes out on it afterwards.
    @Test func afterAnEmptySyncTheLinkToTheNodeIsClosed() async {
        let world = MessagingWorld()
        let net = await productionPastTheProbe(world)
        let (bob, node) = (net.bob, net.node)

        await bob.sync()
        let closed = await world.advance(upTo: 5, until: {
            bob.openLinks(to: node.address) == 0 && node.openLinks(from: bob) == 0
        })
        #expect(closed, "the link to the node was closed within 5 s of the sync")
        #expect(!bob.isLinked(to: node.address))
        #expect(bob.syncReports.contains(.init(state: .complete, lastResult: 0)))
        #expect(!bob.syncReports.contains { $0.state == .transferFailed || $0.state == .linkFailed })

        let after = world.elapsed
        await world.advance(seconds: 600, step: 30)
        #expect(world.keepalivesWritten(by: bob.port, since: after) == 0, "no keepalives on a closed link")
        #expect(bob.openLinks(to: node.address) == 0)
        #expect(node.openLinks(from: bob) == 0)
        await world.shutDown()
    }

    /// Two messages wait at the node. One sync delivers each once, purges them there, and closes the
    /// link once the node has answered the purge.
    @Test(.comprehensive, .tags(.comprehensive)) func aSyncThatDownloadsTwoMessagesDeliversEachOnceAndThenClosesTheLink() async {
        let world = MessagingWorld()
        let net = await productionPastTheProbe(world)
        let (alice, bob, node) = (net.alice, net.bob, net.node)

        world.unplug(bob.port)
        let first = await alice.send("first", to: bob, fallbackToPropagation: true)
        let long = alice.text(.resource, to: bob)
        let second = await alice.send(long, to: bob, fallbackToPropagation: true)
        await world.advance(upTo: 600, until: {
            !alice.outcomes(of: first).isEmpty && !alice.outcomes(of: second).isEmpty
        })
        #expect(alice.outcomes(of: first) == [.acceptedByPropagationNode(first)])
        #expect(alice.outcomes(of: second) == [.acceptedByPropagationNode(second)])
        #expect(node.storedCount == 2)
        // The direct copies give up before bob is back, so the node is the only way in.
        await world.advance(seconds: 300, step: 10)

        world.plug(bob.port)
        await bob.sync()
        await world.advance(upTo: 60, until: { bob.inbox.count >= 2 })
        #expect(bob.inbox.map(\.content).sorted() == ["first", long].sorted())
        #expect(bob.inbox.allSatisfy { $0.method == .propagated && $0.validated && $0.from == alice.address })
        let closed = await world.advance(upTo: 5, until: {
            bob.openLinks(to: node.address) == 0 && node.openLinks(from: bob) == 0
        })
        #expect(closed, "the link closed once the sync was over")
        #expect(bob.syncReports.contains(.init(state: .complete, lastResult: 2)))
        #expect(node.store.state.pn.store.entries(forDestination: bob.address).isEmpty, "the purge reached the node")

        let after = world.elapsed
        await world.advance(seconds: 120, step: 10)
        #expect(bob.inbox.count == 2)
        #expect(node.servedCount == 2)
        #expect(world.keepalivesWritten(by: bob.port, since: after) == 0)
        await world.shutDown()
    }

    /// Alice's short message for the node is out on her open link and still waiting for the node's
    /// proof when she syncs. The sync completes, and the link stays under that copy: it is proved on
    /// that link (its resend) and stored once.
    @Test(.comprehensive, .tags(.comprehensive)) func aSyncWhileAShortStoredCopyAwaitsItsProofLeavesTheLinkUp() async {
        let world = MessagingWorld()
        let net = await productionPastTheProbe(world)
        let (alice, bob, node) = (net.alice, net.bob, net.node)

        world.unplug(bob.port)
        let first = await alice.send("first", to: bob, fallbackToPropagation: true)
        await world.advance(upTo: 600, until: { !alice.outcomes(of: first).isEmpty })
        #expect(alice.outcomes(of: first) == [.acceptedByPropagationNode(first)])
        #expect(alice.hasActiveLink(to: node.address))

        // The hub drops what alice writes until her copy for the node has gone out once: lost.
        world.hubIsDeaf(to: alice.port, forSeconds: 60)
        let second = await alice.send("second", to: bob, fallbackToPropagation: true)
        let key = LXMFRouter.DeliveryKey.propagated(second)
        let handedOff = await world.advance(upTo: 40, until: { alice.store.state.router.pendingDeliveries[key] != nil })
        #expect(handedOff)
        #expect(alice.hasActiveLink(to: node.address), "the copy went out as a link packet on the open link")
        world.hubIsDeaf(to: alice.port, forSeconds: 0)

        await alice.sync()
        #expect(alice.syncReports.last == .init(state: .complete, lastResult: 0))
        #expect(alice.store.state.router.pendingDeliveries[key] != nil, "the copy still awaits its proof")
        #expect(alice.hasActiveLink(to: node.address), "the sync did not close the link under that copy")
        #expect(node.openLinks(from: alice) == 1)

        await world.advance(upTo: 60, until: { !alice.outcomes(of: second).isEmpty })
        #expect(alice.outcomes(of: second) == [.acceptedByPropagationNode(second)])
        #expect(node.storedCount == 2)
        await world.advance(seconds: 60, step: 10)
        #expect(alice.outcomes(of: second) == [.acceptedByPropagationNode(second)], "nothing more was reported")
        #expect(node.storedCount == 2)
        await world.shutDown()
    }

    /// The app asks for mail twice in quick succession, the second time while the node is already
    /// sending a long message. The message is downloaded once; the second request runs as one more
    /// sync after the first, which finds nothing new.
    @Test(.comprehensive, .tags(.comprehensive)) func twoSyncRequestsInQuickSuccessionDownloadALongMessageOnce() async {
        let world = MessagingWorld()
        let net = await productionPastTheProbe(world)
        let (alice, bob, node) = (net.alice, net.bob, net.node)

        world.unplug(bob.port)
        let text = alice.text(.resource, to: bob)
        let sent = await alice.send(text, to: bob, fallbackToPropagation: true)
        await world.advance(upTo: 600, until: { !alice.outcomes(of: sent).isEmpty })
        #expect(alice.outcomes(of: sent) == [.acceptedByPropagationNode(sent)])
        await world.advance(seconds: 300, step: 10)

        world.plug(bob.port)
        await bob.store.send(.syncFromPropagationNode)
        let downloading = await world.run(until: {
            bob.store.state.syncPhase.values.contains(.awaitingMessages)
        }, promptly: true)
        #expect(downloading, "the download request was out when the app asked again")
        await bob.sync()
        await world.advance(upTo: 60, until: { !bob.inbox.isEmpty })
        await world.advance(seconds: 30, step: 5)

        #expect(bob.inbox == [Received(content: text, from: alice.address, validated: true, method: .propagated)])
        #expect(node.servedCount == 1, "the node sent the message once")
        #expect(bob.syncReports.filter { $0.state == .complete }
                == [.init(state: .complete, lastResult: 1), .init(state: .complete, lastResult: 0)])
        #expect(!bob.syncReports.contains { $0.state == .transferFailed })
        #expect(bob.openLinks(to: node.address) == 0)
        await world.shutDown()
    }

    /// Bob's download is in and its purge is out, but the node is slow to answer the purge. Alice
    /// leaves him a second message meanwhile, and his app asks for mail again. Nothing is asked on
    /// the link until the purge is answered; then the waiting sync runs on the same link and
    /// collects the second message.
    @Test(.comprehensive, .tags(.comprehensive)) func aSyncRequestDuringThePurgeWaitsForItAndCollectsWhatArrivedMeanwhile() async {
        let world = MessagingWorld()
        let net = await productionPastTheProbe(world)
        let (alice, bob, node) = (net.alice, net.bob, net.node)

        world.unplug(bob.port)
        let first = await alice.send("first", to: bob, fallbackToPropagation: true)
        await world.advance(upTo: 600, until: { !alice.outcomes(of: first).isEmpty })
        #expect(alice.outcomes(of: first) == [.acceptedByPropagationNode(first)])
        await world.advance(seconds: 300, step: 10)
        #expect(alice.hasActiveLink(to: node.address), "alice's link to the node is still up")

        world.plug(bob.port)
        await bob.store.send(.syncFromPropagationNode)
        let purging = await world.run(until: { bob.store.state.syncPhase.values.contains(.awaitingPurge) },
                                      promptly: true)
        #expect(purging)
        await world.advanceHoldingOutput(of: node.port, seconds: 6) {
            await alice.store.send(.sendViaPropagation(destinationHash: bob.address, title: Data(),
                                                       content: Data("second".utf8)))
            await world.run(until: { node.storedCount == 2 })
            // The purge has reached the node; its answer is held.
            let requestsBefore = world.packetsWritten(by: bob.port, context: .request)
            await bob.sync()
            #expect(world.packetsWritten(by: bob.port, context: .request) == requestsBefore,
                    "no new list request while the purge is out")
        }
        await world.advance(upTo: 30, until: { bob.inbox.count == 2 })

        #expect(bob.inbox.map(\.content) == ["first", "second"])
        #expect(node.servedCount == 2, "each message served once")
        #expect(bob.syncReports.filter { $0.state == .complete }
                == [.init(state: .complete, lastResult: 1), .init(state: .complete, lastResult: 1)])
        let closed = await world.advance(upTo: 5, until: { bob.openLinks(to: node.address) == 0 })
        #expect(closed)
        await world.shutDown()
    }

    /// Bob is back after an outage with one message waiting; his sync is running when a second one is
    /// stored for him, and his app asks again (one sync request per push). Both are collected, each
    /// once, within seconds of each other and with no periodic sync: the second request is
    /// remembered and runs on the same link when the first sync ends, and the link closes after.
    @Test(.comprehensive, .tags(.comprehensive), arguments: [true])
    func aSyncRequestDuringARunningSyncIsRunWhenItEndsFamily(duringDownload: Bool) async {
        await aSyncRequestDuringARunningSyncIsRunWhenItEnds(duringDownload: duringDownload)
    }

    @Test(arguments: [false])
    func aSyncRequestDuringARunningSyncIsRunWhenItEnds(duringDownload: Bool) async {
        let phase: LXMFNode.SyncPhase = duringDownload ? .awaitingMessages : .awaitingList
        let world = MessagingWorld()
        let net = await productionPastTheProbe(world)
        let (alice, bob, node) = (net.alice, net.bob, net.node)

        world.unplug(bob.port)
        let first = await alice.send("first", to: bob, fallbackToPropagation: true)
        await world.advance(upTo: 600, until: { !alice.outcomes(of: first).isEmpty })
        #expect(alice.outcomes(of: first) == [.acceptedByPropagationNode(first)])
        await world.advance(seconds: 300, step: 10)
        #expect(alice.hasActiveLink(to: node.address), "alice's link to the node is still up")

        world.plug(bob.port)
        let started = world.elapsed
        await bob.store.send(.syncFromPropagationNode)
        let running = await world.run(until: { bob.store.state.syncPhase.values.contains(phase) }, promptly: true)
        #expect(running)
        await world.advanceHoldingOutput(of: node.port, seconds: 3) {
            await world.settle()   // bob's request reaches the node; its answer is held
            await alice.store.send(.sendViaPropagation(destinationHash: bob.address, title: Data(),
                                                       content: Data("second".utf8)))
            await world.run(until: { node.storedCount == 2 })
            await bob.sync()
        }
        let both = await world.advance(upTo: 20, until: { bob.inbox.count == 2 })
        #expect(both, "collected within seconds, with no periodic sync")
        #expect((world.elapsed - started) < .seconds(30))
        #expect(bob.inbox.map(\.content).sorted() == ["first", "second"])
        #expect(node.servedCount == 2, "each message served once")
        let closed = await world.advance(upTo: 5, until: { bob.openLinks(to: node.address) == 0 })
        #expect(closed)
        #expect(bob.store.state.router.syncWanted == false)
        await world.advance(seconds: 60, step: 10)
        #expect(bob.inbox.count == 2)
        await world.shutDown()
    }

    /// Bob's link to the node carries his own short message for it, whose proof is lost, when he
    /// syncs, and the node is slow to answer the sync. The lost proof's receipt timeout closes the
    /// link under the sync (`transferFailed`); because our own close cut it off, the sync runs again
    /// once on the link reopened for his message, and collects his mail.
    @Test(.comprehensive, .tags(.comprehensive)) func aSyncCutOffByOurOwnReceiptTimeoutCloseRunsAgainAndCollects() async {
        let world = MessagingWorld()
        let net = await productionPastTheProbe(world)
        let (alice, bob, node) = (net.alice, net.bob, net.node)

        world.unplug(bob.port)
        let first = await alice.send("first", to: bob, fallbackToPropagation: true)
        await world.advance(upTo: 600, until: { !alice.outcomes(of: first).isEmpty })
        #expect(alice.outcomes(of: first) == [.acceptedByPropagationNode(first)])
        await world.advance(seconds: 300, step: 10)

        world.plug(bob.port)
        world.loseNextPacketProofs(from: node.port, 1)
        await bob.store.send(.sendViaPropagation(destinationHash: alice.address, title: Data(),
                                                 content: Data("reply".utf8)))
        let handedOver = await world.run(until: {
            bob.store.state.router.pendingDeliveries.keys.contains { $0.leg == .propagated }
        })
        #expect(handedOver)
        #expect(bob.hasActiveLink(to: node.address), "the reply went out on the node link; its proof is lost")
        guard let reply = bob.store.state.router.pendingDeliveries.keys.first(where: { $0.leg == .propagated })?.messageHash
        else { return }
        await world.advance(seconds: 5, step: 1)
        // The sync's request reaches the node at 5 s; its answer is held past the receipt timeout.
        await world.advanceHoldingOutput(of: node.port, seconds: 10) { await bob.sync() }
        #expect(bob.syncReports.contains { $0.state == .transferFailed }, "\(bob.syncReports)")

        await world.advance(upTo: 60, until: { !bob.inbox.isEmpty && !bob.outcomes(of: reply).isEmpty })
        #expect(bob.inbox.map(\.content) == ["first"], "the sync ran again and collected the mail")
        #expect(bob.outcomes(of: reply) == [.acceptedByPropagationNode(reply)])
        #expect(bob.syncReports.last?.state == .complete)
        #expect(bob.store.state.router.syncWanted == false)
        await world.advance(seconds: 60, step: 10)
        #expect(bob.inbox.count == 1)
        await world.shutDown()
    }

    /// A caller that asks continuously gets at most one more sync after the running one: twenty
    /// requests during one sync make exactly one follow-up, and nothing runs after it.
    @Test(.comprehensive, .tags(.comprehensive)) func manyRequestsDuringOneSyncMakeOneMore() async {
        let world = MessagingWorld()
        let net = await productionPastTheProbe(world)
        let (alice, bob, node) = (net.alice, net.bob, net.node)

        world.unplug(bob.port)
        let first = await alice.send("first", to: bob, fallbackToPropagation: true)
        await world.advance(upTo: 600, until: { !alice.outcomes(of: first).isEmpty })
        await world.advance(seconds: 300, step: 10)
        world.plug(bob.port)

        await bob.store.send(.syncFromPropagationNode)
        let running = await world.run(until: { bob.store.state.syncPhase.values.contains(.awaitingList) }, promptly: true)
        #expect(running)
        await world.advanceHoldingOutput(of: node.port, seconds: 3) {
            for _ in 0..<20 { await bob.store.send(.syncFromPropagationNode) }
            await world.settle()
        }
        await world.advance(seconds: 30, step: 5)
        #expect(bob.inbox.map(\.content) == ["first"])
        #expect(bob.syncReports.filter { $0.state == .requestSent }.count == 2, "\(bob.syncReports)")
        #expect(bob.syncReports.filter { $0.state == .complete }.count == 2)
        #expect(bob.openLinks(to: node.address) == 0)
        await world.shutDown()
    }

    /// The production network with a second propagation node, past the announce probe.
    private func twoNodes(_ world: MessagingWorld)
        async -> (alice: Messenger, bob: Messenger, node: PropagationHost, node2: PropagationHost) {
        let alice = world.messenger("alice", on: [.uplink], ratchets: true)
        let bob = world.messenger("bob", on: [.uplink], ratchets: true)
        let node = world.propagationHost("node", on: [.uplink])
        let node2 = world.propagationHost("node2", on: [.uplink])
        let relay = world.relay()
        await relay.comeOnline()
        await world.bringOnline(alice, bob)
        await node.comeOnline()
        await node2.comeOnline()
        await world.advance(seconds: 5)
        await alice.usePropagationNode(node)
        await bob.usePropagationNode(node)
        await world.advance(seconds: 240, step: 5)
        return (alice, bob, node, node2)
    }

    /// Alice asks her node for mail and switches to another node before its (empty) answer arrives.
    /// The late answer does not complete anything: she has not synced with the new node.
    @Test(.comprehensive, .tags(.comprehensive)) func anEmptyOfferFromANodeSwitchedAwayFromCompletesNothing() async {
        let world = MessagingWorld()
        let (alice, bob, node, node2) = await twoNodes(world)
        // A message left for bob keeps alice's link to the node up, so her sync asks on it at once.
        world.unplug(bob.port)
        let sent = await alice.send("first", to: bob, fallbackToPropagation: true)
        await world.advance(upTo: 600, until: { !alice.outcomes(of: sent).isEmpty })
        #expect(alice.hasActiveLink(to: node.address))

        await world.advanceHoldingOutput(of: node.port, seconds: 3) {
            await alice.sync()
            await alice.usePropagationNode(node2)
        }
        await world.advance(seconds: 10, step: 5)
        #expect(!alice.syncReports.contains { $0.state == .complete }, "\(alice.syncReports)")
        #expect(alice.store.state.router.propagationTransferState == .idle)
        await world.shutDown()
    }

    /// Bob's download from his node is in flight when he switches to another node. The late download
    /// is delivered (it is his mail) but does not complete a sync with the new node, and nothing is
    /// purged at the old one: its next offer will be purged as already held.
    @Test(.comprehensive, .tags(.comprehensive)) func aDownloadFromANodeSwitchedAwayFromIsDeliveredButCompletesNothing() async {
        let world = MessagingWorld()
        let (alice, bob, node, node2) = await twoNodes(world)

        world.unplug(bob.port)
        let sent = await alice.send("first", to: bob, fallbackToPropagation: true)
        await world.advance(upTo: 600, until: { !alice.outcomes(of: sent).isEmpty })
        #expect(alice.outcomes(of: sent) == [.acceptedByPropagationNode(sent)])
        await world.advance(seconds: 300, step: 10)

        world.plug(bob.port)
        await bob.store.send(.syncFromPropagationNode)
        let downloading = await world.run(until: { bob.store.state.syncPhase.values.contains(.awaitingMessages) },
                                          promptly: true)
        #expect(downloading)
        await world.advanceHoldingOutput(of: node.port, seconds: 3) { await bob.usePropagationNode(node2) }
        await world.advance(upTo: 30, until: { !bob.inbox.isEmpty })

        #expect(bob.inbox.map(\.content) == ["first"])
        #expect(!bob.syncReports.contains { $0.state == .complete }, "\(bob.syncReports)")
        #expect(bob.store.state.router.propagationTransferState == .idle)
        #expect(node2.servedCount == 0)
        #expect(node.store.state.pn.store.entries(forDestination: bob.address).count == 1, "not purged")
        await world.shutDown()
    }

    /// Alice's link to the node was opened for a message she left there 594 s ago and has carried
    /// nothing since. She syncs over it and the node is slow to answer: its answer reaches her 8 s
    /// later, after her link's 600 s idle deadline as it stood. The sync's request re-armed that
    /// deadline at both ends, so the sync completes instead of failing with the link closed under it.
    @Test(.comprehensive, .tags(.comprehensive)) func aSyncOnALinkOpenedNearlyTenMinutesAgoSucceeds() async {
        let world = MessagingWorld()
        let net = await productionPastTheProbe(world)
        let (alice, bob, node) = (net.alice, net.bob, net.node)

        world.unplug(bob.port)
        let sent = await alice.send("first", to: bob, fallbackToPropagation: true)
        await world.advance(upTo: 600, until: { !alice.outcomes(of: sent).isEmpty })
        #expect(alice.outcomes(of: sent) == [.acceptedByPropagationNode(sent)])
        // The link came up, carried the copy and was proved within the last second.
        await world.advance(seconds: 594, step: 6)
        #expect(alice.hasActiveLink(to: node.address), "the link opened for the message is still up")

        // The request reaches the node at once; everything the node writes is held for 8 s.
        await world.advanceHoldingOutput(of: node.port, seconds: 8) { await alice.sync() }

        #expect(alice.syncReports.contains(.init(state: .complete, lastResult: 0)))
        #expect(!alice.syncReports.contains { $0.state == .transferFailed })
        await world.advance(seconds: 10, step: 5)
        #expect(alice.openLinks(to: node.address) == 0, "and the link closed once the sync was over")
        await world.shutDown()
    }
}
