# Messaging Scenario Matrix Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make the `MessagingWorld` integration harness cover the situations the last ten days of delivery bugs needed (message size, production topology, prior history, key age, hub faults, push), and prove each new scenario would have caught its bug.

**Architecture:** Tests only, in `Tests/ReTiCANodeTests`. `MessagingWorld` gains a size ladder, named topologies, a link-death fault, a deaf-hub fault and a push inbox. New suites are parameterised over size × topology and send through real `LXMFNode` / `LXMFServiceNode` / relaying `TransportEndpoint` stores, asserting only what the host app is told. A last task adds one live suite against reference RNS/LXMF and one script that runs every live suite.

**Tech Stack:** Swift Testing (`@Test(arguments:)`), TCA `TestStore` with `TestClock`, reference RNS/LXMF from conda env `rns-latest` for the live task.

**Spec:** none separate. The "Background" section below is the spec; it is the analysis of 2026-11-17.

## Background

Delivery bugs fixed 2026-11-08…17 and what each needed that no test built:

| Fix | Situation needed |
|---|---|
| `3d74fe8` 384–391 B payload never sends behind a relay | boundary size × relay |
| `1b7cbd3`, `fb96b76` (revert), `4d1d775`, `7a00261` parked destination never un-parks | relaunch or link failure, THEN a send; a hub answering from its cache |
| `0ea2a3f` relay drops single-packet proofs; restored contacts unverifiable | found by the harness on its first day |
| uncommitted 2026-11-17 `.receivedPushed` | old ratchet + packet injected before the socket is up |
| app `63833f1` hub never learns our path | hub deaf for its first minute |

The harness today: 2 sizes (9 B and 1,800 B), the propagation node only on the shared segment, ratchets in one test with no rotation, faults only on the first frame, virtual time in minutes.

## Global Constraints

- Work in a worktree: `/Users/ell/development/ios/pods/ReTiCA-worktrees/scenario-matrix`, branch `test/scenario-matrix`, created from `main`. Land on `main` locally, no PR.
- `main` has another session's uncommitted `.receivedPushed` work in `Sources/ReTiCATransport/Transport.swift`. Do not touch it. Task 6 starts only after that work is committed on `main` and merged into the branch.
- No production code changes. If a scenario fails against unmodified sources, that is a finding: stop, write it up in the task report with the failing output, mark the test `withKnownIssue("<one line>")`, and continue. Never weaken an assertion to get green.
- Tests assert only on `Messenger.inbox`, `Messenger.outcomes(of:)`, `hadToLookForRecipient`, `PropagationHost.storedCount`, and `world.elapsed`. No internal actions, no seeded paths or identities.
- Every scenario ends with a terminal-outcome assertion inside a stated virtual-time bound, then `await world.advance(seconds: 90)` and a re-check that inbox count and outcomes did not change (no duplicate, no second outcome).
- Verification is the three-step rule: pass → apply the task's named mutation to production code and see the named tests fail → revert and pass. Record all three runs in the task report. `git diff --stat Sources` must be empty before each commit.
- Run one suite: `swift test --filter <SuiteName>`. One shell command per invocation; no pipes or `&&`.
- Build output goes to the default `.build` in the worktree; delete the worktree's `.build` when the branch lands and report the space freed.
- Commit trailers start at column 0.

## Review Focus

Failure modes the background implies that are most likely to bite a user, each pinned to a task:

1. A contact who is really gone, while the hub keeps answering path requests from its cache: the send must fail in bounded time and the contact must not show as freshly heard. `7a00261` re-reports what `fb96b76` reverted for exactly this reason. → Task 3, test 5.
2. A send that produces no outcome at all (`Transport.SendFailure.tooLarge` is emitted at `Transport.swift:2134` and no name in `ReTiCANode` matches it). → Task 1: every ladder case asserts a terminal outcome within a bound.
3. The same message arriving twice when the direct copy and the propagated copy both land. → Task 2, test 2.
4. Two long messages in flight at once, in the same and in opposite directions, on one link pair. → Task 1, tests 2 and 3.
5. A message stored on the propagation node across many ratchet rotations of the recipient. → Task 4, test 3.

