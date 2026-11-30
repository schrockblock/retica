# Messaging scenarios

What the integration scenarios cover, which past fix each one reproduces, and how to run the live
tier against the reference implementation.

The simulated scenarios run real `LXMFNode`, `LXMFServiceNode` and relaying `TransportEndpoint`
stores on the `MessagingWorld` harness (`Tests/ReTiCANodeTests/MessagingWorld.swift`), in virtual
time. Since 2026-11-29 the ordinary `swift test` runs only one scenario per fixed regression (the one
that fails without the fix); the rest of each family, the matrices included, is the comprehensive run,
behind `RETICA_COMPREHENSIVE=1` (`Scripts/comprehensive/run.sh`). Which scenario stays in the main
run, and when to run the rest: [comprehensive-tests.md](comprehensive-tests.md). The live tier runs
one real `LXMFNode` over a loopback socket against reference RNS 1.6 / LXMF 1.3 processes, in real
time, and is off unless its Python is named.

## The size ladder

Sizes are the total `LXMessage.packed.count` (`MessageSize` in `MessagingWorld.swift`). Up to 399 a
message is one packet to the recipient's address; 400 to 431 it is one packet over a link; from 432
it is a Resource over a link.

Columns:

- **segment**: two clients on one shared TCP segment, nothing relaying.
- **relay**: two clients that reach each other only through a relaying transport node.
- **LAN**: two clients on AutoInterface.
- **node behind relay**: what ships. Two phones and a propagation node, each connected only to one
  relay, sending with fallback on; "off" is a recipient that is unplugged and later collects from the
  node, "on" is one that is online.
- **pushed**: the recipient's socket is down and the hub's push service hands it single packets.
- **live reference**: through a reference RNS 1.6 hub to a reference LXMF 1.3 peer that echoes back.

`Ladder` below is `MessageSizeLadderTests.aMessageOfThisSizeArrivesOnceAndIsConfirmed(size:topology:)`,
run with `Topology.sharedSegment`, `.throughRelay` and `.lan`. `Off` and `On` are
`ProductionTopologyTests.aMessageToAPhoneThatIsOffIsLeftWithTheNodeAndCollected(size:)` and
`ProductionTopologyTests.aMessageToAPhoneThatIsOnGoesStraightThere(size:)`. `Live` is
`LiveMessagingLadderTests.aMessageOfThisSizeReachesAReferencePeerAndItsEchoComesBack(size:)`.

