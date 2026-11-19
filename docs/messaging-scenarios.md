# Messaging scenarios

What the integration scenarios cover, which past fix each one reproduces, and how to run the live
tier against the reference implementation.

The simulated scenarios run real `LXMFNode`, `LXMFServiceNode` and relaying `TransportEndpoint`
stores on the `MessagingWorld` harness (`Tests/ReTiCANodeTests/MessagingWorld.swift`), in virtual
time, as part of the ordinary `swift test`. The live tier runs one real `LXMFNode` over a loopback
socket against reference RNS 1.6 / LXMF 1.3 processes, in real time, and is off unless its Python is
named.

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

`AppAnnounceRateScenarioTests` runs two app stores on AppWorld's hub, plus an observer client that runs nothing: `AppWorld.floodedAnnounces(of:)` counts the distinct full announces the hub passed on to it. AppWorld also models rns-push's binding (bind-path-responses 4338d7e). A registered phone is bound to its registration connection. A new connection is bound by a hops-1 announce of the kind the hub binds on: full always; quiet only with `pushHubBindsQuietAnnounces` (the hub after Task 2). From the next 10 s tick, an unbound connection's traffic for the phone is pushed and not carried over the live socket. The `/register` link is not run: `Phone.registerForPush` hands the app the hub's response.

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

`AppDialScenarioTests` (app `a19676b`) on AppWorld, Bob registered for push with the hub as deployed. The 2026-11-18 hub log shows a locked phone reconnecting once a minute after one push. These tests do not reproduce it; they guard against the app arming a repeating dial by itself (they fail when the app redials every minute while locked or after a wake). They never drop the wake's socket, so the library's reconnect after such a drop is not exercised here (see the Qphone field report, Task 6 section).

| Scenario | Test |
|---|---|
| A locked phone gets one push (a message packet; or the "propagated" bare wake with the message on the node): the wake dials once (`reason=pushWake`), takes the message in, and the phone, still locked, dials nothing more in the next hour | `AppDialScenarioTests.aPushWakeToALockedPhoneDialsOnceAndThenStaysQuiet` (2 cases) |
| A phone locked on Wi-Fi for an hour with nothing sent to it dials nothing; one push then gives one dial in the hour after | `AppDialScenarioTests.aLockedPhoneOnWiFiDoesNotDialEveryMinute` |
| A push wakes a locked phone, which redials and takes the message in; when the wake's hold ends (`.pushWakeEnded`) the app closes the connection again, and the next message is pushed, not written into the socket | `AppDialScenarioTests.aPushWakeEndingWhileLockedClosesTheHubConnectionSoTheNextMessageIsPushed` |
| The person opens the app during the wake's hold: its end leaves the connection open | `AppDialScenarioTests.aPushWakeEndingAfterThePersonOpenedTheAppKeepsTheConnection` |

## Known issues and documented limits

The scenario suites carry no `withKnownIssue`: every defect they found is fixed (above). What is
left are documented limits, each asserted as it behaves by the test named, so a change in that
behaviour fails the test.

| Documented limit | Test |
|---|---|
| A send to a contact after a week in which nobody announced fails when the only hub is ReTiCA's own relay: its route has expired too, and it forwards a path request for an unknown destination only with `recursivePathRequests` (off by default), and does not send the answer of such a search back to the requester. A default reference hub shares the limit: RNS 1.6 searches for an unknown destination only when the asking interface has `recursive_prs` or is in a path-discovering mode (access point, gateway, roaming, internal, or boundary; Transport.py:3778-3783, modes Interface.py:55-56); otherwise, with no local clients, it ignores the request ("Ignoring path request … no path known", Transport.py:3962-3963). A network avoids the limit only because its destinations keep announcing (ReTiCAMsgr does every ten hours): `KeyAgeAndUptimeTests.afterAWeekInWhichPeersReannounceEveryTenHoursASendStillArrives`. Since the steady announce probe (rows 7-8 above) a CONNECTED ReTiCA client no longer reaches the limit with no host announcing: its probe finds the relay's expired path within 30 minutes and repairs it, which the relay floods. The limit remains for a destination that is not a connected, probing ReTiCA client; no scenario shows that case now | `KeyAgeAndUptimeTests.afterAWeekWithoutHostAnnouncesThroughOurOwnRelayTheLibrarysRepairLetsASendArrive` (was `afterAWeekOfTotalSilenceThroughOurOwnRelayASendFails`, which asserted `.failed`; now one repair per client after the week, `.confirmed`) |
| A message stored for pickup survives a silent outage (the hub drops everything the phone writes while its socket and its link to the node stay up) only as long as the node's establishment budget lasts: the reopened link's requests and path requests are lost too, and the sixth step gives up. Measured 2026-11-18, outage counted from the send: a short message (one link packet) survives 85 s and fails at 90 s; a long one (2000 bytes packed, a Resource) survives 90 s and fails at 95 s. Both fail with attempts left, by the budget | `HubFaultTests.aStoredMessageFailsByTheNodesEstablishmentBudgetWhenTheHubSwallowsEverythingForLonger`, short at 90 s and long at 100 s (asserts `.failed`, fewer than `maxAttempts` charged, stored once from before) |

### Open items, no scenario yet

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
- The direct leg does nothing on its link packet's receipt timeout, where reference tears the link down (LXMRouter.py:3190-3207). A short direct message without fallback, to a recipient who is online but unreachable, is charged only by its retry timer and fails in about 40-50 s.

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