---

### Task 1: Size ladder and named topologies

**Files:**
- Modify: `Tests/ReTiCANodeTests/MessagingWorld.swift`
- Create: `Tests/ReTiCANodeTests/MessageSizeLadderTests.swift`

**Interfaces:**
- Produces:
  ```swift
  /// A message size named by the total `LXMessage.packed.count` it produces.
  enum MessageSize: Int, CaseIterable, Sendable, CustomTestStringConvertible {
      case tiny = 0                 // content "hi"; packed size is whatever that gives
      case fitsAnyHeader = 399      // opportunistic payload 383 = Packet.encryptedMDU
      case oneOverAnyHeader = 400   // payload 384
      case referenceOnePacket = 407 // payload 391 = LXMessage.encryptedPacketMDU
      case oneOverReference = 408
      case fillsALinkPacket = 431   // Link.mdu
      case oneOverALinkPacket = 432 // first size that goes as a Resource
      case resource = 2000
      /// `.opportunistic` up to `.fitsAnyHeader`, `.direct` above.
      var expectedMethod: LXMFRouter.DeliveryMethod { get }
  }
  enum Topology: CaseIterable, Sendable { case sharedSegment, throughRelay, lan }

  extension Messenger {
      /// Text whose message from this client to `recipient` packs to exactly `size.rawValue` bytes
      /// (`.tiny`: "hi"). Built as LXMFRouterTests.swift:158-160 does: pack a probe, adjust the count.
      func text(_ size: MessageSize, to recipient: Messenger) -> String
  }
  extension MessagingWorld {
      /// Two clients on `topology`, online and introduced; the relay is online for `.throughRelay`.
      func pair(on topology: Topology, ratchets: Bool = false) async -> (alice: Messenger, bob: Messenger, relay: RelayHub?)
  }
  ```

- [ ] **Step 1: Write `MessageSizeLadderTests`** (suite `.timeLimit(.minutes(10))`, `@MainActor`):

  1. `@Test(arguments: MessageSize.allCases, Topology.allCases) func aMessageOfThisSizeArrivesOnceAndIsConfirmed(size:topology:)` — `pair(on:)`, `alice.send(alice.text(size, to: bob), to: bob)`, `world.advance(upTo: 120, until: outcome present)`. Expect `bob.inbox == [Received(content: text, from: alice.address, validated: true, method: size.expectedMethod)]`, `alice.outcomes(of: sent) == [.confirmed(sent)]`, `world.elapsed < .seconds(LXMFDelivery.retryWaitSeconds)` (no retry), then the 90 s re-check.
  2. `@Test(arguments: Topology.allCases) func twoLongMessagesSentTogetherBothArrive(topology:)` — alice sends two `.resource` texts with different content back to back before running the network; both confirmed, `bob.inbox.map(\.content)` equals the two texts as a set, count 2.
  3. `@Test(arguments: Topology.allCases) func longMessagesCrossingInBothDirectionsBothArrive(topology:)` — alice and bob each send `.resource` to the other before the network runs; both confirmed, each inbox has exactly the other's text.
  4. `@Test func theLadderSizesAreWhatTheyClaim()` — for each case except `.tiny`, the message built from `text(size, to:)` has `packed.count == size.rawValue`; and `MessageSize.fitsAnyHeader.rawValue - 16 == Packet.encryptedMDU`, `referenceOnePacket.rawValue - 16 == LXMessage.encryptedPacketMDU`, `fillsALinkPacket.rawValue == Link.mdu`.

