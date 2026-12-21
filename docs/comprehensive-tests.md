# Comprehensive tests

The library's tests run in two tiers.

- **The main run** is a plain `swift test`. It keeps every unit and component test, the harness
  self-tests that build no node, and exactly one scenario per fixed user-visible regression: the
  scenario that fails with the fix undone (testing philosophy rule 3). Its target was 5 minutes;
  after the split and gating the slow unit suites below, the user accepted the time it measures
  (2026-11-30, below). By the user's decision of 2026-12-03 the world tests that are no fix's
  regression scenario left it too ("World tests gated by decision" below).
- **The comprehensive run** adds the rest of each regression's family (rule 4): every
  interface-transition permutation, every size edge on every route and recipient state, every
  medium of a scenario after the first, the ladders, and the twins, guards and bounds of each fix.
  It is opt-in, behind `RETICA_COMPREHENSIVE=1`.

The gate is one trait, `.comprehensive` (`Tests/ReTiCANodeTests/Comprehensive.swift`, with a copy
in each other target that uses it), an
`.enabled(if:)` on the variable, written with the tag `.tags(.comprehensive)`. A gated test is
listed as skipped in the main run, not dropped. A whole comprehensive suite carries it on its
`@Suite`; a suite that mixes both kinds carries it per test. A parameterized scenario whose first
case is a regression scenario is split in two: the kept case keeps the test's name, and every other
case runs in a `…Family` twin that calls it (`mainRunSplit`, Comprehensive.swift).

The ReTiCAMsgr app has the same two tiers (its `docs/comprehensive-tests.md`).

## What the comprehensive run covers

Each row is one family: the dimension it varies along, the suites or tests that cover it, and the
regression whose family it is. "Main" names what stays in the main run.

