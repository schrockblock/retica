import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCAInterfaces
@testable import ReTiCATransport

// A hub that misbehaves the way rnsd does: it accepts a phone's connection and silently drops
// everything the phone writes for a while (its transport identity has not loaded), or it restarts
// and forgets every route it held.
//
// The main run keeps one scenario per fixed regression (docs/messaging-scenarios.md, history rows;
// docs/comprehensive-tests.md lists which). Their twins, guards and bounds, and the documented limit,
// carry `.comprehensive` and run in the comprehensive run.

@Suite(.worldExclusive(minutes: 10)) @MainActor struct HubFaultTests {

    /// Both phones online behind the hub; the hub ignored everything alice wrote for her first
    /// minute, so it never heard her launch announce. Bob announced normally. Seventy seconds in:
    /// the hub hears her again, and her library has not yet asked it whether it heard her (75 s).
    private func aHubThatMissedAlicesLaunchAnnounce(_ world: MessagingWorld) async -> (alice: Messenger, bob: Messenger) {
        let alice = world.messenger("alice", on: [.uplink])
        let bob = world.messenger("bob", on: [.uplink])
        let relay = world.relay()
        await relay.comeOnline()
        world.hubIsDeaf(to: alice.port, forSeconds: 60)
        await alice.comeOnline()
        await bob.comeOnline()
        await bob.announce()
        await world.advance(seconds: 70, step: 5)
        return (alice, bob)
    }

    /// Alice's launch announce went nowhere: the hub has no route to her, so bob does not either
    /// until something finds her. The app papered over this with a ten-hour re-announce.
    @Test func aPhoneWhoseLaunchAnnounceTheHubMissedCanStillBeMessaged() async {
        let world = MessagingWorld()
        let (alice, bob) = await aHubThatMissedAlicesLaunchAnnounce(world)
        #expect(!bob.hasPath(to: alice))
        #expect(alice.hasPath(to: bob))

        let text = bob.text(.tiny, to: alice)
        let hash = await bob.send(text, to: alice)
        await world.advance(upTo: 180, until: { !bob.outcomes(of: hash).isEmpty })
        #expect(bob.outcomes(of: hash) == [.confirmed(hash)])
        #expect(alice.inbox.map(\.content) == [text])

        await world.advance(seconds: 90, step: 5)
        #expect(alice.inbox.count == 1)
        #expect(bob.outcomes(of: hash) == [.confirmed(hash)])
        await world.shutDown()
    }

    @Test(.comprehensive, .tags(.comprehensive)) func aPhoneWhoseLaunchAnnounceTheHubMissedCanStillSend() async {
        let world = MessagingWorld()
        let (alice, bob) = await aHubThatMissedAlicesLaunchAnnounce(world)

        let tiny = alice.text(.tiny, to: bob)
        let big = alice.text(.resource, to: bob)
        let small = await alice.send(tiny, to: bob)
        let large = await alice.send(big, to: bob)
        await world.advance(upTo: 180, until: {
            !alice.outcomes(of: small).isEmpty && !alice.outcomes(of: large).isEmpty
        })
        #expect(alice.outcomes(of: small) == [.confirmed(small)])
        #expect(alice.outcomes(of: large) == [.confirmed(large)])
        #expect(bob.inbox.map(\.content) == [tiny, big])

        await world.advance(seconds: 90, step: 5)
        #expect(bob.inbox.count == 2)
        #expect(alice.outcomes(of: small) == [.confirmed(small)])
        #expect(alice.outcomes(of: large) == [.confirmed(large)])
        await world.shutDown()
    }

    /// The hub's process restarts with the same identity and no memory; the phones reconnect and
    /// their apps announce on the new connection, as ReTiCAMsgr does.
    @Test(.comprehensive, .tags(.comprehensive)) func afterTheHubRestartsMessagesFlowAgain() async {
        let world = MessagingWorld()
        let (alice, bob, relay) = await world.pair(on: .throughRelay, reconnectingUplinks: true)
        let first = await alice.send("first", to: bob)
        await world.advance(upTo: 60, until: { !alice.outcomes(of: first).isEmpty })
        #expect(alice.outcomes(of: first) == [.confirmed(first)])

        await world.quiet()
        _ = await world.restartRelay(relay!)
        await world.advance(seconds: 30, step: 5)

        let big = alice.text(.resource, to: bob)
        let small = await alice.send("second", to: bob)
        let large = await alice.send(big, to: bob)
        await world.advance(upTo: 300, until: {
            !alice.outcomes(of: small).isEmpty && !alice.outcomes(of: large).isEmpty
        })
        #expect(alice.outcomes(of: small) == [.confirmed(small)])
        #expect(alice.outcomes(of: large) == [.confirmed(large)])
        #expect(bob.inbox.map(\.content) == ["first", "second", big])

        await world.advance(seconds: 90, step: 5)
        #expect(bob.inbox.count == 3)
        #expect(alice.outcomes(of: small) == [.confirmed(small)])
        #expect(alice.outcomes(of: large) == [.confirmed(large)])
        await world.shutDown()
    }

    /// The same restart with hosts that announce nothing on reconnect. The new hub holds nothing at
    /// first: a third phone that arrives after the restart asks for bob and gets no answer. The
    /// library does not leave it there: 75 s after each reconnect it asks the hub for a path to
    /// itself, gets no answer within 15 s, and announces on that connection (`LXMFNode.AnnounceProbe`).
    /// From then on bob is found and reached with nobody's host announcing.
    @Test(.comprehensive, .tags(.comprehensive)) func afterTheHubRestartsASilentHostIsCutOffOnlyUntilTheLibraryRepairsItsAnnounce() async {
        let world = MessagingWorld()
        let alice = world.messenger("alice", on: [.uplink], reconnectingUplinks: true, announcesOnReconnect: false)
        let bob = world.messenger("bob", on: [.uplink], reconnectingUplinks: true, announcesOnReconnect: false)
        let carol = world.messenger("carol", on: [.uplink])
        let relay = world.relay()
        await relay.comeOnline()
        await world.bringOnline(alice, bob)
        let first = await alice.send("first", to: bob)
        await world.advance(upTo: 60, until: { !alice.outcomes(of: first).isEmpty })
        #expect(alice.outcomes(of: first) == [.confirmed(first)])

        await world.quiet()
        _ = await world.restartRelay(relay)
        await world.advance(seconds: 30, step: 5)

        await carol.comeOnline()
        await carol.lookUp(bob)
        await world.advance(seconds: 30, step: 5)
        #expect(!carol.hasPath(to: bob), "the new hub holds nothing yet")

        // The redial was 5 s after the restart: the probe goes at 80 s, the repair at 95 s.
        await world.advance(seconds: 45, step: 5)
        await carol.lookUp(bob)
        await world.advance(seconds: 10, step: 5)
        #expect(carol.hasPath(to: bob), "bob's library announced again; his host did not")

        let big = alice.text(.resource, to: bob)
        let small = await alice.send("second", to: bob)
        let large = await alice.send(big, to: bob)
        await world.advance(upTo: 300, until: {
            !alice.outcomes(of: small).isEmpty && !alice.outcomes(of: large).isEmpty
        })
        #expect(alice.outcomes(of: small) == [.confirmed(small)])
        #expect(alice.outcomes(of: large) == [.confirmed(large)])
        #expect(bob.inbox.map(\.content) == ["first", "second", big])

        await world.advance(seconds: 90, step: 5)
        #expect(bob.inbox.count == 3)
        #expect(alice.outcomes(of: small) == [.confirmed(small)])
        #expect(alice.outcomes(of: large) == [.confirmed(large)])
        await world.shutDown()
    }

    /// What rnsd does: it accepts the phones' new connections and drops everything for its first
    /// minute. Each phone's announce on reconnect is lost.
    @Test(.comprehensive, .tags(.comprehensive)) func afterTheHubRestartsAndIsDeafForItsFirstMinuteMessagesFlowAgain() async {
        let world = MessagingWorld()
        let (alice, bob, relay) = await world.pair(on: .throughRelay, reconnectingUplinks: true)
        let first = await alice.send("first", to: bob)
        await world.advance(upTo: 60, until: { !alice.outcomes(of: first).isEmpty })
        #expect(alice.outcomes(of: first) == [.confirmed(first)])

        await world.quiet()
        _ = await world.restartRelay(relay!)
        world.hubIsDeaf(to: alice.port, forSeconds: 60)
        world.hubIsDeaf(to: bob.port, forSeconds: 60)
        await world.advance(seconds: 90, step: 5)

        let big = alice.text(.resource, to: bob)
        let small = await alice.send(alice.text(.tiny, to: bob), to: bob)
        let large = await alice.send(big, to: bob)
        await world.advance(upTo: 300, until: {
            !alice.outcomes(of: small).isEmpty && !alice.outcomes(of: large).isEmpty
        })
        #expect(alice.outcomes(of: small) == [.confirmed(small)])
        #expect(alice.outcomes(of: large) == [.confirmed(large)])
        #expect(bob.inbox.map(\.content) == ["first", "hi", big])

        await world.advance(seconds: 90, step: 5)
        #expect(bob.inbox.count == 3)
        #expect(alice.outcomes(of: small) == [.confirmed(small)])
        #expect(alice.outcomes(of: large) == [.confirmed(large)])
        await world.shutDown()
    }

    // MARK: A host that holds outbound while no interface is up

    /// ReTiCAMsgr holds outbound while no interface is connected and releases when one connects. A
    /// lone interface that flaps (a hub that accepts and closes, a BLE peer at the edge of range)
    /// then holds and releases many times in a few seconds. Ten cycles with no time passing spend no
    /// delivery attempt: a message to a recipient who is away is still sending afterwards, and fails
    /// only when the clock alone would have failed it.
    @Test func tenHoldReleaseCyclesWithNoTimePassingSpendNoDeliveryAttempt() async {
        let world = MessagingWorld()
        let (alice, bob, _) = await world.pair(on: .throughRelay)
        await world.advance(seconds: 120, step: 5)
        world.unplug(bob.port)
        let sent = world.elapsed
        let hash = await alice.send(alice.text(.tiny, to: bob), to: bob)
        let key = LXMFRouter.DeliveryKey.delivery(hash)
        #expect(alice.store.state.router.pendingDeliveries[key]?.attempts == 1)
        for _ in 0..<10 {
            await alice.store.send(.holdOutbound(true))
            await alice.store.send(.holdOutbound(false))
            await world.settle()
        }
        #expect(alice.store.state.router.pendingDeliveries[key]?.attempts == 1, "the cycles spent attempts")
        #expect(alice.outcomes(of: hash).isEmpty)
        await world.advance(upTo: 120, until: { !alice.outcomes(of: hash).isEmpty })
        #expect(alice.outcomes(of: hash) == [.failed(hash)])
        let took = (world.elapsed - sent).components.seconds
        #expect(took >= Int64(LXMFDelivery.retryWaitSeconds * (LXMFDelivery.maxAttempts - 1)),
                "failed after \(took) s: sooner than the retry waits alone")
        await world.shutDown()
    }

    /// A client whose only uplink drops every 8 s for two minutes (redialed 5 s later, so up 3 s in
    /// every 8), its host holding outbound while it is down, as ReTiCAMsgr does. A long message
    /// (a Resource over a link) is waiting when the flapping starts, with fallback on. It is never
    /// failed by the flapping, and is delivered or handed to the node: within two minutes of the
    /// uplink staying up.
    @Test func aMessageWaitingOnAnUplinkThatFlapsForTwoMinutesIsNeverStuckOrFailedByIt() async {
        let world = MessagingWorld()
        let alice = world.messenger("alice", on: [.uplink], ratchets: true, reconnectingUplinks: true)
        alice.holdsOutboundWhileDisconnected = true
        let bob = world.messenger("bob", on: [.uplink], ratchets: true)
        let node = world.propagationHost("node", on: [.uplink])
        let relay = world.relay()
        await relay.comeOnline()
        await world.bringOnline(alice, bob)
        await node.comeOnline()
        await world.advance(seconds: 5)
        await alice.usePropagationNode(node)
        await bob.usePropagationNode(node)
        await world.quiet()

        world.unplug(bob.port)                                    // so it has to wait
        let text = alice.text(.resource, to: bob)
        let hash = await alice.send(text, to: bob, fallbackToPropagation: true)
        for _ in 0..<15 {
            world.dropSocket(of: alice.port)
            await world.advance(seconds: 8, step: 1)
            #expect(!alice.outcomes(of: hash).contains(.failed(hash)), "failed by the flapping")
        }
        await world.advance(upTo: 120, until: { !alice.outcomes(of: hash).isEmpty })
        #expect(alice.outcomes(of: hash) == [.acceptedByPropagationNode(hash)],
                "outcome \(alice.outcomes(of: hash))")
        await world.shutDown()
    }

    // MARK: Probe repairs per interface (review N4)

    /// A client behind a hub that answers no path requests, its uplink reconnecting every 200 s for
    /// an hour (its host announces nothing on reconnect). The probe's early repairs are budgeted per
    /// interface: at most two in any 30 minutes, not two per connection (36 in the hour before).
    /// With the budget spent, the later phase (ruling R52) adds its two unanswered repairs, per
    /// interface for the life of the process: 4 early + 2 later = 6 in the hour.
    @Test func aClientReconnectingEvery200sToAHubThatNeverAnswersSendsSixRepairsAnHour() async {
        let world = MessagingWorld()
        let alice = world.messenger("alice", on: [.uplink], reconnectingUplinks: true, announcesOnReconnect: false)
        let relay = world.relay()
        await relay.comeOnline()
        world.hubAnswersNoPathRequests(relay)
        await alice.comeOnline()
        let before = world.announcesSent(by: alice).full
        for _ in 0..<18 {
            world.dropSocket(of: alice.port)
            await world.advance(seconds: 200, step: 10)
        }
        let repairs = world.announcesSent(by: alice).full - before
        #expect(repairs == 6, "\(repairs) full announces in the hour")
        await world.shutDown()
    }

    /// The same for a propagation node: its uplink reconnects every 200 s for an hour behind a hub
    /// that answers no path requests (the review's probe wrote 37 full announces). Its connect
    /// announces once per 30 minutes, its probe's early repairs at most twice per 30 minutes per
    /// interface, and its later phase (ruling R52) twice per interface until an answer. Here: the
    /// connect 30 minutes after launch (1), the early repairs of the first connection and of the one
    /// 30 minutes later (4), and the two later repairs in between (2): 7.
    @Test(.comprehensive, .tags(.comprehensive)) func aNodeReconnectingEvery200sToAHubThatNeverAnswersAnnouncesSevenTimesAnHour() async {
        let world = MessagingWorld()
        let node = world.propagationHost("node", on: [.uplink], reconnectingUplinks: true)
        let relay = world.relay()
        await relay.comeOnline()
        world.hubAnswersNoPathRequests(relay)
        await node.comeOnline()
        let start = world.elapsed
        for _ in 0..<18 {
            world.dropSocket(of: node.port)
            await world.advance(seconds: 200, step: 10)
        }
        let written = world.announcesWritten(by: node.port, of: node.address, since: start)
        #expect(written == 7, "\(written) full announces in the hour")
        await world.shutDown()
    }

    /// The most a running count grew within any 30 minutes, from samples taken every few seconds.
    private func mostIn30Minutes(_ samples: [(at: Int, count: Int)]) -> Int {
        var most = 0
        for (i, start) in samples.enumerated() {
            for end in samples[i...] where end.at - start.at <= 1800 { most = max(most, end.count - start.count) }
        }
        return most
    }

    /// Ruling R57 (review M2): a hub that answers the probe on every other connection. Each answer
    /// re-arms the later repairs, so each deaf connection got a fresh one: 7 full announces in 30
    /// minutes, sustained. One combined budget, at most 4 repairs of any kind in any 30 minutes per
    /// interface, now bounds it. The client reconnects every 200 s for two hours, its host silent.
    @Test func aClientWhoseHubAnswersOnEveryOtherConnectionRepairsAtMostFourTimesIn30Minutes() async {
        let world = MessagingWorld()
        let alice = world.messenger("alice", on: [.uplink], reconnectingUplinks: true, announcesOnReconnect: false)
        let relay = world.relay()
        await relay.comeOnline()
        await alice.comeOnline()
        let launch = world.announcesSent(by: alice).full
        var samples: [(at: Int, count: Int)] = [(0, 0)]
        for connection in 0..<36 {
            world.hubAnswersNoPathRequests(relay, connection % 2 == 1)
            world.dropSocket(of: alice.port)
            for step in 1...20 {
                await world.advance(seconds: 10, step: 10)
                samples.append((connection * 200 + step * 10, world.announcesSent(by: alice).full - launch))
            }
        }
        let most = mostIn30Minutes(samples)
        #expect(most <= LXMFNode.maxRepairsPerWindow, "\(most) repairs in some 30 minutes")
        #expect(samples.last!.count >= 8, "the deaf connections are still repaired: \(samples.last!.count)")
        await world.shutDown()
    }

    /// The same for a propagation node behind such a hub, reconnecting every 200 s for two hours:
    /// at most 4 probe repairs in any 30 minutes, plus at most one connect announce (30-minute gate).
    @Test(.comprehensive, .tags(.comprehensive)) func aNodeWhoseHubAnswersOnEveryOtherConnectionRepairsAtMostFourTimesIn30Minutes() async {
        let world = MessagingWorld()
        let node = world.propagationHost("node", on: [.uplink], reconnectingUplinks: true)
        let relay = world.relay()
        await relay.comeOnline()
        await node.comeOnline()
        let start = world.elapsed
        var samples: [(at: Int, count: Int)] = [(0, 0)]
        for connection in 0..<36 {
            world.hubAnswersNoPathRequests(relay, connection % 2 == 1)
            world.dropSocket(of: node.port)
            for step in 1...20 {
                await world.advance(seconds: 10, step: 10)
                samples.append((connection * 200 + step * 10,
                                world.announcesWritten(by: node.port, of: node.address, since: start)))
            }
        }
        let most = mostIn30Minutes(samples)
        #expect(most <= LXMFNode.maxRepairsPerWindow + 1, "\(most) full announces in some 30 minutes")
        await world.shutDown()
    }

    /// Review M5: node mode enabled on an interface that is already connected (here the standalone
    /// node's launch: it connects, then enables) starts the probe there, 75 s from the enable, as a
    /// connect in node mode would. Behind a hub that answers no path requests, the probe's first
    /// repair goes out 90 s after the enable (before, none in a day: only the six-hour announce).
    @Test func aNodeEnabledOnAConnectedInterfaceProbesItsHub() async {
        let world = MessagingWorld()
        let node = world.propagationHost("node", on: [.uplink])
        let relay = world.relay()
        await relay.comeOnline()
        world.hubAnswersNoPathRequests(relay)
        let start = world.elapsed
        await node.comeOnline()
        #expect(world.announcesWritten(by: node.port, of: node.address, since: start) == 1, "the enable's announce")
        #expect(node.store.state.nodeProbes.count == 1, "a probe on the connected uplink")
        await world.advance(seconds: 100, step: 5)
        #expect(world.announcesWritten(by: node.port, of: node.address, since: start) == 2, "the probe's first repair")
        await world.shutDown()
    }

    // MARK: A hub deaf past both repairs

    /// The hub restarts and then loses everything the phones write for six minutes (a reference
    /// Transport that takes minutes to become ready): each phone's reconnect announce, its first
    /// probe and repair, its second probe and repair. The phones stay connected (no redial, not
    /// push-registered). The probe goes on asking at its backoff (5, 10, 20, then every 30 minutes),
    /// and because this hub answered a probe before the restart, a probe it does not answer is
    /// repaired again: both phones are reachable within ten minutes of the hub hearing again.
    @Test func afterTheHubRestartsDeafPastBothRepairsTheConnectedPhonesAreReachableAgain() async {
        let world = MessagingWorld()
        let (alice, bob, relay) = await world.pair(on: .throughRelay, reconnectingUplinks: true)
        // Through the launch probe, finely: the hub answers it.
        await world.advance(seconds: 120, step: 5)
        let first = await alice.send("first", to: bob)
        await world.advance(upTo: 60, until: { !alice.outcomes(of: first).isEmpty })
        #expect(alice.outcomes(of: first) == [.confirmed(first)])
        await world.quiet()

        _ = await world.restartRelay(relay!)
        world.hubIsDeaf(to: alice.port, forSeconds: 360)
        world.hubIsDeaf(to: bob.port, forSeconds: 360)
        await world.advance(seconds: 360, step: 5)
        for phone in [alice, bob] {
            #expect(world.hubPath(for: phone) == nil, "the hub heard \(phone.name) after all")
            #expect(phone.store.state.announceProbes[phone.relaySlotID]?.repairs == 2,
                    "\(phone.name): both of the connection's first repairs went unheard")
        }

        let back = await world.advance(upTo: 600, until: {
            world.hubPath(for: alice) != nil && world.hubPath(for: bob) != nil
        })
        #expect(back, "not reachable within ten minutes of the hub hearing again")
        for phone in [alice, bob] {
            #expect(phone.store.state.announceProbes[phone.relaySlotID]?.repairs == 3,
                    "\(phone.name): one more repair on the same connection (no reconnect)")
        }

        let text = alice.text(.tiny, to: bob)
        let hash = await alice.send(text, to: bob)
        await world.advance(upTo: 120, until: { !alice.outcomes(of: hash).isEmpty })
        #expect(alice.outcomes(of: hash) == [.confirmed(hash)])
        #expect(bob.inbox.map(\.content) == ["first", text])
        await world.shutDown()
    }

    /// The bound on that: a hub that never answers a probe (one that answers no path requests at
    /// all) gets the connection's two early repairs and two later ones (ruling R52: two later repairs
    /// that go unanswered, per interface, then none until an answer), and no more, however long the
    /// phone stays connected. The probe itself keeps asking: 75 s after the announce, 75 s after the
    /// first repair, then 5, 10 and 20 minutes after each unanswered one, then every 30 minutes.
    @Test(.comprehensive, .tags(.comprehensive)) func aHubThatNeverAnswersAProbeGetsExactlyFourRepairsInThreeHoursAndNoMoreInADay() async {
        let world = MessagingWorld()
        let alice = world.messenger("alice", on: [.uplink])
        let relay = world.relay()
        await relay.comeOnline()
        world.hubAnswersNoPathRequests(relay)
        await alice.comeOnline()
        let launch = world.announcesSent(by: alice).full
        #expect(launch == 1)
        await world.advance(seconds: 3 * 3600, step: 5)
        // Repairs at 90 and 180 s (early), 495 and 1110 s (later).
        #expect(world.announcesSent(by: alice).full == launch + 4, "two early and two later repairs")
        #expect(alice.store.state.announceProbes[alice.relaySlotID]?.repairs == 4)
        // Probes at 75, 165, 480, 1095, 2310, 4125, 5940, 7755 and 9570 s.
        #expect(world.probesSent(by: alice) == 9, "the probe keeps asking")
        await world.advance(seconds: 21 * 3600, step: 600)
        #expect(world.announcesSent(by: alice).full == launch + 4, "and no more in a day")
        await world.shutDown()
    }

    /// Ruling R52, from the app's integration run: the hub restarts 60 s after our launch, before it
    /// ever answered a probe of ours, and is deaf for 200 s, past both early repairs. The later
    /// phase repairs it although it has never answered (two later repairs per interface until an
    /// answer): both phones are reachable within ten minutes of the hub hearing again, with no
    /// further reconnect.
    @Test func aHubThatRestartsBeforeItEverAnsweredAndStaysDeafIsStillRepairedByTheLaterPhase() async {
        let world = MessagingWorld()
        let (alice, bob, relay) = await world.pair(on: .throughRelay, reconnectingUplinks: true)
        await world.advance(seconds: 55, step: 5)                 // 60 s after launch, before the probe
        #expect(alice.store.state.announceProbes[alice.relaySlotID]?.echoed == false)
        _ = await world.restartRelay(relay!)
        world.hubIsDeaf(to: alice.port, forSeconds: 200)
        world.hubIsDeaf(to: bob.port, forSeconds: 200)
        await world.advance(seconds: 200, step: 5)
        for phone in [alice, bob] {
            #expect(world.hubPath(for: phone) == nil, "the hub heard \(phone.name) after all")
        }
        let back = await world.advance(upTo: 600, until: {
            world.hubPath(for: alice) != nil && world.hubPath(for: bob) != nil
        })
        #expect(back, "not reachable within ten minutes of the hub hearing again")
        let text = alice.text(.tiny, to: bob)
        let hash = await alice.send(text, to: bob)
        await world.advance(upTo: 120, until: { !alice.outcomes(of: hash).isEmpty })
        #expect(alice.outcomes(of: hash) == [.confirmed(hash)])
        await world.shutDown()
    }

    /// A hub that answered the launch probe and then never answers another path request (it still
    /// routes: reconfigured as non-transport, or dropping unstamped requests). A day connected: the
    /// connection's two repairs, two more (it had answered), then only the 30-minute probe. Without
    /// the stop this was a full, flooded announce every 30 minutes (49 a day).
    @Test func aHubThatAnsweredOnceThenNeverAgainGetsAtMostFourRepairsADay() async {
        let world = MessagingWorld()
        let alice = world.messenger("alice", on: [.uplink])
        let relay = world.relay()
        await relay.comeOnline()
        await alice.comeOnline()
        await world.advance(seconds: 240, step: 5)
        #expect(alice.store.state.announceProbes[alice.relaySlotID]?.echoed == true)
        let before = world.announcesSent(by: alice).full
        world.hubAnswersNoPathRequests(relay)
        await world.advance(seconds: 24 * 3600, step: 600)
        #expect(world.announcesSent(by: alice).full == before + 4, "two early and two later repairs, then none")
        #expect(world.probesSent(by: alice) > 45, "still asking every 30 minutes")
        await world.shutDown()
    }

    // MARK: A hub that forgets idle clients (MODELLED from reference RNS 1.6; evidence about the MODEL)

    /// Two clients idle behind a hub that forgets a path nothing was routed along 1 h 45 min after
    /// its announce (`RelayHub.forgetsUnusedPaths`, modelled from reading Transport.py's
    /// `UNUSED_PATH_LINGER`, not reproduced against a real rnsd).
    private func idleBehindAForgetfulHub(_ world: MessagingWorld, bobQuiet: Bool) async -> (alice: Messenger, bob: Messenger) {
        let alice = world.messenger("alice", on: [.uplink])
        let bob = world.messenger("bob", on: [.uplink], quietAnnounces: bobQuiet)
        let relay = world.relay()
        relay.forgetsUnusedPaths(after: 60 * 60 * 1.75)
        await relay.comeOnline()
        await world.bringOnline(alice, bob)
        await world.advance(seconds: 240, step: 5)
        return (alice, bob)
    }

    /// Bob's host allows quiet announces on his uplink. Every 90 minutes of connection the library
    /// sends one quiet announce there, which the hub adopts as a fresh path (RNS 1.6 Transport.py
    /// :2517-2521, :2726; PATH_RESPONSE is exempt from the rate limit, :2584), so the path never
    /// reaches 1 h 45 min unused. Three idle hours: the hub still knows him, he sent no full announce
    /// beyond his launch, and alice's message arrives.
    @Test func anIdleClientThatMayAnnounceQuietlyKeepsItsHubPathWithoutAFullAnnounce() async {
        let world = MessagingWorld()
        let (alice, bob) = await idleBehindAForgetfulHub(world, bobQuiet: true)
        let before = world.announcesSent(by: bob)
        await world.advance(seconds: 3 * 3600, step: 600)
        #expect(world.hubKnows(bob), "the hub forgot idle bob")
        let after = world.announcesSent(by: bob)
        #expect(after.full == before.full, "no full announce beyond the launch")
        #expect(after.quiet == before.quiet + 2, "one quiet announce per 90 minutes of connection")

        let text = alice.text(.tiny, to: bob)
        let hash = await alice.send(text, to: bob)
        await world.advance(upTo: 120, until: { !alice.outcomes(of: hash).isEmpty })
        #expect(alice.outcomes(of: hash) == [.confirmed(hash)])
        #expect(bob.inbox.map(\.content) == [text])
        await world.shutDown()
    }

    /// Bob's host does not allow quiet announces. The hub forgets him 1 h 45 min after each
    /// announce; the library times one probe 60 s after that (`LXMFNode.cullProbeDelay`, from the
    /// last full announce it sent there), finds the hub silent and repairs (one full announce). So
    /// he is unreachable for about 75 s after each cull (60 s to the probe, 15 s window), and each
    /// cull costs exactly one full announce. Six idle hours, then a message.
    @Test(.comprehensive, .tags(.comprehensive)) func anIdleClientThatMayNotAnnounceQuietlyIsRelearnedWithinTwoMinutesOfACull() async {
        let world = MessagingWorld()
        let (alice, bob) = await idleBehindAForgetfulHub(world, bobQuiet: false)
        let start = world.announcesSent(by: bob)
        var culls = 0
        var longestGap = 0
        var forgottenSince: Int?
        for _ in 0..<(6 * 360) {
            await world.advance(seconds: 10, step: 10)
            let t = Int(world.elapsed.components.seconds)
            if world.hubKnows(bob) {
                if let since = forgottenSince { longestGap = max(longestGap, t - since) }
                forgottenSince = nil
            } else if forgottenSince == nil {
                forgottenSince = t
                culls += 1
            }
        }
        // A cull near the end: let its repair land (within the same bound).
        if let since = forgottenSince {
            let relearned = await world.advance(upTo: 120, until: { world.hubKnows(bob) })
            #expect(relearned, "bob was not relearned after the last cull")
            longestGap = max(longestGap, Int(world.elapsed.components.seconds) - since)
        }
        #expect(culls >= 2, "the hub forgot bob \(culls) times in six hours")
        // 75 s, sampled every 10 s.
        #expect(longestGap <= 90, "unreachable for \(longestGap) s after a cull")
        let sent = world.announcesSent(by: bob)
        #expect(sent.full == start.full + culls, "one full repair per cull, nothing periodic")
        #expect(sent.quiet == start.quiet)

        let text = alice.text(.tiny, to: bob)
        let hash = await alice.send(text, to: bob)
        await world.advance(upTo: 120, until: { !alice.outcomes(of: hash).isEmpty })
        #expect(alice.outcomes(of: hash) == [.confirmed(hash)])
        #expect(bob.inbox.map(\.content) == [text])
        await world.shutDown()
    }

    // MARK: A standalone propagation node behind a restarted hub

    /// Two phones and a propagation node behind one hub, every uplink redialing after a drop; the
    /// phones' hosts announce on reconnect, the node's host never sends anything after launch.
    private func aStandaloneNodeBehindTheHub(_ world: MessagingWorld, nodeHostReenables: Bool = false)
        async -> (alice: Messenger, bob: Messenger, node: PropagationHost, relay: RelayHub) {
        let alice = world.messenger("alice", on: [.uplink], ratchets: true, reconnectingUplinks: true)
        let bob = world.messenger("bob", on: [.uplink], ratchets: true, reconnectingUplinks: true)
        let node = world.propagationHost("node", on: [.uplink], reconnectingUplinks: true,
                                         reenablesNodeModeOnReconnect: nodeHostReenables)
        let relay = world.relay()
        await relay.comeOnline()
        await world.bringOnline(alice, bob)
        await node.comeOnline()
        await world.advance(seconds: 5)
        await alice.usePropagationNode(node)
        await bob.usePropagationNode(node)
        await world.quiet()
        return (alice, bob, node, relay)
    }

    /// The hub restarts and forgets every route. The phones' hosts announce on their reconnect; the
    /// node's host (a standalone `LXMFServiceNode`) does not. The node announced under 30 minutes
    /// ago, so its reconnect sends nothing at once; 75 s after it the library asks the hub for a
    /// path to the node's propagation destination, gets no answer, and announces it there. The hub
    /// relearns the node within two minutes, and a message to a phone that is off is stored there
    /// and collected once.
    @Test func afterTheHubRestartsAStandaloneNodeIsRelearnedAndStoresAMessageToAPhoneThatIsOff() async {
        let world = MessagingWorld()
        let (alice, bob, node, relay) = await aStandaloneNodeBehindTheHub(world)
        #expect(world.hubHoldsPath(to: node.address))

        _ = await world.restartRelay(relay)
        let relearned = await world.advance(upTo: 120, until: { world.hubHoldsPath(to: node.address) })
        #expect(relearned, "the new hub has not relearned the node")

        world.unplug(bob.port)
        let hash = await alice.send("for later", to: bob, fallbackToPropagation: true)
        await world.advance(upTo: 600, until: { !alice.outcomes(of: hash).isEmpty })
        #expect(alice.outcomes(of: hash) == [.acceptedByPropagationNode(hash)])
        #expect(node.storedCount == 1)

        world.plug(bob.port)
        await bob.sync()
        await world.advance(upTo: 120, until: { !bob.inbox.isEmpty })
        #expect(bob.inbox.map(\.content) == ["for later"])
        #expect(bob.inbox.allSatisfy { $0.method == .propagated && $0.validated })
        await world.advance(seconds: 90, step: 5)
        #expect(bob.inbox.count == 1)
        await world.shutDown()
    }

    /// Review I1: rnsd drops everything for its first minute after a restart, so an announce at the
    /// reconnect would be lost. The node's probe (75 s after the connect) and its repair are not:
    /// the hub knows the node again within five minutes.
    @Test(.comprehensive, .tags(.comprehensive)) func aStandaloneNodeIsRelearnedWithinFiveMinutesWhenTheRestartedHubIsDeafForItsFirstMinute() async {
        let world = MessagingWorld()
        let (_, _, node, relay) = await aStandaloneNodeBehindTheHub(world)
        _ = await world.restartRelay(relay)
        world.hubIsDeaf(to: node.port, forSeconds: 60)
        let relearned = await world.advance(upTo: 300, until: { world.hubHoldsPath(to: node.address) })
        #expect(relearned, "the hub did not relearn the node within five minutes")
        await world.shutDown()
    }

    /// A node that last announced over 30 minutes ago announces at once when its interface
    /// connects: the hub knows it again well before the probe would have gone (75 s).
    @Test(.comprehensive, .tags(.comprehensive)) func aStandaloneNodeAnnouncesAtOnceOnAConnectThirtyMinutesAfterItsLastAnnounce() async {
        let world = MessagingWorld()
        let (_, _, node, relay) = await aStandaloneNodeBehindTheHub(world)
        await world.advance(seconds: 31 * 60, step: 60)
        let restartedAt = world.elapsed
        _ = await world.restartRelay(relay)
        await world.advance(seconds: 10, step: 5)
        #expect(world.hubHoldsPath(to: node.address), "no connect announce")
        #expect(world.announcesWritten(by: node.port, of: node.address, since: restartedAt) == 1)
        await world.shutDown()
    }

    /// Review I2: a node whose uplink reconnects every 30 s for ten minutes. A connect announces
    /// only when the last announce there is 30 minutes old, and a connection this short never
    /// reaches its probe: the first reconnect (31 minutes after launch) announces, the other 19 send
    /// nothing. Bound: one connect announce per interface per 30 minutes, plus at most two probe
    /// repairs per connection.
    @Test func aNodeWhoseUplinkReconnectsTwentyTimesInTenMinutesAnnouncesOnce() async {
        let world = MessagingWorld()
        let (_, _, node, _) = await aStandaloneNodeBehindTheHub(world)
        await world.advance(seconds: 31 * 60, step: 60)
        let start = world.elapsed
        for _ in 0..<20 {
            world.dropSocket(of: node.port)
            await world.advance(seconds: 30, step: 5)
        }
        #expect(world.announcesWritten(by: node.port, of: node.address, since: start) == 1)
        #expect(world.hubHoldsPath(to: node.address))
        await world.shutDown()
    }

    /// The node's host also enables node mode again on every reconnect, as ReTiCAMsgr does for its
    /// own node mode. Over 30 minutes after the last announce: the library's connect announce goes
    /// out and the host's enable adds none on that interface, ONE announce, not two.
    @Test(.comprehensive, .tags(.comprehensive)) func aNodeWhoseHostAlsoEnablesNodeModeOnReconnectAnnouncesOncePerConnection() async {
        let world = MessagingWorld()
        let (_, _, node, relay) = await aStandaloneNodeBehindTheHub(world, nodeHostReenables: true)
        await world.advance(seconds: 31 * 60, step: 60)
        let restartedAt = world.elapsed
        _ = await world.restartRelay(relay)
        await world.advance(seconds: 60, step: 5)
        #expect(world.hubHoldsPath(to: node.address))
        #expect(world.announcesWritten(by: node.port, of: node.address, since: restartedAt) == 1)
        await world.shutDown()
    }

    /// The same host, reconnecting within 30 minutes of the last announce: neither the connect nor
    /// the host's enable announces on that interface; the probe's repair re-teaches the restarted
    /// hub, one announce in all.
    @Test(.comprehensive, .tags(.comprehensive)) func aNodeWhoseHostAlsoEnablesNodeModeSendsNothingAtAConnectWithinThirtyMinutes() async {
        let world = MessagingWorld()
        let (_, _, node, relay) = await aStandaloneNodeBehindTheHub(world, nodeHostReenables: true)
        let restartedAt = world.elapsed
        _ = await world.restartRelay(relay)
        await world.advance(seconds: 60, step: 5)
        #expect(world.announcesWritten(by: node.port, of: node.address, since: restartedAt) == 0)
        let relearned = await world.advance(upTo: 120, until: { world.hubHoldsPath(to: node.address) })
        #expect(relearned)
        #expect(world.announcesWritten(by: node.port, of: node.address, since: restartedAt) == 1)
        await world.shutDown()
    }

    /// With node mode on and no reconnect, the library re-announces the propagation destination
    /// every six hours, as lxmd does with its default configuration (`[propagation]
    /// announce_interval = 360`, lxmd.py:986-989, run by its job loop, :489-493): a hub that lost
    /// the node without the node's socket dropping relearns it within six hours. Node mode off
    /// stops it.
    @Test(.comprehensive, .tags(.comprehensive)) func aNodeReannouncesEverySixHours() async {
        let world = MessagingWorld()
        let node = world.propagationHost("node", on: [.uplink])
        let relay = world.relay()
        await relay.comeOnline()
        await node.comeOnline()
        let launched = world.elapsed
        await world.advance(seconds: 6 * 3600 - 60, step: 600)
        #expect(world.announcesWritten(by: node.port, of: node.address, since: launched) == 1)
        await world.advance(seconds: 120, step: 5)
        #expect(world.announcesWritten(by: node.port, of: node.address, since: launched) == 2)
        await world.advance(seconds: 6 * 3600, step: 600)
        #expect(world.announcesWritten(by: node.port, of: node.address, since: launched) == 3)
        // Node mode off: the unpeer announce, then nothing periodic.
        await node.store.send(.setNodeMode(false))
        await world.settle()
        let off = world.elapsed
        await world.advance(seconds: 7 * 3600, step: 600)
        #expect(world.announcesWritten(by: node.port, of: node.address, since: off) == 1)
        await world.shutDown()
    }

    /// The hub swallows everything alice writes for over a minute while her socket and her link to
    /// the node stay up. A short message (one link packet to the node) loses every proof in that
    /// time. Each lost proof is charged once: the link packet's receipt timeout closes the node link
    /// (reference `__link_packet_timed_out`, LXMessage.py:638-643), and the copy is sent again when
    /// the link is reopened. Before, the receipt timeout charged a second attempt on top of the
    /// retry timer's, so the copy ran out of its five attempts in about 30 s and the message
    /// failed, where a long message survived the same outage.
    ///
    /// The margin is small, by design of the constants and not of this test: the 85 s outage is
    /// about 5 s short of the node's establishment budget. With 90 s the short message fails (the
    /// reopened link's requests are lost, and the budget gives up), as the test below pins. A timing
    /// change that flips this one should be read against that limit before it is called a regression.
    @Test func aShortStoredMessageSurvivesAMinuteInWhichTheHubSwallowsEverything() async {
        let world = MessagingWorld()
        let net = await world.production()
        let (alice, bob, node) = (net.alice, net.bob, net.node)

        world.unplug(bob.port)
        let first = await alice.send("first", to: bob, fallbackToPropagation: true)
        await world.advance(upTo: 600, until: { !alice.outcomes(of: first).isEmpty })
        #expect(alice.outcomes(of: first) == [.acceptedByPropagationNode(first)])
        #expect(node.storedCount == 1)
        // Past the announce probe, and the first message's direct copy has given up. The link to
        // the node is still open (it idles out after 600 s).
        await world.advance(seconds: 120, step: 5)
        #expect(alice.hasActiveLink(to: node.address))

        let outageStart = world.elapsed
        world.hubIsDeaf(to: alice.port, forSeconds: 85)
        let second = await alice.send("second", to: bob, fallbackToPropagation: true)
        let key = LXMFRouter.DeliveryKey.propagated(second)
        // The direct copy stalls (three attempts) and the copy for the node goes out on the open link.
        let handedOff = await world.advance(upTo: 30, until: { alice.store.state.router.pendingDeliveries[key] != nil })
        #expect(handedOff)
        #expect(alice.hasActiveLink(to: node.address), "the copy went out as a link packet on the open link")
        let handedOffAfter = (world.elapsed - outageStart).components.seconds
        #expect(handedOffAfter <= 25, "at least a minute of the outage is left")

        // Until the hub hears alice again: everything she sends the node is lost.
        let left = Int(85 - (world.elapsed - outageStart).components.seconds) - 1
        await world.advance(seconds: left, step: 5)
        #expect(alice.outcomes(of: second).isEmpty, "the message has not failed")
        // Two sends, two charges: the hand-over and the retry 10 s later, still on the open link.
        // The first packet's receipt timeout then closed the link, and a copy is charged nothing
        // while its node link is being reopened.
        #expect(alice.store.state.router.pendingDeliveries[key]?.attempts == 2)

        await world.advance(upTo: 300, until: { !alice.outcomes(of: second).isEmpty })
        #expect(alice.outcomes(of: second) == [.acceptedByPropagationNode(second)])
        #expect(node.storedCount == 2)

        world.plug(bob.port)
        await bob.sync()
        await world.advance(upTo: 120, until: { bob.inbox.count >= 2 })
        #expect(bob.inbox.map(\.content).sorted() == ["first", "second"])
        #expect(bob.inbox.allSatisfy { $0.method == .propagated && $0.validated && $0.from == alice.address })

        await world.advance(seconds: 90, step: 5)
        #expect(bob.inbox.count == 2)
        #expect(alice.outcomes(of: first) == [.acceptedByPropagationNode(first)])
        #expect(alice.outcomes(of: second) == [.acceptedByPropagationNode(second)])
        #expect(node.storedCount == 2)
        await world.shutDown()
    }

    /// The limit of the scenario above, pinned as it behaves. Five seconds more of silence than a
    /// message survives, it fails, and it fails by the node's establishment budget (the reopened
    /// link's requests and path requests are lost too, and the sixth step gives up), not by running
    /// out of attempts. Measured 2026-11-18, outage counted from the send: a short message survives
    /// 85 s and fails at 90 s; a long one (2000 bytes packed, a Resource) survives 90 s and fails at
    /// 95 s. Pinned at the short message's 90 s and the long message's 100 s.
    @Test(.comprehensive, .tags(.comprehensive), arguments: [(MessageSize.tiny, 90), (MessageSize.resource, 100)])
    func aStoredMessageFailsByTheNodesEstablishmentBudgetWhenTheHubSwallowsEverythingForLonger(
        size: MessageSize, outage: Int
    ) async {
        let world = MessagingWorld()
        let net = await world.production()
        let (alice, bob, node) = (net.alice, net.bob, net.node)

        world.unplug(bob.port)
        let first = await alice.send("first", to: bob, fallbackToPropagation: true)
        await world.advance(upTo: 600, until: { !alice.outcomes(of: first).isEmpty })
        #expect(alice.outcomes(of: first) == [.acceptedByPropagationNode(first)])
        await world.advance(seconds: 120, step: 5)
        #expect(alice.hasActiveLink(to: node.address))

        world.hubIsDeaf(to: alice.port, forSeconds: outage)
        let second = await alice.send(alice.text(size, to: bob), to: bob, fallbackToPropagation: true)
        let key = LXMFRouter.DeliveryKey.propagated(second)
        var mostAttempts = 0
        await world.advance(upTo: 600, until: {
            mostAttempts = max(mostAttempts, alice.store.state.router.pendingDeliveries[key]?.attempts ?? 0)
            return !alice.outcomes(of: second).isEmpty
        })
        #expect(alice.outcomes(of: second) == [.failed(second)])
        #expect(mostAttempts > 0, "the copy for the node was handed over")
        #expect(mostAttempts < LXMFDelivery.maxAttempts, "it failed with attempts left: by the node's establishment budget")
        #expect(node.storedCount == 1)

        await world.advance(seconds: 90, step: 5)
        #expect(alice.outcomes(of: second) == [.failed(second)], "nothing more was reported")
        #expect(node.storedCount == 1)
        await world.shutDown()
    }
}