- [ ] **Step 2: Run** `swift test --filter MessageSizeLadderTests`. Expected: compile failure (`MessageSize` undefined).
- [ ] **Step 3: Add `MessageSize`, `Topology`, `Messenger.text(_:to:)`, `MessagingWorld.pair(on:ratchets:)`** to `MessagingWorld.swift` with the signatures above. `pair` uses media `[.hub]`, `[.uplink]` + `relay()` (created after the clients, brought online before them), `[.lan]`.
- [ ] **Step 4: Run** the suite. Expected: all pass. A case that fails is a finding (see Global Constraints).
- [ ] **Step 5: Mutation.** In `Sources/ReTiCA/LXMF/LXMessage+Opportunistic.swift` make `opportunisticFits` compare against `LXMessage.encryptedPacketMDU` instead of `Packet.encryptedMDU` (undoing `3d74fe8`). Run the suite. Expected: `aMessageOfThisSizeArrivesOnceAndIsConfirmed` fails for `oneOverAnyHeader` and `referenceOnePacket` on `.throughRelay`. Revert, run, all pass.
- [ ] **Step 6: Commit** `test(lxmf): size ladder across segment, relay and LAN`.

### Task 2: Production topology — propagation node behind the relay

**Files:**
- Modify: `Tests/ReTiCANodeTests/MessagingWorld.swift`
- Create: `Tests/ReTiCANodeTests/ProductionTopologyTests.swift`

**Interfaces:**
- Consumes: `MessageSize`, `Messenger.text(_:to:)` (Task 1).
- Produces:
  ```swift
  /// What ships: two phones and a propagation node that reach each other only through one hub.
  struct ProductionNetwork { let alice: Messenger, bob: Messenger, node: PropagationHost, relay: RelayHub }
  extension MessagingWorld {
      /// All four online, clients introduced, both clients using `node`. `ratchets` applies to both clients.
      func production(ratchets: Bool = true) async -> ProductionNetwork
  }
  ```
  `propagationHost(_:on:)` already takes media; pass `[.uplink]` and create the relay last.

- [ ] **Step 1: Write `ProductionTopologyTests`** (`.timeLimit(.minutes(15))`):

  1. `@Test(arguments: MessageSize.allCases) func aMessageToAPhoneThatIsOffIsLeftWithTheNodeAndCollected(size:)` — `world.unplug(bob.port)`; alice sends with `fallbackToPropagation: true`; `advance(upTo: 600)` → `alice.outcomes == [.acceptedByPropagationNode(sent)]`, `node.storedCount == 1`. `advance(seconds: 300, step: 10)`, outcomes unchanged. `plug(bob.port)`, `bob.sync()`, `advance(upTo: 120)` → `bob.inbox == [Received(content:, from:, validated: true, method: .propagated)]`.
  2. `@Test(arguments: [MessageSize.tiny, .resource]) func aMessageThatArrivesBothWaysIsShownOnce(size:)` — bob unplugged until alice has `.acceptedByPropagationNode`, then plugged while alice's direct copy still has retries left; `advance(upTo: 300)` until bob's inbox is non-empty, then `bob.sync()` and `advance(seconds: 120)`. Expect `bob.inbox.count == 1`, and alice's outcomes contain `.acceptedByPropagationNode(sent)` and no `.failed`.
  3. `@Test(arguments: MessageSize.allCases) func aMessageToAPhoneThatIsOnGoesStraightThere(size:)` — both online, `fallbackToPropagation: true`; `[.confirmed(sent)]`, `node.storedCount == 0`, method `size.expectedMethod`.

  4. `aLinkToTheNodeThatDiesMidUploadIsRetriedAndTheMessageIsStoredOnce` — bob unplugged; alice sends `.resource` with fallback; as soon as `alice.isLinked(to: node.address)` (Task 3 helper; move it to this task) and before any outcome, `world.unplug(node.port)`; `advance(seconds: 60)`; `plug(node.port)`; `advance(upTo: 900)` → `[.acceptedByPropagationNode(sent)]`, `node.storedCount == 1`.
  5. `afterSwitchingNodesMailGoesToTheNewOneAndOldMailIsStillCollectable` — a second `propagationHost("node2", on: [.uplink])` created before the relay; bob unplugged; first `.tiny` accepted by `node`; `alice.usePropagationNode(node2)`; second `.tiny` accepted, `node2.storedCount == 1`, `node.storedCount == 1`; plug bob; `bob.sync()` collects the first; `bob.usePropagationNode(node2)`, `bob.sync()` collects the second; `bob.inbox.count == 2`.