| Family | Dimension | Comprehensive tests | Expands |
|---|---|---|---|
| Interfaces: the transition matrix | first medium × second medium (8 kinds) × transition × recipient state × size; bursts; change of network; the MeshCore pairing row; the radio tie cells under each tie order | the 27 `InterfaceTransitionsFrom<Medium>{Online,Asleep,Off}` and `InterfaceTransitionsChangeNetwork*` suites (3627 cells), `InterfaceTransitionMatrixTests.everyTieCellIsAssertedUnderEachRadioTieOrder`, `.bobSendsRightAfterPairingOnMeshCore` | IS-1 (stale route), IS-21, IS-22, IS-24, IS-25, IS-26, IS-30. Main: the header and partition tests, and one cell each for IS-21, IS-22, IS-25 (`InterfaceTransitionRegressionCells`) |
| Interfaces: LAN and hub | the first path's state × the recipient's state, two sizes | every `InterfaceSwitchingTests` scenario but one, and the other three cases of the sleeping-phone test | IS-1. Main: `aMessageToAPhoneAsleepWhoseLANPathIsStaleIsPushed(.tiny, .justNow)` |
| Interfaces: a saved route after a relaunch | size | `RelaunchRestoredRouteScenarioTests` `.resource` | IS-30. Main: `.tiny` |
| Interfaces: a LAN peer that cannot hear us | fault onset (mid-session, before a relaunch) × send time (at onset, after the peer dropped us) × size | `OneWayLANPeerScenarioTests` (every case but one) | field failure 2026-12-19. Main: `aLANPeerThatCanNoLongerHearMeStopsBeingMyRoute(.tiny)` |
| Sizes: the ladder | 8 sizes × 3 topologies; two long messages at once, crossing | `MessageSizeLadderTests` (23 of 24 cells, both long-message tests) | `3d74fe8`, `6db84d7`. Main: 400 B through the relay |
| Sizes: online edges | each side of every threshold × topology × payload × stamp | `MessageSizeBoundaryTests` (every edge but one, the compressed hashmap edge) | IS-10. Main: 70,001 B refused at bob's 70 KB, shared segment |
| Sizes: the node's path (recipient off) | each side of every off threshold | `MessageSizeBoundaryOfflineTests` (all edges but three), the fallback side of the sync-limit refusal | IS-11, IS-12, IS-13 (departure), IS-14. Main: 256,001 B (IS-11), 69,871 B at bob's 70 KB (IS-12), 69,872 B explicit over the node's limit (IS-14) |
| Sizes: asleep (pushed) | each side of the push edge, batches | `MessageSizeBoundaryPushTests` | no fixed regression |
| Sizes: radio fragments | message and announce fragments on each paced medium | `MessageSizeBoundaryRadioTests` | no fixed regression |
| Sizes: split response | the response's `d` at and over the split, a two-message bundle, a node over the client's limit | `SplitResponseScenarioTests` (all four edges) | IS-31. Main-run guard: `LinkSessionSplitRequestResponseTests`; scenario: comprehensive |
| Sizes: the production topology | sizes off and on | `ProductionTopologyTests` off (all sizes), on (all but tiny), the third request's Resource | `0ea2a3f`, R58. Main: tiny on, 431 B at the third request |
| Media: a half-open delivery link | every medium kind plus LongFast | `HalfOpenDeliveryLinkScenarioTests` (8 of 9 media) | IS-32. Main: the hub |
| Media: a silent receiver mid-transfer | LongFast, MeshCore | `SilentReceiverMidTransferTests` | a documented limit, no fix |
| Recipient and node states: hub faults | restarts, deaf hubs, flaps, reconnect rates, culls, node announces | the twins, guards and bounds in `HubFaultTests` (14 of 27 tests) | the announce probe, governor and node-announce rows of the history table. Main: one test per row (below) |
| Recipient and node states: the sync link | sync phases, purge, many requests, node switches | `PropagationSyncLinkTests` (all but two scenarios, and the during-download case) | the sync-link close and the remembered request. Main: an empty sync closes the link; a request during the list phase |
| Time: keys and uptime | topology, burst, relaunch, a week | `KeyAgeAndUptimeTests` (4 tests, the relay topology) | `d4fb807`, `822a3ef`, two documented limits |
| Time: the announce governor | restarts, quiet announces, a week | `AnnounceRateScenarioTests` (4 of 5) | the governor. Main: twenty reconnects flood one announce |
| Failures before a send | topology, size, twins | `SendAfterFailureTests` (the relay topology, the other relaunch sizes, the recipient-relaunch Resource, the node-named-first and dropped-route twins) | `4d1d775`/`1b7cbd3`, `00cd77e`/`c004603` |
| Pushed link requests | replay order | `PushedLinkRequestTests` (two of three orders) | `1d38170`, `dbf878c`. Main: the push wake (`beforeSocket`) |
| Resource sends: a split send is cancelled | when the cancel lands (during a segment's transfer, as the last proof is due, between the segments of a two- and a three-segment send, with the next segment waiting its turn, after the last proof) × what happens while the cancelled segment is prepared (the link closes from either end, a second cancel, another send) × which of the fix's two packets is lost; the cost guard; a real thread; the node | the gated tests under "A split send is cancelled" in `ResourcePreparationOffMainTests` (ReTiCATransportTests, 12 tests, 17 cases; its header has the matrix), `SplitDeliveryCancelledBetweenSegmentsTests` | a cancel between segments reaches the receiver. Main: `aSplitSendCancelledBetweenSegmentsIsAdvertisedAndCancelledSoTheReceiverIsTold` |

## Slow unit suites gated by decision

One unit suite is comprehensive because of its cost alone, by the user's decision of
2026-11-30. It belongs to no scenario family and expands no regression. Each test target defines
its own copy of the trait (`Comprehensive.swift` in ReTiCAInterfacesTests and ReTiCATransportTests;
the test targets share no support module), and `Scripts/comprehensive/run.sh` runs it from its
own bundle (`<Bundle>:<Suite>` in its `units` list). `ResourceTimerTests` (ReTiCATransportTests),
gated by the same decision, is back in the main run by the user's decision of 2026-12-03: alone it
takes 0.05 s, and inside its bundle the difference it makes was within run-to-run noise.

| Suite | Target | Cost (last unsplit plain run) |
|---|---|---|
| `FCBDriverAdapterCBMTests` | ReTiCAInterfacesTests | about 140 s, serialized |

`FCBDriverAdapterCBMTests` holds 11 nested suites, declared in `extension FCBDriverAdapterCBMTests`
in their own files so that they share its serialization (the CoreBluetoothMock simulation is
process-global): the CBM-driven BLE, MeshCore, Meshtastic and RNode live-driver, live-interface,
coexistence and stop-ticket suites. The gate covers all of them, 152 tests; the 140 s is the
parent suite's time with them. To keep one in the main run, it would have to leave the nest and
keep its serialization some other way.

No other unit suite is gated.

## World tests gated by decision

By the user's decision of 2026-12-03, a main-run test that builds a world and is not in the table
"The one regression scenario per fix in the main run" below moves to the comprehensive run, and so
do the harness self-tests that build a world with nodes in it. They belong to no regression's
family and expand none. Each suite here is in `others` in `Scripts/comprehensive/run.sh`.

| Suite | Moved to the comprehensive run | Cases moved | Still in the main run |
|---|---|---|---|
| `PushedDeliveryTests` | `aPushedMessageIsShownBeforeTheSocketIsUp`, `aLongMessageToASleepingPhoneGoesToTheNodeNotThePush` (and `aPushedMessageIsNotShownAgainWhenTheSocketDeliversARetry`, since removed: below) | 3 | `aPushedMessageToAnOldKeyIsShown` (`1d2ec1b`) |
| `MessagingWorldMediaTests` | the whole suite (harness self-test, 10 tests over the media) | 53 | none |
| `InterfaceSwitchingHarnessTests` | the whole suite (harness self-test) | 5 | none |
| `WorldDeterminismTests` | `aStepDoesNotEndWhileAStampSearchRuns` (a world with two messengers and a real stamp search) | 1 | the quiet's two tripwires; its two four-run repeats were already comprehensive |
| `MessagingIntegrationTests` | the whole suite (12 tests) | 12 | none |
| `AnnounceAndPathIntegrationTests` | the whole suite (7 tests) | 7 | none |
| `RestartIntegrationTests` | the whole suite (10 tests) | 10 | none |
| `ProductionTopologyTests` | `aMessageThatArrivesBothWaysIsShownOnce(.tiny)` (its `…Family` twin, the Resource case, was already comprehensive; the split stays so the names do not change), `afterSwitchingNodesMailGoesToTheNewOneAndOldMailIsStillCollectable` | 2 | the three regression scenarios in the table below |
| `SendAfterFailureTests` | `afterTheLinkToAContactDiesTheNextLongMessageStillArrives(.sharedSegment)`, `aConfirmedMessageIsStillThereAfterTheRecipientRelaunches(.tiny)` (each `…Family` twin was already comprehensive; the splits stay so the names do not change), `aContactWhoComesBackAfterAFailedSendIsReachableAgain`, `aSendParkedWhileTheSocketWasDownGoesOutWhenItReconnects`, `aSendToTheNodeAfterItsParkGaveUpStillGoesOutOnceTheNodeIsBack` | 5 | the three regression scenarios in the table below |

98 cases in all left the main run (62 in a first step, 36 in a second), and the move removed none.
One was removed after it, in the comprehensive run: `aPushedMessageIsNotShownAgainWhenTheSocketDeliversARetry`
made a subset of the assertions of `aPushedMessageIsShownBeforeTheSocketIsUp` in the same world,
and both fail when the router's `seen` check is dropped or a pushed packet is ignored. The other 97
run there. Run alone on 2026-12-03 (debug, after the test-context lookup fix, other builds
running), the first step's four suites took 25 s of CPU in the main run before the move (load
average 16 to 20) and 9 s after it (load 31), nearly all of it `aPushedMessageToAnOldKeyIsShown`.
The second step's five suites took 25 s of CPU in the main run before (load 33 to 24, falling
from 200) and 6 s after (load 9). The main run's world scenarios, run alone in one process, went
from 110 s of CPU (119 s wall, load 205 falling to 36) to 99 s (111 s wall, load 41 falling to 14).

