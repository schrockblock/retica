import Testing
import Foundation
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCATransport

// A message I send arrives by whichever interface currently reaches the recipient, and a path that
// stopped working does not block the others. The pair here is AutoInterface (the LAN) and the hub
// TCP uplink.
//
// Topology for every scenario: alice and bob on [.uplink, .lan], one relay, one propagation node on
// the relay, both clients using the node, `fallbackToPropagation: true`. Each scenario first asserts
// its starting route, so a setup that silently routes by the other medium fails instead of passing.
//
// Outcomes: `LXMFNode` may report two successes for one message, `deliveryConfirmed` and
// `propagationAccepted`, when the fallback copy was already handed to the node before the delivery
// copy was confirmed (its documented contract, LXMFNode.swift:574-582). An "arrives" scenario
// therefore asserts that the message was confirmed and never failed, not that confirmed was the
// only outcome.
//
// Times are virtual seconds from the send. Each pinned bound is the measured time, and its comment
// names the timer that sets it. A bound over 60 s for a recipient the hub reaches throughout would
// be a finding.

/// IS-1's cause, shared by every IS-1 string: four differences from reference named by the final
/// review (F2), and a fifth, (e), found by a simulated fix in the final-review fix wave. A fix that
/// only culls the route (with its announce blobs) and clears knownPaths, without (c) to (e), still
/// misses two bounds, and those wrappers staying recorded while the others surface is a correct
/// failure, because reference meets them: just-left, its first pathless retry is the 30 s attempt
/// and the 7 s wait puts the resend at 37 s [ran, simulated fix], past 32 s (reference: (d));
/// long ago, the send asks for no path until the 10 s retry, then waits 7 s: 17 s [ran], past 5 s
/// (reference: (e)).
private let staleLANCause = """
    (a) ReTiCA never removes a route whose interface went (Transport.swift:1411-1427), where \
    reference RNS culls it within 5 s (Transport.py:1141-1144, tables_cull_interval :345); \
    (b) the router's knownPaths is never told that Transport dropped a route: Transport has no \
    path-removed delegate (Transport.swift:785-840), and its age-only expiry sweep deletes learned \
    rows and tells nobody either (Transport.swift:2207-2223), so the opportunistic retry resends on \
    the held route and asks for no path while knownPaths holds bob (LXMFRouter.swift:1147-1155), \
    where reference asks Transport.has_path at every attempt (LXMRouter.py:3111); Transport sends \
    each copy into the departed LAN peer (Transport.swift:1307) or, once that interface is gone, \
    fails it .interfaceUnavailable (:1275-1278), or .notLearned once the route is gone \
    (:1271-1273), and nothing consumes that .sendFailed (TransportEndpoint.swift:710-711); \
    (c) a pathless retry waits out the whole 7 s even when its path is answered at once \
    (LXMFRouter.swift:1150-1151; .learnedPath releases only a direct link awaiting a path, \
    :1753-1762), where reference sends on the next 4 s pass (attempt_due, LXMRouter.py:2014); \
    (d) for a peer that left seconds ago, reference's time comes from dropping and rediscovering a \
    path two attempts were sent on (LXMRouter.py:3120-3135), not from the cull; (e) an opportunistic \
    send to a destination the router holds no path for is handed to Transport anyway (which fails \
    it .notLearned, Transport.swift:1271-1273) and asks for no path until its 10 s retry \
    (LXMFRouter.swift:1383-1392), where reference asks at once \
    (LXMRouter.py:2105-2108), which is what meets the long-ago bound; so a fix needs to drop routes \
    whose interface went (with their announce blobs, or the hub's replayed answer is taken as seen \
    and dropped, Transport.swift:1758-1783), clear knownPaths for them (or have the router consult \
    Transport), release a pathless retry when its path is answered, rediscover after two attempts \
    on the same path, and ask for an unknown path at the send
    """

/// IS-1: what the person sees, and why (see the Task 2 report).
private let staleLANShortMessage = """
    IS-1: a short message to bob, who is on the hub throughout, is only stored on the node (at 20 s) \
    and never reaches him directly. Cause: \(staleLANCause)
    """

/// IS-1 seen in the route itself, either size: a minute after alice evicted bob's LAN peer, her
/// route to him is still the LAN's. Reference has culled it 5 s after the eviction. This is the
/// state the other IS-1 wrappers start from, so it is wrapped rather than required: a fix that
/// culls the route makes this wrapper surface ("Known issue was not recorded") instead of
/// stopping the test before the others run (final review F1).
private let staleLANRouteKept = """
    IS-1 (route): a minute after alice evicted bob's LAN peer, her route to bob is still the LAN's; \
    ReTiCA never removes a route whose interface went (Transport.swift:1411-1427), where reference \
    RNS culls it within 5 s of the interface going (Transport.py:1141-1144, tables_cull_interval \
    :345; the AutoInterface peer is removed from Transport at its timeout, AutoInterface.py:687-703)
    """

/// The IS-1 route expectation, wrapped for every size.
@MainActor private func expectRouteCulled(_ body: () -> Void) {
    withKnownIssue(Comment(rawValue: staleLANRouteKept)) { body() }
}

/// One expectation of an IS-1 scenario, wrapped as the known issue for `.tiny` only. Each
/// expectation gets its own wrapper, so a fix that makes any one of them pass fails the test (the
/// known issue is no longer recorded) instead of hiding behind the others that still fail.
@MainActor private func expectIS1(_ size: MessageSize, _ body: () -> Void) {
    withKnownIssue(Comment(rawValue: staleLANShortMessage)) { body() } when: { size == .tiny }
}