- [ ] **Step 2: Run** `swift test --filter ProductionTopologyTests`. Expected: compile failure.
- [ ] **Step 3: Add `ProductionNetwork` and `production(ratchets:)`.**
- [ ] **Step 4: Run.** Expected: pass.
- [ ] **Step 5: Mutation.** In `Sources/ReTiCATransport/Transport.swift`, make the relay's reverse-table lookup added by `0ea2a3f` never match (return before forwarding the proof). Run. Expected: test 3 fails for the sizes with `expectedMethod == .opportunistic`. Revert. Then a second mutation: in `Sources/ReTiCANode/LXMFNode.swift` make `startPropagatedCopy` return `.none` at entry; expected: tests 1 and 2 fail. Revert, run, all pass.
- [ ] **Step 6: Commit** `test(lxmf): production topology, node and phones behind one hub`.

### Task 3: History — a send after something went wrong

**Files:**
- Modify: `Tests/ReTiCANodeTests/MessagingWorld.swift`
- Create: `Tests/ReTiCANodeTests/SendAfterFailureTests.swift`

**Interfaces:**
- Consumes: `production()`, `pair(on:)`, `MessageSize`.
- Produces:
  ```swift
  extension MessagingWorld {
      /// Unplug `port`, let virtual time pass until every link through it has timed out at its
      /// peers (advance in 10 s steps up to 30 min, stopping when `stillLinked()` is false), plug it
      /// back. The node behind `port` announces nothing.
      func killLinks(through port: NetworkPort, stillLinked: () -> Bool) async
  }
  extension Messenger {
      /// Whether the router holds an active or establishing link to `destination`.
      func isLinked(to destination: Data) -> Bool
      /// When this client last heard `other` announce, as the contact list shows it.
      func lastHeard(_ other: Messenger) -> Date?
      /// `comeOnline`, but the host names its propagation node BEFORE handing back what it saved
      /// (the order ReTiCAMsgr had on 2026-11-11, fix 4d1d775).
      func comeOnline(restoring saved: SavedSession?, namingNodeFirst node: PropagationHost) async
  }
  ```
  `isLinked` and `lastHeard` read `store.state` (router link status, `learnedPeers[...]`); they are the only state reads this plan adds.