Not gated, and why: `WorldExclusiveTests` builds no world (0.2 s), and the two tripwires of
`WorldDeterminismTests` build an empty `MessagingWorld` only to drive its quiet (about a second);
they stay as harness self-tests, as do the header and partition checks that build no node
(`MessageSizeLadderTests.theLadderSizesAreWhatTheyClaim` makes two messengers to pack messages and
never brings them online). Every other world test in the main run is in the table below. The live
tier keeps its own gate (`Scripts/run-live-tests.sh`, docs/messaging-scenarios.md).

## The one regression scenario per fix in the main run

| Fix or issue | Scenario kept in the main run |
|---|---|
| `3d74fe8` (ENCRYPTED_MDU behind a relay), `6db84d7` (a link packet confirmed by its receipt) | `MessageSizeLadderTests.aMessageOfThisSizeArrivesOnceAndIsConfirmed(400, .throughRelay)` |
| `0ea2a3f` (a relay returns single-packet proofs) | `ProductionTopologyTests.aMessageToAPhoneThatIsOnGoesStraightThere(.tiny)` |
| `7a00261` (a hub's answer for a held route) | `SendAfterFailureTests.afterTheLinkToTheNodeDiesTheNextStoredMessageStillReachesIt` |
| `4d1d775`, `1b7cbd3` (parked destinations and restored paths) | `SendAfterFailureTests.afterARelaunchASendGoesOutWithoutLooking(400)` (`.tiny` is its control case and never parks) |
| `d4fb807` (the bounded deep scan) | `KeyAgeAndUptimeTests.aSenderHoldingAnOldKeyOfOursStillGetsThrough(.sharedSegment)` |
| `822a3ef` (one decrypt per download with the whole ring) | `KeyAgeAndUptimeTests.aMessageWaitingOnTheNodeOpensAfterManyKeyRotations` |
| `1d2ec1b` (pushed packets with the whole ring) | `PushedDeliveryTests.aPushedMessageToAnOldKeyIsShown` |
| `cc05764`, `3409554`, `f2585c5` (a stored send outlives a short node outage) | `ProductionTopologyTests.aLinkToTheNodeThatDiesWhileOpeningIsRetriedAndTheMessageIsStoredOnce` |
| `7745cb3`, `01e10a3` (the announce probe) | `HubFaultTests.aPhoneWhoseLaunchAnnounceTheHubMissedCanStillBeMessaged` |
| `00cd77e`, `c004603` (a replayed answer is `.pathConfirmed`) | `SendAfterFailureTests.aContactWhoIsGoneFailsEvenThoughTheHubStillRemembersThem` |
| the announce governor | `AnnounceRateScenarioTests.twentyReconnectsInTenMinutesFloodOneAnnounce` |
| `1d38170`, `dbf878c` (the writer wedge, pushed non-DATA ignored) | `PushedLinkRequestTests.afterReplayingAPushedLinkRequestTheNodeCanStillSendAndCollectItsMail(.beforeSocket)` |
| `d6139eb` (a lost proof charges a stored copy once) | `HubFaultTests.aShortStoredMessageSurvivesAMinuteInWhichTheHubSwallowsEverything` |
| the sync-link close | `PropagationSyncLinkTests.afterAnEmptySyncTheLinkToTheNodeIsClosed` |
| the remembered sync request | `PropagationSyncLinkTests.aSyncRequestDuringARunningSyncIsRunWhenItEnds(false)` |
| a node re-announces on connect | `HubFaultTests.afterTheHubRestartsAStandaloneNodeIsRelearnedAndStoresAMessageToAPhoneThatIsOff` |
| the probe keeps asking | `HubFaultTests.afterTheHubRestartsDeafPastBothRepairsTheConnectedPhonesAreReachableAgain` |
| the quiet refresh | `HubFaultTests.anIdleClientThatMayAnnounceQuietlyKeepsItsHubPathWithoutAFullAnnounce` |
| review I3/M1 (later repairs bounded, the cull-timed probe) | `HubFaultTests.aHubThatAnsweredOnceThenNeverAgainGetsAtMostFourRepairsADay` |
| the node's reconnect announce checked and rate-limited | `HubFaultTests.aNodeWhoseUplinkReconnectsTwentyTimesInTenMinutesAnnouncesOnce` |
| a release spends no attempt that was not due | `HubFaultTests.tenHoldReleaseCyclesWithNoTimePassingSpendNoDeliveryAttempt` |
| one rule for every timer across a hold | `HubFaultTests.aMessageWaitingOnAnUplinkThatFlapsForTwoMinutesIsNeverStuckOrFailedByIt` |
| probe repairs budgeted per interface | `HubFaultTests.aClientReconnectingEvery200sToAHubThatNeverAnswersSendsSixRepairsAnHour` |
| R52 (a later repair for a hub that never answered) | `HubFaultTests.aHubThatRestartsBeforeItEverAnsweredAndStaysDeafIsStillRepairedByTheLaterPhase` |
| R57 (one repair budget; review M2) | `HubFaultTests.aClientWhoseHubAnswersOnEveryOtherConnectionRepairsAtMostFourTimesIn30Minutes` |
| R57 (review M5, a node enabled while connected is probed) | `HubFaultTests.aNodeEnabledOnAConnectedInterfaceProbesItsHub` |
| R58 (the hand-off armed when the request is sent) | `ProductionTopologyTests.aMessageToAPhoneThatIsOffReachesTheNodeAtTheThirdLinkRequest(431)` |
| R55, R56, `f3b682d` | unit and component tests only (`LXMFRouterLinkAttemptTests`, `LXMFNodeAnnounceGovernorTests`), as before |
| IS-1 | `InterfaceSwitchingTests.aMessageToAPhoneAsleepWhoseLANPathIsStaleIsPushed(.tiny, .justNow)` |
| IS-10 | `MessageSizeBoundaryTests.eachSideOfAnEdgeArrivesOnceByItsMethod("delivery limit: 70001 incompressible sharedSegment (bob 70 KB)")` |
| IS-11 | `MessageSizeBoundaryOfflineTests.eachSideOfAnEdgeIsLeftWithTheNodeOnceAndCollected("PN transfer limit: 256001 incompressible fallback")` |
| IS-12 | the same test, `"pull cap: 69871 compressible explicit (bob 70 KB)"` |
| IS-14 | `MessageSizeBoundaryOfflineTests.aCopyOverTheNodesSyncLimitIsRefusedRetriedAndFails("PN sync limit: 69872 compressible explicit (node 64/70 KB)")` |
| IS-21 | `InterfaceTransitionRegressionCells.transition("uplink→meshtastic(longFast) moved online 431")` |
| IS-22 | `InterfaceTransitionRegressionCells.transition("hub→meshCore take online 2000")` |
| IS-24 | component tests only (`LXMFSlowLinkRetryTests`, `LXMFNodeFirstSendStampTests`); its matrix clauses are comprehensive |
| IS-25 | `InterfaceTransitionRegressionCells.transition("hub→meshCore senderFlapping asleepUnregistered tiny")` |
| IS-30 | `RelaunchRestoredRouteScenarioTests.afterARelaunchASavedRouteOnALANPeerThatIsGoneDoesNotDelayTheMessage(.tiny)` |
| field failure 2026-12-19 (a LAN peer that no longer hears us stays a route) | `OneWayLANPeerScenarioTests.aLANPeerThatCanNoLongerHearMeStopsBeingMyRoute(.tiny)`. With a peer accepted on its multicast and never withdrawn (the reference rule) every scenario fails, and the `.resource` cases end failed ("Not sent"), as on the phone |
| IS-31 | main-run guard: `LinkSessionSplitRequestResponseTests` (ReTiCATransportTests); scenario: comprehensive (`SplitResponseScenarioTests`, about 225 s a cell). With only the receiver's reassembly undone, 3 of its tests fail with 8 issues; with the sender's split undone, 2 fail (fix wave, 2026-11-29) |
| IS-32 | `HalfOpenDeliveryLinkScenarioTests.aMessageIntoALinkTheRecipientForgotIsDeliveredOnceOnANewLink(.hub)` |
| IS-13, IS-20, IS-26 | none: a departure and two reference-equal behaviours, not fixes |
| IS-23 | none: a harness artefact |
| IS-33 | app only (ReTiCAMsgr's main run) |
| the store kept every finished effect task of a long-lived effect (TCA 1.26.2; fixed in the TCA copy `Package.swift` names, 2026-12-10) | `LongUptimeScenarioTests.aRelayedFrameCostsTheSameAfterManyFrames`, `.anAnnounceTickCostsTheSameAfterManyTicks` (no world: a real `Store` over `TransportEndpoint` and over `AutoInterface`; serial tier). With `Core.swift` of tag 1.26.2 put back, both fail on retained bytes per event (about 2,370 B against a bound of 200) |
| a split send cancelled between segments left the receiver holding the proven segments, untold (since `904344d`; the segment being prepared is now advertised and cancelled at once) | `ResourcePreparationOffMainTests.aSplitSendCancelledBetweenSegmentsIsAdvertisedAndCancelledSoTheReceiverIsTold` (ReTiCATransportTests; no world: two `LinkSession`s and a held preparer). With the cancel stopping the preparation again, it fails with 8 issues |

The three IS-21, IS-22 and IS-25 cells also run in their matrix suites, so they run in both tiers.

## How to run it

```
swift build --build-tests --package-path . --scratch-path <scratch>
SCRATCH=<scratch> Scripts/comprehensive/run.sh <log-dir>
```

It runs every suite that holds a comprehensive test as its own process, at most 9 at once
(`PROCESSES`, ruling S35), the matrix suites first with 6 cases at once each (`WORKERS`). A mixed
suite runs whole, so its main-run tests run again. Give suite names to run some
(`Scripts/comprehensive/run.sh <log-dir> InterfaceTransitionsFromHub HubFaultTests`). One test or
suite alone: `RETICA_COMPREHENSIVE=1 swift test --filter <name>`. `Scripts/transition-matrix/run.sh`
still runs the matrix alone, and sets the variable itself.

Measured on this Mac (2026-11-30), nothing else running before it: 2,521 s (42 minutes) for its 48
processes. The longest are `SplitResponseScenarioTests` (1,327 s, run first),
`InterfaceTransitionsFromLANAsleep` and `…FromLANOff` (about 1,045 s each) and
`InterfaceTransitionsFromMeshCoreAsleep` (883 s).

### The main run over several processes

```
swift build --build-tests --package-path . --scratch-path <scratch>
SCRATCH=<scratch> Scripts/main-run/run.sh <log-dir>
```

It runs the same tests as a plain `swift test` (the main-run tier, `RETICA_COMPREHENSIVE` unset),
each exactly once, over `PROCESSES` lanes at once (default 6), and exits 0 only when every
process passed and every test ran or was skipped exactly once (1: a test or process failed; 2:
the exactly-once check failed). A plain `swift test` still works and stays the reference; one
process uses about one core, which is why this is faster.

- **Listing and assignment.** It lists every test with `swift test list` and splits them into
  units: a top-level suite (with everything nested in it), or one test outside any suite. Each
  unit is one `--filter` anchored on its whole ID (`^Target\.Suite/`, or
  `^Target\.name\(args\)/[^/]*$`), so a suite whose name begins another's
  (`MessageSizeBoundaryTests`, `MessageSizeBoundaryOfflineTests`) is never caught twice.
  Units go to lanes longest first, each to the lane that ends soonest
  (`Scripts/main-run/mainrun.py plan`). A lane runs one process per test target it holds, one
  after another. Suites that carry `.worldExclusive` on their `@Suite(` line run in processes of
  their own, apart from unit tests: a `TestStore` made by a unit test before a world can turn the
  main serial executor off during that world's quiet ("MainSerial", `WorldQuiet.swift`). The
  plan is kept in `<log-dir>/plan`; `PLAN=<dir>` runs a saved plan again.
- **The serial tier.** After the lanes end, one process at a time, each alone: the wall-clock
  benchmarks (`RehydrationScaleTests.swift`'s four, `AnnounceScaleTests.swift`'s two,
  `SplitTableTests.swift`'s two timed ones), `AutoInterfaceDriverLiveTests` (its held-delivery
  test fails under load only, even beside the rest of its own bundle), `LongUptimeScenarioTests`
  (its bounds are on what the whole process keeps on its heap and on the instructions it retires
  per event; 14 to 47 s alone, by the machine's load), the rest of the interfaces
  bundle in one process (it holds the tests over real sockets, which failed now and then beside
  busy lanes), and `ReTiCAWriterRaceTests`. The list is `SERIAL_UNITS` and `SERIAL_TARGETS` in
  `mainrun.py`. It took about 40 s before `LongUptimeScenarioTests` joined it (2026-12-10).
- **Weights.** `Scripts/main-run/weights.txt` holds the CPU seconds each unit costs.
  `Scripts/main-run/measure-weights.sh <log-dir>` regenerates it on a quiet machine: every unit
  alone in its own process (about 4 minutes, 4 at once), then every bundle whole in one process
  (about 4 minutes). A unit's weight is its CPU alone less its bundle's median (mostly process
  start), scaled so a bundle's units add up to the bundle's own CPU. A unit missing from the file
  (a new suite or test) still runs, at 2 s for a suite and 0.5 s for a test.
- **What it prints and keeps.** One log and one xUnit file per process
  (`<log-dir>/<job>.log`, `.xml`); each log ends with `exit <code> wall <s> s cpu: user <s> sys
  <s>`. `<log-dir>/summary.txt` has every process's exit, wall, CPU and test count, the
  exactly-once line, and every failed, missing or repeated test by its full name.
- **Exactly once.** The check (`mainrun.py check`) reads every process's xUnit file and requires
  each name `swift test list` printed to be reported, run or skipped, exactly once. Gated tests
  count as reported because they show as skipped, as under `swift test`. Shown failing both ways on
  2026-12-03: a plan without `MessageSizeBoundaryTests` reported its 5 tests missing, and one with
  `OwnRatchetTests` in two processes reported its 20 tests repeated; both exited 2.

The main run's time is checked with `Scripts/check-main-run-time.sh <scratch>` after a build: it
prints the wall time and the 5 slowest suites and exits non-zero over `BUDGET` (default 300 s, the
original target) or when the run failed. `PARALLEL=1` times `Scripts/main-run/run.sh` instead of a
plain `swift test` (the log argument is then a directory) and prints the 5 slowest processes.

Measured 2026-12-03 at `c946ea3` (`test-speed/integration`: the test-context lookup fix, the
stamp, unit and world-gating lanes, without the world-stepping change), debug build. The machine
was never idle: other apps held 2 to 4 cores throughout, so each run's load average is given (1
minute, before and after), and CPU is user + sys of the whole run.

| Run | Wall | CPU | Load | Failures |
|---|---|---|---|---|
| plain `swift test` | 240 s | 279 s | 17 → 13 | 2 `RehydrationScaleTests` bounds |
| plain `swift test` | 250 s | 282 s | 15 → 17 | the same 2 |
| runner, 4 processes | 153 s | 442 s | 11 → 19 | `splitTableDumpsAsOneFlatCollection` (below) |
| runner, 4 processes | 140 s | 404 s | 22 → 15 | `aHeldDelivery…` (load-only) |
| runner, 6 processes | 117 s | 406 s | 17 → 20 | none |
| runner, 6 processes | 122 s | 420 s | 48 → 21 | none |
| runner, 8 processes | 128 s | 454 s | 20 → 36 | `aHeldDelivery…` (load-only) |
| runner, 8 processes | 128 s | 448 s | 32 → 56 | none |
| runner, 6, serial `AutoInterfaceDriverLiveTests` | 113 s | 369 s | 14 → 15 | none |
| the same, through `PARALLEL=1` | 121 s | | 13 → 27 | none |

Six processes was fastest: eight put more processes than this Mac has cores beside the other
apps, and four leaves the node bundle's halves as the longest lanes. At 6 the longest lane is
`transferEndToEndThreeMegabytesConfirmWithMonotonicProgress` alone (about 42 s of CPU when the
machine is quiet, 60 to 70 s in these runs), the world processes about 55 s each, and the
serial tier about 35 s; that test is the floor for any process count. Under a load of 90 to 186
(someone else building) the runner took 234 s and two load-sensitive tests failed (below).

The runner's failures match a plain `swift test` apart from load-dependent ones. Every benchmark
and `ReTiCAWriterRaceTests` passed alone and in the serial tier of every run (load about 17);
in a plain `swift test` two or three `RehydrationScaleTests` bounds fail in every run, beside the
rest of the bundle. Seen in the runner only under load, each passing 10 of 10 alone:
`AutoInterfaceDriverLiveTests.aHeldDeliveryKeepsOnePendingTaskPerSocketAndCoalescesUpToTheLimit`
(2 of 6 runs before its suite moved to the serial tier), `theNewerListenSurvivesALateOlderOne`
(once), `LinkPlaneStampedRequestTests.aSearchThatTimesOutFailsTheLinkWithoutSendingARequest`
(once), and at load 90 and over `cancelPropagationStampsStopsADeliveryStampSearchForTheCopy` (its
60 s limit) and `PathRequestStampTests.aStampedPathRequestIs64BytesAndValidates`.
`splitTableDumpsAsOneFlatCollection` fails in 2 of 20 runs alone: it compares the dump of a
two-key dictionary with a split one, and their order follows the process's hash seed, so it fails
the same way under a plain `swift test`. No MainSerial issue was recorded in any of the runner's
2,720 process logs (the self-test's expected one aside); in the whole node bundle in one process
it was, once (`RelaunchRestoredRouteScenarioTests`, `.tiny`).

A second set of runs the same evening (load 13 to 21 throughout, other apps holding about four
cores) is why the interfaces bundle is in the serial tier. With it in a lane, one run of one
failed `TCPListenerLiveTests.restartWithoutStopReportsOldConnectionsClosed` (ten binds refused in
a row). With the whole bundle in the serial tier in one process,
`AutoInterfaceDriverLiveTests`' held-delivery test failed in the one run tried, so that suite
keeps a process of its own. With the tier as it is now, seven runs: six passed (three at 6
processes, 137 to 140 s; three at 4 processes, 138 to 140 s) and one failed
`LinkPlaneStampedRequestTests.aSearchWhoseInterfaceDisconnectsIsCancelled` (a 5 s real-time
wait for an action, 148 s, 6 processes). At this load 4 and 6 processes take the same time, because
the lane that holds the 3 MB transfer alone (84 to 90 s here) is the longest either way; 6 stays
the default for the lighter load of the table above. A test that waits on real time can still
fail in the runner when the machine is busy; none of the benchmarks did.

Measured 2026-11-30, before the test-context lookup fix and the gating, load under 3: the plain
main run took 635 s and 639 s (before the split, about 2,200 s), with `RehydrationScaleTests`,
`LXMFFallbackPhotoTests` (a 60 s limit) and the held-delivery test failing.

## When to run it

- Before a release, and before a TestFlight upload of the app built against this library.
- After any change to routing (Transport, the router's paths), an interface or its driver,
  Resource or LinkSession transfer, a size limit, or the propagation node.
- After any change to `MessagingWorld` (or the app's `AppWorld`), since a harness change can make
  every scenario pass for the wrong reason.

## Comparing a run with the last one

- The main run over processes: compare two `<log-dir>/summary.txt` files. The exactly-once line
  gives the counts (on 2026-12-03: 3,553 listed, 3,203 passed, 350 skipped); every failure is
  named there with its process.
- Each suite's log ends with `exit <code> wall <s> s`, and its `Test run with N tests … passed`
  line. `run.sh` prints both for every suite at the end; compare the test counts and failures
  suite by suite.
- The matrix's CELL lines: `Scripts/transition-matrix/compare-runs.py <last-run-dir> <this-run-dir>
  [fast|all]` compares every cell's virtual time and costs; `Scripts/transition-matrix/failures.py
  <run-dir>` lists every failed clause.
- The last recorded run: 2026-11-30, branch `test/comprehensive-split` at `fa75944`, logs in
  `/tmp/ReTiCA/comprehensive-logs/comp` (not kept in the repo). All 48 suites passed
  (`WorldDeterminismTests` with its 2 known issues). Its 4,706 CELL lines over 28 matrix suites
  equal those of the 11e run A line for line, the baseline the final fix wave also matched at
  `2caf485`.
  The case counts reconcile: for each of the 156 world tests before the split, the cases the main
  run ran plus the cases of its `…Family` twin, or of the test itself where it is gated whole,
  equal the cases it had before.
  The 2026-12-03 gating ("World tests gated by decision") moved cases and removed none:
  `PushedDeliveryTests` 4 = 1 main + 3 gated (of which 1 was then removed, so 1 + 2 now),
  `MessagingWorldMediaTests` 53 = 0 + 53,
  `InterfaceSwitchingHarnessTests` 5 = 0 + 5, `WorldDeterminismTests` 5 = 2 + 3 (2 of the 3 were
  gated before); and in its second step `MessagingIntegrationTests` 12 = 0 + 12,
  `AnnounceAndPathIntegrationTests` 7 = 0 + 7, `RestartIntegrationTests` 10 = 0 + 10,
  `ProductionTopologyTests` 24 = 3 main + 21 gated (19 of the 21 were gated before),
  `SendAfterFailureTests` 14 = 3 + 11 (6 of the 11 were gated before).

## The rule for new tests

A fix for a user-visible failure adds one scenario that fails without it, in the main run. The
rest of the regression's family (other media, sizes, recipient states, orders, guards and bounds)
goes behind `.comprehensive`. So does any other new test that builds a `MessagingWorld` or runs
longer than about 10 s. Add a new gated suite to `others` in `Scripts/comprehensive/run.sh`, and a
row to the tables above.

A regression scenario that costs more than about 30 s may itself be comprehensive, but only when a
fast lower-level test that fails with the fix undone runs in the main run. Record it in the table
above as "main-run guard: <test>; scenario: comprehensive", with the mutation that showed the guard
fails. IS-31 is the one case so far.