/// IS-1, its push manifestation (the user's reported bug): what is lost, and why (see the Task 3
/// report). Comes off when the fix for stale LAN paths lands.
///
/// What it costs, narrowed to the evidence: the packet itself is never pushed, and alice is never
/// shown "delivered". The message still reaches bob through the node copy stored at 20 s:
/// ReTiCAMsgr syncs from the propagation node on every hub (TCP-client) connect, so on opening
/// the app (AppFeature.swift:2021-2026, :343, app abfea3a); and rns-push sends a "propagated
/// arrival" push if its `propagation_store` watcher watches that node's lxmd store
/// (interface.py:397-399, store_watch.py:11-12, dispatcher.py:71-74, :91-92, :147-151), which is
/// unverified for the deployed hub. Neither is modelled here: `foreground(injecting:)` does not
/// sync, so bob's empty inbox after opening the app is partly the harness.
private let staleLANToSleepingPhone = """
    IS-1 (push): a short message to bob, whose phone is asleep (off the LAN, hub socket closed, \
    the hub holding his dormant slot), never reaches the hub, so the packet is never pushed and \
    alice is never told it was delivered; it falls back to the node (stored at 20 s), from which \
    bob gets it on his next sync or a propagated-arrival push if the hub watches that node \
    (neither modelled here). In reference the hub's answer to the path request routes the \
    message to the push interface. Cause: \(staleLANCause)
    """

/// One expectation of the reported-bug scenario's `.tiny` case, wrapped as IS-1 (push). Each gets its
/// own wrapper, so a fix that makes any one pass fails the test instead of hiding behind the others.
@MainActor private func expectStaleToSleeping(_ body: () -> Void) {
    withKnownIssue(Comment(rawValue: staleLANToSleepingPhone)) { body() }
}