- [ ] **Step 1: Write `SendAfterFailureTests`** (`.timeLimit(.minutes(15))`):

  1. `afterTheLinkToTheNodeDiesTheNextStoredMessageStillReachesIt` — production; bob unplugged; first `.tiny` send with fallback accepted (link to node now exists); `world.quiet()`; `killLinks(through: node.port) { alice.isLinked(to: node.address) }`; second send with fallback; `advance(upTo: 120)` → `[.acceptedByPropagationNode(second)]`, `node.storedCount == 2`. This is `7a00261`.
  2. `@Test(arguments: [Topology.sharedSegment, .throughRelay]) afterTheLinkToAContactDiesTheNextLongMessageStillArrives(topology:)` — `.resource` confirmed; `quiet()`; `killLinks(through: bob.port)`; second `.resource`; `advance(upTo: 120)` → confirmed, `bob.inbox.count == 2`.
  3. `aNodeNamedBeforeTheSavedPathsLoadIsStillReached` — production; `let saved = alice.saved()`; `quiet()`; `let fresh = await world.relaunch(...)` variant using `comeOnline(restoring: saved, namingNodeFirst: node)` (add a `relaunch(_:restoring:namingNodeFirst:)` overload); bob unplugged; send `.tiny` with fallback; `advance(upTo: 120)` → accepted. This is `4d1d775`.
  4. `@Test(arguments: [MessageSize.tiny, .oneOverAnyHeader, .resource]) afterARelaunchASendGoesOutWithoutLooking(size:)` — `.throughRelay`; alice relaunched restoring `saved()` after `quiet()`; send; confirmed within 60 s and `!fresh.hadToLookForRecipient(of: sent)`. This is `1b7cbd3`.
  5. `aContactWhoIsGoneFailsEvenThoughTheHubStillRemembersThem` — `.throughRelay`; `let heard = alice.lastHeard(bob)`; `quiet()`; `world.quit(bob)`; alice sends `.resource` (no fallback); `advance(upTo: 1800)` → `[.failed(sent)]`; `alice.lastHeard(bob) == heard`. Review Focus 1.
  6. `aContactWhoComesBackAfterAFailedSendIsReachableAgain` — as 5 through the failure, then relaunch bob (he announces), second send confirmed within 120 s.

  7. `aSendParkedWhileTheSocketWasDownGoesOutWhenItReconnects` — `.throughRelay` with `reconnectingUplinks: true` (Task 5 parameter; move it to this task); a confirmed exchange; `quiet()`; drop alice's uplink socket (add `world.dropSocket(of: NetworkPort)`, which yields the disconnect event and, after 5 s of virtual time, `.connected` again); alice sends `.resource` while it is down; `advance(upTo: 120)` → confirmed. Nobody announces in between.
  8. `aSendToTheNodeAfterItsParkGaveUpStillGoesOutOnceTheNodeIsBack` — production; bob unplugged; `unplug(node.port)`; alice sends `.tiny` with fallback; `advance(upTo: 1800)` until a terminal outcome (`.failed`); `plug(node.port)` (the node announces nothing); second send with fallback; `advance(upTo: 120)` → accepted.
  9. `@Test(arguments: [MessageSize.tiny, .resource]) aConfirmedMessageIsStillThereAfterTheRecipientRelaunches(size:)` — `.throughRelay`; alice sends; the moment `alice.outcomes(of: sent) == [.confirmed(sent)]`, `#expect(bob.inbox.count == 1)` (confirmed never precedes delivery to the host), then relaunch bob restoring `saved()`, `advance(seconds: 120)`: the relaunched bob's inbox is empty (no redelivery) and alice has no second outcome.

- [ ] **Step 2: Run** `swift test --filter SendAfterFailureTests`. Expected: compile failure.
- [ ] **Step 3: Add the harness members above.**
- [ ] **Step 4: Run.** Expected: pass; test 5 is the likeliest finding.
- [ ] **Step 5: Mutation (one batch).** (a) `Transport.swift`: delete the `if packet.context == .pathResponse, state.reachableLearned(...)` block added by `7a00261`. (b) `LXMFNode.swift`: delete the answer-from-Transport's-table branch added by `4d1d775`. (c) `LXMFNode.swift`: delete the `router.knownPaths` insert in `rehydrateLearnedDestinations` added by `1b7cbd3`. Run. Expected: tests 1, 3, 4 fail (test 2 `.throughRelay` may also fail under (a)). If one of 1/3/4 still passes, the scenario does not reproduce its bug: fix the scenario, restart from Step 4. Revert, run, pass.
- [ ] **Step 6: Commit** `test(lxmf): sends after a dead link, a relaunch and a vanished contact`.

### Task 4: Time and key age

**Files:**
- Modify: `Tests/ReTiCANodeTests/MessagingWorld.swift`
- Create: `Tests/ReTiCANodeTests/KeyAgeAndUptimeTests.swift`

**Interfaces:**
- Consumes: `production(ratchets: true)`, `pair(on:ratchets:)`.
- Produces:
  ```swift
  extension Messenger {
      /// Announce `count` times, `Transport.ratchetInterval` + 60 s apart, so the ring gains `count`
      /// new ratchets. Nobody unplugged hears them.
      func rotateRatchets(_ count: Int) async
      var ratchetRingCount: Int { get }   // from the journal's last `.ratchetsChanged`
  }
  ```