| Size | segment | relay | LAN | node behind relay | pushed | live reference |
|---|---|---|---|---|---|---|
| tiny ("hi") | Ladder | Ladder | Ladder | Off, On | `PushedDeliveryTests.aPushedMessageIsShownBeforeTheSocketIsUp`, `.aPushedMessageToAnOldKeyIsShown`, `.aPushedMessageIsNotShownAgainWhenTheSocketDeliversARetry` | Live |
| 399 fitsAnyHeader | Ladder | Ladder | Ladder | Off, On | none | Live |
| 400 oneOverAnyHeader | Ladder | Ladder | Ladder | Off, On | none | Live; `LiveMessagingLadderTests.aMessageToAReferencePeerThatIsOffIsAcceptedByTheReferenceNodeAndDeliveredWhenItReturns` (the reference node's own store holds it, our direct copy is then cancelled, and the returning reference peer collects it from the node: method PROPAGATED, signature valid, once) |
| 407 referenceOnePacket | Ladder | Ladder | Ladder | Off, On | none | Live |
| 408 oneOverReference | Ladder | Ladder | Ladder | Off, On | none | Live |
| 431 fillsALinkPacket | Ladder | Ladder | Ladder | Off, On | none | Live |
| 432 oneOverALinkPacket | Ladder | Ladder | Ladder | Off, On | none | Live |
| 2000 resource | Ladder; `MessageSizeLadderTests.twoLongMessagesSentTogetherBothArrive`, `.longMessagesCrossingInBothDirectionsBothArrive` | Ladder; same two | Ladder; same two | Off, On; `ProductionTopologyTests.aLinkToTheNodeThatDiesMidUploadIsRetriedAndTheMessageIsStoredOnce` | `PushedDeliveryTests.aLongMessageToASleepingPhoneGoesToTheNodeNotThePush` (nothing pushed opens to it; the woken phone collects it from the node while the sender is unplugged); `PushedLinkRequestTests.afterReplayingAPushedLinkRequestTheNodeCanStillSendAndCollectItsMail` (the sender's pushed link requests are replayed before the socket is up, after it is up, and right after a same-process redial; they open nothing, and the phone still collects the message and can send) | Live; `LiveMessagingLadderTests.afterTheReferencePeerDropsItsLinksTheNextLongMessageStillArrives` (the second message arrives over a new link) |

Single packets are the only thing a push carries, so "none" in the pushed column for 399 to 432 is a
gap in the scenarios, not a claim that those sizes cannot be pushed: 399 is one packet and could be.

## History: the fix each scenario reproduces

Each of these fails with its fix undone. "Added in" names the commits that added and revised the
scenario. The mutation that undoes each fix is spelled out in the plan,
`docs/superpowers/plans/2026-11-17-messaging-scenario-matrix.md` (each task's "Mutation" step), and,
for the fixes the scenarios themselves found (`6db84d7` onwards), in each fix commit's message.

| Fix | What went wrong | Scenario | Added in |
|---|---|---|---|
| `3d74fe8` opportunistic only up to RNS `ENCRYPTED_MDU` | a 384 to 391 byte payload never sent behind a relay: the relay's header made the packet too large | `MessageSizeLadderTests.aMessageOfThisSizeArrivesOnceAndIsConfirmed`, sizes 400 and 407 on `.throughRelay`; live: `LiveMessagingLadderTests.aMessageOfThisSizeReachesAReferencePeerAndItsEchoComesBack`, sizes 400 and 407 through the reference hub | `eea70c1`; live `4407bf5` |
| `0ea2a3f` a relay returns single-packet proofs | a message through a relay arrived but its sender was never told | `ProductionTopologyTests.aMessageToAPhoneThatIsOnGoesStraightThere`, sizes tiny and 399 | `9fda83c` |
| `7a00261` a hub's path answer for a held route is reported | after a link to the node died, the next stored message never left | `SendAfterFailureTests.afterTheLinkToTheNodeDiesTheNextStoredMessageStillReachesIt` (fails with this fix alone undone) | `7a458de` |
| `4d1d775` parked destinations connect once Transport holds a route; `1b7cbd3` the router knows restored paths | after a relaunch, a node named before the saved paths loaded, or a contact, was never reached | `SendAfterFailureTests.aNodeNamedBeforeTheSavedPathsLoadIsStillReached` (fails with `7a00261`, `4d1d775` and `1b7cbd3` all undone), `SendAfterFailureTests.afterARelaunchASendGoesOutWithoutLooking` (fails with `4d1d775` and `1b7cbd3` undone). Each of the two covers the other's case, so neither alone is observable here | `7a458de`, `2e1ae70` |
| `d4fb807` bound the inbound own-ratchet decrypt cost (the deep scan) | a sender holding an old key of ours could not get through | `KeyAgeAndUptimeTests.aSenderHoldingAnOldKeyOfOursStillGetsThrough`, `.moreOldKeyMessagesThanTheBurstAllArriveEventually`, `.aRelaunchAfterManyRotationsStillOpensAMessageToAnOldKey` | `218ea12`, `5db4804` |
| `822a3ef` one decrypt per download with the whole ring | a message waiting on the node did not open after many key rotations | `KeyAgeAndUptimeTests.aMessageWaitingOnTheNodeOpensAfterManyKeyRotations` | `218ea12`, `5db4804` |
| `1d2ec1b` pushed packets decrypt with the whole ratchet ring | a pushed message to an old key was not shown | `PushedDeliveryTests.aPushedMessageToAnOldKeyIsShown` | `d1611e3`, `21d8969` |
| `6db84d7` a message sent as one link packet is confirmed by its receipt (reference LXMessage.py:489-497) | a direct message of 400 to 431 bytes packed arrived, but its sender was never told: it reported `.failed`, or with fallback on stored a needless copy on the node | `MessageSizeLadderTests.aMessageOfThisSizeArrivesOnceAndIsConfirmed`, sizes 400, 407, 408 and 431 on all three topologies; `ProductionTopologyTests.aMessageToAPhoneThatIsOnGoesStraightThere`, sizes 400 to 431 (outcome, and nothing stored on the node); `SendAfterFailureTests.afterARelaunchASendGoesOutWithoutLooking`, size 400; live: `LiveMessagingLadderTests.aMessageOfThisSizeReachesAReferencePeerAndItsEchoComesBack`, sizes 400 to 431 | `eea70c1`, `9fda83c`, `7a458de`; live `4407bf5` |
| `cc05764`, `3409554`, `f2585c5` a stored send outlives a short propagation-node outage: the node's link is reopened a retry wait after it closes, a propagated copy is charged nothing while that link is reopened, and every link-up sends and charges the copies waiting for it, each once (reference LXMRouter.py:3269-3291) | a node away for a minute while its link was being opened, or mid-upload, failed the message and never stored it. The bound kept, per copy: a Resource-sized one at most 5 uploads and 25 link requests; a packet-sized one at most 6 link-ups and 30 link requests (`LXMFRouter.State.propagationLinkRetryWaits`). Behind a slow link the wait stretches, so a node that never answers fails a message after about 9 minutes at an 80 s wait | `ProductionTopologyTests.aLinkToTheNodeThatDiesWhileOpeningIsRetriedAndTheMessageIsStoredOnce`, `.aLinkToTheNodeThatDiesMidUploadIsRetriedAndTheMessageIsStoredOnce` | `9fda83c`, `69e3623` |
| app `63833f1` ten-hour re-announce; then `7745cb3`, `01e10a3` a connect-time announce the hub missed is detected and re-sent: 75 s after its delivery announce on a hub uplink the library asks the hub for a path to itself, and announces again there (at most twice per connection) when no answer comes within 15 s (`LXMFNode.AnnounceProbe`) | a hub that missed a phone's launch announce never learned it | `HubFaultTests.aPhoneWhoseLaunchAnnounceTheHubMissedCanStillBeMessaged`, `.afterTheHubRestartsAndIsDeafForItsFirstMinuteMessagesFlowAgain`, `.afterTheHubRestartsASilentHostIsCutOffOnlyUntilTheLibraryRepairsItsAnnounce` (hosts that never announce on reconnect); live: `LiveMessagingLadderTests.aHubThatHeardOurAnnounceEchoesItWhenAsked` (a reference hub answers the probe) | `2362a5f`, `adb1bd9`, `7745cb3` |
| `fb96b76` revert: cached path responses do not report `.pathLearned`; then `00cd77e`, `c004603` a hub's replayed answer confirms or re-homes a route as `.pathConfirmed` | a vanished contact showed as just heard | `SendAfterFailureTests.aContactWhoIsGoneFailsEvenThoughTheHubStillRemembersThem`; `7a00261` brought it back, and the hub's answer is now reported as `.pathConfirmed`, which ends the park without touching the contact. The same holds when the copy moves a route off an interface that has gone: `SendAfterFailureTests.aContactWhoseOnlyRouteDroppedIsNotShownAsFreshlyHeardWhenTheHubRemembersThem` (a LAN contact switches off, the hub's copy re-homes the route) | `7a458de`, `c004603` |
| app `3657bf7` one dial per node per launch (a foreground leaves a dial younger than 20 s alone; an older one is redialed); dial history in the diagnostics; `ecee10e` a dial before the path monitor's first report is recorded `unknown`, not `none` | every cold launch dialed the hub twice a second apart, each connection carrying an announce | app (`ReTiCAMsgrCore`): `AppDialScenarioTests.aColdLaunchDialsEachNodeOnce`, `.aForegroundWhileConnectingDoesNotDialAgain` (fail without the fix); guards `.aForegroundAfterADialStuckConnectingRedials`, `.aForegroundAfterADropDialsOnce`, `.aPushWakeWhileConnectedDoesNotDial`, `.twentyForegroundBackgroundCyclesMakeTwentyDialsNotForty`; export `.theExportListsALaunchAForegroundAndAReconnectWithTheirOutcomes`, `.theDialHistoryWrittenBeforeARelaunchIsStillExported`, `.aDialBeforeThePathMonitorReportsIsListedAsUnknownNotNone` | `3657bf7`, `ecee10e` |
| `feat/announce-governor` (announce rate limiting plan, Task 4): the announce governor (`LXMFNode.fullAnnounceMinInterval`): an unprompted delivery announce on an interface where the host allows quiet announces is full at most once per 30 minutes (or when its content changed), quiet otherwise; a probe repair is always full; no unprompted announce in the same wall-clock second as the previous one | a phone that reconnected often flooded the network with one full announce per reconnect (the Qphone report: about 50 an hour), and hubs rate-limit announces | `AnnounceRateScenarioTests.twentyReconnectsInTenMinutesFloodOneAnnounce` (the observer on the other relay hears 21 announces without the governor, 1 with it), `.aReconnectAfterAHubRestartReteachesTheHubWithAQuietAnnounce`, `.aPeerThatOnlyHeardTheFullAnnounceCanStillSendAfterQuietOnes`; guards `.aHubThatDropsQuietAnnouncesStillLearnsTheClientWithinTwoMinutes` (the probe's full repair), `.aWeekOfUptimeStillAnnouncesEveryTenHours`; unit: `LXMFNodeAnnounceGovernorTests` (including `.aReconnectInTheSameSecondStillEndsWithTheHubsPathOnTheNewConnection`) | `feat/announce-governor` |
| app `4930913`, `a0a520b` (announce rate limiting plan, Task 5): the app adopts the governor. It consents to quiet announces per node by ruling R9 (on a node it is not push-registered with; on its push node only when that hub's last `/register` response said `binds_path_responses`), before every governed announce (interface-up and the radio-down re-announce); saves the governor's memory (by `tcp:host:port`) and hands it back at launch before `registerDelivery`. The tap, a name change and the ten-hour ticker stay full | each foreground of a phone flooded a full announce through its hub (about 50 an hour in the Qphone report), and so did each relaunch | app (`ReTiCAMsgrCore`): `AppAnnounceRateScenarioTests.aConversationWithTwentyBackgroundingsFloodsOneAnnounce` (21 floods per phone without it, 1 with it), `.aRegisteredPhoneIsReboundOnEveryForeground`, `.aPushHubWithTheCapabilityGetsQuietOnes`, `.aRelaunchInsideTheIntervalDoesNotFlood` (fail without the fix); guards `.aPushHubWithoutTheCapabilityGetsFullAnnounces`, `.aPhoneBehindAHubWithoutTask2StillGetsItsMessages`, `MeshtasticWholeSliceProbeTests.meshSliceARadioGoingDownAfterAPushRegistrationReannouncesFullOverTCP` (fail when R9 lets quiet announces reach a hub that binds only on full ones, or forgets the registration at relaunch), `.aNameChangeAnnouncesAtOnce`, `.theAnnounceTapAnnouncesAtOnce` | `4930913`, `a0a520b` |
| lib `f3b682d` (announce rate limiting, final review M1): an explicit announce in the same wall-clock second as one of ours waits for the next second (≤ 1 s), full, unless that interface already had a full announce of the same content in this second | a name change or Announce tap in the second of a quiet reconnect announce was dropped by the hub (emission time not newer) yet recorded as that hub's last full announce, so the new name was not flooded for 30 min to 10 h | lib (`ReTiCANodeTests`): `LXMFNodeAnnounceGovernorTests.aNameChangeInTheSameSecondAsAGovernedAnnounceEndsWithTheHubHoldingTheNewName` (hub held "Old" without it); guard `.anExplicitAnnounceDuplicatingAFullOneInTheSameSecondGoesOutAtOnce` | `f3b682d` |
| app `9808a2b` (announce rate limiting, final review I1): the radio-down re-announce sends `.announceDeliveryFullOnInterface` on each TCP target, full whatever the governor's interval and R9 consent; same-second guard and 10-min throttle kept | since Task 5 the radio-down re-announce was governed, so on a phone with quiet consent inside 30 min it went quiet and stopped at the hub; peers beyond it that routed through the radio were not moved off it | app (`ReTiCAMsgrCore`): `MeshtasticWholeSliceProbeTests.meshSliceARadioGoingDownOnAnUnregisteredPhoneReannouncesFullOverTCPInsideTheInterval` (quiet without the fix); guard `.meshSliceASecondRadioDropInsideTenMinutesAddsNoTCPAnnounce`; lib `LXMFNodeAnnounceGovernorTests.aFullOnInterfaceAnnounceIsFullInsideTheIntervalAndWaitsOutTheSameSecond` | `9808a2b` |
| `1d38170` the TCP writer can no longer be wedged, and a TCP interface writes only while online (reference TCPInterface.py:314-315); `dbf878c` a pushed packet that is not DATA is reported as `.pushedPacketIgnored` and not acted on | a phone that replayed pushed link requests while redialing its hub opened half-open links, sent proofs nobody waited for, and could wedge its hub socket so that nothing more was sent until it was rebuilt | `PushedLinkRequestTests.afterReplayingAPushedLinkRequestTheNodeCanStillSendAndCollectItsMail`, all three replay orders (the writer race itself is pinned by `TCPWriterWedgeTests`, below the harness) | `dbf878c`, `0854c43` |
| `d6139eb` a lost proof charges a stored-for-pickup packet copy once: its receipt timeout closes the node link instead of charging a second attempt (reference `__link_packet_timed_out`, LXMessage.py:638-643; LXMRouter.py:3269-3284) | a short message (one link packet to the node) whose proofs were lost on an open link was charged twice per loss, by its retry timer and again by the packet's receipt timeout, so about 30 s of silence used up its five attempts and it failed, where a long message survived the same outage. Now the timeout closes the node link, the copy is charged nothing while the link is reopened, and the link-up sends it once | `HubFaultTests.aShortStoredMessageSurvivesAMinuteInWhichTheHubSwallowsEverything` (the hub drops everything alice writes for 85 s, about 60 s of it after the hand-over; asserts two charges at the end of the outage, stored once, collected by the recipient once). It passes about 5 s short of the node's establishment budget: a 90 s outage fails the short message (see the limit below), so a timing change that flips it is that limit moving, not necessarily a regression. Unit: `LXMFRouterLegTests.routerLegAPropagatedPacketsReceiptTimeoutClosesTheNodeLinkAndChargesNothing`, `.routerLegAPropagatedPacketsReceiptTimeoutIsIgnoredWithoutAnOpenLinkOrWhileTransferring` (link establishing, awaiting a path, or the copy's Resource transferring: nothing closed, nothing charged) | `d6139eb` and the commit after `afa9351` |
| (this commit) the link to the propagation node closes when a sync completes and nothing else needs it (`LXMFRouter.Action.syncFinished`: after an empty offer, an empty download, or the node's answer to the purge that follows a download; kept while any copy for the node is pending, queued, transferring or in its stamp search, explicit sends included); that close keeps `complete` and its last result, as reference shows them until lxmd reaps the link; a sync request during the purge waits for its answer and then runs on the same link; each sync `/get` sent or answered re-arms the client's idle timer for the link, and each request a ReTiCA-hosted node receives re-arms the node's; a sync request while one is in progress is not restarted but remembered, and runs once when the running sync ends (see the next row), and switching nodes ends a sync in progress at idle. Deliberate departure from reference, whose client leaves the link open after a sync (LXMF 1.3 LXMRouter.py:1815-1818, 1850-1861) and lets lxmd reap it after 180 s without data (`P_LINK_MAX_INACTIVITY`, :1072-1080) | every sync left the link open for 600 s sending keepalives (a ReTiCA-hosted node idles it out only after the same 600 s, through its client router); a sync on a link opened about 600 s earlier for a send could be cut off by the idle close at either end (`transferFailed`); and a second sync request during a download restarted the sync, discarding the download in flight and fetching it again | `PropagationSyncLinkTests.afterAnEmptySyncTheLinkToTheNodeIsClosed` (closed at both ends within 5 s, no keepalive in the next 600 s), `.aSyncThatDownloadsTwoMessagesDeliversEachOnceAndThenClosesTheLink`, `.aSyncWhileAShortStoredCopyAwaitsItsProofLeavesTheLinkUp`, `.twoSyncRequestsInQuickSuccessionDownloadALongMessageOnce` (the node serves it once), `.aSyncOnALinkOpenedNearlyTenMinutesAgoSucceeds` (the node's answer is held 8 s, past the old deadline), `.aSyncRequestDuringThePurgeWaitsForItAndCollectsWhatArrivedMeanwhile` (the purge answer held; no list request goes until it lands). Live: `LiveAuthPNSyncTests.aSyncDownloadsAMessageWaitingAtLxmdOncePurgesItAndClosesTheLink`. Unit: `LXMFRouterSyncLinkTests`, `LXMFNodeSyncLinkTests`, `LXMFServiceNodeSyncLinkTests` | this commit |
| (this commit) a sync request during a running sync is remembered (`LXMFRouter.State.syncWanted`, one slot) and run once when that sync ends: on the same link at `.syncFinished` (after the purge's answer if one is out), instead of closing it; on a new link a retry wait later when the sync ended `transferFailed` or its link closed after completing; dropped after `noIdentityReceived` / `noAccess` / the give-up, and by a node switch; held, it waits for the release. A sync answers every request made before its list request goes out, so requests made while it waits for its link make no second sync (the slot is cleared wherever a sync sends its list request); a request made after that makes exactly one more. A request between a failed purge and its link's close is remembered the same way, not sent on the closing link. A sync cut off by our own close of the node link (a lost proof, a failed upload) is wanted again the same way | the no-op rule of the row above dropped the request: the hub pushes one notice per stored message and the app syncs on each, so a second message stored while the first sync ran waited on the node until the next periodic sync (901 s instead of 64 s in the app probe); and the row-2 receipt-timeout close aborted a sync running on the node link (`transferFailed`, not retried) | `PropagationSyncLinkTests.aSyncRequestDuringARunningSyncIsRunWhenItEnds` (the second request during the list phase and during the download; both messages collected once, within seconds, link closed), `.aSyncCutOffByOurOwnReceiptTimeoutCloseRunsAgainAndCollects`, `.manyRequestsDuringOneSyncMakeOneMore` (twenty requests, one follow-up), `.aSyncRequestDuringThePurgeWaitsForItAndCollectsWhatArrivedMeanwhile`. Unit: `LXMFRouterSyncLinkTests` (remembered, runs on the same link, after `transferFailed` held and not, dropped after a refusal, the give-up and a switch, the receipt-timeout re-run; `requestsBeforeLinkUpMakeOneSync` for two and three requests, `aRequestBeforeLinkUpAndOneAfterTheListRequestMakeTwoSyncs`, `aRequestDuringTheTransferFailedRetryWaitIsAnsweredByTheRerun`), `LXMFNodeSyncLinkTests.aSyncRequestBetweenAFailedPurgeAndItsCloseRunsAfterTheClose` | this commit |

| (this commit) a propagation node re-announces when an interface connects: while node mode is on, `LXMFServiceNode` announces its propagation destination on an interface that connects, and on every interface every six hours (`LXMFServiceNode.nodeAnnounceInterval`, lxmd's default `[propagation] announce_interval = 360`, lxmd.py:986-989, 489-493). An interface announced on within 10 s (`connectAnnounceWindow`) is not announced on again by a connect or an enable, so a host that also enables node mode on every connect (ReTiCAMsgr) sends one announce per connection. The peer-sync job is untouched. Reference LXMF/lxmd do not announce on a reconnect (deliberate addition) | a standalone node (a host that enables node mode once, at launch) behind a hub that restarted was never relearned, so stored-for-pickup fallback failed until the node's process restarted | `HubFaultTests.afterTheHubRestartsAStandaloneNodeIsRelearnedAndStoresAMessageToAPhoneThatIsOff` (the hub has no path to the node without the fix; the message ends `failed`); guards `.aNodeWhoseHostAlsoEnablesNodeModeOnReconnectAnnouncesOncePerConnection` (one announce, not two), `.aNodeReannouncesEverySixHours` (and stops with node mode off) | this commit |
| (this commit) the announce probe keeps asking after its repairs are spent: after the second unanswered probe of a connection it asks again 5, 10 and 20 minutes after each unanswered one, then every 30 minutes, for as long as the interface stays connected (`LXMFNode.probeBackoff`). Past the connection's two repairs, an unanswered probe is repaired (full) only where the hub has answered a probe of ours before in this process (`State.echoingHubs`, kept across reconnects), at most once per 5 minutes (`minRepairInterval`). One timer per probed interface, cancelled on disconnect | after a hub restart whose Transport took minutes to become ready (deaf past both repairs), a connected device that was not push-registered stayed unreachable until its host's ten-hour announce: the probe had stopped after two unanswered repairs | `HubFaultTests.afterTheHubRestartsDeafPastBothRepairsTheConnectedPhonesAreReachableAgain` (deaf six minutes; both phones reachable within ten minutes of the hub hearing again, on the same connection; fails without the fix); bound `.aHubThatNeverAnswersAProbeGetsExactlyTwoRepairsInThreeHours` (two repairs, nine probes); unit `LXMFNodeAnnounceProbeTests` (`withoutAnEchoEverTheNodeReannouncesTwiceThenOnlyAsksAtTheBackoff`, `laterRepairsAreAtLeastFiveMinutesApartEvenWhenAHostAnnounceHurriesTheProbe`, `aDisconnectStopsTheBackoff`, `aSecondConnectWithoutADisconnectStillProbesTheNewConnection`) | this commit |
| (this commit) a connected node keeps its hub's path alive: an answered probe puts the probe in a steady state (it asks every 30 minutes, `steadyProbeInterval`; a silence is repaired as in the row above), and where the host allows quiet announces on a probed interface (`.setQuietAnnouncesAllowed`) one QUIET announce goes out there every 90 minutes of connection (`quietRefreshInterval`), never a full one. A reference RNS 1.6 hub forgets a path nothing was routed along 1 h 45 min after its announce (`UNUSED_PATH_LINGER`, Transport.py:228, cull :1145; the "used" mark is set only by routing, :1618, :2387, :2440, :3641, never by answering a path request, :3809-3871); a newer announce, PATH_RESPONSE included, rewrites the entry's time (:2517-2521, :2726; PATH_RESPONSE skips the rate limit, :2584) | a device that stayed connected, was not push-registered and nobody wrote to was forgotten by a plain reference hub 1 h 45 min after its announce, until its host's ten-hour announce (READ, not reproduced against rnsd) | MODELLED cull (`RelayHub.forgetsUnusedPaths`): `HubFaultTests.anIdleClientThatMayAnnounceQuietlyKeepsItsHubPathWithoutAFullAnnounce` (three idle hours, two quiet announces, no full one, still reachable), `.anIdleClientThatMayNotAnnounceQuietlyIsRelearnedWithinTwoMinutesOfACull` (six idle hours: each cull repaired by exactly one full announce; within 30 minutes at this commit, about 75 s since the next fix); both fail without the fix. Unit `LXMFNodeAnnounceProbeTests` (`anEchoWithinTheWindowSendsNothingMoreForThirtyMinutes`, `aSilenceInTheSteadyStateIsRepairedAndProbedAtTheBackoff`, the three quiet-refresh tests) | this commit |
| (this commit) a hub that stops answering is not announced to every 30 minutes, and a culled client is back within about 75 s: past a connection's two repairs, at most `maxUnansweredLaterRepairs` (2) later repairs may go unanswered, then only the probe runs until the hub answers again; without quiet consent one probe is timed 60 s after the hub can first have culled our last full announce (`cullProbeDelay`, `UNUSED_PATH_LINGER` + 60 s) | review I3: a hub that answered once and then stopped answering path requests while still routing got a full, flooded announce every 30 minutes for ever (49 a day); review M1: without quiet consent a culled client was unreachable for up to 30 minutes per cull (3.65 h a day) | `HubFaultTests.aHubThatAnsweredOnceThenNeverAgainGetsAtMostFourRepairsADay` (4 full announces in 24 h; 49 without the fix), `.anIdleClientThatMayNotAnnounceQuietlyIsRelearnedWithinTwoMinutesOfACull` (re-pinned from 30 minutes: at most 90 s unreachable per cull, sampled every 10 s); unit `LXMFNodeAnnounceProbeTests.aHubThatStopsAnsweringGetsTwoLaterRepairsThenOnlyProbes`, `.withoutQuietConsentAProbeIsTimedJustAfterTheHubsCull`, `.withQuietConsentThereIsNoCullTimedProbe` | this commit |
| (this commit) a propagation node's reconnect announce is checked and rate-limited: a connect in node mode announces the propagation destination only when its last full announce on that interface is 30 minutes or more old (`LXMFNode.fullAnnounceMinInterval`), and always starts a probe for it (`LXMFServiceNode.NodeProbe`: a path request 75 s after the connect, a repair announce on silence, at most two per connection; no backoff, no quiet refresh). The host enable after a connect still leaves that interface out | review I1: the connect announce went out inside rnsd's deaf first minute after a restart and nothing checked it, so the hub did not know the node for up to six hours; review I2: an uplink that reconnected every 30 s flooded one full announce per reconnect (20 in 10 minutes) | `HubFaultTests.aStandaloneNodeIsRelearnedWithinFiveMinutesWhenTheRestartedHubIsDeafForItsFirstMinute`, `.aNodeWhoseUplinkReconnectsTwentyTimesInTenMinutesAnnouncesOnce` (1, was 20), `.aNodeWhoseHostAlsoEnablesNodeModeSendsNothingAtAConnectWithinThirtyMinutes` (fail without the fix); `.aStandaloneNodeAnnouncesAtOnceOnAConnectThirtyMinutesAfterItsLastAnnounce` (the library's own connect announce), `.aNodeWhoseHostAlsoEnablesNodeModeOnReconnectAnnouncesOncePerConnection` (now 31 minutes after the last announce: the host's enable adds none); `.afterTheHubRestartsAStandaloneNodeIsRelearnedAndStoresAMessageToAPhoneThatIsOff` now relearns through the probe's repair (within two minutes) | this commit |
| (this commit) releasing a hold does not spend a delivery attempt that was not due: at the release a copy retries at once only if its retry came due while held (`LXMFRouter.State.retriesDueWhileHeld`) or it was never sent; any other keeps its timer from where it stood. Bound: an interface that flaps costs at most the attempts the clock alone would have spent | the app now holds outbound whenever no interface is connected and releases when one connects; every release fired every held copy's retry at once, so a lone interface that flapped (a BLE peer at the edge of range, a hub that accepts then closes) spent one attempt per reconnect with no time passing, and five cycles failed the message | `HubFaultTests.tenHoldReleaseCyclesWithNoTimePassingSpendNoDeliveryAttempt`; unit `LXMFRouterHoldTests.holdReleaseCyclesWithNoTimePassingSpendNoAttempt`, `.aReleaseBeforeTheDueTimeRetriesAtTheOriginalDueTime`, `.aReleaseAfterTheDueTimeRetriesOnceAtOnce`, `.aCopyArmedWhileHeldGoesOutAtTheRelease` | this commit |
| (this commit) a connection that keeps dropping neither stalls nor fails a waiting message. One rule for every timer across a hold (`LXMFRouter.Action.setHold`): held time counts toward every wait; a deadline that runs out while held is recorded (`retriesDueWhileHeld`, `parksDueWhileHeld`) and acted on once at the release; a release never starts a wait over or restarts a running timer. A due link copy whose link is down at the release goes when its link comes up (`dueAwaitingLink`) or after its ordinary wait; a parked destination asks for its path again at a release without its deadline moving; a copy armed while held is due at once. A link whose key search ended with nothing sent (`.pathStale`) is not counted unless a retry wait of clock went into such searches (`LXMFNode.chargeUnsentLinkSearch`). Invariants: (A) no copy is stalled by the holds: it reaches its fallback and failure after the same counted attempts as the clock alone, in connected time (in wall time up to the held time later, since nothing fails or hands off while held; corrected in fix round 3, review M1); (B) holds and releases with no clock time spend nothing | review N1: a link copy due at a release while its link was down was pushed a full wait past every release, and `.linkEstablished` never sent it, so a flapping interface starved it ("sending" for ever); N2: every release restarted a parked destination's 7 s deadline, so it never failed or fell back; N3: each disconnect that ended a link key search, with no clock time, cost an establishment attempt (five flaps failed a stamped-link message); M-c: a Resource refunded to 0 attempts restarted its whole transfer at every release | `LXMFRouterFlapTests` (zero-time cycles for a link copy whose link survives / dies, a parked destination, a refunded transfer; flapping: a link copy armed while held goes in the first window (3 s), an accept-then-close hub fails a link copy at 50-60 s, a parked destination gives up at 42-49 s and hands off at 21-28 s; all but the two survive/dies guards fail without the fix), `LXMFNodeUnsentLinkTests`, `HubFaultTests.aMessageWaitingOnAnUplinkThatFlapsForTwoMinutesIsNeverStuckOrFailedByIt` (MessagingWorld: two minutes of 8 s flaps with the host holding while down; handed to the node, never failed). Re-pinned: `LXMFRouterHoldTests.holdStopsAttemptsCounting`, `.holdStopsThePathRequestPark` (one held deadline, then no timer), `.holdCyclesDoNotGrowALinkCopysAttempts` (one attempt per 60 s suspension; renamed `holdCyclesCountOneAttemptPerLinkRequestMadeForTheDueCopy` in fix round 3, where the attempt is counted for the release's link request), `LXMFRouterFallbackTests.successDropsAHeldUnsentPropagatedCopy` (state only) | this commit |
| (this commit) probe repairs are budgeted per interface, not per connection: the delivery probe's early repairs (the first two of a connection) and the propagation node probe's repairs go out at most twice in any 30 minutes per interface id, across reconnects (`LXMFNode.State.earlyRepairsAt`, `LXMFServiceNode.State.nodeRepairsAt`); the delivery probe's later-phase rules are unchanged and apply when the early budget is spent (on a hub that has answered before). A restarted hub is one reconnect, so its two repairs are there unless a flap in the 30 minutes before spent them; then the delivery probe's later phase repairs it (5 minutes into the backoff, if this hub answered before), and the node is relearned at the next connect once 30 minutes have passed, at the next probe with budget, or by its six-hour announce. `NodeProbe` doc corrected: 2 path requests and 2 repairs per connection (the second repair is not checked); its unreachable branch removed | review N4: a propagation node behind a hub that answers no path requests, reconnecting every 200 s, wrote 37 full announces an hour, because each connection's two probe repairs skipped the 30-minute gate; the delivery probe had the same per-connection shape (2 per connection, 36 an hour) | `HubFaultTests.aNodeReconnectingEvery200sToAHubThatNeverAnswers...` (then `...AnnouncesFiveTimesAnHour`, 5; renamed and re-pinned by the next row), `.aClientReconnectingEvery200sToAHubThatNeverAnswers...` (then `...SendsAtMostFourRepairsAnHour`, 4; likewise); both fail without the budget. The hub-restart scenarios pass unchanged | this commit |
| (this commit) a hub that has not answered yet still gets a bounded later repair (ruling R52): a silent later-phase probe repairs on ANY probed hub, answered before or not, until two later repairs in a row went unanswered, counted per interface id across reconnects (`LXMFNode.State.unansweredLaterRepairs`; `echoingHubs` removed); an answer re-arms them. The propagation node's probe follows the same rules (`LXMFServiceNode.NodeProbe` now has the backoff and the later phase, `State.nodeUnansweredLaterRepairs`). A hub that never answers gets, in the life of the process, 2 later repairs plus the budgeted early ones (at most 2 per 30 minutes) | the app integration run: a hub that restarted within 75 s of our launch (so it never answered a probe in this process) and stayed deaf past both early repairs got no later repair (the `echoingHubs` gate), so the device was unknown to it until the host's ten-hour announce | `HubFaultTests.aHubThatRestartsBeforeItEverAnsweredAndStaysDeafIsStillRepairedByTheLaterPhase` (restart at 60 s, deaf 200 s: both phones reachable within ten minutes); re-pinned `.aHubThatNeverAnswersAProbeGetsExactlyFourRepairsInThreeHoursAndNoMoreInADay` (2 early + 2 later, none more in 24 h; was 2), `.aClientReconnectingEvery200sToAHubThatNeverAnswersSendsSixRepairsAnHour` (4 early + 2 later; was 4), `.aNodeReconnectingEvery200sToAHubThatNeverAnswersAnnouncesSevenTimesAnHour` (launch + 4 early + 2 later, at 0, 100, 190, 300, 500, 1900, 1990 s; no connect announce went out, each connect fell within 30 minutes of a repair; was 5; this breakdown corrected in fix round 3, review M4); all fail without the change; unit `LXMFNodeAnnounceProbeTests` re-pinned (see the commit) | this commit |
| (this commit) an attempt counts only when something for the message goes on the wire (rulings R55, R56). A delivery link copy whose retry wait runs out while its link is down or being set up counts nothing and stays due (`LXMFRouter.State.dueAwaitingLink`, no timer); the next link request (or park path request) for its destination counts its attempt, one per request actually made and only while it is due, and the send on that link counts nothing more (`PendingDelivery.prepaid`; reference LXMRouter.py:3174-3184, 3208-3231); `.linkEstablished` sends due and prepaid copies at once. A hand-off reached by a link request's count is armed at that request's outcome (link up, or the establishing link's close; since the row after next, when the request goes on the wire), so a request refunded as never sent (`.refundEstablishment`) gives the copies' attempts back and arms nothing. A copy whose attempts are spent fails when its wait runs out; `giveUp` fails every link copy stranded on the destination. A Resource transfer that started while connected keeps its attempt when a hold kills it (one that started while held stays free, `PendingDelivery.startedWhileHeld`); the copy starts again only after its retry wait, so at most one attempt per retry wait; nothing fails while held | review F1: a link copy counted an attempt each time its timer fired, link up or not: after a 2-hour hold with the link 45 s late the message was handed off at release + 19.5 s and its direct leg failed at release + 49.5 s with nothing sent; on a fast flap 2 of its 5 attempts went out. F2: a Resource copy killed by every hold was refunded every time, so on an interface whose windows were shorter than the transfer it restarted 121 times in 20 minutes and never ended | `LXMFRouterLinkAttemptTests`: 2-hour hold with the link 15 s / 45 s late, both drop orders (attempt 2 is the release's link request, or none close-first; sent the moment the link is up; no hand-off); fast flap 5 s, up 3.5 s, link 1 s after each release: 5 attempts, 5 transmissions (2 before), hand-off 21 s, failed 51 s, both orders; a destination that never answers link requests on a stable connection (15 s establishment timeout, path answered in 1 s): hand-off 48 s (33 s since the row after next), failed 75 s, the message sent once, 5 link requests; a refunded request gives its attempt back and arms no hand-off; a destination given up fails the copy waiting on it; Resource fast flap (transfer never finishes): 5 transfers, hand-off 25 s, failed 45 s close-first / 55 s hold-first; a transfer started while held is free; one killed by a hold counts but fails nothing while held. Re-pinned (see the commit): `LXMFRouterFallbackTests.fallbackDueAtTheThirdLinkAttempt` (at the request's outcome; restored by the row after next), `LXMFRouterFlapTests.zeroTimeCyclesDoNotRestartAKilledTransfer`, `LXMFRouterHoldTests.holdKeepsTheAttemptOfATransferItKilledButFailsNothingWhileHeld`, `.holdCyclesCountOneAttemptPerLinkRequestMadeForTheDueCopy`, `LXMFRouterTests.routerDirectDeliveryBoundedWhenLinkNeverReturns`, `.routerStaleEstablishBudgetDoesNotTruncateTheNextMessage`, `LXMFRouterTransferTests.routerTransferFailureClosesTheLinkAndArmsOneRetry`, `LXMFNodeDirectReceiptTests.aLinkClosingBeforeTheReceiptLeavesTheMessageToTheRetryPath`, `LXMFSlowLinkRetryTests.aFailedResourceAndTheWaitAfterItsLinkRequestBothWaitTheStretchedWait`, `.aResourceOrphanedByALostLinkWaitsTheStretchedWait` | this commit |
| (this commit) probe repairs share one budget per interface (ruling R57): at most 4 repairs of any kind (early or later) in any 30 minutes per interface id across reconnects, for the delivery probe and the propagation node's probe alike (`LXMFNode.State.repairsAt`, `LXMFServiceNode.State.nodeAllRepairsAt`; early repairs keep their 2 inside it). Node mode enabled on an interface already connected starts the node probe there, 75 s from the enable (review M5; a standalone node connects first and enables after, so its launch connection was never probed). A repair dated in the future (the clock stepped back) counts as made at the next read, for one window, instead of blocking the early budget for the size of the step (review M3). The unsent-search carry (`LXMFNode.State.unsentLinkSearchTime`) ends with its establishment saga (review M3). `NodeProbe.dueAt` lets `MessagingWorld.advance` stop at a node probe as it does at a delivery probe | review M2: a hub that answers on every other connection re-armed the later repairs at each answer: 22 full announces in 2 h, 7 in 30 minutes, sustained; M5: a node enabled while connected was never probed (24 h behind a deaf hub: no repair) | `HubFaultTests.aClientWhoseHubAnswersOnEveryOtherConnectionRepairsAtMostFourTimesIn30Minutes`, `.aNodeWhoseHubAnswersOnEveryOtherConnectionRepairsAtMostFourTimesIn30Minutes` (at most 4 repairs, plus one connect announce for the node, in any 30 minutes over 2 h of 200 s reconnects), `.aNodeEnabledOnAConnectedInterfaceProbesItsHub` (first repair 90 s after the enable); unit `LXMFNodeAnnounceProbeTests.aRepairDatedInTheFutureCountsForOneWindowAtMost`, `LXMFNodeUnsentLinkTests.theUnsentSearchCarryEndsWithItsSaga`. Row 7's `aHubThatNeverAnswersAProbeGetsExactlyFourRepairsInThreeHoursAndNoMoreInADay` (2 early + 2 later inside 1110 s) passes unchanged | this commit |
| (this commit) the hand-off to the propagation node is armed when the link request is sent (ruling R58): `LXMFNode` reports the moment the router's LINKREQUEST is transmitted (LinkPlane's `localLinkOpened`) as `LXMFRouter.Action.linkRequestSent`, which arms the hand-offs that request's count reaches, for queued messages and counted copies alike. A request still in its key search, or stopped by the stale-route gate, sends nothing and can still be refunded (`.pathStale`), so it arms nothing; its outcome stays a fallback for a request whose transmission was never reported. A hand-off reached while held waits for the release (`LXMFRouter.State.handOffsDeferred`, review M1) | review round 3, I1: fix round 3 armed the hand-off at the request's outcome, so a send to an offline recipient reached the propagation node 15 s later (22 s → 37 s), and more on multi-hop or slow paths (the establishment timeout grows by 6 s per hop) | `ProductionTopologyTests.aMessageToAPhoneThatIsOffReachesTheNodeAtTheThirdLinkRequest` (a link-packet message and a Resource: accepted by the node 21-23 s after the send; 37 s without the fix), `.aMessageOnALinkThatNeverReturnsStillFails` (review M2, through the real `LinkSession` deadlines: the transfer dies with the link, the copy waits due for its re-requested link, and fails 72 s after the send); unit `LXMFRouterLinkAttemptTests.aHandOffReachedWhileHeldWaitsForTheRelease` (by transmission and by outcome); `.aDestinationThatNeverAnswersLinkRequestsHandsOffAndFailsOnTheClock` re-pinned 48 → 33 s; `LXMFRouterFallbackTests.fallbackDueAtTheThirdLinkAttempt` restored to a hand-off at the third request (once it is sent). The R55/R56 results do not move | this commit |
| LANDED (finding IS-1), lib `d526fad`, `e69395a`, `86aed2d`, `c58cfdb` (and `2a54182`, which bounds the in-memory store's removed-row memory and stops debouncing a hold release's path request, ReTiCA-specific rather than reference behaviour); (a)–(e) follow reference RNS 1.6.0 / LXMF 1.3.0 except the deviations listed under Findings: (a) Transport culls every route on a spawned interface (an AutoInterface LAN peer, a TCP-server connection, a BLE peer; `InterfaceProfile.spawned`) at its departure, and every route on an interface removed for good (`.interfaceRemoved`, a dropped TCP-client slot), where reference culls a path whose interface left `Transport.interfaces` within 5 s (Transport.py:1141-1144, :345); a TCP client's routes survive its drop, as reference keeps a reconnecting client (TCPInterface.py:431-433); every removal (cull, expiry, `.dropPath`) is reported once as `.pathsRemoved` and the store's path row is deleted (`DestinationStore.removePaths`, order-independent against a late save). (b) The router forgets a removed path and checks it at every opportunistic attempt (LXMRouter.py:3110-3143). (c) A copy waiting for its path is sent the moment the path arrives (`attempt_due`, :2014). (d) After two attempts sent on one path it drops and rediscovers it (:3120-3136), or, with a request already pending, keeps it and goes on the next 4 s pass (:3125-3126). (e) A send with no path asks at once and waits 7 s for it (:2104-2109); this is the router's rule, for a recipient with a peer row (a heard contact): a send to an unheard one already waited in `LXMFNode`'s first-contact cost wait, which also asks at once (`waitForPeerCost`, LXMFNode.swift:3406-3420). Also: reference's opportunistic budget (6 attempts, :3108) and its path request debounce (one request per destination per 7 s, :1986-1999; a hold's release is not debounced). A hub's replayed answer must be accepted for a destination whose route was culled: reference has dropped the announce's random blob with the path and takes the copy as new; ReTiCA keeps the blobs and adopts a copy of an already-taken announce for a destination with no route, reported `.pathConfirmed`, so a contact is not shown as freshly heard (Task 1 report, design 4) | a Mac on the same Wi-Fi as a phone had its route to the phone on the LAN. The phone went to sleep (off the LAN, hub socket closed), or its LAN discovery stopped while its hub connection stayed up. The Mac's short message to it was never written to the hub, so it was never pushed, and the Mac's row read "Stored for pickup" from 20 s, not "Delivered"; the phone got it only from the node (a "propagated" push if the hub watches the node's store, else on opening the app). The same for a recipient online on the hub throughout: a short message was only stored on the node. Now (IST, measured): the evicted sleeping phone is pushed at 0 s, the just-asleep one at 20 s; a recipient who left the LAN long ago, or whose sender's LAN went down, has it at 0 s; one who left seconds ago at 20 s | lib (`ReTiCANodeTests`): `InterfaceSwitchingTests`, every IS-1 wrapper removed (29 expectations, now plain): `.whenTheSendersLANGoesDownTheMessageGoesByTheHub(.tiny)`, `.aRecipientWhoLeftTheLANButIsOnTheHubStillGetsTheMessage(.tiny)`, `.aRecipientWhoLeftTheLANLongAgoGetsTheMessageByTheHub` (both sizes: the route expectation; `.tiny`: delivery), `.aMessageToAPhoneAsleepWhoseLANPathIsStaleIsPushed` (`.tiny` x both timings; `.resource` x `.longEnoughToBeEvicted`: the route expectation). With the production diff `7d4e300..2a54182` undone in the working tree, all 29 fail (`Test run with 15 tests in 2 suites failed ... with 29 issues`). Unit: `TransportRouteCullTests`, `LXMFRouterPathParityTests`, `LXMFNodeStalePathTests`, `SpawnedInterfaceProfileTests`, and the tests the Task 1 and 2 reports list as rewritten. App (`ReTiCAMsgrCore`, other repository): `AppInterfaceSwitchingScenarioTests` carried 28 IS-1 wrappers; they were removed in app `b3b8d17`, built against this fix | lib `5a90cbe` (finding; text revised `485b641`); fix `d526fad`, `e69395a`, `86aed2d`, `c58cfdb`, `2a54182`; wrappers removed in (this commit). App wrappers `38daa93` through `4cd65e7` (ReTiCAMsgr repo) |

## Quiet announces (live premise)

A quiet announce is our signed announce sent with context PATH_RESPONSE, so that a hub learns which
socket we are on without flooding it (announce rate limiting plan, Task 0). The live hub is
`Scripts/msgprobe/quiet_announce.py serve`: RNS 1.6 with rns-push's PushTCPServerInterface
(unmodified, APNs recorded) and a reference observer on a second hub interface. The script's `run`
mode drives the same claims with reference clients, registered for push and not, plus the tunnel
cases; its output of 2026-11-18 is `Scripts/msgprobe/quiet_announce-2026-11-18.jsonl`.

| Scenario | Test |
|---|---|
| After a reconnect, one quiet announce points the hub's path at the new connection, the observer (which heard our full announce) never hears it, and the observer's packet then reaches us over the live socket. We are not registered for push | `QuietAnnounceLiveTests.aQuietAnnounceRepointsTheHubAndIsNotFlooded` |
| A client registered with rns-push: the quiet announce re-points the path, but rns-push's 10 s `repin_paths` tick moves it back to the dormant bound interface, so later packets are pushed while the socket is live (`quiet_announce.py run`, scenario `registered`) | none in Swift; `quiet_announce-2026-11-18.jsonl` |
| The same claims with the quiet announce chosen by the governor: the host allows quiet announces on the uplink and announces on reconnect (`.announceDeliveryOnInterface`), as ReTiCAMsgr does | `QuietAnnounceLiveTests.theGovernorsReconnectAnnounceIsQuietRepointsTheHubAndIsNotFlooded` |

## The announce governor (simulated)

`AnnounceRateScenarioTests` runs the production topology plus an observer phone on a second relay
(`MessagingWorld.relay(_:uplinkTo:)`) connected to the first: the rest of the network, which hears of
a phone only what is flooded (`MessagingWorld.floodedAnnounces(of:)`). The relay keeps one slot per
client across reconnects, so "the hub's path is on the new connection" is shown by the path's
emission second (`MessagingWorld.hubPath(for:)`): the hub learned the announce sent after the
reconnect. The same-second case, where a real hub's new connection is a new interface, is pinned below
the harness by `LXMFNodeAnnounceGovernorTests.aReconnectInTheSameSecondStillEndsWithTheHubsPathOnTheNewConnection`.

| Scenario | Test |
|---|---|
| Twenty reconnects in ten minutes: each time the hub's path is refreshed by the reconnect's (quiet) announce and a message from the peer arrives; the observer heard one announce in all | `AnnounceRateScenarioTests.twentyReconnectsInTenMinutesFloodOneAnnounce` |
| The hub restarts inside the interval; the reconnect's quiet announce alone re-teaches it, and the observer finds and reaches the phone before the announce probe could have repaired anything | `AnnounceRateScenarioTests.aReconnectAfterAHubRestartReteachesTheHubWithAQuietAnnounce` |
| A non-reference hub whose transport drops path-response announces (`MessagingWorld.dropPathResponseAnnounces(at:)`): no path, no echo, so the probe's full repair teaches it 90 s after the redial (under two minutes) | `AnnounceRateScenarioTests.aHubThatDropsQuietAnnouncesStillLearnsTheClientWithinTwoMinutes` |
| A relaunch inside the interval with the governor's memory and the ratchet ring restored is quiet, so are later reconnects, and none rotates the ratchet: a peer that heard only the earlier full announce holds the phone's newest ratchet and gets through | `AnnounceRateScenarioTests.aPeerThatOnlyHeardTheFullAnnounceCanStillSendAfterQuietOnes` |
| The host's ten-hour announce stays full with quiet announces allowed: the observer hears every one in a week | `AnnounceRateScenarioTests.aWeekOfUptimeStillAnnouncesEveryTenHours` |

## The announce governor in the app (simulated)

`AppAnnounceRateScenarioTests` runs two app stores on AppWorld's hub, plus an observer client that runs nothing: `AppWorld.floodedAnnounces(of:)` counts the distinct full announces the hub passed on to it. AppWorld also models rns-push's binding (bind-path-responses 4338d7e). A registered phone is bound to its registration connection. A new connection is bound by a hops-1 announce of the kind the hub binds on: full always; quiet only with `pushHubBindsQuietAnnounces` (the hub after Task 2: on rns-push local main only, not origin/main or rns-1.6 b841395). From the next 10 s tick, an unbound connection's traffic for the phone is pushed and not carried over the live socket. The `/register` link is not run: `Phone.registerForPush` hands the app the hub's response.

| Scenario | Test |
|---|---|
| Twenty backgroundings each of two phones, with a line each way after every return: all delivered directly, none stored or pushed, one flood per phone (still one 120 s later) | `AppAnnounceRateScenarioTests.aConversationWithTwentyBackgroundingsFloodsOneAnnounce` |
| A name change minutes after the last flood floods at once, and the peer has the new name within 5 s | `AppAnnounceRateScenarioTests.aNameChangeAnnouncesAtOnce` |
| The Announce tap floods at once | `AppAnnounceRateScenarioTests.theAnnounceTapAnnouncesAtOnce` |
| A phone registered with a hub that binds on quiet announces: every foreground's quiet announce binds the new connection, and a line 12 s later arrives over it, not by push | `AppAnnounceRateScenarioTests.aRegisteredPhoneIsReboundOnEveryForeground` |
| A phone registered with today's hub (binds on full only): lines written while it is away are pushed and shown on return; lines written while it is on screen arrive within 5 s over the live socket, none pushed or lost | `AppAnnounceRateScenarioTests.aPhoneBehindAHubWithoutTask2StillGetsItsMessages` |
| Registered, the hub's response without `binds_path_responses`: each return, and a relaunch inside the interval, sends a full announce, which binds (one flood each), and lines arrive directly | `AppAnnounceRateScenarioTests.aPushHubWithoutTheCapabilityGetsFullAnnounces` |
| Registered, the response with `binds_path_responses`: each return and a relaunch send a quiet announce, which binds; one flood in all; the relaunch kept the registration and the flag | `AppAnnounceRateScenarioTests.aPushHubWithTheCapabilityGetsQuietOnes` |
| A relaunch 60 s after the last flood registers with a quiet announce (the saved memory), and a peer's line reaches the phone directly; a relaunch 31 minutes later floods | `AppAnnounceRateScenarioTests.aRelaunchInsideTheIntervalDoesNotFlood` |
| A radio goes down after the phone registered with a hub without `binds_path_responses`: the re-announce over TCP is full, not quiet | `MeshtasticWholeSliceProbeTests.meshSliceARadioGoingDownAfterAPushRegistrationReannouncesFullOverTCP` |

## A locked phone does not redial (simulated, announce rate limiting plan Task 6)

`AppDialScenarioTests` (app `a19676b`) on AppWorld, Bob registered for push with the hub as rns-push origin/main / rns-1.6 b841395 (full-announce binding only; what the host runs is unverified). The 2026-11-18 hub log shows a locked phone reconnecting once a minute after one push. These tests do not reproduce it; they guard against the app arming a repeating dial by itself (they fail when the app redials every minute while locked or after a wake). They never drop the wake's socket, so the library's reconnect after such a drop is not exercised here (see the Qphone field report, Task 6 section).

| Scenario | Test |
|---|---|
| A locked phone gets one push (a message packet; or the "propagated" bare wake with the message on the node): the wake dials once (`reason=pushWake`), takes the message in, and the phone, still locked, dials nothing more in the next hour | `AppDialScenarioTests.aPushWakeToALockedPhoneDialsOnceAndThenStaysQuiet` (2 cases) |
| A phone locked on Wi-Fi for an hour with nothing sent to it dials nothing; one push then gives one dial in the hour after | `AppDialScenarioTests.aLockedPhoneOnWiFiDoesNotDialEveryMinute` |
| A push wakes a locked phone, which redials and takes the message in; when the wake's hold ends (`.pushWakeEnded`) the app closes the connection again, and the next message is pushed, not written into the socket | `AppDialScenarioTests.aPushWakeEndingWhileLockedClosesTheHubConnectionSoTheNextMessageIsPushed` |
| The person opens the app during the wake's hold: its end leaves the connection open | `AppDialScenarioTests.aPushWakeEndingAfterThePersonOpenedTheAppKeepsTheConnection` |

## Known issues and documented limits

The scenario suites above carry no `withKnownIssue`: every defect they found is fixed. IS-1 is
fixed in the library, and the library's interface switching suite carries no known issue either;
the app's suite (other repository) dropped its 28 IS-1 wrappers in app `b3b8d17`, built against
the library's fix (section "Interface switching" below). The findings of the two matrices (IS-10 to
IS-30) and of the final reviews (IS-31, IS-32) are in "Findings IS-10 to IS-32" below. What is left in the suites above are documented limits, each asserted as it behaves by the test named, so a change in that
behaviour fails the test.

| Documented limit | Test |
|---|---|
| A send to a contact after a week in which nobody announced fails when the only hub is ReTiCA's own relay: its route has expired too, and it forwards a path request for an unknown destination only with `recursivePathRequests` (off by default), and does not send the answer of such a search back to the requester. A default reference hub shares the limit: RNS 1.6 searches for an unknown destination only when the asking interface has `recursive_prs` or is in a path-discovering mode (access point, gateway, roaming, internal, or boundary; Transport.py:3778-3783, modes Interface.py:55-56); otherwise, with no local clients, it ignores the request ("Ignoring path request … no path known", Transport.py:3962-3963). A network avoids the limit only because its destinations keep announcing (ReTiCAMsgr does every ten hours): `KeyAgeAndUptimeTests.afterAWeekInWhichPeersReannounceEveryTenHoursASendStillArrives`. Since the steady announce probe (rows 7-8 above) a CONNECTED ReTiCA client no longer reaches the limit with no host announcing: its probe finds the relay's expired path within 30 minutes and repairs it, which the relay floods. The limit remains for a destination that is not a connected, probing ReTiCA client; no scenario shows that case now | `KeyAgeAndUptimeTests.afterAWeekWithoutHostAnnouncesThroughOurOwnRelayTheLibrarysRepairLetsASendArrive` (was `afterAWeekOfTotalSilenceThroughOurOwnRelayASendFails`, which asserted `.failed`; now one repair per client after the week, `.confirmed`) |
| A receiver that goes silent while a Resource to it is TRANSFERRING, on a paced radio, holds the sender for 600 s from its last packet: then LXMF's link inactivity close ends the link and the transfer (`LXMFDelivery.linkMaxInactivitySeconds`), as reference's `clean_links` does at 600 to 604 s (LXMRouter.py:45, :1056-1064; its `no_data_for` counts packets received and only the link's own control packets sent, not Resource parts, Link.py:738-746, :1029-1030; Packet.py:302). The final review (lib F-2) expected the stale time to end it, about 12 min on LongFast; it does not, in either implementation: the stale watchdog would close at 757 s (LongFast) and 739 s (MeshCore) here (Link.py:831-853). Measured 600 s on both | `SilentReceiverMidTransferTests.aReceiverSilentWhileTransferringIsGivenUpWhenReferenceGivesUp` (LongFast, MeshCore; asserts 600 to 604 s, nothing confirmed) |
| A message stored for pickup survives a silent outage (the hub drops everything the phone writes while its socket and its link to the node stay up) only as long as the node's establishment budget lasts: the reopened link's requests and path requests are lost too, and the sixth step gives up. Measured 2026-11-18, outage counted from the send: a short message (one link packet) survives 85 s and fails at 90 s; a long one (2000 bytes packed, a Resource) survives 90 s and fails at 95 s. Both fail with attempts left, by the budget | `HubFaultTests.aStoredMessageFailsByTheNodesEstablishmentBudgetWhenTheHubSwallowsEverythingForLonger`, short at 90 s and long at 100 s (asserts `.failed`, fewer than `maxAttempts` charged, stored once from before) |

### Open items, no scenario yet

- A restarted hub that is NOT deaf goes about 90 s without a propagation node that announced on that interface in the last 30 minutes: the connect sends nothing (the 30-minute gate) and the node's probe repairs at about 90 s. A sender's propagated copy parked on a path request in that window can spend its park budget (about 35 s) first. Edge case, no scenario.

- `MessagingWorld.announcesWritten(by:of:since:)` counts FULL announces only (context NONE): every row-5 count is a count of flooded announces. A node answering path requests with PATH_RESPONSE announces in a loop would not show in those counts.
- A hold's release establishes a destination whose establishment the hold deferred; when that link's request does go out (no key search, or one that finishes), it is a real attempt and counts. A flapping interface with a link that never establishes therefore still spends one establishment attempt per release, each a LINKREQUEST on the wire.
- The host's own reconnect announce (`LXMFNode.announceDeliveryOnInterface`, which ReTiCAMsgr sends on every reconnect) goes out FULL without quiet consent and is not counted by the probe's repair budget (R50, R57): a client reconnecting every 200 s with that announce sends 25 full announces in an hour, 14 in some 30 minutes (review M6). It predates this work and is left to the app's governor rule; "4 repairs per 30 minutes" is a bound on the library's probe, not on everything the library is asked to send.
- A delivery link copy that is due waits for its link's outcome (R55). That outcome comes from `LinkSession`'s establishment timeout (15 s on TCP), which always reports; a request that never reported would leave the copy due until the destination's establishment budget gives up, which needs further outcomes (`ProductionTopologyTests.aMessageOnALinkThatNeverReturnsStillFails` drives this through the real deadlines). A hand-off reached by a link request's count is armed when the LINKREQUEST is transmitted (R58); only a request whose transmission is never reported falls back to its outcome.
- A LINKREQUEST made into a socket that is up but black-holed (the Wi-Fi case of the dial-timeout notes) holds its destination for one establishment timeout: the router waits for that request's outcome and a release does not re-request while it is `.establishing`. In the review's router model (socket closed before the hold, fast flap) that stretched a link copy's hand-off to 43.5 s and its failure to 85-93.5 s, against 20 / 50 s. A socket that is actually gone fails such a request at once at the stale-route gate (`.pathStale`, refunded), and the times are 20 / 50 s. Bounded; accepted (review round 3, M3).
- A `.stampFailure` (the link's key search timed out or its cost was too high: no LINKREQUEST left) reaches the router as a plain close, so it counts like a request that went out. Bounded by the establishment budget; not refunded like `.pathStale`.
- The propagated leg still counts its attempt when its node link comes up and the copy is sent, not per link request to the node (its timer counts nothing while that link is reopened); the node's establishment budget bounds it.

- No longer exercised: ReTiCA's relay failing to resolve a destination it has forgotten (it forwards a path request for an unknown destination only with `recursivePathRequests`, and does not send such a search's answer back). The only scenario of it was the week-of-silence test, and since the steady announce probe a connected ReTiCA client repairs the relay's expired path itself, so that test now shows the repair, not the limit. Showing the limit again needs a recipient that is not a connected, probing ReTiCA TCP client (a LAN-only peer behind a second relay, or a reference peer).
- A link-packet timeout on the node link now tears down everything else on that link (`.propagatedPacketTimedOut`): a Resource upload in flight there is charged once more when it restarts (and fails if already at `maxAttempts`), and a sync or download in progress is reported failed (`transferFailed`); since the sync-request fix it then runs once more on the link reopened for the copy (`syncWanted`). This matches reference (`__link_packet_timed_out` tears the link down), and it widens F15 (our own concurrent transfers destroying each other).
- On an open link a packet copy is resent every 10 s while its proof is outstanding, where reference sends once per link (LXMRouter.py:3264-3268). Each link-up that loses its proof therefore costs two attempts, halving the tolerance for a node that accepts links but never proves (about 52 s + 14 · rtt to failure here, about 100 s or more in reference; `LXMFRouter.State.propagationLinkRetryWaits`).
- Reusing an open link near the FAR end's idle limit still races: a request that reaches the node
  after the node has closed the link fails the sync (`transferFailed`). lxmd closes after 180 s
  without data; a ReTiCA-hosted node 600 s after the link's last request or Resource progress. The
  client re-arms only its own timer.
- A ReTiCA-hosted node holds every inbound link under one router key, its own propagation destination (`LXMFRouter.State.directLinks`), so with more than one client only the latest link is idled out by the node. Reference clients (Sideband, NomadNet), which never close after a sync and keep sending keepalives, each leak a link for as long as they stay alive (confirmed by a two-client probe in review; bounded by the live clients and the 256-responder cap). Needs a per-link inactivity timer like reference `clean_links`.
- Nothing live covers a download plus purge against real lxmd except `LiveAuthPNSyncTests.aSyncDownloadsAMessageWaitingAtLxmdOncePurgesItAndClosesTheLink` (one message); a purge large enough to go as a request Resource is covered nowhere.
- Fixed (the commit after `5263395`): after a node switch, the old node's late list or download answer no longer reaches the router's `.offeredMessageList` / `.messagesDownloaded`, which act on the current node: an offer from it is dropped, a download from it is delivered and recorded as held without completing anything (`PropagationSyncLinkTests.anEmptyOfferFromANodeSwitchedAwayFromCompletesNothing`, `.aDownloadFromANodeSwitchedAwayFromIsDeliveredButCompletesNothing`; unit `LXMFNodeSyncLinkTests.anOldNodesLateOfferDoesNotDriveTheNewNodesSync`).
- Fixed (the commit after `a87f767`): a sync request made after a purge request FAILS and before its link close is reported no longer goes out on the closing link, where it ended `transferFailed` with nothing left to run it again. `LXMFNode` marks the link closing (`syncLinksClosing`); the request is remembered (`syncWanted`) and runs once on a new link a retry wait after the close (unit `LXMFNodeSyncLinkTests.aSyncRequestBetweenAFailedPurgeAndItsCloseRunsAfterTheClose`).
- A caller that requests continuously gets back-to-back syncs with no gap (each a list request and answer, about 0.2 kB each way on an open link); coalescing bounds it at one sync per running sync, so it never amplifies requests. No minimum gap is applied: the main caller is a push per stored message, which a floor would delay.
- The node-side re-arm is narrower than reference's `no_data_for`: only requests (and Resource progress) re-arm a client's inbound link; inbound propagated link packets do not.
- Fixed (IS-32): the direct leg tears its link down on the lost proof of any send of a message still waiting, on the link that send used (`LXMFNode`, `.packetDeliveryFailed`), as reference's `__link_packet_timed_out` does (LXMessage.py:638-643); the router then opens a new link (reference LXMRouter.py:3190-3207). Since `7b51d94` the teardown followed only the LATEST send's lost proof, and on a fast medium the router's 10 s resend always came before the 11.25 s receipt timeout, so it never fired there: a half-open link (the recipient's app restarted) took all five sends and the message failed at about 50 s. It did fire on LongFast and MeshCore, where the stretched retry wait (16000/bitrate s) is longer than the receipt. `HalfOpenDeliveryLinkScenarioTests` covers every medium. A short direct message without fallback to a recipient who is unreachable (no link at all) is still charged only by its retry timer and fails in about 40-50 s.

**Read in reference and NOT reproduced: a reference hub forgets an unused path after 1 h 45 min.**
Now handled by the library (the steady probe and the quiet refresh, history row above) and
covered against a MODEL of the cull (`RelayHub.forgetsUnusedPaths`); never against a real rnsd. The
reading, in RNS 1.6 (`rns-latest`, Transport.py):

```
228:    UNUSED_PATH_LINGER          = 60*60*1.75   # Linger time for never used paths
1145:   elif path_used == 0 and now > path_timestamp + (Transport.unused_path_linger * (Transport.PATH_SLOW_LINGER_FACTOR if slow_interface else 1)):
2494:   path_used    = 0
```

A transport-enabled hub uses `UNUSED_PATH_LINGER` (:451-454; a non-transport instance uses 12 min,
:229). A path learned from an announce starts unused (:2494, stored with the announce's time at
:2726) and is marked used only when the hub sends a packet along it (:1618, :2387, :2440). Its table
cull (:1145) removes a path still unused 1 h 45 min after that announce (ten times longer on an
interface below `PATH_SLOW_BITRATE`, :233, :1132; not a TCP link). So a destination nobody has
routed to through the hub is forgotten 1 h 45 min after its last announce there, and the hub then
ignores path requests for it (the limit above). A newer announce adopted for the path, context
PATH_RESPONSE included, rewrites its time (:2517-2521, :2726; the rate limit that can leave the time
alone, :2714-2724, skips PATH_RESPONSE, :2584), and answering a path request does not mark it used
(:3809-3871 touch only `Identity._used_destination_data`, Identity.py:354-362).

What the library does now (no host change needed): a connected node whose hub has answered a probe
asks again every 30 minutes, and, where the host does not allow quiet announces, once more 60 s after
the hub can first have culled its last full announce (`LXMFNode.cullProbeDelay`), so after a cull it
is unreachable for about 75 s before one full repair; where the host allows quiet announces it sends
one quiet announce every 90 minutes of connection, so the cull never happens. Limits left open:

- Not reproduced against a real rnsd; the cull is a model (`RelayHub.forgetsUnusedPaths`, the same
  rule as ReTiCAMsgr's `AppWorld` model). The model sees only the relay's latest announce for a
  path, so a refresh overtaken by another after the cull time would be missed.
- The same cull hits, on any hub, the path a SENDER's hub holds to a recipient behind another hub
  that nobody there has routed to; this one-hub world cannot show that, and neither the probe nor the
  quiet refresh (both talk only to our own hub) helps there.
- Without quiet consent each cull costs one full (flooded) announce, about one per 1 h 46 min of
  idle connection (about 13 a day).
- What one connected client sends in 24 h with no host announce (measured with a throwaway
  MessagingWorld test after ruling R52, and again after R57 with the same figures, counting from
  240 s after launch; MODELLED cull for a and b):
  (a) culling hub, quiet allowed: 0 full, 16 quiet, 48 probes, never unknown to the hub;
  (b) culling hub, quiet not allowed: 13 full (one per cull), 66 probes, unknown 910 s in all (about
  70 s per cull); (c) a hub that answered at launch and never again: 4 full (2 early + 2 later),
  49 probes; (d) a hub that never answers: 2 full after the first 240 s (its 2 early repairs fall
  inside them, so 4 in all: 2 early + 2 later), 49 probes. A standalone propagation node behind a
  hub that never answers, 24 h from launch: 9 full announces of its propagation destination (the
  enable, 2 early + 2 later repairs from the probe the enable now starts, and 4 six-hourly); 5
  before fix round 3, when its launch connection was never probed.
- Reference hub settings no scenario covers (READ, RNS 1.6 Transport.py). If the hub's interface for
  us is in a path-discovering mode (`DISCOVER_PATHS_FOR`: access point, gateway, roaming, ...;
  :3779-3783) or has `recursive_prs`, a probe for a path the hub has culled becomes a network-wide
  discovery for our own destination (:3881-3918). A hub interface with `announce_rate_target` set
  can rate-block the backoff's full repairs, and a blocked announce adds no path entry when the path
  is absent (:2584-2589, :2714-2724); the quiet refresh is exempt (PATH_RESPONSE, :2584).
- Only `wantsTunnel` (TCP client) interfaces are probed and refreshed.
- Harness trap: `MessagingWorld.advance` now stops at each pending probe and steps 1 s
  while one awaits its answer; ReTiCAMsgr's `AppWorld` does not, so coarse steps there across a
  30-minute steady probe make clients repair (full announces).

## Interface switching (simulated)

The promise: a message I send arrives by whichever interface currently reaches the recipient, and a
path that stopped working does not block the others. The pair covered is AutoInterface (the LAN) and
the hub TCP uplink, with the push hub's dormant interface for a sleeping phone.

Two suites, in two repositories:

- **IST** (library): `InterfaceSwitchingTests` (`Tests/ReTiCANodeTests/InterfaceSwitchingTests.swift`)
  on `MessagingWorld`; alice and bob on `[.uplink, .lan]`, one relay, one propagation node,
  `fallbackToPropagation: true`. Sizes are `.tiny` and `.resource` (2000 bytes packed) only. Added in
  `a7dbd4c`, revised `a7455d7`; the sleeping-phone test in `5a90cbe`, `485b641`. Its IS-1 wrappers
  were removed when the fix landed (history row).
- **AIS** (app, in the ReTiCAMsgr repository, not this one):
  `AppInterfaceSwitchingScenarioTests` in
  `ReTiCAMsgrCore/Tests/ReTiCAMsgrCoreTests/AppInterfaceSwitchingScenarioTests.swift`, on `AppWorld`
  (its LAN: `AppWorldLANTests`, app `d80a891`, `9f7ac7e`); alice's Mac and bob's iPhone, both
  `onLAN`. App commits `38daa93` through `4cd65e7`. Its IS-1 wrappers were removed in app
  `b3b8d17`, built against the library's fix branch; both landed on main in the stale-route
  plan's Task 5 (library `24d894b`, app `d4efe7d`).

Each cell names scenarios; "(lib)" is IST, "(app)" is AIS. An app scenario marked **IS-1** is
wrapped as a known issue (see below); a library one marked "pass (was **IS-1**)" was wrapped until
the fix and now passes as written; "pass" means every expectation passes. Where a test runs two sizes, the
result is given per size. "First path" is the interface the sender's route to the recipient is on
when the message is sent, except in the first hub-first row.

### LAN-first (the sender's route to the recipient is the LAN's)

| First path's state when the message is sent | recipient online on the other interface | recipient asleep, registered for push | recipient asleep, not registered | recipient off |
|---|---|---|---|---|
| goes down cleanly at the sender | (lib) `IST.whenTheSendersLANGoesDownTheMessageGoesByTheHub`: tiny pass (was **IS-1**), resource pass | none | none | none |
| up, peer left it seconds ago | (lib) `IST.aRecipientWhoLeftTheLANButIsOnTheHubStillGetsTheMessage`: tiny pass (was **IS-1**), resource pass; (app) `AIS.aMessageToAPhoneWhoseLANWentQuietWhileItsHubConnectionStayedUpArrivesOverTheHub`, `justNow`: **IS-1** (LAN discovery stops, hub socket stays up; not a walk-off, see the limits) | (lib) `IST.aMessageToAPhoneAsleepWhoseLANPathIsStaleIsPushed`, `.justNow`: tiny pass (was **IS-1**), resource pass; (app) `AIS.aMessageFromAMacToAPhoneThatWentToSleepOnTheSameWiFiIsPushed`, `justNow`: **IS-1** with no store watcher (4) and with `binds_path_responses` (1), pass by the rescue with the store watcher (0; see the history row); (app) `AIS.aLongMessageToASleepingPhoneWithAStaleLANPathIsStoredAndCollected` (2000 bytes, `justNow` only): pass | (app) `AIS.anUnregisteredPhoneAsleepWithAStaleLANPathGetsTheMessageFromTheNode` (`justNow`, short message): pass | (lib) `IST.aRecipientWhoLeftBothIsStoredOnTheNodeNotFailed`: pass; (lib) `IST.aStaleLANPathDoesNotMakeTheSenderLookForTheRecipientForever` (resource only): pass |
| up, peer left it long ago | (lib) `IST.aRecipientWhoLeftTheLANLongAgoGetsTheMessageByTheHub`: tiny pass (was **IS-1**), resource pass; (app) `AIS.aMessageToAPhoneWhoseLANWentQuietWhileItsHubConnectionStayedUpArrivesOverTheHub`, `longEnoughToBeEvicted`: **IS-1** | (lib) `IST.aMessageToAPhoneAsleepWhoseLANPathIsStaleIsPushed`, `.longEnoughToBeEvicted`: tiny pass (was **IS-1**), resource pass; (app) `AIS.aMessageFromAMacToAPhoneThatWentToSleepOnTheSameWiFiIsPushed`, `longEnoughToBeEvicted` x 3 hub setups: **IS-1** (4 each) | none | none |
| peer moved to the other interface | none | none | none | none |
| comes back mid-send | (lib) `IST.whenTheLANComesBackMidSendTheMessageArrivesOnce`: pass; (lib) `IST.aRecipientFlappingOnTheLANEveryTenSecondsCostsNoExtraAnnouncesOrFailedSends` (flapping, not a single return; a guard on cost, tiny only): pass | none | none | none |

"Long ago" is a minute: the sender's AutoInterface has evicted the peer (22-26 s) and holds a
stranded route. In "seconds ago" it still holds the peer. In the "online" column of every "left" row the
recipient is on the hub throughout; a recipient that first appears on the hub as it leaves the LAN is the "moved" row,
and no scenario sends to one.

### Hub-first (the sender's route to the recipient is the hub's, or the hub is what fails)

| First path's state when the message is sent | recipient online on the other interface | recipient asleep, registered for push | recipient asleep, not registered | recipient off |
|---|---|---|---|---|
| goes down cleanly at the sender | (lib) `IST.whenTheSendersHubSocketDropsTheMessageGoesByTheLAN`: pass; a guard that a dead second path costs nothing (its premise is a LAN route; it is the sender's hub socket that drops) | none | none | none |
| up, peer left it seconds ago | none | none | none | none |
| up, peer left it long ago | none | none | none | none |
| peer moved to the other interface | (lib) `IST.aRecipientWhoMovedFromTheHubToTheLANIsReachedOnTheLAN`: pass; (app) `AIS.aPhoneThatComesHomeIsReachedOnTheLANAgain`, both cases (the phone comes home to the LAN; the guard case, where it stays away, keeps the hub route): pass | none | none | none |
| comes back mid-send | none | none | none | none |

### Interface pairs not covered by these two suites

These two suites cover LAN and hub only. Every other ordered pair of interface kinds, and a change
from Wi-Fi to cellular, is now covered by the interface-transition matrices (section
"Interface-transition matrix" below): the library tier crosses all 8 kinds, the app tier the hub,
the listener and the LAN. What is still not covered at all:

- Three or more interfaces at once: none. Every cell has two media, and the LAN model has one
  segment.
- App BLE and app radios: none at the app tier (NOMEDIUM, see the gaps).

### Findings

**IS-1** (LANDED in the library; history row above). A short message to a recipient whose LAN
route was stale was never sent by the hub, though the hub reached the recipient: for an online
recipient throughout, and for a sleeping phone by a push on its dormant interface. In IST it was
the `.tiny` case of every library scenario marked "was IS-1" above, plus, in both sizes, the route
expectation after the eviction (17 known issues in the matrix tests: 15 for `.tiny` and 2 route; 12
in the sleeping-phone test: 10 for `.tiny` and 2 route; 29 in all). All 29 are now plain
expectations, and all 29 fail with the fix undone. In AIS it is 28 known issues in the two scenarios
marked IS-1 (20 and 8, of which 4 are the route wrapper of the evicted setups; not every case:
`justNow` x `watchesStore` has none); they were removed in app `b3b8d17`. The hub's
standby interfaces and 10 s re-pinning (rns-push) correct only the hub's own path to the phone;
while the Mac's route is on `auto:`, it writes nothing addressed through the hub, so they could not
change this outcome, and rns-push `825f58a` does not bear on it. Per-size result: a Resource-sized
message arrives by the hub in 0-30 s (IST), and goes to the node in the sleeping-phone case. The
pinned bounds are reference RNS/LXMF's worst case (18 s, 32 s or 5 s, by case; LXMF's outbound pass
runs on a fixed 4 s cadence, so its typical times of about 17 s and 28 s are not its worst). ReTiCA
now meets each: 0 s where reference needs up to 18 s or 5 s, and 20 s where it needs up to 32 s.

How the wrappers surfaced. After the eviction ("long ago", and the app's evicted setups), "alice's
route to bob is no longer the LAN's" was its own IS-1 wrapper, not a premise: the premises are only
that bob was evicted at alice and that the route was the LAN's before he left. So the cull made
that wrapper report "Known issue was not recorded" instead of stopping the test before the others
ran. Before the fix this was checked with a simulated fix in the working tree (see the final-review
fix report): which wrappers surface depends on which of the five parts of the cause (history row) a
fix covers. With (a) and (b) only, 25 of the 29 IST wrappers surfaced, and the four time bounds of
the just-left and long-ago cases stayed recorded (37 s and 17 s against 32 s and 5 s); in AIS only
14 of 28 surfaced. Those staying recorded was a correct failure: reference meets them through (c),
(d) and (e). The real fix surfaced 4 IST wrappers with (a) alone (Task 1's run after `d526fad`:
the 4 route wrappers), and all 29 with (a) to (e) (Task 2's runs after `86aed2d` and `c58cfdb`).

**Deviations from reference that remain after the IS-1 fix.** Each is bounded, and none is slower
or stricter than reference except where noted.

- *An opportunistic send after a path-shaped link failure waits (Task 2, M5).* After a link fails
  in a way that names the path, the router forgets the route while Transport keeps it as
  `failedRoutes[dest]`, so LXMFNode does not hand it back. An opportunistic send there waits for the
  path answer or 7 s, where reference (`has_path` true) sends at once. Handing it back would also
  reopen the parked link on that route, which `failedRoutes` exists to prevent. Documented at the
  `.router(.delegate(.requestPath))` handler in `LXMFNode.swift`. This is the one case slower than
  reference, by at most the 7 s path wait.
- *Re-adopted copies are not relayed (Task 1, M2).* When a hub's copy of an already-taken announce
  is adopted for a destination whose route was culled (reported `.pathConfirmed`), ReTiCA does not
  rebroadcast it, where reference, having dropped the blob, takes it as new and may retransmit it.
  It matters only for a ReTiCA node relaying for others.
- *Store-loaded rows on a spawned interface (Task 1, M8): CLOSED by the IS-30 fix.* A rehydrated
  or store-loaded path row naming a spawned interface was not culled at load. Since `842a968` such
  a route is dropped at the restore unless that interface is registered and the route was learned
  on it since it connected (`Transport.restoredRouteUsable`, Transport.swift:2940-2952), as
  reference never loads such paths (Transport.py:555, :565). See IS-30 below.

**Open owner decision (Task 2, M4).** The propagation fallback still hands off at the third delivery
attempt, and for a recipient who just left the LAN that attempt is now the rediscovery. So in
`aRecipientWhoLeftTheLANButIsOnTheHubStillGetsTheMessage(.tiny)` the message is both confirmed and
accepted by the node at 20 s (measured `[confirmed, acceptedByPropagationNode]`), and the just-asleep
phone of `aMessageToAPhoneAsleepWhoseLANPathIsStaleIsPushed(.tiny, .justNow)` is pushed at 20 s while
a copy is also stored (`[acceptedByPropagationNode, confirmed]`, one inbox entry). The person may see
"Stored for pickup" and "Delivered" for one message; that a copy is then left on the node is
inferred from the `acceptedByPropagationNode` outcome, not observed (these tests do not assert the
node's store). The scenarios'
contract allows two outcomes (`LXMFNode.swift:574-582`). Whether the hand-off should wait for the
rediscovery's answer is for the owner to decide. Nothing here changes it.

### Limits

Each bound below is pinned at the value measured; the timer that sets it is named. Times are virtual
seconds from the send.

| Scenario | Bound | Timer that sets it |
|---|---|---|
| (lib) sender's LAN goes down, resource; and recipient left the LAN long ago, resource | at most 1 s (measured 0 s) | none: the LAN route was culled at the departure (the sender's stop, or the peer's eviction), so the link finds no path, the router parks and asks, and the hub's answer gives a route in the same instant |
| (lib) sender's LAN goes down, tiny (was **IS-1**) | at most 18 s (reference's worst case; typically 16-17 s); measured 0 s: the route is culled at the stop, the send asks at once and goes on the answer | reference: cull 5 s (Transport.py:345), `DELIVERY_RETRY_WAIT` 10 s, outbound pass on a fixed 4 s cadence (`jobs`, LXMRouter.py:978-983), so retry in (10, 14] s and send in (14, 18] s |
| (lib) sender's hub socket drops, both sizes; recipient moved from the hub to the LAN, both sizes | at most 1 s | none: the LAN route is live; for the move, bob's host announce on the new LAN peer is a newer emission |
| (lib) recipient left the LAN seconds ago, resource | at most 31 s (measured 30 s) | two link establishment timeouts (`LinkTiming.defaultEstablishmentTimeout`, 15 s): both links go into the LAN peer still registered, which is evicted 22-26 s after he left |
| (lib) recipient left the LAN seconds ago, tiny (was **IS-1**) | at most 32 s (reference's worst case; typically about 28 s); measured 20 s: the third attempt rediscovers and the answer sends at once, with no 4 s pass to wait for | reference: peering timeout 22 s (AutoInterface.py:61); on the fixed 4 s cadence (LXMRouter.py:978-983) attempt 2 in (10, 14] s, the third attempt drops and rediscovers the path (:3120-3135) in (20, 28] s, the send in (24, 32] s |
| (lib) recipient left the LAN long ago, tiny (was **IS-1**) | at most 5 s (reference's); measured 0 s | reference: path already culled, asks at once (LXMRouter.py:2105-2108), next 4 s pass |
| (lib) recipient off | stored on the node at most 20 s (tiny), 30 s (resource); never failed in 30 minutes | hand-off at the third attempt (`propagationFallbackAfterAttempts` 3): two retry waits of 10 s (`retryWaitSeconds`), or two 15 s establishment timeouts |
| (lib) LAN comes back mid-send | exactly 10 s (tiny), 15 s (resource), asserted as both an upper and a lower bound (the lower one fails with the fault removed: then the first attempt is confirmed at once, seen at the 3 s mark); arrives by the LAN; 2 on the wire in both sizes, asserted as at least 2 (the copy or link request lost in the gap) and at most 2 (none sent twice); attempts counted: `.tiny` exactly 2 (asserted at least 2 and at most 2), `.resource` at most 2, measured 1 (its second link request comes before its retry is due, so it is charged to the destination's establishment budget, not the copy's: a link request counts an attempt only for copies in `dueAwaitingLink`, LXMFRouter.swift:1101-1117, and always counts `establishAttempts`, :1324; read, not traced in this run). `attemptsCounted` samples after every action the node reduces | one retry wait (10 s); one establishment timeout (15 s) |
| (lib) recipient flapping on the LAN every 10 s | all 5 messages confirmed, never failed; the sender's full announces while flapping at most those while steady (0 and 0 measured). Not asserted, measured: while flapping 4 of the 5 messages were also handed to the node (`[confirmed, acceptedByPropagationNode]`), where steady every one is `[confirmed]` only. Each send falls at the start of an off window and the 10 s period equals the 10 s retry wait, so every retry lands on a window edge while bob is off and the message reaches the hand-off at the third attempt (20 s) before it is confirmed | none; 10 s off is under the 22 s peering timeout, so no interface event fires |
| (lib) stale LAN path, recipient off both, resource | exactly 6 path requests, all within 75 s, none in the next 28.75 minutes | one request per failed link (15 s establishment timeout) until the establishment budget (`LXMFDelivery.maxAttempts` 5; give-up at LXMFRouter.swift:1189-1190) |
| (lib) sleeping phone, stale LAN path, resource | stored on the node at most 30 s, collected once; link requests reach the hub and are pushed silently (asserted: at least one; measured 1 for `justNow`, 3 for `longEnoughToBeEvicted`) | third attempt after two 15 s establishment timeouts; a pushed LINKREQUEST is reported and not acted on (lib `dbf878c`) |
| (lib) sleeping phone, stale LAN path, tiny (was **IS-1**) | pushed within 32 s (`justNow`, reference's worst case) or 5 s (`longEnoughToBeEvicted`) (reference's); measured: pushed at 20 s (`justNow`, where a copy is also stored on the node at the same attempt: M4 in the findings) and 0 s (`longEnoughToBeEvicted`); shown once after opening, and alice told it was delivered. Before the fix: never pushed in 120 s, stored on the node at 20 s | as for the two tiny rows above |
| (app) sleeping phone, or LAN gone quiet with the hub socket up, short message (**IS-1**, wrapped where noted) | bounds of the lib sleeping-phone row (32 s `justNow`, 5 s `longEnoughToBeEvicted`; reference's worst case). "Pushed" and "pushed in time" are wrapped only where reference pushes before the 20 s hand-off: `longEnoughToBeEvicted`, or `justNow` with no store watcher. For the sleeping phone, where a push is expected, "shows it" and Alice's "Delivered" get the push bound plus 5 s (`afterThePush`: the wake's hand-in, and the proof's way back), since both follow the push; where none is (`justNow` with a store watcher, Bob awake on his live socket), "Delivered" gets the plain bound, because the slack would there accept a fix that only culls and resends at about 37 s (seen with a simulated fix). The phone "shows it in time" is wrapped where a push is expected, otherwise asserted within 20 s unwrapped. Alice's row "Delivered by the bound" is wrapped except `justNow` x `watchesStore`, which passes by the rescue (Delivered at 30 s; `longEnoughToBeEvicted` x `watchesStore` is rescued at 30 s too, but that is past its 10 s bound). After the eviction, "the route is no longer the LAN's" is its own IS-1 wrapper, not a premise. Measured: never pushed in 120 s; stored for pickup at 20 s | as above; the phone's copy at 20 s through the "propagated" push, else on opening the app |
| (app) unregistered sleeping phone, short | stored for pickup within 20 s; shown once on opening the app | third attempt after two 10 s retry waits |
| (app) sleeping phone, 2000 bytes | stored within 30 s (measured 22 s); collected once | third attempt after two 15 s establishment timeouts; the "propagated" push wakes the app |
| (app) phone comes home to the LAN | Delivered at 0 s, over the LAN; peered and on the LAN within 2 s | the phone's announce on the new `auto:` interface (AppFeature.swift:1978-1979) |

Each pinned bound is a measured value: a change in a timer fails the test that names it where the bound is
asserted, and that is the limit moving, not necessarily a regression. Figures marked "measured" are
not asserted, and the flapping row cannot fail on announces.

What the harnesses do not model:

- **The LAN (both harnesses).** One LAN segment, every node on it hears every other (no partial
  reachability, which would need three nodes); in these two suites no Wi-Fi to cellular change, no
  address change, no NIC loss, nothing re-dials on another network (the matrices below model one
  change of network, `changeNetwork`, as the slow death of the Wi-Fi-borne sockets); no datagram lost, delayed or reordered except by
  `leaveLAN`; the Local Network permission is always granted. `leaveLAN` raises no interface-down
  event at the node: it learns by the peering timeout (22 s, a 4 s job, so 22-26 s). The library
  model's `stopLAN` is a clean stop (`.auto(.stop)` or `.removeAuto`). In the app world, a send into
  a stopped session (the ENXIO failure of the mock driver) is not observable in any scenario: a
  stopped AutoInterface sends nothing, so only "a stopped phone hears nothing" is proven.
- **The hub.** The library relay is never told a client's socket closed, which stands for the push
  hub's dormant interface; it learns a client only from announces. The app world's hub has no
  standby interfaces and does not re-pin paths every 10 s the way rns-push does (it models the
  binding re-pin of a registered phone only), and has no LAN of its own, so a real hub's
  AutoInterface giving the Mac a second copy of Bob's announces is not modelled. The
  hub modelled is rns-push origin/main / rns-1.6 b841395, which binds on full announces only
  (`binds_path_responses` is on rns-push local main only). What the hub host runs is unverified:
  whether it sets `propagation_store` (the "propagated" push), and whether rns-push `825f58a` is
  deployed.
- **Push and wake timing (app).** The "propagated" push is modelled on and immediate: no 3 s watcher
  poll, no APNs latency, no rate limit or batching, no iOS wake throttling, and the real wake holds the
  process about 20 s. The "Delivered at 30 s" in `justNow` x `watchesStore` is the only app case where
  "Delivered" passes today; `longEnoughToBeEvicted` x `watchesStore` also turns "Delivered" at 30 s by
  the same rescue, but that is 25 s later than the 5 s a fixed Mac gives, so it stays wrapped. It needs that push to wake the phone before the Mac's attempts at 30 s
  and 40 s, and rests on the hub binding only on full announces, the world's hub being a ReTiCA relay
  (not reference RNS), and a wake hold that never ends (no `.pushWakeEnded`); whether the real
  phone's reconnect announce arrives in time was not run. The suspended iOS process runs nothing; the world keeps its timers.
- **Syncing (library).** `foreground(injecting:)` does not sync from the node, and the world has no
  "propagated" push, so the library sleeping-phone test's empty inbox after opening is partly the
  harness; the person-visible outcome is the app suite's. The app suites run with the periodic sync
  off, so the delay without the store watcher (up to `propagationSyncInterval`, 5 minutes) is read,
  not run.
- **No hub at launch (app).** A LAN phone launched with no hub redials 5 s after each refused dial,
  and after a refusal over Wi-Fi that redial avoids Wi-Fi (ReTiCA TCPConnection.swift:79-81; on a
  Mac it has no path, on an iPhone it goes over cellular; app final review F-2), each dial in the
  dial history; the lifting of the refusal when the hub starts later is untested.
- **Attempt counts (library).** `attemptsCounted(for:)` samples after every action the node reduces,
  so it sees every attempt (until the final review it sampled once per drain and read 1 where the
  router counted 2). It is the router's count against the copy's budget: a link copy's second link
  request, made before its retry is due, is charged to the destination's establishment budget, so a
  Resource that needed two links reads 1. `packetsSent(by:to:since:)` counts what went on the wire.
- **A phone walking off the Wi-Fi (app).** AppWorld's `leaveLAN` keeps the hub socket up, so it
  models LAN discovery stopping while the hub connection survives (multicast lost on the same
  Wi-Fi, a device on Ethernet whose Wi-Fi drops). A real walk-off kills the Wi-Fi-borne hub socket
  within about 29 s (TCPConnection.swift:93-107), the app redials off the Wi-Fi, and a phone
  registered with a full-only hub announces in full on that reconnect (ruling R9), which likely
  re-homes the sender's route onto the hub after up to about 29 s of dead socket plus a dial.
  Unmodelled; IS-1 is person-visible for a walk-off only where that announce is quiet and not
  passed on (an unregistered phone, a hub that binds quiet announces).
- **The app's route accessor.** `Phone.routeMedium` falls back to the stored path row only for a
  destination whose rows Transport does not hold (`rowsLoaded(for:)` false); elsewhere state is
  authoritative, so a route Transport dropped is reported gone even if its row is left behind.
- **Sizes.** IST runs `.tiny` and `.resource` only; AIS sends short messages, and 2000 bytes in one
  scenario (`justNow` only). The 400 to 431 byte one-packet-over-a-link band is not run in either.
- **Two outcomes for one message.** A message that takes three attempts can be reported
  `.confirmed` and `.acceptedByPropagationNode` and leave a stored copy on the node (the documented
  contract, LXMFNode.swift:574-582). The "arrives" scenarios assert "confirmed, never failed", not
  "only confirmed".

Open gaps, in order of cost:

- **A cost-guard gap:** a flap longer than the 22 s peering timeout (the peer is evicted and added
  back each cycle, and the host announces on every `interfaceConnected`) is untested, so its
  announce cost is unguarded. The 10 s flap test cannot fail on announces (see the table).
- The flap guard's send phase: every send falls at the start of an off window, and the 10 s period
  equals the 10 s retry wait, so 4 of 5 messages were also handed to the node (measured, not
  asserted). A case sending 5 s into a window would separate that edge artefact from the flap's own
  cost; none exists.
- The IS-1 fix against a real device, and against a real hub, is not run; the app suite, once
  rebuilt against the fix, is the nearest.
- With the fix, the just-asleep phone is pushed at 20 s, the same attempt that hands a copy to the
  node, and the library test sees one inbox entry after opening. It does not sync from the node
  (`foreground(injecting:)`), so whether the phone later collects the node's copy as a second
  entry is the app suite's to show, not this one's.
- `justNow` x `watchesStore` is not person-visible IS-1 only under the three harness assumptions
  above; any one changing turns it into the `watchesStoreBindsQuietAnnounces` outcome (row stays
  "Stored for pickup" where a fix gives "Delivered" at about 28 s).
- AIS scenario 5 (2000 bytes) runs `justNow` only; the sleeping-phone Resource case after the eviction
  is covered in IST only.
- Hub-first rows 2 and 3 (the recipient left the hub, the LAN still reaches them) have no scenario
  in these two suites; the matrices below cover them (`hub → lan` and `hub → listener`,
  `silentRecently` and `silentLongAgo`).

## Interface-transition matrix (simulated, both tiers)

The promise: a message moves from a first interface that stopped working to a second one that
still reaches the recipient, arrives once, and the sender is told what happened.
`InterfaceSwitchingTests` and `AppInterfaceSwitchingScenarioTests` (above) reproduce one pair; these
two matrices are the family (testing philosophy rule 4). Each matrix file's header holds the whole
table, one pointer per cell (`run`, `run:NODE` or `n/a:<reason>`), generated from the parameter
lists and checked against them by `theHeaderTableIsTheMatrix`. The counts below are tallied from
those tables at library `7f53e86` and app `aafdbf8`, and match each header's own totals line.
The last full runs were green with no known issue: library `e57289b` (the final fix wave, IS-31 and
IS-32 included: 28 of 28 suites in 33.4 min, 4706 CELL lines, 0 different from Task 11e's run A),
app `13a5bf6` (s33-run1, against the
library snapshot at `fe4386c`; the app's later commits add size cells, harness readers and a printed
counter). Neither matrix has an open known issue: the library's generated table,
`InterfaceTransitionKnownIssues.swift`, is empty since Task 11c (`e8e3d77`), and the app's IS-30
table was emptied in app `0ef68bd`.

### Library tier

File `Tests/ReTiCANodeTests/InterfaceTransitionMatrixTests.swift`. 27 suites,
`InterfaceTransitionsFrom<Medium>{Online,Asleep,Off}` for each of the 8 first media plus three for
`changeNetwork` (`TransitionMatrix.Part`, ruling S21), and `InterfaceTransitionMatrixTests` (the
header, partition and tie-order tests). `Scripts/transition-matrix/run.sh` runs them as separate
processes, at most 9 at a time; each also runs alone (`RETICA_COMPREHENSIVE=1 swift test --filter
InterfaceTransitionsFromHubOff`; every matrix suite is comprehensive, docs/comprehensive-tests.md). Longest suite 42.7 min at load average 63.8 (Task 11c fix round
1). The quiet rule that makes two runs print the same CELL lines is below ("Harness determinism").

The dimension, as the code defines it:

- **Media** (`TransitionMatrix.media`, which is `Medium.everyKind` with Meshtastic on LongFast):
  `hub` (a shared TCP segment, no relay), `uplink` (a TCP client of the relay, which is also the
  push hub), `lan` (AutoInterface), `tcpServer` (alice listens, bob dials her, so alice's route is
  on a spawned `tcpserver:<n>`), `ble`, `meshtastic(longFast)`, `rnode`, `meshCore`. Every ordered
  pair of distinct media: 56.
- **Transition along the first medium** (`Transition`): `take` (it goes down cleanly at the
  sender), `silentRecently` (bob went silent on it seconds ago), `silentLongAgo` (past
  `MessagingWorld.silentLifetime`), `moved` (bob moved from first to second), `comesBack` (bob back
  on it 3 s after the send), `flapping` (bob off and on every 10 s for 60 s), and on the sender's
  side `senderComesBack` and `senderFlapping`. Plus `changeNetwork` (alice moves from Wi-Fi to
  cellular, `MessagingWorld+Faults.swift:318-335`) for a first medium of `lan` or `tcpServer`
  (14 rows); burst rows (`3tiny`, `431+tiny`) after `take` or `silentRecently` on every pair (112
  rows, 224 cells, online only); one MeshCore pairing row.
- **Recipient**: `online` on the second; `asleepRegistered` (pushed); `asleepUnregistered` (wakes and
  syncs later); `off` (stored on the node).
- **Size**: `tiny` ("hi", one opportunistic packet), 431 B (one link packet), 2000 B incompressible
  (a Resource).
- Held fixed, with the reasons in the header: the Meshtastic preset (LongFast; presets change only
  the fragment delay, covered by `MessageSizeBoundaryRadioTests`), the `tcpServer` roles, and hosts
  that announce on every reconnect and redial.

Totals: **5769 cells, 3627 run, 2142 n/a**. Every cell asserts the premise (the route is on the
first medium before the fault), the outcome the person sees, the inbox once, the medium it arrived
by, a bound composed from both media's timers (`TransitionTimers`), and the cost guard (alice's
path requests, full announces, link requests and, for a node Resource, one upload; burst cells
also the `spacing` of her requests). Radio frames are printed on every CELL line and not bounded
(see the gaps).

The n/a reasons (the header's legend; each can be checked in the code):

| Reason | Cells | Why |
|---|---|---|
| PUSH | 1038 | asleep and registered needs the push hub, which here is the relay (`.uplink`); only a route that moves onto it can end in a push. `.hub` is a segment with no relay, and no other medium has a push service |
| AW | 714 | peer-side `comesBack` and `flapping` with an asleep or off recipient: his app is not running, so his first medium cannot come back mid-send. The sender-side variants are cells for every recipient |
| RT | 198 | `silentLongAgo` on a radio first: a radio never times out a silent peer (`silentLifetime` is nil for radios), so it is the same state as `silentRecently`, which is a cell |
| PUSH1 | 168 | a scope choice of the Task 8 brief, not an impossible cell: push is crossed only where the SECOND medium is the push hub, and here (`.uplink` first) the hub is the medium that fails. A pushed message after the hub itself failed is not covered |
| CN | 24 | `changeNetwork` silences `lan` and `tcpServer` for good, so neither can be the second medium |

Per transition (all recipients and sizes; the per-cell pointer is the header table):

| Transition | Run | n/a |
|---|---|---|
| take | 525 | 147 (PUSH 126, PUSH1 21) |
| silentRecently | 525 | 147 (PUSH 126, PUSH1 21) |
| silentLongAgo | 327 | 345 (RT 198, PUSH 126, PUSH1 21) |
| moved | 525 | 147 (PUSH 126, PUSH1 21) |
| comesBack | 168 | 504 (AW 357, PUSH 126, PUSH1 21) |
| flapping | 168 | 504 (AW 357, PUSH 126, PUSH1 21) |
| senderComesBack | 525 | 147 (PUSH 126, PUSH1 21) |
| senderFlapping | 525 | 147 (PUSH 126, PUSH1 21) |
| changeNetwork | 114 | 54 (PUSH 30, CN 24) |
| burst after take | 112 | 0 |
| burst after silentRecently | 112 | 0 |
| MeshCore pairing row | 1 | 0 |

Per ordered pair, with its 8 transitions × 4 recipients × 3 sizes and its 4 burst cells (100
cells; 112 where `changeNetwork` applies). Rows grouped where the counts are equal:

| First → second | Run | n/a |
|---|---|---|
| hub → uplink, ble → uplink | 82 each | 18 (AW 18) |
| hub → {lan, tcpServer, ble, meshtastic, rnode, meshCore} | 64 each | 36 (PUSH 24, AW 12) |
| uplink → {hub, lan, tcpServer, ble, meshtastic, rnode, meshCore} | 64 each | 36 (PUSH1 24, AW 12) |
| lan → uplink, tcpServer → uplink | 94 each | 18 (AW 18) |
| lan → {hub, ble, meshtastic, rnode, meshCore}, tcpServer → {hub, ble, meshtastic, rnode, meshCore} | 73 each | 39 (PUSH 27, AW 12) |
| lan → tcpServer, tcpServer → lan | 64 each | 48 (PUSH 24, AW 12, CN 12) |
| ble → {hub, lan, tcpServer, meshtastic, rnode, meshCore} | 64 each | 36 (PUSH 24, AW 12) |
| {meshtastic, rnode, meshCore} → uplink | 70 each | 30 (AW 18, RT 12) |
| {meshtastic, rnode, meshCore} → every other medium but uplink | 55 each | 45 (PUSH 24, AW 12, RT 9) |

Result per cell: every run cell passed in the last full run. Three groups pass by asserting a stated behaviour rather
than the plain bound: IS-20's 10 cells and 4 burst cells assert reference's behaviour
(`acceptedAsReference`, InterfaceTransitionMatrixTests.swift:1256); IS-26's 4 cells carry
reference's advertisement schedule in their bound (`halfOpenAdvertisement`, :1228); and the 8
cells whose result depends on which of two radio frames written at one instant lands first are
asserted exactly under each `RadioTieOrder` (`TransitionTieCells`,
`everyTieCellIsAssertedUnderEachRadioTieOrder`). Mutation evidence: after Task 8's fix round 2
(`ec54b54`) every passing cell was broken by at least one production or harness mutation
(task-8-report.md); the whole-matrix count was not taken again after Tasks 11b to 11e, whose
mutations were run on the cells each changed.

### App tier

File `ReTiCAMsgrCore/Tests/ReTiCAMsgrCoreTests/AppInterfaceTransitionMatrixTests.swift` (ReTiCAMsgr
repository). 23 suites (`AppTransitionsHubToListener` to `AppTransitionsWakesMidSend`) and
`AppInterfaceTransitionMatrixTests` (the header test). It runs two real app stores in `AppWorld`
against the library snapshot (`findings-snapshot`, ruling S17). Longest suite 30.4 min (Task 8 app
fix round 7, contended).

The dimension, as the code defines it:

- **Media** (`AppTransitionMatrix.media`): the ones the app turns on by default: `hub` (the hub
  TCP client, `Phone.hubEntry`), `listener` (the TCP listener, on by default,
  AppFeature.swift:517; Alice's Mac listens, Bob's iPhone dials), `lan` (AutoInterface, on by
  default where available, AppFeature.swift:528). Six ordered pairs, plus `hub → hub` for a change
  of network on the hub slot.
- **Transitions** (`AppTransition`, each only on the pairs it applies to): the library's eight;
  `changeNetwork` and `bobChangesNetwork`; the app's own Settings paths `listenerOff`,
  `listenerPortChanged`, `bobDisablesEntry`, `hubEntryDisabled`, `autoInterfaceOff`; relaunches
  `senderRelaunchesBeforeFlush`, `…AfterFlush`, `…Unannounced`; the launch resend of an orphan
  `orphanResent{Before,After}Flush`, `orphanKilled{Before,After}Flush`, `orphanKilledReusedConn`,
  `orphanKilledCarolFirst`, `orphanQuit{Before,After}Flush`; recovery at the send
  `silentLongAgoUnannounced`, `movedUnannounced`; `bobWakesMidSend`; burst rows after `take` or
  `silentRecently`.
- **Recipient** and **size**: as the library's (`tiny`, 431, 2000, the 2000 B mostly an
  incompressible file).

Totals: **1548 cells, 876 run (42 of them NODE), 672 n/a**. Every cell asserts, through the apps'
outputs, the premise (`Phone.routeMedium`), the sender's row as the chat shows it, Bob's row once,
the arrival medium, a bound (`AppTransitionTimers`), and the cost guard (path requests with the
spacing rule, both phones' full announces). NODE cells, where the node on the hub is out of Alice's
reach, assert that her row is honest (`T8A_LIE_ROW` breaks all 42).

| Reason | Cells | Why |
|---|---|---|
| RELAUNCH | 264 | a scope choice (the Task 8 brief; review fix round 3, B): the relaunch and orphan rows cross online and off; an asleep recipient is crossed by the `take` rows, whose fault they share |
| PUSH | 126 | asleep and registered is crossed only where the second medium is the hub: an asleep iPhone app closes its TCP sockets (`closeHubSockets`, AppFeature.swift:4412-4416), so only a route that moves onto the hub can end in a push |
| UNANN | 120 | the suppression rows isolate Alice's recovery at the send, which only an online Bob shows; an asleep or off Bob ends at the node hand-off, crossed by the unsuppressed rows |
| AW | 84 | as the library's |
| WAKE | 36 | `bobWakesMidSend` needs an asleep Bob |
| CN | 24 | `AppWorld.changeNetwork` silences the LAN and the listener for good |
| REUSE | 12 | the reused-id rows ask whether an orphan for an ONLINE Bob goes to a peer holding his old `tcpserver:` id; off, it ends on the node, covered by the `orphanKilled…` off cells |
| CNOFF | 6 | `bobChangesNetwork` with Bob off: nothing of his rides either network |
| NOMEDIUM | not counted | any pair with BLE, Meshtastic, RNode or MeshCore: AppWorld has no driver for them (a gap, below) |

Per transition:

| Transition | Run | n/a |
|---|---|---|
| take, silentRecently, silentLongAgo, moved, senderComesBack, senderFlapping | 60 each | 12 (PUSH 12) |
| comesBack, flapping | 18 each | 54 (AW 42, PUSH 12) |
| changeNetwork | 36 | 24 (CN 24) |
| bobChangesNetwork | 18 | 6 (CNOFF 6) |
| listenerOff, listenerPortChanged, bobDisablesEntry, autoInterfaceOff | 21 each | 3 (PUSH 3) |
| hubEntryDisabled | 18 | 6 (PUSH 6) |
| senderRelaunchesBeforeFlush, senderRelaunchesAfterFlush | 36 each | 36 (RELAUNCH 36) |
| senderRelaunchesUnannounced | 12 | 36 (RELAUNCH 24, UNANN 12) |
| orphanResent, orphanKilled, orphanQuit (before and after flush, 6 rows) | 24 each | 24 (RELAUNCH 24) |
| orphanKilledReusedConn, orphanKilledCarolFirst | 6 each | 18 (RELAUNCH 12, REUSE 6) |
| silentLongAgoUnannounced, movedUnannounced | 18 each | 54 (UNANN 54) |
| bobWakesMidSend | 24 | 48 (WAKE 36, PUSH 12) |
| burst after take, after silentRecently | 12 each | 0 |

Per ordered pair: `hub → listener` and `hub → lan` 94 run each (78 n/a); `listener → hub` 208
(120); `listener → lan` 157 (159); `lan → hub` 178 (102); `lan → listener` 133 (135); `hub → hub`
12 (0).

Result per cell: every run cell passed, with no known issue, in the last full run (app `13a5bf6`
against library `fe4386c`). The 83 IS-30 wrappings (app fix rounds 5 to 7) were removed in app
`0ef68bd` after the library fix. Every cell's person-visible clause was broken by a mutation at
app `3c06409` (Task 8 app fix round 3); the orphan, kill and quit rows added later were checked by
their own mutations (the S26 fix as a mutation left exactly 83 "known issue not recorded").

## Message-size threshold matrix (simulated, both tiers)

Library: `MessageSizeBoundaryTests` (online), `MessageSizeBoundaryOfflineTests` (off: the
recipient is off, the node keeps it, he collects it), `MessageSizeBoundaryPushTests` (asleep),
`MessageSizeBoundaryRadioTests` (fragments), with the matrix and its n/a list in the header of
`MessageSizeBoundaryTests.swift` and the arithmetic pinned by
`theEdgesAreWhereTheProductionCodePutsThem`. App: `AppMessageSizeBoundaryTests.swift`
(`AppSizeOnline{Hub,LAN,Listener}`, `AppSizeToReferenceApp`, `AppSizeAsleep`, `AppSizeOff`, the
composer-note test), its arithmetic in `theEdgesAreWhereTheCodePutsThem`, and
`AppSizeScenarioTests` (1.5 MB between ReTiCAMsgr phones; over the recipient's limit). Sizes are
`LXMessage.packed.count` without a stamp; "+ stamp" adds 34 B (`.bin(32)`, LXMessage.swift:110-115).
Each cell asserts what the person sees on both sides, the method, arrival once, and the cost on the
wire exactly (packets, link requests, parts, segments, HMUs, uploads, pushes, fragments), then that
nothing more is sent for 90 s (online) or 300 s (off). Counts (header rows): library 60 online + 6
compressed hashmap + 25 off + 8 asleep + 19 radio; app 83 cells (Task 9 app fix round 1).

| Threshold | Derivation (file:line) | Both sides | Topologies | Payload | Method and cost asserted |
|---|---|---|---|---|---|
| opportunistic | one packet while `packed − 16 ≤ Packet.encryptedMDU` 383 (LXMessage+Opportunistic.swift:24-25, Packet.swift:19); reference LXMessage.py:68, 404-408 | 399 / 400; + stamp 365 / 366 | lib: shared segment, relay, LAN; off; asleep. app: hub, LAN, listener; reference app; asleep; off | compressible / text | 1 DATA packet, 0 link requests / 1 link request + 1 link packet |
| link packet | one link packet while `packed ≤ Link.mdu` 431 (LXMessage+Direct.swift:12, Link.swift:14); reference LXMessage.py:417-431 | 431 / 432; + stamp 397 / 398 | lib: 3 online topologies. app: hub, LAN, listener, reference app | both (431/432 run both: the 432 Resource's parts differ) | link packet / Resource 1 part bz2 or 2 parts |
| propagated cut (IS-13) | node copy one link packet while its container ≤ Link.mdu (LXMFRouter.swift:1702, :1896); reference ≤ 319 (LXMessage.py:434, 445-446) | 303 / 304 (containers 430 / 446); reference's 191 / 192 (318 / 334) and 157 / 158 + stamp; lib also 269 / 270 + stamp | off, through the relay (lib) or the hub (app) | compressible (the container is ciphertext) | link packet / Resource 2 parts; at 191/192 both sides a link packet (ReTiCA's real behaviour) |
| hashmap | 74 map hashes per advertisement (`Resource.hashmapMaxLen`, Resource.swift:10), parts of 464 B (LinkSession.swift:53): an incompressible stream ≤ 74 × 464 | 34,283 / 34,284; + stamp 34,249 / 34,250; off 34,143 / 34,144 (containers 34,270 / 34,286); bz2: an 80,000 B file of r random bytes then 'x', r found by bisection (lib) or fixed at 33,380 / 33,843 with a ±150 B margin (app) | lib 3 online topologies, off; app hub, LAN, listener, off | incompressible; mixed for bz2 | Resource 74 parts / 75 parts + 1 HMU |
| reference delivery limit (IS-10) | a recipient refuses an advertisement whose uncompressed data size exceeds `deliveryTransferLimitKB × 1000` (LinkSession.swift:830-831; set at LXMFNode.swift:336 from LXMFNode.swift:767, 1000 KB); reference LXMRouter.py:2313-2320, sender REJECTED LXMessage.py:621-624 | 1,000,000 / 1,000,001; + stamp 999,966 / 999,967; at a configured 70 KB 70,000 / 70,001 (lib) | lib 3 online topologies; app: a reference app (a library `LXMFNode` at its defaults) on the hub; between ReTiCAMsgr phones both sides are delivered (S15) | compressible; incompressible at 70 KB | Resource / REJECTED at the first advertisement, 0 parts, never shown |
| multi-segment | one segment while data ≤ `LinkSession.maxEfficientSize` 1,048,575 (LinkSession.swift:55) | 1,048,575 / 1,048,576; off 1,048,431 / 1,048,432 (containers 1,048,560 / 1,048,576) | lib 3 online (refused by bob's 1 MB limit, the advertisement asserted) and off; app hub, LAN, listener (delivered) and off | compressible | 1 / 2 segments |
| PN per-transfer limit (IS-11) | `defaultPropagationTransferLimitKB` 256 (LXMFPropagation.swift:121); reference applies it only between peered nodes (LXMPeer.py:364-381) | lib packed 256,000 / 256,001 (+ stamp); app containers 256,000 / 256,016 (packed 255,871 / 255,872) | off | incompressible (lib), compressible (app) | both stored and collected (Resource 552 or 553 parts, 7 HMU) |
| client pull cap (IS-12) | the node serves while 24 + Σ(stored + 16) ≤ the cap, the stored entry counted with its stamp (PropagationNode.swift:96-105); reference LXMRouter.py:1757-1768 | lib at bob's 70 KB: 69,839 / 69,840 (also 69,871 / 69,872); app at bob's 1000 KB: 999,839 / 999,840 | off, explicit (lib); off (app) | compressible | collected / kept by the node; with the app's own 65,536 KB this single-message pair is collected. The cap counts EVERY message in one response, so several waiting messages reach it (n/a below) |
| split response (IS-31) | a node answers a `/get` with every wanted message that fits the cap in ONE response (LXMRouter.py:1743-1768), sent as a Resource over the MDU and split over `MAX_EFFICIENT_SIZE` 1,048,575 B (Link.py:933-939; Resource.py:117, :278-312); the response's `d` = 20 + Σ(bin header + stored − 32) | `d` 1,048,575 / 1,048,576 exactly (one message of packed 1,047,776 or 1,047,728 and three small ones), and a bundle of 2 × 800 KB (`d` 1,600,222); app also a short text behind a 1.5 MB file (`d` 1,500,347) | off, explicit, through the relay, bob at 65,536 KB (lib `SplitResponseScenarioTests`); app: hub, off, the app's own 65,536 KB from its init (`AppSizeSplitMailbox`, app final review F-1) | compressible | 1 / 2 / 2 (/ 2) response segments, all collected once; one link to the node, no part sent twice |
| PN per-sync limit (IS-14) | a node refuses an upload over `effectivePropagationSyncLimitKB` (LXMFServiceNode.swift:144, :151; default 10,240 KB, LXMFPropagation.swift:134); refused at LinkSession.swift:830-831; reference LXMRouter.py:2555-2559 | at node limits 64 / 70 KB: 69,871 / 69,872 (containers 70,000 / 70,016); app also the default's refused side, 10,239,872 | off, explicit and fallback | compressible | stored and collected / refused at the advertisement, retried, failed (2-5 links and advertisements, 0 parts) |
| app delivery limit (S15) | `AppDeliveryLimit.kilobytes` 65,536 (PendingAttachment.swift:72-75), set at AppFeature.swift:721 (the harness no longer re-applies it: app final review F-3) | 65,536,000 / 65,536,001 | app: hub, LAN, listener | compressible | Resource 63 parts, 63 segments / refused at the first advertisement |
| push | one DATA packet can be pushed; a Resource needs a link | 399 / 400; + stamp 365 / 366 (lib) | asleep (lib `PushHubModel`; app the hub's dormant interface) | compressible / text | pushed and shown from the push / not pushed, from the node |
| push batch (lib only) | rns-push MAX_B64 3500 (`PushHubModel.maxBase64`), at most 8 packets (`maxPackets`) | 5 / 6 × 399 (483 B packets); 8 / 9 × 120 (211 B) | asleep | compressible | 5 / 5 + 1 pushes; 8 / 8 + 1 |
| radio fragments (lib only) | Meshtastic 199 / 200 B per fragment (`LandandairCodec`), MeshCore 148 B (`ScotMeshRawCodec`), BLE 180 B at `WorldRadio.bleMTU` | messages 111 / 112 and 303 / 304 (Meshtastic ShortTurbo), 207 / 208 (MeshCore), 271 / 272 (BLE), direct 111 / 112 (BLE) and 127 / 128 (Meshtastic); announces 199 / 200, 296 / 297, 180 / 181; RNode one frame at 399 | that medium alone | compressible | 1 / 2 or 2 / 3 fragments |
| composer notes (app only) | raw file bytes over 256,000 (a node's default per-transfer limit toward its peers, LXMPeer.py:375; app final review F-6), 1,000,000, 10,240,000, 65,536,000 (PendingAttachment.swift:104-110) | each limit / + 1 | composer | compressible | none / overPeer / overDelivery / overNode / overApp; the message packs 125 B more than its file |

The n/a cells, each with its reason (the full lists are in the two headers):

- Compression on the opportunistic and link-packet edges: no packet is compressed; bz2 is tried
  only on a Resource (ResourceTransfer.swift:119-121), and the method is chosen on the packed size.
- Incompressible payloads on the delivery-limit, app-limit and segment edges: all three compare the
  uncompressed data size (`dataSize`), so the edge does not move and only the parts grow (about
  141,000 a cell at 64 MB).
- Compressible payloads on every off edge: the node copy is ciphertext.
- Off and asleep on the shared segment, the LAN and the listener: every off edge is on the container
  or the link MDU, which no medium changes (no link MTU negotiation, Link.swift:16-21), and the only
  node is a relay or hub client.
- 431 / 432 off and asleep: both sides need a link, so they behave as the 400 rows (containers
  558 / 574); covered by `ProductionTopologyTests` (431, 432 off).
- Hashmap, limits and segments asleep: a Resource needs a link; a push carries only DATA.
- **The per-sync limit at its default 10,240 KB, accepted side** (packed 10,239,871, container
  10,240,000), both tiers: one cell ran over 17 minutes in the library and 1,386 s in the app, where
  AppWorld's 600 s settle watchdog fires twice (the 22,071-part Resource runs inside one settle). The
  comparison is the same code as the 70 KB pair (LinkSession.swift:830-831); the default is pinned in
  both derivation tests, and the app runs the default's refused side.
- The pull cap at its default 1000 KB (library): the same edge runs at 70 KB; the 1 MB cells took
  73-137 s each. The app runs it at 1000 KB.
- The app's 64 MB limit and the reference delivery limit off: the node refuses anything over its
  per-sync limit first. The pull cap at the app's 65,536 KB, by contrast, IS reachable: it counts
  every message in one response (PropagationNode.swift:96-107; LXMRouter.py:1750-1768), so seven
  waiting messages of 10,240 KB exceed it (an earlier version of this list called it unreachable,
  wrongly; app final review F-7). Not run as a cell: one 10 MB upload alone takes about 17 minutes
  in the library harness (the per-sync row above), so a 64 MB mailbox is n/a for time. The
  cumulative count is the code the 70 KB pair runs, and a response over 1 MiB, which any mailbox
  near the cap is, is IS-31's cells.
- Stamped phone-to-phone rows (app): no ReTiCAMsgr recipient demands a stamp (AppFeature.swift:1984,
  :3563).
- Push batching in the app: AppWorld hands every waiting push over at once; the library tier models
  it. Radio rows in the app: no medium (NOMEDIUM).
- MAX_B64 as an exact byte pair: it bounds a sum of base64 lengths of packets that grow in 16 B
  steps; only the count edge is reachable.
- MeshCore 1 / 2 fragments for a message: the smallest message's packets are over 148 B. RNode has no
  fragment edge (whole packets, 500 B MTU).

**The app's 64 MB limit (ruling S15, the owner's decision of 2026-11-27).** ReTiCAMsgr raises its
own delivery limit from reference's 1000 KB to 65,536 KB (PendingAttachment.swift:72-75, set on the
node at AppFeature.swift:721) so that ReTiCAMsgr phones can exchange original-quality images; the
library default stays 1000 KB (LXMFNode.swift:767). Both sides are cells: 65,536,000 B is delivered
on the hub, the LAN and the listener (63 segments), and 65,536,001 B is refused at its first
advertisement with 0 parts. What it means against reference peers: a reference recipient (Sideband,
MeshChat) still refuses any direct message whose data is over 1,000,000 B, and the sender sees
"Rejected by recipient" (MessageInfo.swift:262; `AppSizeToReferenceApp`: 1,000,001 and 999,967 +
stamp refused at the first advertisement, 0 parts). A recipient's delivery limit is not announced,
so the app cannot tell the two kinds of recipient apart before sending (PendingAttachment.swift:77-91). Offline delivery is bounded first by
the node: a reference lxmd refuses an upload over its per-sync limit, 10,240 KB by default, and
passes a stored message on to its peer nodes only up to their per-transfer limit, 256 KB by default
(LXMPeer.py:375), so a message between 256 KB and 10,240 KB is stored but reaches a recipient only
through the node it was given to. The composer shows an informational note over 256 KB (stored, not
passed on; app final review F-6), 1 MB, 10.24 MB and 64 MB of raw file bytes, never blocking; the
message packs about 125 B more than the file, so a file of exactly 1,000,000 B gets the 256 KB note,
not the 1 MB one, and is still refused by a reference app. A 64 MB transfer was never run on an
iPhone's memory (see the gaps).

## Findings IS-10 to IS-33

Found by the two matrices (stale-route plan Tasks 8 and 9, both tiers) and fixed in Tasks 11a to
11d. Reference is RNS 1.6.0 and LXMF 1.3.0 (`rns-latest`); "read" means its code was read, not run.
Line numbers are at library `7f53e86` (files marked "app" at app `fec7394`) unless a commit is
named. IS-15 to IS-19, IS-28 and IS-29 were never assigned. Ruling S31 considered an IS-31 for the
app's listener redial and found it not needed; the IS-31 and IS-32 below are the final reviews'
findings (app F-1 and F-5, library F-1; rulings S37 and S38), fixed in the final fix wave.

| ID | Mechanism | Reference | Status | Pinned by |
|---|---|---|---|---|
| IS-10 | ReTiCA accepted every incoming advertisement: a direct message over 1,000,000 B to a ReTiCA recipient was delivered. Now `LinkSession.State.incomingResourceLimit` refuses a plain Resource whose data size is over the limit, with an RCL (LinkSession.swift:830-831), the limit set for the delivery destination at LXMFNode.swift:336 | refuses over 1,000,000 B (LXMRouter.py:2313-2320); the sender is told REJECTED (LXMessage.py:621-624) | fixed, `26f1345`; limits never 0 `1a73745`; held to LXMF delivery links only `5ed3c31` | `MessageSizeBoundaryTests.eachSideOfAnEdgeArrivesOnceByItsMethod`, delivery limit rows (3 topologies, stamped, 70 KB); unit `anAdvertisementOverTheLinksLimitIsRefusedWithAnRCL`, `theDeliveryDestinationRefusesOverTheDeliveryLimit`; app `AppSizeToReferenceApp` |
| IS-11 | the sender refused the node copy of a message packed over the node's announced per-transfer limit × 1000 (`.tooLargeForNode`, LXMFNode.swift:1600-1604 at `cf764a3`), so 256,001 B to a phone that was off FAILED | no sender check; a node refuses an incoming propagation Resource only over its per-sync limit (LXMRouter.py:2555-2559); 256 KB applies between peered nodes (LXMPeer.py:364-381) | fixed, `834f10e` (check removed); `.tooLargeForNode` deprecated `1a73745` (LXMFNode.swift:644); app handler dropped (app `17032c5`) | `MessageSizeBoundaryOfflineTests`, PN transfer limit rows (plain and stamped); unit `sendMessageFallbackOverTheAnnouncedTransferLimitIsStillEligible`; app `AppSizeOff` PN pair |
| IS-12 | the node counted a stored message without its 32 B stamp against the client's pull cap (PropagationNode.swift:100-104 at `cf764a3`), so it served messages up to 32 B larger | counts the stored entry with the stamp (LXMRouter.py:1757-1768) | fixed, `6f7902a` (PropagationNode.swift:99-105) | `MessageSizeBoundaryOfflineTests`, pull cap rows at 70 KB; unit `propagationNodeCountsTheStampAgainstTheClientsCap`; app `AppSizeOff` pull cap at bob's 1000 KB |
| IS-13 | the node copy goes as one link packet while its container ≤ Link.mdu 431 (LXMFRouter.swift:1702, :1896), so packed 192 to 303 goes as a link packet | cuts at LINK_PACKET_MAX_CONTENT 319 (LXMessage.py:434, 445-446): packed 192 to 303 goes as a Resource; `propagation_packet` has no size check (LXMRouter.py:2569-2595), so it is interop-safe | departure (owner decides), faster than reference; not wrapped (ruling S8) | `MessageSizeBoundaryOfflineTests`, propagated-cut rows 191 / 192, 157 / 158 + stamp, 303 / 304, 269 / 270 + stamp; app `AppSizeOff` 191 / 192, 303 / 304 |
| IS-14 | LinkSession accepted every advertisement (LinkSession.swift:775-794 at `c181ccd`), so a node took an upload of any size | a node refuses over its per-sync limit, 10,240 KB (LXMRouter.py:72, 2555-2559; lxmd.py:184), and the sender retries (LXMessage.py:630-636) | fixed, `3510b7f`: the node's limit (LXMFServiceNode.swift:144, :151) and the retry path | `MessageSizeBoundaryOfflineTests`, PN sync limit rows at 64 / 70 KB; `aCopyOverTheNodesSyncLimitIsRefusedRetriedAndFails`; unit `routerTransferPropagatedRefusalRetriesAndFailsOnlyWhenAttemptsRunOut`; app `AppSizeOff` (and the default's refused side) |
| IS-20 | a 431 B or 2000 B message to a recipient silent on a first route that never times out (the hub segment, a radio) is never moved to the uplink he is still on: the hub answers each path request from its cache with an announce alice already took, and a path response with a seen blob for a live route is kept (Transport.swift:1912-1937); a direct copy never drops its path (the rediscovery is opportunistic-only, LXMFRouter.swift:1299-1315). Alice is told it FAILED | the same, read: the direct branch only calls `request_path` (LXMRouter.py:3190-3200); Transport.py:2533-2577 adopts a worse or older answer only when the path expired or is unresponsive | reference-equal, accepted | 10 matrix cells ({hub, meshCore, meshtastic, rnode} → uplink `silentRecently`, hub → uplink `silentLongAgo`, × {431, 2000}) and 4 burst cells, asserted as reference's behaviour (`acceptedAsReference`); adopting a seen-blob answer over a live route breaks all 10 |
| IS-21 | on Meshtastic LongFast a link packet's receipt timed out before it had finished going on the air: 6·rtt + 11.25 s (LinkSession.swift:1168 at `ec54b54`) with an rtt measured on a one-fragment link request that went out unqueued (about 0 s) | the same formula (Packet.py:430, max(rtt·6, 5 ms)); its rtt differs, because landandair's write loop sleeps the preset delay every iteration (landandair_Meshtastic_Interface.py:281-304), read | fixed, `e9aff6f`: a paced radio's timers take an rtt no lower than the handshake's airtime (`LinkSession.State.timingRTT`, LinkSession.swift:151; `LinkTiming.handshakeAirtime`, LinkTiming.swift:79), with `f97a6ed` and fix round 1 (`6dfd0ef` to `e44d119`) | matrix cells X → meshtastic `moved` × {431, 2000} and meshtastic → X `flapping` 431 (wrappers removed in `80bdc3f`); the tests in `Tests/ReTiCATransportTests/LinkPacedRTTTests.swift` |
| IS-22 | a 2000 B Resource over MeshCore or LongFast took 1.3 to 1.7 times its airtime: the receiver watchdog was rtt × factor + grace with no rate term (ResourceTransfer.swift:196-199 at `0e4a6af`), so queued parts were re-requested and aired again (14 parts aired for 5 on MeshCore) | adapts the wait to the measured rate (Resource.py:565-575, 616-623, 922-927), read | fixed, `990bdfc` (`ResourceTransfer.receiverWatchdogWait`, ResourceTransfer.swift:275) and `dc73fa8` (reference's window tiers) | the bound clauses of 55 to 57 matrix cells (wrappers removed in `80bdc3f`) |
| IS-23 | after alice changed network, bob proved a pushed message but no proof reached her: `Messenger.foreground(injecting:)` handed pushed packets in while his hub slot was still connecting, so the proof was dropped (TCPClientInterface.swift:240) | not applicable: in production the notification extension proves the packet before the app runs (app AppFeature.swift:1698-1708 at `d4efe7d`) and the hub routes the proof through the dormant interface (rns_push/interface.py:283-297) | harness artefact, fixed in the harness (`MessagingWorld.extensionProves`, `68dcf55`) | every push cell asserts the confirmation follows the pushed copy with no virtual time passing; `T8_NO_EXTENSION_PROOF` breaks all 41 push cells |
| IS-24 | ReTiCA debounced path requests and waited for a path at a flat 7 s; on LongFast or MeshCore it could ask up to about 8.5 times as often as reference | 60 s debounce while an interface under 2000 bit/s is online, else max(7, medium_path_timeout) (LXMRouter.py:41-42, 1978-1988; Transport.py:3550-3553) | fixed, `59f2201` (LXMFDelivery.swift:64-81; LXMFRouter.swift:816-857); the first-send wait shares the debounce `15e462a` (ruling S23) | the matrix cost guard (`requests`) and burst `spacing` clauses, 12 clauses on 10 cells unwrapped in `e8e3d77`; `LXMFSlowLinkRetryTests.thePathRequestWaitAndDebounceFollowTheSlowestInterfaceAsReference`; `LXMFNodeFirstSendStampTests.onASlowInterfaceTheWaitAsksOncePerDebounceWindow` |
| IS-25 | bob woke, synced over MeshCore or LongFast and never got the message: each sync `/get` waited 6·rtt + 11.25 s with rtt 0.0 (LinkSession.swift:1042 at `ec54b54`), the answer needed longer, and a failed sync request closes its link (`transferFailed`) | the same request formula (Link.py:577), read; its stale time would be 10 s at rtt 0 (Link.py:883-884) | fixed, `e9aff6f` (the same rtt floor as IS-21) | 15 matrix cells, `senderFlapping asleepUnregistered` with MeshCore or Meshtastic second (wrappers removed in `80bdc3f`) |
| IS-26 | after flapping on LongFast, alice's link to bob is half-open: her LRRTT went out while he was off, so his side never activated; her advertisement is resent every 6·rtt + 1 = 49.5 s into it until the Resource fails after five sends, then LXMF tears the link down and a new link delivers (488 s) | the same, read: a responder link before its LRRTT stays ACCEPT_NONE (Link.py:250, :1152), and LongFast's stale time is 720 s there too | reference-equal, accepted; owner decision raised (below) | 4 cells `meshtastic(longFast) → {uplink, ble, rnode, meshCore} flapping online 2000`, bound with reference's schedule (`halfOpenAdvertisement`, `is26Schedule`, 247.4 s; confirmed at 488 s against 715 s); one is a tie cell (488 s or 88 s by order) |
| IS-27 | candidate, never run: the rtt floor uses the FIRST hop's bitrate (`interfaceBitrate`), so a path whose radio is a later hop (TCP to a transport node that relays over LongFast) is not floored, and its timers sit near their minimums as IS-21 and IS-25 did | not checked: reference measures its rtt end to end (Link.py:504), so it would include the relay's radio delay (inferred, not read for this case) | candidate | none: no cell has a radio behind a relay (multi-hop gap) |
| IS-30 | after a kill (the harness's stand-in for a crash or power loss) or ANY ordinary Mac quit (which never stops the endpoint, app AppDelegate.swift:143-149, AppFeature.swift:1843-1851), the relaunched app restored routes on spawned interfaces of the earlier process (`.destinationsLoaded`, Transport.swift:2804-2840 at `9fea132`, no interface check). The orphan resend used them: a tiny orphan was 15 to 23 s late against a 4 to 9 s bound; with `tcpserver:1` reissued to another peer, the orphan was handed to Carol; toward the hub the 431 B and 2000 B orphans with Carol first ended Not sent | loads the path table only with transport enabled and drops an entry whose interface is absent (Transport.py:534-581, :555, :565, :581); persisting skips inactive interfaces (:4332), read | fixed, `842a968` (`Transport.restoredRouteUsable`, Transport.swift:2940) and `9c2200c` (judged at the store's 1 ms precision, :2957); app wrappings removed `0ef68bd`. Reproduced in the harness only (AppWorld's kill and quit), not on a device | library `RestoredSpawnedRouteTests`, `RelaunchRestoredRouteScenarioTests`; app matrix rows `orphanKilled{Before,After}Flush`, `orphanKilledReusedConn`, `orphanKilledCarolFirst`, `orphanQuit{Before,After}Flush` (the S26 fix as a mutation of the old code left exactly the 83 wrappings unrecorded) |

| IS-31 | a `/get` response over 1 MiB was dropped: `LinkSession` dispatched a request or response Resource BEFORE its split accumulator (LinkSession.swift:1324-1345 at `d895c65`), so each segment, a fragment of the msgpack array, failed to decode and was dropped; the request timer was already cancelled at the first advertisement, so nothing failed either, and the next sync asked again. Since the app pulls at 65,536 KB (S15), more than about 1 MB waiting on a REFERENCE node meant nothing arrived. ReTiCA's own sender never split a request or response, so ReTiCA to ReTiCA was unaffected and no cell saw it. Fixed: the sender splits requests and responses as reference (`LinkSession.startReplySend`), and the receiver reassembles a split Resource before it dispatches it as a request, a response or a plain Resource. A split advertisement is held to what a reference sender makes (`splitIsSound`: `l` = ((d − 1) // 1,048,575) + 1, 1 ≤ `i` ≤ `l`, the split flag iff `l` > 1, `t` ≤ 3 × 1,048,575, and later segments repeat the first's `d` and `l`), and the held segments never exceed the `d` they claim (app F-5: a peer could otherwise advertise `d` = 1, `l` = 2^32). That is segment consistency, not a memory bound: `d` is what the sender claims. A plain Resource's `d` is also held to the link's incoming limit; a request's or a response's is not, unless the requester sets `maxResponseSize` (reference `max_response_size`), which LXMF's `/get` does not, as reference's client does not (ruling S40). The exposure this leaves, parity with reference (ruling S41), is gap 35 | splits every Resource over MAX_EFFICIENT_SIZE, requests and responses included, carrying the request id and the response flag (Resource.py:117, :278-312, :787-797; Link.py:592, :939); hands the callback the whole after the last segment (Resource.py:742-757; Link.py:972-999); refuses an unsplit advertisement whose `t` is over 3,145,725 and tears the link down (Resource.py:1407, Link.py:1164-1166); refuses a response over `max_response_size` (Link.py:1135-1140), which its LXMF client does not set (LXMRouter.py:1808-1813); writes segments to a file, so it bounds none of `l`, `i` or their sum (Resource.py:202, :725-727). Read, not run against a live lxmd | fixed, `8a52ce6` (LinkSession.swift); `/get` response unbounded in fix round 1 (S40) | `SplitResponseScenarioTests` (`d` 1,048,575 / 1,048,576 / 1,600,222: before the fix "0 of 4" and "0 of 2" messages arrived, the unsplit side passed; and 1,500,222 B from a node that ignores bob's 1000 KB, which failed with the `/get` bounded by bob's limit); unit `LinkSessionSplitRequestResponseTests` (two real sessions: responses at MAX and MAX + 1, the reviewer's 2 × 800 KB probe, a split request, the response limit at and over), `LinkSessionHostileSplitTests` (9 advertisements, a disagreeing later segment, segments over `d`, an unsound response) |
| IS-32 | a direct message into a half-open delivery link (the recipient's app restarted, so no proof comes back) FAILED at about 50 s on every fast medium: `LXMFNode` tore the link down only on the LATEST send's lost proof (LXMFNode.swift:2539-2549 at `d895c65`), and the router's resend (10 s) always came before the receipt's timeout (6·rtt + 11.25 s), so the teardown never fired; all five sends went into the dead link. Also on RNode and Meshtastic ShortTurbo; MeshCore and LongFast were not affected (their stretched retry wait is longer than the receipt). Fixed: any send's lost proof tears down the link it went out on, while the message is unconfirmed | the receipt times out at max(rtt·6, 5 ms) (Packet.py:430, Link.py:81-82) and tears the link down (`__link_packet_timed_out`, LXMessage.py:638-643); the next pass opens a new link (LXMRouter.py:3190-3207, :3211-3226); it never has two sends of one message outstanding (:3177-3181) | fixed, `c874ce5` (LXMFNode.swift, `.packetDeliveryFailed`) | `HalfOpenDeliveryLinkScenarioTests` on 9 media (before: FAILED at 50 s after 5 sends on 7; after: confirmed at 20 to 33 s with one new link on those, 47 s and 100 s on MeshCore and LongFast as before); unit `LXMFNodeDirectReceiptTests.anEarlierSendsLostProofTearsDownTheLinkCarryingTheResend` |
| IS-33 (app) | a refused dial over Wi-Fi makes the next dial avoid Wi-Fi (TCPConnection.swift:79-81, `endOfDial` :213-218, `prohibitedInterfaceTypes` :123), so after Alice's app ends (quit or killed; the dial is refused, ECONNREFUSED) Bob's iPhone dials her LAN listener next over cellular, which cannot reach it, and waits out the 15 s connect timeout (:114); his next Wi-Fi dial is 25 s after the refusal (a Mac's off-Wi-Fi dial has no path and fails at once: 10 s). The 18 online lan → listener orphan cells (resent, killed, quit; before and after the flush; three sizes) are Delivered at +27 s against their 9 s bound; the message arrives, once. Found when AppWorld began to model the route (app final review F-2) | redials on the same route after `RECONNECT_WAIT` = 5 s (RNS 1.6.0 TCPInterface.py:80, :253-277) | fixed, `cec186e` (ruling S42): `DialRoute.next` keeps the next dial on any route after a failed dial to a private, link-local or loopback literal (`isLocalAddress`: 10/8, 172.16/12, 192.168/16, 169.254/16, 127/8, fe80::/10, fc00::/7, ::1), since cellular cannot reach one; hostnames and public addresses keep the avoidance (the blocked-port field case). App cells unwrapped | unit `aFailedWiFiDialAvoidsWiFiNextOnlyForAHostCellularCanReach` (each class on both sides, public, hostnames); app `AppTransitionsOrphan*FromLAN*` (the 18 cells meet their 9 s bound unwrapped, and miss it with the check removed); harness `AppWorldMediaTests.aDialOfAPhoneWhoseAppIsNotRunningIsRefusedAtOnceAndRedialledOnWiFi` (Mac and iPhone, every 5 s on Wi-Fi), `AppDialScenarioTests.aRefusedRedialOverWiFiMakesTheNextDialAvoidWiFi` (the hub, a hostname, keeps the avoidance) |

## Harness determinism

Both harnesses end a virtual step only on quiet, never after a pause in real time (Task 11e,
library `fe4386c` to `7f53e86`, app `16d75fc` to `13a5bf6`). Before, a step ended after four idle
passes 300 µs apart in real time, and the 23 library `meshCore → lan` stored cells varied from run
to run, so a difference between two runs was evidence of nothing.

The rule (`Tests/ReTiCANodeTests/WorldQuiet.swift`; app `AppWorldQuiet.swift`, the same rule copied
because a test target cannot be imported): every job runs on the main serial executor; `quiet()`
yields until `WorldActivity.idleTurns` (16) turns in a row pass with no action reduced, no driver
call, no sleep begun or ended on the world clock and no stamp search running; stamp searches are
counted and waited for, taking no virtual time; the clock moves from one pending deadline to the
next with a quiet at each. The app also counts every database statement and access on each phone's
GRDB queue and waits on each database with a synchronous barrier. Evidence: library runs A and B
printed the same 4706 CELL lines (0 differ), the other radio tie order differed only in the 8 tie
cells; app runs 1 and 2 printed the same 1118 result lines.

The guards, because repeatability alone does not show the quiet is complete (the determinism test
passed even at `idleTurns = 1`):

- **The tripwire, guard (a).** `WorldActivity` keeps the longest chain of work that stayed unseen
  for some turns and then acted again (`longestUnseen`, on every library WALL line and every app
  `QUIET longestUnseen` line), and `shutDown` records an Issue at `idleTurns / 2`, 8.
  `aChainUnseenForHalfTheQuietIsReported` (both tiers) shows it fires; the app's
  `aChainEndingInADatabaseWriteIsMeasured` shows it fires for a chain that ends in a write.
  Measured maximum: 4 over the library matrix, 5 over the full app run (s33-run1, 1257 shutdowns).
- **The long-run check, guard (b).** `aLongerQuietChangesNothing` runs one ordering-sensitive cell
  at 16 and at 128 turns, requires identical records, and requires the 128-turn run's
  `longestUnseen` below half the BASE count (ruling S34). A single 20-yield chain started mid-run
  reads 4 at 16 turns and 20 at 128, and fails it (library review probe).
- **`keep()`.** `MainSerial.keep()` runs on every turn of `quiet()`; a turn that finds the serial
  executor off restarts the idle count and records an Issue (`aStoreReleasedMidQuietIsCaught`).
- **The watchdogs.** A single `quiet()` that runs past a wall-clock limit records an Issue and goes
  on waiting, so the order of work is the same with or without it: 120 s in the library, 600 s in
  the app (one app cell takes 184 to 285 s of wall time). The app also has `OuterWatchdog` on
  `AppWorld.quiet()` and `settle()` and `BarrierWatchdog` on the synchronous database barriers.

Their stated limits:

- **A chain longer than one window.** Guard (a) measures a chain only within the window in which it
  acts: a 20-turn chain reads 4 and an 80-turn chain reads 0 (library review probe, R-1). Guard (b)
  covers a jump past the window on its one cell, up to 127 turns; neither sees a chain of 128 turns
  or more, or a long chain on a path that cell does not take.
- **The app's global database gate (N-1).** The app's chain measure pauses while any database access
  or marker is in flight on ANY phone, so a 10-turn main-queue chain reads 0 while an unrelated
  write holds another phone's GRDB queue for 50 ms (app review probe). The share of quiet turns
  that began with the gate closed is now printed as `gateClosed N of M` on each `QUIET
  longestUnseen` line (app `fec7394`, print only): 1.79% in `AppWorldDeterminismTests` (4,433 of
  247,873 turns, worst world 22.3%) and 1.17% in `AppTransitionsWakesMidSend` (21,445 of 1,835,784,
  worst world 6.0%). Over the final full app run (app final fix wave, 45 suites, 9 at a time,
  1,343 worlds): 1.68% (699,092 of 41,570,808 quiet turns), worst world 24.7% (350 of 1,416, in
  `AppWorldMediaTests`), worst suite `AppAnnounceRate` 10.69%.
- **The uncounted observation re-fetch.** A GRDB observation's re-fetch is no counted access; a
  marker posted behind each turn's statements stands for it, and a chain that the marker's latency
  or an uncounted re-fetch overlaps is under-measured.
- **Repeatable only for a world alone on the main queue (lib final review F-4).** Every job of every
  world, and every stamp search in the process, runs on ONE main serial queue, so worlds running side
  by side take turns on it: each one's wall time grows with its neighbours, and how two worlds' jobs
  interleave is covered by none of the guards above. Every suite that builds a `MessagingWorld`
  carries `.worldExclusive` (`Tests/ReTiCANodeTests/WorldExclusive.swift`, ruling S38): a
  process-wide gate held around each test case, so no two world cases run at once in one process
  (`WorldExclusiveTests` checks it). Tests without worlds still run beside one, and a `TestStore` made
  while the serial executor was off and released during a world's quiet still turns it off (the
  `keep()` Issue above). The transition matrix does not carry the gate: `run.sh` runs it one process
  per suite, `WORKERS` cases at once (6), the configuration its CELL lines were measured repeatable in;
  `WORKERS=1` runs it one world at a time. **The gate command** for the library is a plain
  `swift test --package-path <package> --scratch-path <scratch> --skip "InterfaceTransitions"`,
  then the matrix with `Scripts/transition-matrix/run.sh`. Swift Testing applies a suite's
  `.timeLimit` outside a trait's scope, so it would count the wait at the gate (a first run with the
  gate failed about 25 world tests at their 300 s limits while queueing); the world suites' limits
  are therefore the trait's own (`.worldExclusive(minutes:)`), counted from when a case holds the
  gate. Measured on the final code, twice: 38.0 and 37.1 min of wall time (ReTiCANodeTests 34.0 and
  33.1 min, 1371 and 1372 tests), green apart from load-only tests that pass alone:
  `RehydrationScaleTests` ×3 (gap 27) both times, `LXMFFallbackPhotoTests.photoFallbackReachesThePropagationNode`
  both times and `.photoFallbackSurvivesReapplyingTheSameNodeDuringItsStampSearch` once (60 s
  limits on a stamp search that shares the cores with the rest of the run), and once
  `AutoInterfaceDriverLiveTests.aHeldDeliveryKeepsOnePendingTaskPerSocketAndCoalescesUpToTheLimit`
  (live sockets). No world test failed in either run.
- Also not covered (both headers): work that is not a Swift job on the main serial executor or a
  GRDB access; no timer fires during a stamp search; no ordering race between tasks can happen
  under one serial FIFO order; two stamp searches the library world does not count
  (LinkPlane.swift:464, PNNode.swift:300).

## Gaps that remain

Each is open; none is hidden by a scenario reshaped to pass. Source: the stale-route plan's ledger
(`.superpowers/sdd/2026-11-26-stale-route-fix-and-comprehensive-scenarios/progress.md`), its task
reports and review verdicts, and the matrix headers.

Coverage and models:

1. **Radio frames are measured, not bounded.** Alice's frames on the cell's radios are printed on
   every CELL line and compared run to run (`Scripts/transition-matrix/compare-runs.py`), but no
   frame allowance tried failed under a mutation without reference's re-sent parts explaining it;
   duplicate uploads are bounded exactly by `uploads` and link churn by `links` (Task 11b fix
   round 1). Airtime that grows without an extra upload or link is caught only by the time bound.
2. **App radio and BLE have no medium model (NOMEDIUM).** AppWorld has no BLE, Meshtastic, MeshCore
   or RNode driver; they are off by default in the app (ruling S2). An app-only wiring defect on
   those media would be missed; the library tier covers the media themselves.
3. **Multi-hop.** Every cell has at most one relay between the phones, and no radio sits behind a
   relay (relays and nodes are TCP-only in MessagingWorld), so a later radio hop, and IS-27, cannot
   be shown.
4. **IS-27 multi-hop candidate.** The rtt floor uses the first hop's bitrate; a later radio hop is
   not floored (task-11b-report.md, fix round 1 gaps). Read, never run.
5. **Re-homing keeps the bitrate.** A `LinkSession` that re-homes to the interface a packet arrived
   on keeps its `interfaceBitrate`: radio to TCP keeps the radio's floor (lenient), TCP to a radio
   gets none (stricter). No cell re-homes across those kinds.
6. **S22 depends on the hub's configuration.** The two `bobChangesNetwork asleepRegistered tiny` app
   cells are judged as stored because the hub's end of Bob's dead socket lingers 24 or 29 s (read
   from RNS and rns-push source) and the push hub runs its store watcher (`propagation_store`)
   beside a node on the hub. That setting was read from rns-push's source and not checked on the
   deployment; without it the person's outcome differs.
7. **Reference LXMF has no automatic propagation fallback** (LXMRouter.py:30). The matrices'
   "stored" outcomes rest on ReTiCA's hand-off at the third attempt, so they say nothing about a
   reference sender; in the `bobChangesNetwork` asleep cells a reference client would reach Bob by
   push at about 30 s instead (app matrix header). No cell has a reference sender.
8. **Bob's redial timing is not controlled.** The relaunch rows pin the app's redial at reference
   literals (1.6 s, 5 s, `upAfterLaunch`), and `orphanKilledReusedConn` pins Bob first (ruling S31)
   while `orphanKilledCarolFirst` pins Carol first; the phases between them are not exercised.
   Since app final review F-2 AppWorld models the app's Wi-Fi-avoiding redial after a REFUSED dial
   (the hub, a hostname: a Mac's next Wi-Fi dial 10 s after the refusal, an iPhone's over cellular;
   a LAN listener is redialled on Wi-Fi every 5 s since IS-33's fix, `cec186e`), not after a
   timed-out one (the product avoids Wi-Fi then too; unmodelled, because whether cellular
   reaches the hub during a silence is a premise the world does not state).
9. **The per-sync default size side.** The 10,240 KB accepted side is n/a in both tiers (17 min
   and 1,386 s for one cell); a defect seen only above about 2 segments or 2,300 parts in one
   transfer would be missed (app review of `8ea884f`).
10. **64 MB was not exercised on an iPhone's memory.** Read from the code, a 64 MB message is held
    about 3-4 times over at each side's peak, roughly 200-260 MB (the sender's data, packed message
    and segments; the receiver's held segments and their concatenation, then LXMF's copies; a `/get`
    response is decoded, re-encoded and decoded again; app PendingAttachment.swift:57-71, app final
    review F-4); unmeasured, and the cells ran on a Mac.
11. **Rows left out by scope, not because they cannot run:** in the library size header (marked GAP)
    the PN per-transfer limit against the container (applied only between peered nodes; one node,
    no peering) and the stamped segment and pull-cap rows; in the library transition matrix a
    pushed recipient after the push hub's own uplink failed (PUSH1, 168 cells).
12. App hub model: no standby interfaces, no 10 s re-pinning, one listener per world, a TCP death
    counted from the cut rather than from the first write (Task 7 deferred minor), `changeNetwork`
    as the slow death only.

Harness determinism:

13. **No timer fires during a stamp search** (both worlds). On a device a search takes seconds and
    timers run meanwhile; only the held-generator unit tests (`LXMFStampQueueTests` and others) cover
    it.
14. **No ordering race between tasks** under one serial FIFO order: for example the TCA
    `cancelInFlight` registration race cannot happen in a world.
15. **PNNode.swift:300** (`LXStamper.generatePeeringKey`) is not counted by the world; no world uses
    PNNode.
16. **LinkPlane.swift:464** (`NetworkStamp.generateKey`, a link stamp search) is not counted; no world
    sets a link cost.
17. **The library 120 s watchdog fired once under load (O-1).** In a reviewer's mutated run at load
    average about 100, one `quiet()` ran 120 s with one search running; a clean rerun did not fire.
    Cause not found; it records an Issue only.
18. **The app N-1 database gate** (above): the chain measure reads lower than the truth while another
    phone's database is busy; the share is printed, not bounded (1.68% over the final full run).

Product and library items, parked:

19. **`rehydrateLastFullAnnounces` keyed by a renumbered `tcpserver:N` id.** The governor's memory
    (LXMFNode.swift:529, :1556) is keyed by `InterfaceID` and carries a `tcpserver:N` entry across a
    relaunch, where the id now names another connection. No effect in the app: ReTiCAMsgr consents to
    quiet announces only on TCP client slots (app AnnounceGovernorSettings.swift:103-108). Latent for
    a library host that allows quiet announces on a listener.
20. Re-adopted announce copies are not relayed by a transport node (Task 1, M2; reference
    Transport.py:2603).
21. The app's GRDB `removing` table holds one path per destination, so two overlapping removals of
    different paths inside one held write can let the first one's late save through (Task 4 minor).
22. TCPListener: a residual preemption window between the `Task.isCancelled` guard and `listen()`
    (listener task minor).
23. Any RESOURCE part on a link refreshes every incoming transfer, with no map-hash match (ruling S19;
    reference-equal, Resource.py:850-875): a stalled transfer can be held open by stray parts until
    the link closes.
24. The commit message of `ca59aaf` says "eight tries in about a second"; `ChannelConstants.maxTries`
    is 5 (corrected in task-11b-report.md, not in the commit).

Tests that fail under load and pass alone (each seen in full-module runs; none traced to a product
change):

25. `TransportTests.nonImprovingFreshAnnounceIsStillRebroadcast` (the announce test): takes 11 to 13 s
    with a 1 s TestStore receive and fails under CPU load at every commit tried (review of
    `80bdc3f..e44d119`).
26. `PathRequestStampTests.aStampedPathRequestIs64BytesAndValidates`: a 30 s receive timed out under
    the matrix's load (Task 11b fix round 1, Task 11e library round 2).
27. `RehydrationScaleTests.restoringLearnedPeersIsLinearInTheTableSize`: its 2 s wall-clock bound
    fails when its 4 tests run together (3.2 to 7.7 s), on the baseline too.
28. `LXMFNodeTransferEndToEndTests.transferEndToEndThreeMegabytesConfirmWithMonotonicProgress`: over
    its time limit under load (CPU time 256 s against 244 s on base); its limit was raised to 20 min
    (`8c20f5c`).

Added by the final fix wave (IS-31, IS-32):

29. **Several split Resources at once on one link.** Each split holds at most the `d` it claims
    (a plain one's `d` is also held to the link's limit; a request's or response's is not, gap 35),
    and the number of splits held at once on a link is not bounded: a peer can start many, each held
    up to its `d` once real segments have arrived. Reference writes them to files and bounds none of
    it (Resource.py:202, :725-727).
30. **Closed by ruling S40:** the `/get` sets no response size limit, as reference's client sets
    none (LXMRouter.py:591, :1808-1813, :1850-1856), so a node that ignores the client's stated
    limit is collected from (the `SplitResponseScenarioTests` cell over bob's 1000 KB).
31. **A request sent as a Resource is timed from its send**, where reference times it from the
    request Resource's conclusion (Link.py:1454-1463). Pre-existing; a split request (over 1 MiB) on
    a slow link could time out mid-upload. LXMF's requests are id lists, far below that.
32. **More load-only failures in a plain `swift test`** (each passes alone): the two
    `LXMFFallbackPhotoTests` (60 s limits on a stamp search) and, once,
    `AutoInterfaceDriverLiveTests.aHeldDeliveryKeepsOnePendingTaskPerSocketAndCoalescesUpToTheLimit`.
33. **A hung world case.** A case that runs past its limit is cancelled, but a world's `quiet()`
    does not check for cancellation, so a case hung there (a stamp search that never ends) keeps
    running. Since S41 the gate does not wait for it: `margin` (60 s) past its limit an Issue names
    the holding test and the gate is released, so the waiting cases run and are reported
    (`WorldExclusiveTests.aCaseHungInsideTheGateIsReportedByNameAndTheNextCaseRuns`; with the
    release removed it times out). The hung case itself stays running, so the process does not end
    until it does: the report comes, the exit does not. Suites without a limit (AnnounceRateScenarioTests,
    InterfaceSwitchingHarnessTests, MessagingWorldMediaTests, WorldDeterminismTests) get no such
    bound. Separately, in a mutation run with the gate taken out, world cases twice stopped making
    progress (0% CPU, every task suspended) after recording their expected failures; not
    investigated.
34. **Split responses were never run against a live lxmd.** The reference behaviour is read, and
    `ResourceAdvertisement.unpack` was run (rns-latest): it accepts an unsplit `t` up to 3,145,725
    and refuses 3,145,726, and accepts a split advertisement with `d` = 1, `l` = 2^32.
35. **A split request, or a split response from a hostile node, can hold as much memory as it
    claims** (lib re-review N-1; accepted by ruling S41 as parity with reference). The link's
    incoming limit applies only to plain Resources (LinkSession.swift, the advertisement branch), and
    `splitIsSound` checks only that `l` agrees with `d`, which the sender chooses. The reviewer's
    probe held 8,388,600 B (8 segments of a request claiming `d` = 1000 × 1,048,575) behind a
    1000 B link limit, with nothing refused; the claimed `d` caps what is held, about 1 GB there.
    Reference has the same exposure: it accepts a request Resource unless
    `Destination.max_request_size` is set (Link.py:1123-1130), which defaults to None
    (Destination.py:168) and LXMF never sets, and a response unless `max_response_size` is set
    (Link.py:1135), which LXMF's client never sets. The reference-faithful mitigation would be an
    opt-in knob: a per-destination request limit and a requester's response limit (the latter exists,
    `maxResponseSize`), off by default.

Not run anywhere: the fixes against a real device or a real hub. IS-30 in particular was reproduced
in AppWorld only.

## Owner decisions

- **IS-13, the faster propagated cut.** (a) Keep it: a node copy of packed 192 to 303 B goes as one
  link packet where reference sends a Resource; faster and interop-safe. (b) Match reference: cut at
  319 (LXMessage.py:434), by changing the comparison at LXMFRouter.swift:1702 and :1896; the
  192 and 304 cells then both assert a Resource, and the band 192 to 303 B costs a link plus a
  Resource advertisement and part instead of one link packet.
- **M4, confirmed and stored at 20 s** (Task 2). The fallback hands off at the third attempt, which
  for a recipient who just left the LAN is also the rediscovery, so the person can see "Stored for
  pickup" and "Delivered" for one message (both outcomes, `LXMFNode.swift` contract). (a) Keep it.
  (b) Make the hand-off wait for the rediscovery's answer (up to the path wait), so a reachable
  recipient shows only "Delivered", at the cost of a later hand-off when he is not.
- **IS-26, the half-open link after flapping on LongFast.** (a) Accept as reference-equal (what the
  cells assert now: delivered at 488 s). (b) Depart from reference: detect the half-open link sooner,
  for example a shorter stale time on paced radios, at the cost of keepalive frames (a 60 s stale
  time meant one 8 s fragment every 5 s before Task 11b).
- **"Rejected by recipient" as the text for a size refusal** (app MessageInfo.swift:262). A reference
  recipient refuses over 1 MB with an RCL that carries no reason. (a) Keep the text. (b) Say why when
  the refusal came at the first advertisement of a message over 1,000,000 B, for example "The
  recipient's app accepts at most 1 MB". (c) Also warn in the composer for a contact not known to be
  a ReTiCAMsgr phone; the app cannot tell today.

## Running the live tier

```
Scripts/run-live-tests.sh /Users/ell/opt/anaconda3/envs/rns-latest/bin/python
```

It points every `RETICA_LIVE_*_PYTHON` variable and `RETICA_REFERENCE_PYTHON` at that Python (the
`rns-latest` conda env: RNS 1.6, LXMF 1.3) and runs `swift test --no-parallel --filter Live`. Suites
that need hardware or a second host (`RETICA_LIVE_HOST`, `RETICA_LIVE_PROBE`, `RETICA_LIVE_AUTO_*`)
stay skipped. One suite alone:

```
RETICA_LIVE_MSG_PYTHON=/Users/ell/opt/anaconda3/envs/rns-latest/bin/python \
  swift test --no-parallel --filter LiveMessagingLadderTests
```

`LiveMessagingLadderTests` runs `Scripts/msgprobe/network.py`: a reference transport hub, a reference
propagation node and a reference echo peer, three processes. When a live case fails, read the
reference side first: the failure message names the workdir under `/tmp/ReTiCA`, where
`peer/received.log` is what the peer's router delivered and `peer/echo.log` says whether each echo
was delivered.

`QuietAnnounceLiveTests` (`RETICA_LIVE_QUIET_PYTHON`) runs `Scripts/msgprobe/quiet_announce.py serve`,
which imports rns-push from `RNS_PUSH_PATH` (default `/Users/ell/development/python/rns-push`) and the
h2 wheels in its `dist/`, so nothing is installed into the env. Its workdir and stderr are under
`/tmp/ReTiCA/live-quiet-*`.

## The rule

A fix for a message that did not arrive, or did not send, adds a `MessagingWorld` scenario that fails
without the fix, in addition to its unit test.