@Suite(.timeLimit(.minutes(20))) @MainActor struct InterfaceSwitchingTests {

    /// The production network with both clients on the LAN and the uplink, quiet.
    private func network(beforeLaunch: (MessagingWorld, Messenger, Messenger) -> Void = { _, _, _ in })
        async -> (world: MessagingWorld, net: ProductionNetwork) {
        let world = MessagingWorld()
        let net = await world.production(clientMedia: [.uplink, .lan],
                                         beforeLaunch: { alice, bob in beforeLaunch(world, alice, bob) })
        await world.quiet()
        return (world, net)
    }

    /// The `auto:` interfaces (one per LAN peer) the node's Transport holds.
    private func autoInterfaces(of node: Messenger) -> Int {
        node.store.state.endpoint.transport.interfaces.keys.filter { $0.rawValue.hasPrefix("auto:") }.count
    }

    /// What one send came to.
    private struct Sent {
        let hash: Data
        /// Virtual time from the send until `until` held; nil when it never did within the wait.
        let took: Duration?
        /// `recipient.arrivalMark` at the send.
        let mark: Int
    }

    /// Alice sends `size` to `recipient`, and the world runs until the app is told the message was
    /// confirmed, up to `upTo` seconds (well past the 60 s that would be a finding).
    private func sendUntilConfirmed(_ size: MessageSize, from alice: Messenger, to recipient: Messenger,
                                    in world: MessagingWorld, upTo: Int = 120) async -> Sent {
        await send(size, from: alice, to: recipient, in: world, upTo: upTo) { alice.outcomes(of: $0).isConfirmed($0) }
    }

    private func send(_ size: MessageSize, from alice: Messenger, to recipient: Messenger,
                      in world: MessagingWorld, upTo: Int, until done: @escaping (Data) -> Bool) async -> Sent {
        let mark = recipient.arrivalMark
        let start = world.elapsed
        let hash = await alice.send(alice.text(size, to: recipient), to: recipient, fallbackToPropagation: true)
        let held = await world.advance(upTo: upTo, until: { done(hash) })
        return Sent(hash: hash, took: held ? world.elapsed - start : nil, mark: mark)
    }

    private func seconds(_ d: Duration?) -> String {
        guard let d else { return "never" }
        return "\(Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18) s"
    }

    // MARK: The first path goes down cleanly (the interface reports down)

    /// Alice's LAN stops cleanly, so her LAN route to bob is stranded at once and she is told; bob is
    /// still on both. The message goes by the hub. `stopLAN` sends `.auto(.stop)`, as iOS does in the
    /// background; turning the LAN setting off (`.removeAuto`) runs the same `disconnectAllAutoPeers`
    /// (TransportEndpoint.swift:839-840, :855-866), so this covers both.
    @Test(arguments: [MessageSize.tiny, .resource])
    func whenTheSendersLANGoesDownTheMessageGoesByTheHub(size: MessageSize) async throws {
        let (world, net) = await network()
        let (alice, bob) = (net.alice, net.bob)
        try #require(world.routeMedium(from: alice, to: bob) == .lan)

        await world.stopLAN(alice)
        try #require(autoInterfaces(of: alice) == 0, "alice's LAN peers went down at alice")

        let sent = await sendUntilConfirmed(size, from: alice, to: bob, in: world)
        print("MEASURE whenTheSendersLANGoesDown \(size) took \(seconds(sent.took)) outcomes \(alice.outcomes(of: sent.hash))")
        // `.resource`: 0 s, no timer. The link's stale-route gate fails at once (`.pathStale`,
        // TransportEndpoint.swift:426), the router parks and asks for a path, and the hub's answer
        // re-homes the stranded route (Transport.swift:1761-1773) in the same instant; the park's
        // own timer (`pathRequestWaitSeconds`, 7 s) never runs out.
        // `.tiny` (IS-1): the bound is reference's worst case, not a measurement. The first copy goes
        // into the dead interface; reference culls the route within 5 s (RNS Transport.py:1141-1144,
        // `tables_cull_interval` 5 s :345). LXMF's outbound pass runs on a fixed 4 s cadence
        // (`jobs`, LXMRouter.py:978-983; `PROCESSING_INTERVAL`, :38), not timed from the send, so
        // the retry after `DELIVERY_RETRY_WAIT` (10 s, :39) runs on the first pass after 10 s, in
        // (10, 14] s; it finds no path and asks for one (:3113-3118); the hub answers at once and
        // the message goes on the next pass, which an answered path makes due (`attempt_due`,
        // :2014), in (14, 18] s. About 16-17 s typically, 18 s at worst.
        let bound: Duration = size == .tiny ? .seconds(18) : .seconds(1)
        expectIS1(size) { #expect(alice.outcomes(of: sent.hash).isConfirmed(sent.hash)) }
        expectIS1(size) { #expect(bob.inbox.count == 1) }
        expectIS1(size) { #expect(bob.arrivalMedia(since: sent.mark) == [.uplink], "it travelled by the hub") }
        expectIS1(size) { #expect((sent.took ?? .seconds(9999)) <= bound) }

        await world.advance(seconds: 90, step: 5)
        expectIS1(size) { #expect(bob.inbox.count == 1, "once") }
        #expect(!alice.outcomes(of: sent.hash).contains(.failed(sent.hash)))
        await world.shutDown()
    }

    /// The opposite direction: alice's hub socket drops and stays down; bob is still on the LAN.
    @Test(arguments: [MessageSize.tiny, .resource])
    func whenTheSendersHubSocketDropsTheMessageGoesByTheLAN(size: MessageSize) async throws {
        let (world, net) = await network()
        let (alice, bob, node) = (net.alice, net.bob, net.node)
        try #require(world.routeMedium(from: alice, to: bob) == .lan)

        world.dropUplink(of: alice, redialable: false)
        await world.advance(seconds: 2)
        try #require(alice.store.state.endpoint.transport.interfaces[alice.relaySlotID] == nil,
                     "alice's hub interface is down")

        let start = world.elapsed
        let sent = await sendUntilConfirmed(size, from: alice, to: bob, in: world)
        print("MEASURE whenTheSendersHubSocketDrops \(size) took \(seconds(sent.took)) outcomes \(alice.outcomes(of: sent.hash))")
        #expect(alice.outcomes(of: sent.hash) == [.confirmed(sent.hash)])
        #expect(bob.inbox.count == 1)
        #expect(bob.arrivalMedia(since: sent.mark) == [.lan], "it travelled by the LAN")
        #expect(!alice.hadToLookForRecipient(of: sent.hash), "the app never showed \"Looking for them\"")
        #expect(world.pathRequestsSent(by: alice, for: bob.address, since: start) == 0,
                "the LAN route alice held was enough: she never asked for another")
        // 0 s, no timer: the LAN route is live and the first transmission arrives.
        #expect((sent.took ?? .seconds(9999)) <= .seconds(1))

        await world.advance(seconds: 90, step: 5)
        #expect(bob.inbox.count == 1, "once")
        #expect(node.storedCount == 0, "nothing was stored on the node")
        await world.shutDown()
    }

    // MARK: The first path is up but the peer has left it (no interface-down event at the sender)

    /// Bob leaves the LAN and alice sends at once, while her AutoInterface still holds bob as a peer
    /// (inside the 22 s peering timeout). Bob is on the hub the whole time.
    @Test(arguments: [MessageSize.tiny, .resource])
    func aRecipientWhoLeftTheLANButIsOnTheHubStillGetsTheMessage(size: MessageSize) async throws {
        let (world, net) = await network()
        let (alice, bob) = (net.alice, net.bob)
        try #require(world.routeMedium(from: alice, to: bob) == .lan)

        world.leaveLAN(bob)
        let sent = await sendUntilConfirmed(size, from: alice, to: bob, in: world)
        print("MEASURE aRecipientWhoLeftTheLANButIsOnTheHub \(size) took \(seconds(sent.took)) outcomes \(alice.outcomes(of: sent.hash))")
        // `.resource`: 30 s = two link establishment timeouts (`LinkTiming.defaultEstablishmentTimeout`,
        // 15 s, LinkTiming.swift:14). The first link request goes into the LAN; at 15 s it times
        // out and the router asks for a path, but bob's LAN peer is still registered (evicted
        // 22-26 s after he left), so the hub's answer, a copy of the announce the LAN route came
        // from, keeps the LAN route (Transport.swift:1804-1808) and the second link goes into the
        // LAN too. It times out at 30 s, after the eviction, and the next answer re-homes the
        // stranded route onto the hub (Transport.swift:1761-1773).
        // `.tiny` (IS-1): 32 s is reference's worst case. Its passes run on a fixed 4 s cadence
        // (`jobs`, LXMRouter.py:978-983), not timed from the send. Its 1st and 2nd copies (0 s,
        // and the first pass after the 10 s retry wait, in (10, 14] s, :38-39) go on the LAN path
        // it still holds (peer timeout 22 s, AutoInterface.py:61); the 3rd attempt, in (20, 28] s,
        // finds either a path two attempts were sent on, which it drops and rediscovers
        // (:3120-3135), or no path (peer evicted and culled), for which it asks (:3113-3118); the
        // hub answers at once and the next pass sends it (:2014), in (24, 32] s. About 28 s
        // typically. The drop-and-rediscover rule, not the cull, is what meets this bound (part (d)
        // of `staleLANCause`).
        expectIS1(size) { #expect(alice.outcomes(of: sent.hash).isConfirmed(sent.hash)) }
        expectIS1(size) { #expect(bob.inbox.count == 1) }
        expectIS1(size) { #expect(bob.arrivalMedia(since: sent.mark) == [.uplink], "it travelled by the hub") }
        expectIS1(size) { #expect((sent.took ?? .seconds(9999)) <= .seconds(32)) }

        await world.advance(seconds: 90, step: 5)
        expectIS1(size) { #expect(bob.inbox.count == 1, "once") }
        #expect(!alice.outcomes(of: sent.hash).contains(.failed(sent.hash)))
        await world.shutDown()
    }

    /// Bob left the LAN a minute ago: alice's AutoInterface has evicted him (22-26 s), so her LAN
    /// route is stranded. Separates "the timeout already fired" from "the timeout still running".
    @Test(arguments: [MessageSize.tiny, .resource])
    func aRecipientWhoLeftTheLANLongAgoGetsTheMessageByTheHub(size: MessageSize) async throws {
        let (world, net) = await network()
        let (alice, bob) = (net.alice, net.bob)
        try #require(world.routeMedium(from: alice, to: bob) == .lan)

        world.leaveLAN(bob)
        await world.advance(seconds: 60, step: 5)
        // The premise is the situation (bob was evicted at alice; the route was the LAN's before he
        // left, above), not the defect: that the route is still the LAN's now is IS-1 itself.
        try #require(autoInterfaces(of: alice) == 0, "alice evicted bob's LAN peer")
        expectRouteCulled { #expect(world.routeMedium(from: alice, to: bob) != .lan, "reference has culled the LAN route by now") }

        let sent = await sendUntilConfirmed(size, from: alice, to: bob, in: world)
        print("MEASURE aRecipientWhoLeftTheLANLongAgo \(size) took \(seconds(sent.took)) outcomes \(alice.outcomes(of: sent.hash))")
        // `.resource`: 0 s, no timer, as when the sender's own LAN went down: the stale-route gate
        // fails the link at once and the hub's answer re-homes the stranded route.
        // `.tiny` (IS-1): the bound is what reference meets. Reference culled the route 5 s after
        // the eviction (RNS Transport.py:1141-1144, :345), so at the send it has no path, asks for
        // one at once (LXMRouter.py:2105-2108), and sends on the next 4 s outbound pass after the
        // hub's answer (`PROCESSING_INTERVAL`, :38; `attempt_due`, :2014). At most about 5 s.
        let bound: Duration = size == .tiny ? .seconds(5) : .seconds(1)
        expectIS1(size) { #expect(alice.outcomes(of: sent.hash).isConfirmed(sent.hash)) }
        expectIS1(size) { #expect(bob.inbox.count == 1) }
        expectIS1(size) { #expect(bob.arrivalMedia(since: sent.mark) == [.uplink], "it travelled by the hub") }
        expectIS1(size) { #expect((sent.took ?? .seconds(9999)) <= bound) }

        await world.advance(seconds: 90, step: 5)
        expectIS1(size) { #expect(bob.inbox.count == 1, "once") }
        #expect(!alice.outcomes(of: sent.hash).contains(.failed(sent.hash)))
        await world.shutDown()
    }

    /// Bob quits: he is on neither medium. The message is stored on the node, never failed.
    @Test(arguments: [MessageSize.tiny, .resource])
    func aRecipientWhoLeftBothIsStoredOnTheNodeNotFailed(size: MessageSize) async throws {
        let (world, net) = await network()
        let (alice, bob, node) = (net.alice, net.bob, net.node)
        try #require(world.routeMedium(from: alice, to: bob) == .lan)

        await world.quit(bob)
        let sent = await send(size, from: alice, to: bob, in: world, upTo: 120) { !alice.outcomes(of: $0).isEmpty }
        print("MEASURE aRecipientWhoLeftBoth \(size) took \(seconds(sent.took)) outcomes \(alice.outcomes(of: sent.hash)) stored \(node.storedCount)")
        #expect(alice.outcomes(of: sent.hash) == [.acceptedByPropagationNode(sent.hash)])
        #expect(node.storedCount == 1)
        // The hand-off to the node comes at the third counted attempt
        // (`LXMFDelivery.propagationFallbackAfterAttempts`, 3). `.tiny`: 20 s, two retry waits
        // (`LXMFDelivery.retryWaitSeconds`, 10 s). `.resource`: 30 s, two link establishment
        // timeouts (15 s, LinkTiming.swift:14) into the LAN peer that is still registered.
        let bound: Duration = size == .tiny ? .seconds(20) : .seconds(30)
        #expect((sent.took ?? .seconds(9999)) <= bound)

        await world.advance(seconds: 1800, step: 30)
        #expect(!alice.outcomes(of: sent.hash).contains(.failed(sent.hash)), "never failed")
        #expect(alice.outcomes(of: sent.hash) == [.acceptedByPropagationNode(sent.hash)])
        #expect(node.storedCount == 1)
        await world.shutDown()
    }

    // MARK: The peer moved to the other interface

    /// Alice knows bob only through the hub (he came up off the LAN). Bob then joins the LAN and his
    /// hub socket drops for good. The message reaches him on the LAN.
    @Test(arguments: [MessageSize.tiny, .resource])
    func aRecipientWhoMovedFromTheHubToTheLANIsReachedOnTheLAN(size: MessageSize) async throws {
        let (world, net) = await network(beforeLaunch: { world, _, bob in world.leaveLAN(bob) })
        let (alice, bob) = (net.alice, net.bob)
        try #require(world.routeMedium(from: alice, to: bob) == .uplink)

        world.rejoinLAN(bob)
        await world.advance(seconds: 10, step: 5)
        world.dropUplink(of: bob, redialable: false)
        await world.advance(seconds: 2)

        let sent = await sendUntilConfirmed(size, from: alice, to: bob, in: world)
        print("MEASURE aRecipientWhoMoved \(size) took \(seconds(sent.took)) outcomes \(alice.outcomes(of: sent.hash))")
        #expect(alice.outcomes(of: sent.hash) == [.confirmed(sent.hash)])
        #expect(bob.inbox.count == 1)
        #expect(bob.arrivalMedia(since: sent.mark) == [.lan], "it travelled by the LAN")
        // 0 s, no timer: bob's host announced on the new LAN peer (ReTiCAMsgr's announce on
        // `.interfaceConnected`), a newer emission than the hub's, so the route was already the LAN's.
        #expect((sent.took ?? .seconds(9999)) <= .seconds(1))

        await world.advance(seconds: 90, step: 5)
        #expect(bob.inbox.count == 1, "once")
        await world.shutDown()
    }

    // MARK: The first path comes back mid-send

    /// Bob leaves the LAN, alice sends, and 3 s later bob is back on the LAN. Delivered once, the
    /// attempts are not spent twice, and no link is left behind.
    @Test(arguments: [MessageSize.tiny, .resource])
    func whenTheLANComesBackMidSendTheMessageArrivesOnce(size: MessageSize) async throws {
        let (world, net) = await network()
        let (alice, bob) = (net.alice, net.bob)
        try #require(world.routeMedium(from: alice, to: bob) == .lan)

        world.leaveLAN(bob)
        let start = world.elapsed
        let mark = bob.arrivalMark
        let hash = await alice.send(alice.text(size, to: bob), to: bob, fallbackToPropagation: true)
        await world.advance(seconds: 3)
        world.rejoinLAN(bob)
        let confirmed = await world.advance(upTo: 120, until: { alice.outcomes(of: hash).isConfirmed(hash) })
        let took = confirmed ? world.elapsed - start : nil
        print("MEASURE whenTheLANComesBack \(size) took \(seconds(took)) outcomes \(alice.outcomes(of: hash)) attempts \(alice.attemptsCounted(for: hash)) onTheWire \(world.packetsSent(by: alice, to: bob.address, since: start)) media \(bob.arrivalMedia(since: mark))")
        #expect(alice.outcomes(of: hash) == [.confirmed(hash)])
        #expect(bob.inbox.count == 1)
        #expect(bob.arrivalMedia(since: mark) == [.lan], "it travelled by the LAN, back before either side evicted the other")
        // Back within 3 s, so neither side ever evicted the other's LAN peer. `.tiny`: 10 s, the
        // first retry wait (`LXMFDelivery.retryWaitSeconds`). `.resource`: 15 s, one link
        // establishment timeout (LinkTiming.swift:14); the hub's answer to the path request that
        // follows keeps the LAN route (Transport.swift:1804-1808), now working again.
        // The same timer is the lower bound: the first attempt went into the gap and was lost, so
        // nothing can be confirmed before the timer that sets the second one. With the fault
        // removed the first attempt is confirmed at once (seen at the 3 s mark) and this fails
        // (final review F3).
        let bound: Duration = size == .tiny ? .seconds(10) : .seconds(15)
        #expect((took ?? .seconds(9999)) <= bound)
        #expect((took ?? .zero) >= bound, "the first attempt went into the gap: confirmed \(seconds(took)) after the send")
        // The attempts are not spent twice. On the wire: exactly two, the one lost in the gap and
        // the one that arrives, as reference makes them (`.tiny`: a lost opportunistic copy, then
        // its retry, LXMRouter.py:3137-3141; `.resource`: a link request that timed out, then a new
        // one, one attempt per link it creates, :3214-3225). Each bound on its own, so each half
        // can fail: fewer than 2 means the fault cost nothing; more than 2 means an attempt was
        // made twice.
        let onTheWire = world.packetsSent(by: alice, to: bob.address, since: start)
        #expect(onTheWire >= 2, "the copy (or link request) lost in the gap was sent: \(onTheWire)")
        #expect(onTheWire <= 2, "nothing was sent twice: \(onTheWire)")
        // What the router counted against the copy's budget (`attemptsCounted` samples after every
        // action, so it sees an attempt that is counted and confirmed inside one drain). `.tiny`:
        // the same two. `.resource`: one. A link copy is charged only for a request made while it
        // is due (R55, `chargeDueLinkCopies`, LXMFRouter.swift:1015-1037), and the second link
        // request, at the first link's 15 s timeout, comes before its retry is due, so it is
        // charged to the destination's establishment budget (`establishAttempts`) instead. Not
        // spent twice means at most two for both sizes: reference's own count. For `.resource`
        // that catches a copy charged above reference's two, not a single extra charge (which
        // would read 2); a doubled link request is caught on the wire above.
        let attempts = alice.attemptsCounted(for: hash)
        if size == .tiny { #expect(attempts >= 2, "the attempt lost in the gap was counted: \(attempts)") }
        #expect(attempts <= 2, "no attempt was counted twice: \(attempts)")

        await world.advance(seconds: 60, step: 5)
        print("MEASURE whenTheLANComesBack \(size) openLinks \(alice.openLinks(to: bob.address))")
        #expect(alice.openLinks(to: bob.address) <= 1)
        #expect(bob.inbox.count == 1, "once")
        #expect(alice.outcomes(of: hash) == [.confirmed(hash)])
        await world.shutDown()
    }

    // MARK: Cost guards

    /// One run of the flap guard: five tiny messages, one a minute, over 5 minutes, with bob flapping
    /// on the LAN or not. Returns alice's full announces in those minutes, every message's outcomes,
    /// and what the flap did.
    private func fiveMinutesOfSends(flapping: Bool) async throws
        -> (fullAnnounces: Int, outcomes: [[MessagingEvent]], hashes: [Data], evidence: MessagingWorld.FlapEvidence?) {
        let (world, net) = await network()
        let (alice, bob) = (net.alice, net.bob)
        try #require(world.routeMedium(from: alice, to: bob) == .lan)

        let fullBefore = world.announcesSent(by: alice).full
        var hashes: [Data] = []
        let tick: (Int) async -> Void = { passed in
            if passed % 60 == 0 { hashes.append(await alice.send("hi", to: bob, fallbackToPropagation: true)) }
        }
        var evidence: MessagingWorld.FlapEvidence?
        if flapping {
            evidence = await world.flapLAN(bob, every: 10, for: 300, tick: tick)
        } else {
            for passed in stride(from: 0, to: 300, by: 10) {
                await tick(passed)
                await world.advance(seconds: 10, step: 5)
            }
        }
        let fullAnnounces = world.announcesSent(by: alice).full - fullBefore
        await world.advance(upTo: 120, until: { hashes.allSatisfy { !alice.outcomes(of: $0).isEmpty } })
        let outcomes = hashes.map { alice.outcomes(of: $0) }
        await world.shutDown()
        return (fullAnnounces, outcomes, hashes, evidence)
    }

    /// Bob leaves and rejoins the LAN every 10 s for 5 minutes (off 10 s, on 10 s, so never long
    /// enough for the 22 s peering timeout) while on the hub throughout; alice sends one tiny
    /// message a minute. Every message is confirmed, and alice sends no more full announces than in
    /// the same 5 minutes without the flapping.
    ///
    /// Limit of the announce half: at a 10 s period no LAN peer is ever evicted (the peering timeout
    /// is 22 s), so no interface comes or goes and no production mechanism can raise announces here;
    /// that comparison cannot fail at this period. The plan fixes the period at 10 s. A flap longer
    /// than the peering timeout (eviction and re-add each cycle, with the host's announce on every
    /// `interfaceConnected`) is the open cost-guard gap; see the Task 2 report.
    ///
    /// A cost this guard measures and does not bound (final review F7): while flapping, 4 of the 5
    /// messages were also handed to the propagation node (MEASURE outcomes
    /// `[[confirmed], [confirmed, acceptedByPropagationNode] x4]`), where in the steady run every one
    /// is `[confirmed]` only. Each send falls at the start of an off window, and the 10 s flap
    /// period equals the 10 s retry wait, so every retry lands on a window edge while bob is still
    /// off; the message reaches the third attempt (the hand-off, at 20 s) and is confirmed later.
    /// The flapping branch asserts only "confirmed, never failed", so the extra stored copies and
    /// the delay are not asserted. A case sending 5 s into a window would separate this phase
    /// artefact from the flap's own cost; it is a gap (docs, interface switching gaps).
    @Test func aRecipientFlappingOnTheLANEveryTenSecondsCostsNoExtraAnnouncesOrFailedSends() async throws {
        let steady = try await fiveMinutesOfSends(flapping: false)
        let flapping = try await fiveMinutesOfSends(flapping: true)
        print("MEASURE flapping steady \(steady.fullAnnounces) flapping \(flapping.fullAnnounces) evidence \(String(describing: flapping.evidence)) outcomes \(flapping.outcomes)")
        try #require(flapping.evidence == MessagingWorld.FlapEvidence(offWindows: 15, silentOffWindows: 15),
                     "bob was off the LAN 15 times, and nothing of his reached the LAN in any of them")
        #expect(steady.hashes.count == 5 && flapping.hashes.count == 5)
        for (hash, outcomes) in zip(steady.hashes, steady.outcomes) { #expect(outcomes == [.confirmed(hash)]) }
        for (hash, outcomes) in zip(flapping.hashes, flapping.outcomes) {
            #expect(outcomes.isConfirmed(hash), "every message confirmed while flapping")
            #expect(!outcomes.contains(.failed(hash)))
        }
        #expect(flapping.fullAnnounces <= steady.fullAnnounces)
    }

    /// Bob leaves the LAN and his hub socket drops: alice's LAN route is stale and nothing reaches
    /// bob. With one (Resource-sized) message pending, alice's path requests for bob over 30
    /// minutes are bounded.
    @Test func aStaleLANPathDoesNotMakeTheSenderLookForTheRecipientForever() async throws {
        let (world, net) = await network()
        let (alice, bob) = (net.alice, net.bob)
        try #require(world.routeMedium(from: alice, to: bob) == .lan)

        world.leaveLAN(bob)
        world.dropUplink(of: bob, redialable: false)
        let start = world.elapsed
        let hash = await alice.send(alice.text(.resource, to: bob), to: bob, fallbackToPropagation: true)
        await world.advance(seconds: 240, step: 5)
        let early = world.pathRequestsSent(by: alice, for: bob.address, since: start)
        await world.advance(seconds: 1800 - 240, step: 30)
        let requests = world.pathRequestsSent(by: alice, for: bob.address, since: start)
        print("MEASURE aStaleLANPath requests \(requests) early \(early) outcomes \(alice.outcomes(of: hash))")
        // 6, all within 75 s. One path request per failed link (each a 15 s establishment timeout,
        // LinkTiming.swift:14), until the destination's establishment budget is spent
        // (`LXMFDelivery.maxAttempts`, 5; the give-up at LXMFRouter.swift:1189-1190). The first
        // goes out on both interfaces, the LAN peer still being registered at 15 s; the rest on
        // the uplink only. None after the give-up.
        #expect(requests == 6)
        #expect(early == requests, "none after the first 4 minutes")
        #expect(alice.outcomes(of: hash) == [.acceptedByPropagationNode(hash)])
        await world.shutDown()
    }

    // MARK: The reported bug: a sleeping phone whose LAN path is stale

    /// The user's report: alice on a Mac (stays awake and on both media) sends to bob's phone, which
    /// has gone to sleep. Bob was on the LAN, so that is where alice's route to him is. Asleep, his
    /// phone is off the LAN and its hub socket is closed; the hub keeps his dormant interface and
    /// pushes what it is given for him. The message must reach the hub, which pushes it; bob opens
    /// the app, the pushed packet is handed in, and alice is told it was delivered. A message too
    /// long for one packet cannot be pushed (it needs a link), so it is stored on the node and bob
    /// collects it when he returns.
    ///
    /// `asleep`: `.justNow` sends while alice's AutoInterface still holds bob as a LAN peer (it
    /// evicts him 22-26 s after he left; the peer's interface stays UP until then). Neither side
    /// is told anything. `.longEnoughToBeEvicted` sends a minute later, when the peer is gone and
    /// alice's route to bob is stranded on an interface that no longer exists.
    ///
    /// The harness stands for the hub this way. `pushedPackets(for:)` is what the relay wrote for
    /// bob while he was unreachable. The relay is never told that bob's socket closed, so it still
    /// routes to bob's slot, as the push hub routes to his dormant interface. In rns-push
    /// (`rns_push/`, branch `rns-1.6`, b841395):
    /// - a bound client's closed connection goes dormant and stays attached to Transport
    ///   (interface.py:161-172, :176-202);
    /// - the hub keeps a 1-hop path through it (`ensure_push_path`, interface.py:102-140), re-pinned
    ///   every 10 s (`repin_paths`, :562-570);
    /// - what Transport hands the dormant interface for the bound destination, if it is DATA or
    ///   LINKREQUEST, is queued as a push, LINKREQUEST silent (`process_outgoing`, interface.py:217-226;
    ///   `PUSHABLE_TYPES` :23);
    /// - the dispatcher sends it if the destination is registered and under its rate limit
    ///   (dispatcher.py:156-171).
    /// So a DATA packet for bob that reaches the hub is a push. rns-push 825f58a (re-pin a bound
    /// client's path when any interface leaves Transport) is the hub-side twin of this bug, for the
    /// hub's own LAN peer of the phone. It does not bear on this scenario: here the packet never
    /// leaves alice for the hub.
    ///
    /// `.tiny` is wrapped as IS-1 (see `staleLANToSleepingPhone`), each expectation on its own. The
    /// wrappers come off when the fix for stale LAN paths lands (Task 0 found none on any branch,
    /// 2026-11-26).
    @Test(arguments: [MessageSize.tiny, .resource], SleepingPhone.allCases)
    func aMessageToAPhoneAsleepWhoseLANPathIsStaleIsPushed(size: MessageSize, asleep: SleepingPhone) async throws {
        let (world, net) = await network()
        let (alice, bob, node, relay) = (net.alice, net.bob, net.node, net.relay)
        try #require(world.routeMedium(from: alice, to: bob) == .lan)

        // Bob's phone goes to sleep.
        world.leaveLAN(bob)
        await bob.background()
        try #require(bob.store.state.endpoint.transport.interfaces[bob.relaySlotID] == nil, "bob's hub socket is closed")
        if asleep == .longEnoughToBeEvicted {
            await world.advance(seconds: 60, step: 5)
            // The premise is the eviction (and the LAN route before he slept, above). That the
            // route is still the LAN's a minute later is IS-1 itself, so it is wrapped, not
            // required: a fix that culls it surfaces here instead of stopping the test (F1).
            try #require(autoInterfaces(of: alice) == 0, "alice evicted bob's LAN peer")
            expectRouteCulled { #expect(world.routeMedium(from: alice, to: bob) != .lan, "reference has culled the LAN route by now") }
        } else {
            try #require(autoInterfaces(of: alice) == 1, "alice still holds bob's LAN peer")
            // Reference holds the LAN path too while the peer is registered, so this is a premise.
            try #require(world.routeMedium(from: alice, to: bob) == .lan, "alice's route to bob is still the LAN's")
        }
        try #require(relay.store.state.learned[bob.address]?.interfaceID == bob.slotAtRelay,
                     "the hub still routes to bob's (dormant) slot")

        let start = world.elapsed
        let text = alice.text(size, to: bob)
        let hash = await alice.send(text, to: bob, fallbackToPropagation: true)

        switch size {
        case .tiny:
            let pushedInTime = await world.advance(upTo: 120, until: { !world.pushedPackets(for: bob).isEmpty })
            let took = pushedInTime ? world.elapsed - start : nil
            print("MEASURE asleep \(size) \(asleep) pushed after \(seconds(took)) hubWrites \(world.packetsWrittenToHub(by: alice, to: bob.address, since: start)) pathRequests \(world.pathRequestsSent(by: alice, for: bob.address, since: start)) knownPath \(alice.store.state.router.knownPaths.contains(bob.address)) outcomes \(alice.outcomes(of: hash))")
            // The bound is reference RNS/LXMF's worst case (derived in the Task 2 report, fix round
            // 1; worst case per final review F6). LXMF's passes run on a fixed 4 s cadence (`jobs`,
            // LXMRouter.py:978-983), not timed from the send.
            // `.justNow`: ≤ 32 s. Its copies at 0 s and in (10, 14] s (`DELIVERY_RETRY_WAIT` 10 s,
            // LXMRouter.py:39, on the next pass, `PROCESSING_INTERVAL` :38) go on the LAN path it
            // still holds (AutoInterface `PEERING_TIMEOUT` 22 s, AutoInterface.py:61). At the 3rd
            // attempt, in (20, 28] s, it drops and rediscovers a path two attempts were sent on
            // (:3120-3135), or, once the peer is evicted and the path culled (5 s,
            // Transport.py:1141-1144, :345), asks for one (:3113-3118). The hub answers from its
            // standing path, and the next pass sends (`attempt_due`, :2014), in (24, 32] s. About
            // 28 s typically. The rediscover rule, not the cull, meets it (`staleLANCause` (d)).
            // `.longEnoughToBeEvicted`: ≤ 5 s. The path was culled 5 s after the eviction, so at the
            // send reference has none, asks at once (LXMRouter.py:2105-2108) and sends on the next
            // 4 s pass after the answer.
            let bound: Duration = asleep == .justNow ? .seconds(32) : .seconds(5)
            expectStaleToSleeping { #expect(world.pushedPackets(for: bob).count >= 1, "the hub pushed it") }
            expectStaleToSleeping { #expect((took ?? .seconds(9999)) <= bound) }

            // Bob opens the app: the pushed packets are handed in as his hub socket comes back.
            await bob.foreground(injecting: world.pushedPackets(for: bob, includingLinkRequests: true))
            await world.advance(upTo: 30, until: { alice.outcomes(of: hash).isConfirmed(hash) })
            print("MEASURE asleep \(size) \(asleep) after foreground inbox \(bob.inbox.count) outcomes \(alice.outcomes(of: hash))")
            expectStaleToSleeping { #expect(bob.inbox.count == 1, "the pushed packet delivers it") }
            expectStaleToSleeping { #expect(alice.outcomes(of: hash).isConfirmed(hash), "alice is told it was delivered") }

            await world.advance(seconds: 90, step: 5)
            expectStaleToSleeping { #expect(bob.inbox.count == 1, "once") }
            #expect(!alice.outcomes(of: hash).contains(.failed(hash)))

        default:
            let decided = await world.advance(upTo: 120, until: { !alice.outcomes(of: hash).isEmpty })
            let took = decided ? world.elapsed - start : nil
            print("MEASURE asleep \(size) \(asleep) outcome after \(seconds(took)) outcomes \(alice.outcomes(of: hash)) stored \(node.storedCount) pushed \(world.pushedPackets(for: bob).count) pushedWithLinkRequests \(world.pushedPackets(for: bob, includingLinkRequests: true).count)")
            #expect(alice.outcomes(of: hash) == [.acceptedByPropagationNode(hash)])
            #expect(node.storedCount == 1, "stored on the node once")
            #expect(world.pushedPackets(for: bob).isEmpty, "nothing of it can be pushed as a packet")
            #expect(!world.pushedPackets(for: bob, includingLinkRequests: true).isEmpty,
                    "alice's link requests reached the hub: the route left the stale LAN path")
            // 30 s in both: the hand-off to the node comes at the 3rd attempt
            // (`LXMFDelivery.propagationFallbackAfterAttempts`, 3), after two link establishment
            // timeouts (`LinkTiming.defaultEstablishmentTimeout`, 15 s, LinkTiming.swift:14).
            // `.justNow`: links 1 and 2 go into the LAN peer that is still registered. The hub's
            // answer to the path request after the first keeps the LAN route
            // (Transport.swift:1804-1808); after the eviction, the next answer re-homes the
            // stranded route onto the hub, and the 3rd link request (30 s) is the one the hub
            // pushes. `.longEnoughToBeEvicted`: the stale-route gate fails the first link at once,
            // the hub's answer re-homes the route, and all three link requests (0, 15, 30 s) go to
            // the hub, which pushes them silently; nobody answers (a pushed LINKREQUEST is reported
            // and not acted on, by design: lib dbf878c).
            #expect((took ?? .seconds(9999)) <= .seconds(30))

            // Bob opens the app as soon as the message is stored (the pushed link requests are
            // handed in too) and syncs.
            await bob.foreground(injecting: world.pushedPackets(for: bob, includingLinkRequests: true))
            await bob.sync()
            await world.advance(upTo: 300, until: { bob.inbox.count >= 1 })
            print("MEASURE asleep \(size) \(asleep) collected at \(seconds(world.elapsed - start)) outcomes \(alice.outcomes(of: hash))")
            #expect(bob.inbox == [Received(content: text, from: alice.address, validated: true, method: .propagated)],
                    "bob collects it from the node")

            await world.advance(seconds: 90, step: 5)
            print("MEASURE asleep \(size) \(asleep) 90 s later inbox \(bob.inbox.map(\.method)) served \(node.servedCount) outcomes \(alice.outcomes(of: hash)) linksToBobsDestination \(bob.store.state.endpoint.linkPlane.links.filter { $0.destinationHash == bob.address }.count)")
            #expect(bob.inbox.count == 1, "once")
            #expect(node.servedCount == 1, "collected from the node once")
            #expect(node.storedCount == 1)
            // Alice's delivery copy still has attempts left when bob returns (a later link reaches
            // him over the hub), so she is also told `.confirmed`: the two-successes
            // contract in the header (LXMFNode.swift:574-582). Bob still sees it once.
            #expect(alice.outcomes(of: hash).contains(.acceptedByPropagationNode(hash)))
            #expect(!alice.outcomes(of: hash).contains(.failed(hash)), "never failed")
        }
        await world.shutDown()
    }
}

/// How long bob's phone has been asleep when alice sends.
enum SleepingPhone: CaseIterable, Sendable, CustomTestStringConvertible {
    /// Alice sends at once: her AutoInterface still holds bob as a LAN peer (evicted 22-26 s later).
    case justNow
    /// Alice sends a minute later: she has evicted bob's LAN peer, so her route to him is stranded.
    case longEnoughToBeEvicted

    var testDescription: String {
        switch self {
        case .justNow: "justNow"
        case .longEnoughToBeEvicted: "longEnoughToBeEvicted"
        }
    }
}

private extension Array where Element == MessagingEvent {
    /// The app was told this message was confirmed (whatever else it was told).
    func isConfirmed(_ hash: Data) -> Bool { contains(.confirmed(hash)) }
}