- [ ] **Step 1: Write `KeyAgeAndUptimeTests`** (`.timeLimit(.minutes(20))`), `let stale = Transport.ratchetShallowDepth + 4`:

  1. `@Test(arguments: [Topology.sharedSegment, .throughRelay]) aSenderHoldingAnOldKeyOfOursStillGetsThrough(topology:)` — pair with ratchets; `unplug(alice.port)`; `bob.rotateRatchets(stale)`; `#expect(bob.ratchetRingCount > Transport.ratchetShallowDepth)`; `plug(alice.port)`; alice sends `.tiny`; `advance(upTo: 120)` → confirmed, bob has it once.
  2. `moreOldKeyMessagesThanTheBurstAllArriveEventually` — as 1 on `.throughRelay`, alice sends `Transport.ratchetDeepScanBurst + 3` tiny messages at once; `advance(upTo: 600)` → all confirmed, `bob.inbox.count` equals the number sent.
  3. `aMessageWaitingOnTheNodeOpensAfterManyKeyRotations` — production; bob unplugged; alice's `.tiny` and `.resource` accepted by the node; plug bob; `bob.rotateRatchets(stale)`; `bob.sync()`; both in the inbox once, `.propagated`. Review Focus 5.
  4. `afterAWeekOfSilenceASendFindsTheContactAgain` — `.throughRelay`; `advance(seconds: Int(Transport.pathExpiry) + 3600, step: 3600)`; alice sends `.tiny`; `advance(upTo: 120)` → confirmed and `alice.hadToLookForRecipient(of: sent)`.
  5. `aRelaunchAfterManyRotationsStillOpensAMessageToAnOldKey` — pair with ratchets on `.sharedSegment`; alice unplugged; `bob.rotateRatchets(stale)`; relaunch bob restoring `saved()`; plug alice; alice sends `.tiny`; confirmed.

- [ ] **Step 2: Run** `swift test --filter KeyAgeAndUptimeTests`. Expected: compile failure.
- [ ] **Step 3: Add `rotateRatchets` and `ratchetRingCount`.**
- [ ] **Step 4: Run.** Expected: pass.
- [ ] **Step 5: Mutation.** In `Transport.swift` make the deep scan condition false (`own.ring.count > Transport.ratchetShallowDepth` → `false`). Run. Expected: tests 1, 2, 5 fail. Revert, run, pass. Test 3's own mutation: in the propagated-download decrypt (`recoverPacked`), pass `Array(ring.prefix(Transport.ratchetShallowDepth))`; expected: test 3 fails. Revert, pass.
- [ ] **Step 6: Commit** `test(lxmf): old ratchets, expired paths and stored mail across rotations`.

### Task 5: A hub that misbehaves the way rnsd does

**Files:**
- Modify: `Tests/ReTiCANodeTests/MessagingWorld.swift`
- Create: `Tests/ReTiCANodeTests/HubFaultTests.swift`

**Interfaces:**
- Produces:
  ```swift
  extension MessagingWorld {
      /// For `seconds` of virtual time from now, everything `client` writes to the relay is lost
      /// while its socket stays open (rnsd drops packets until its transport identity has loaded).
      func hubIsDeaf(to client: NetworkPort, forSeconds seconds: Int)
      /// The relay's process ends and a new one starts with the same identity and an empty memory;
      /// every client sees its socket drop and reconnect. No client is told to announce.
      func restartRelay(_ relay: RelayHub) async -> RelayHub
  }
  ```
  Reconnect needs `reconnectOnDrop: true` for uplink sockets; add a `reconnectingUplinks: Bool = false` parameter to `messenger(...)` rather than changing the default.

- [ ] **Step 1: Write `HubFaultTests`** (`.timeLimit(.minutes(10))`):

  1. `aPhoneWhoseLaunchAnnounceTheHubMissedCanStillBeMessaged` — relay online; `hubIsDeaf(to: alice.port, forSeconds: 60)` before `alice.comeOnline()`; bob online and announced; `advance(seconds: 90)`; bob sends `.tiny` to alice; `advance(upTo: 180)` → confirmed. (App fix `63833f1` papered over this with a ten-hour re-announce.)
  2. `aPhoneWhoseLaunchAnnounceTheHubMissedCanStillSend` — same setup, alice sends `.tiny` and `.resource` to bob after the deaf minute; both confirmed.
  3. `afterTheHubRestartsMessagesFlowAgain` — `.throughRelay` with `reconnectingUplinks: true`; a confirmed exchange; `restartRelay`; `advance(seconds: 30)`; alice sends `.tiny` and `.resource`; `advance(upTo: 300)` → both confirmed.

- [ ] **Step 2: Run** `swift test --filter HubFaultTests`. Expected: compile failure.
- [ ] **Step 3: Add the two faults.**
- [ ] **Step 4: Run.** Tests 1 and 3 are likely findings (nothing in the library re-announces on its own). Treat per Global Constraints.
- [ ] **Step 5: Mutation.** In `Transport.swift`, make the handler that answers a path request for one of our own local destinations return `.none`. Expected: test 1 fails (if it passed in Step 4). Revert, pass.
- [ ] **Step 6: Commit** `test(lxmf): a deaf hub and a restarted hub`.

### Task 6: Pushed packets (blocked until `.receivedPushed` is on `main`)

**Files:**
- Modify: `Tests/ReTiCANodeTests/MessagingWorld.swift`
- Create: `Tests/ReTiCANodeTests/PushedDeliveryTests.swift`

**Interfaces:**
- Consumes: `Transport.Action.receivedPushed(InterfaceID, Data)`, `Transport.Action.Delegate.undecryptable`.
- Produces:
  ```swift
  extension MessagingWorld {
      /// Raw packets the relay wrote for `client` while it was unplugged, oldest first, limited to
      /// DATA packets addressed to its delivery destination: what the hub's push service would send.
      /// Frames are deframed with the decoder `TCPClientInterface` uses.
      func pushedPackets(for client: Messenger) -> [Data]
      /// End `old`'s process and start a new one that restores `saved` but whose socket is NOT
      /// connected yet (a push wake). Call `connect(_:)` on it later.
      func wake(_ old: Messenger, restoring saved: SavedSession?) async -> Messenger
      func connect(_ node: Messenger) async
  }
  extension Messenger {
      /// Hand packets over as the app's push inbox drain does: `.receivedPushed(InterfaceID("push"), raw)`.
      func drainPushInbox(_ packets: [Data]) async
  }
  ```

- [ ] **Step 1: Write `PushedDeliveryTests`**, on `production(ratchets: true)`:

  1. `aPushedMessageIsShownBeforeTheSocketIsUp` — bob unplugged; alice sends `.tiny` (no fallback); `advance(seconds: 5)`; `let woken = await world.wake(bob, restoring: bob.saved())`; `woken.drainPushInbox(world.pushedPackets(for: bob))` → `woken.inbox.map(\.content) == ["hi"]`.
  2. `aPushedMessageToAnOldKeyIsShown` — as 1, but before unplugging bob, unplug alice and `bob.rotateRatchets(Transport.ratchetShallowDepth + 4)`, then plug alice and unplug bob. The 2026-11-17 device case.
  3. `aPushedMessageIsNotShownAgainWhenTheSocketDeliversARetry` — as 1, then `world.connect(woken)`, `advance(seconds: 120)`; `woken.inbox.count == 1` and alice ends with `[.confirmed(sent)]`.
  4. `aLongMessageToASleepingPhoneGoesToTheNodeNotThePush` — alice sends `.resource` with fallback; `pushedPackets(for: bob)` contains no packet that decrypts to it; alice gets `.acceptedByPropagationNode`; woken bob collects it after `connect` + `sync`.

- [ ] **Step 2: Run** `swift test --filter PushedDeliveryTests`. Expected: compile failure.
- [ ] **Step 3: Add the harness members.** `NetworkPort` records, per client name, frames the relay wrote to that client's downlink while the client was not `reachable`.
- [ ] **Step 4: Run.** Expected: pass.
- [ ] **Step 5: Mutation.** In `Transport.swift` replace `inboundIsPushed ? $0.ring : Array($0.ring.prefix(...))` with the prefix only. Expected: test 2 fails, test 1 passes. Revert, pass.
- [ ] **Step 6: Commit** `test(lxmf): pushed packets on a woken node`.

### Task 7: Live ladder against reference, one command for every live suite

**Files:**
- Create: `Scripts/msgprobe/network.py`, `Scripts/run-live-tests.sh`
- Create: `Tests/ReTiCANodeTests/LiveMessagingLadderTests.swift`
- Create: `docs/messaging-scenarios.md`

**Interfaces:**
- `Scripts/msgprobe/network.py <port> <workdir>`: starts three reference processes with separate config dirs under `<workdir>` — a transport hub (`TCPServerInterface` on `<port>`, `enable_transport = yes`), an `lxmd`-equivalent propagation node, and an LXMF peer that echoes every message it receives back to its sender with the same content. Prints one JSON line `{"peer": "<hex delivery hash>", "node": "<hex propagation hash>"}` when all three have announced, `NETWORK-FAILED <reason>` on stderr and exit 1 otherwise (pattern: `Scripts/tunnelprobe/hub.py`). On stdin line `drop-links` the peer tears down its inbound links; on `peer-off` / `peer-on` the peer process stops / starts.
- Gate: `RETICA_LIVE_MSG_PYTHON` (path to the `rns-latest` env's `python`), same shape as `LiveStampInteropTests.swift:20,165`.
- `Scripts/run-live-tests.sh <python>`: exports every `RETICA_LIVE_*_PYTHON` and `RETICA_REFERENCE_PYTHON` to `<python>` and runs `swift test --filter Live`. It does not set `RETICA_LIVE_HOST`, `RETICA_LIVE_PROBE` or the AutoInterface variables (those need hardware or a second host).

- [ ] **Step 1: Write `LiveMessagingLadderTests`** (`.serialized, .enabled(if: pythonPath != nil), .timeLimit(.minutes(10))`), one live `LXMFNode` store over a real loopback socket (as `LiveStampInteropTests` builds it):

  1. `@Test(arguments: MessageSize.allCases) aMessageOfThisSizeReachesAReferencePeerAndItsEchoComesBack(size:)` — delivery confirmed; the echo arrives once with identical content, `validated: true`.
  2. `afterTheReferencePeerDropsItsLinksTheNextLongMessageStillArrives` — `.resource` confirmed, write `drop-links`, wait 5 s real time, second `.resource` confirmed.
  3. `aMessageToAReferencePeerThatIsOffIsAcceptedByTheReferenceNodeAndDeliveredWhenItReturns` — `peer-off`, send `.oneOverAnyHeader` with fallback → accepted; `peer-on`; the echo of that content arrives within 3 minutes.

- [ ] **Step 2: Write `network.py` and `run-live-tests.sh`.** Read the live peer's log, not ours, when a case fails (memory: MeshChatX stamp interop).
- [ ] **Step 3: Run** `Scripts/run-live-tests.sh <path to rns-latest python>`. Expected: `LiveMessagingLadderTests` pass along with the existing live suites; report any existing live suite that fails as a finding without fixing it.
- [ ] **Step 4: Mutation.** Same as Task 1 Step 5 (`opportunisticFits` against 391). The reference hub adds a HEADER_2 on the way, so expected: test 1 fails for `oneOverAnyHeader` and `referenceOnePacket`. Revert, pass.
- [ ] **Step 5: Write `docs/messaging-scenarios.md`:** the matrix as a table (rows: size ladder; columns: segment / relay / LAN / node behind relay / pushed / live reference), each cell naming the test that covers it or "none"; the list of history scenarios with the fix each reproduces; the command to run the live tier; and one rule: a fix for a message that did not arrive or did not send adds a `MessagingWorld` scenario that fails without the fix, in addition to its unit test.
- [ ] **Step 6: Commit** `test(lxmf): live size ladder against reference, one script for the live tier`.

---

## Not in this plan

A second plan, in ReTiCAMsgr, for what the library harness cannot see: two `AppFeature` stores exchanging messages over a bridged socket with the real database; the notification extension and the app handling the same pushed packet (proof sent, message stored); the APNs environment choice (`f5354d7`, no test today); the macOS composer's stale field (`e6c1a53`). It should reuse `MessageSize` by moving it to a test-support target if the app needs it.
