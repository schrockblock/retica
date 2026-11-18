# Smart Announce Rate Limiting Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A phone that reconnects often (foreground/background during a conversation, push wakes, network changes) floods the network with at most one announce per interval, while its hub always knows which socket it is on.

**Architecture:** Two kinds of announce. A FULL announce is flooded by every hub and is what peers learn from. A QUIET announce is the same signed announce sent with context `PATH_RESPONSE`: the hub it is sent to updates its path to the new socket but does not rebroadcast it and does not charge its rate table. A governor in `LXMFNode` decides per interface which kind an unprompted announce is. Tests come first: they count flooded announces and prove reachability after every reconnect, in the library harness (`MessagingWorld`) and the app harness (`AppWorld`). The app also stops dialling twice at launch and records why every dial happened.

**Tech Stack:** Swift, The Composable Architecture, swift-testing; ReTiCA (library), ReTiCAMsgr (app), rns-push (Python hub plug-in), reference RNS 1.6 in the `rns-latest` conda env.

**Spec:** none. The requirement and the evidence are in `docs/field-reports/2026-11-18-qphone-silent-after-1.5.0.md` ("Announce noise seen in the same log") and in this plan's "Evidence" section. Rulings made without a spec are provisional; record them in the ledger.

## Evidence (read on 2026-11-18)

- Every app launch dials its hub twice about a second apart; each connection is bound by the hub, so each carried an announce (hub log, e.g. Qphone 07:36:11 and 07:36:12; same on earlier builds). Dial sites: `AppFeature.swift` `.onLaunch` → `.endpoint(.start)` (~1154), `.foregrounded` → `redialDownNodes` (~1323, 4346), `.pushWake` (~1331), and the library's own 5 s reconnect.
- One locked phone on home Wi-Fi made about 50 connections in 50 minutes, each with an announce, each closed 2-10 s later. Cause unknown.
- The app announces on EVERY `interfaceConnected` (`AppFeature.swift` ~1630-1632: `registerDelivery` on the first interface, `announceDeliveryOnInterface` afterwards), on a ten-hour ticker (~1101, 3022), on the Announce tap (~3019), on a display-name change (~3013) and when a radio goes down (~1697-1711, limited to once per ten minutes). The library adds at most 2 repair announces per connection (`LXMFNode.AnnounceProbe`).
- The reconnect announce is load-bearing: without it a hub's path still points at the dead socket (app harness mutation "no announce on reconnect" broke delivery after a hub restart), and rns-push binds a phone to a socket only on an announce heard there with hops 1, or on a registration (`rns_push/service.py:171-185`, `:124-143`).
- Reference RNS 1.6 `Transport.py` (read on the hub): an announce with context `PATH_RESPONSE` is not put in the announce table for retransmission (`:2603`), is not charged to the per-interface rate table (`:2584`), still updates the path table (`:2725-2727`), and reaches an announce handler only if the handler sets `receive_path_responses = True` (`:2777-2779`). The rns-push handler does not set it (`service.py:68`).
- The Gaefu hub sets no `announce_rate_target`, and ingress holding applies only to destinations not in the path table, so the hub itself is not throttling its phones. Other hubs do rate-limit rebroadcasts (memory `field-failures-2026-10-19`).

## Global Constraints

- ReTiCA work happens in a worktree under `/Users/ell/development/ios/pods/ReTiCA-worktrees/announce-governor`; app work in an app worktree; both land on `main` locally, no PR, no push.
- One command per Bash invocation: no `|`, `&&`, `||`, `;`, `$(...)`, no inline scripts. Scripts go under `/tmp/<repo basename>/`.
- Build output goes in a disposable folder (`/tmp/ReTiCA/dd-announce-governor`, `/tmp/ReTiCAMsgr/dd-announce-governor`) and is deleted when the lane lands; report space freed.
- Every new or changed test is verified three ways: passes; fails under a production mutation made in one batch; passes again after the revert.
- Harness stepping: ≤ 5 s through the first 240 s after any connect or announce.
- `docs/messaging-scenarios.md` gets a row for every new scenario.
- Nothing on the hub is changed or restarted without the user. The rns-push change (Task 2) is committed locally in `/Users/ell/development/python/rns-push` and NOT deployed.
- Commit trailers at column zero: `Co-Authored-By:` (the agent's own model name) and `Claude-Session:` with the EXECUTING session's URL (the controller gives it in each dispatch).
- `fullAnnounceMinInterval` = 30 minutes per interface (confirmed by the user 2026-11-18); ten-hour ticker unchanged.

## Review Focus

1. A phone reconnects inside the interval after its hub RESTARTED and lost it: the quiet announce re-teaches that hub, but no other node hears it. Expected: peers still reach the phone (their path request is answered by the hub from the quiet announce it cached), and the probe's repair is a FULL announce.
2. A quiet announce reaches a hub whose push plug-in ignores path-response announces for binding (rns-push before Task 2, or a third-party plug-in). The probe does NOT catch this: its echo proves only that the hub's Transport path table holds a path (`LXMFNode.swift:755-756`), and a quiet announce updates that table (Transport.py `:2725-2727`), so the echo arrives and no repair is sent. What keeps the phone reachable is rns-push's `restore_paths_through` (`rns_push/interface.py:572-598`): it works from the path table, not the handler, so when the unbound socket closes the path goes back to the phone's bound (dormant) interface and pushes continue. Expected: direct delivery while the socket is live, pushes after it closes, never silently unreachable. Task 0 must prove this against real rns-push.
3. The user changes their display name, or taps Announce, inside the interval. Expected: an immediate FULL announce on every connected interface.
4. A quiet announce must not rotate the ratchet: peers keep encrypting to the ratchet of the last FULL announce they heard. Expected: a message sent by a peer that only ever heard the full announce opens after any number of quiet announces, including through the notification extension's ring.
5. A second hub (a node the phone never announced to) or a radio comes up inside the interval. Expected: the first announce on an interface that has never carried one is FULL.

---

### Task 0: Verify the premise against reference, live

**Files:**
- Create: `Scripts/msgprobe/quiet_announce.py`
- Create: `Tests/ReTiCALiveTests/QuietAnnounceLiveTests.swift` (in the existing live tier; follow `LiveMessagingLadderTests`)
- Modify: `Scripts/run-live-tests.sh`

**Interfaces:**
- Produces: a written verdict in the ledger for each of the five claims below. Claims 1, 2, 4 and 5 gate Tasks 1, 4 and 5; claim 3 gates only Task 2. If 1 or 2 is false, there is no quiet announce and the plan reduces to Tasks 3, 5 (without the governor) and 6. If 5 is false, rule between "Task 2 is required before the app ships quiet announces" and "re-register on reconnect".

- [ ] **Step 1:** Write `quiet_announce.py` driving genuine RNS 1.6 (`rns-latest`, run with `python`): a transport hub with a TCP server, with the local rns-push (`/Users/ell/development/python/rns-push`, installed into the env or on `PYTHONPATH`, its `PushTCPServerInterface` as the server and an APNs stub that records pushes instead of sending); a client C that registers for push, connects, announces fully, disconnects, reconnects and sends the same destination's announce with `path_response=True` (`Destination.announce(path_response=True)`), then disconnects again; and an observer O on a second hub interface with an announce handler. Print JSON lines: what O received (count, context), the hub's path-table interface for C after each step, rns-push's binding for C after each step, whether a packet from O to C arrives while C is connected after the quiet announce, and whether a packet from O to C after the final disconnect is pushed.
- [ ] **Step 2:** Run it. Expected, all five: (1) O receives the full announce once and the quiet one never; (2) the hub's path for C points at the NEW spawned interface after the quiet announce; (3) a handler with `receive_path_responses = True` on the hub is called for the quiet announce, one without is not; (4) O's packet to C after the reconnect arrives over the live socket; (5) with UNMODIFIED rns-push, after the final disconnect `restore_paths_through` points C's path back at its bound interface and O's packet is pushed. Also list anything in rns-push besides path restore that reads the binding (grep `bindings` and `bound_hash`), and say whether each is affected when a quiet announce leaves the binding on the dormant interface.
- [ ] **Step 3:** Record whether a reconnecting client with tunnel synthesis is re-pointed by `handle_tunnel` WITHOUT any announce (Transport.py ~3099-3155). If yes, note it: the quiet announce is then belt and braces on stock hubs and essential only for rns-push binding.
- [ ] **Step 4:** Write `QuietAnnounceLiveTests`: ReTiCA as client C against the same reference hub (after Task 1 exists this test drives ReTiCA's quiet announce; in this task write it against a hand-built announce packet with context `PATH_RESPONSE` and assert claims 1, 2 and 4). Commit.

### Task 1: Library — quiet announces on the wire, and a relay that does not rebroadcast them

**Files:**
- Modify: `Sources/ReTiCATransport/Transport.swift` (the `.announce` / `.announceOn` actions and the inbound announce branch)
- Modify: `Sources/ReTiCANode/TransportEndpoint.swift` if the endpoint actions forward a new parameter
- Test: `Tests/ReTiCATransportTests/QuietAnnounceTests.swift`

**Interfaces:**
- Produces: `Transport.Action.announceOn(interface: InterfaceID, destinationHash: Data, appData: Data?, quiet: Bool)` (existing call sites pass `quiet: false`); `Transport.AnnounceKind { case full, quiet }` if a type reads better than a Bool. A quiet announce is the normal signed announce packet with `context == .pathResponse` and must NOT rotate the destination's ratchet.

- [ ] **Step 1:** Failing tests: (a) `.announceOn(…, quiet: true)` transmits a packet whose context is path response and whose ratchet equals the last full announce's; (b) a relaying Transport that receives an announce with context path response updates its path table to the receiving interface and transmits NOTHING for it (no rebroadcast, on any interface), while a full announce is rebroadcast as today; (c) the delegate that tells hosts about heard announces: decide and pin whether a quiet announce is reported (reference reports it only to handlers that opted in; ReTiCA's `learned` table must still store the identity and app data, because the hub answers path requests from it).
- [ ] **Step 2:** Run; watch each fail for its own reason.
- [ ] **Step 3:** Implement. Check first what ReTiCA's relay does TODAY with an inbound path-response announce (grep `pathResponse` in `Transport.swift`); if it already declines to rebroadcast, test (b) passes before the change — then mutate to prove it bites.
- [ ] **Step 4:** Run the transport and node targets; mutation check; commit.

### Task 2: Hub — rns-push binds on a quiet announce, and says so (local commit only)

Task 0 verdict (2026-11-18, ledger ruling R9): this task RUNS. With unmodified rns-push, a registered phone that sends only a quiet announce gets its path moved to the new socket, but rns-push's 10 s `repin_paths` tick (`interface.py:562-570`, `service.py:254-260`) moves it back to the dormant bound interface, so packets are pushed through APNs while the socket is live. Re-registering on every reconnect is not a safe substitute: `REQUEST_LIMIT` 10 per `REQUEST_WINDOW` 1 h (`service.py:17-18`).

Added by R9: the `/register` response gains `"binds_path_responses": true` (old clients ignore unknown keys), so the phone knows this hub binds on a quiet announce; the app sends quiet announces to a hub it is push-registered with only after seeing it (Tasks 4-5). Test it in the existing register tests. Also probe Task 0's same-second hazard: a quiet announce whose emission second equals the standing path entry's install second (`9120f47`) — state what happens and, if it is dropped, whether binding still happens (the handler is called before or after the path-table decision?).

**Files:**
- Modify: `/Users/ell/development/python/rns-push/rns_push/service.py:68` (`receive_path_responses = True` on the handler class)
- Test: the existing test module for `received_announce` in `/Users/ell/development/python/rns-push/tests/`

Why the hub ignores quiet announces today (commit history read 2026-11-18): no decision was ever made. No commit, test or doc in rns-push mentions path responses; the handler was written against RNS's default (handlers do not get path responses unless they opt in) and pinned at arity 3 in `9a45e9c`. Three commits constrain the change:
- `4fa2ae6` "bind only directly connected phones": the handler binds only when the PATH TABLE entry has hops 1 through an owned interface. Opting in means the handler is also called for path responses RELAYED by other transport nodes (any hub answering a path request for the phone). The hops-1 rule must hold for those: test that a relayed path response for a registered phone never moves or creates a binding, including while the phone is dormant.
- `9120f47`: the standing path entry's random blob carries its install time, "so only a later announce replaces it". A quiet announce must carry a fresh emission time or the hub discards it (Task 1 must assert the timestamp advances).
- `7b9e84f` and `825f58a`: an announce on a short-lived unbound connection moves the path there, and the path is restored when that connection closes. Check that a quiet announce on such a connection goes through the same restore.
- `b841395`: announce handlers run on their own threads, so a proof can arrive before the bind. Unchanged by this task, but the bind after a quiet announce is no faster than after a full one.

- [ ] **Step 1:** Failing test: a registered destination's announce delivered to the handler as a path response, arriving with hops 1 on an owned interface, binds; one arriving with hops 2 does not; one for an unregistered destination does nothing; a relayed path response while the phone is dormant leaves the dormant binding in place. Note the handler signature: with `receive_path_responses` RNS may pass `is_path_response` — read Transport.py ~2785-2801 for the callback signature rule and match it.
- [ ] **Step 2:** Implement, run the rns-push test suite (find its command in the repo's README), commit locally. Do NOT deploy. Report to the user that deployment is theirs, and that until then Review Focus 2 is the live behaviour.

### Task 3: App — one dial per node per launch, and a reason for every dial

**Files:**
- Modify: `ReTiCAMsgrCore/Sources/ReTiCAMsgrCore/AppFeature.swift` (`redialDownNodes` ~4346, `.foregrounded` ~1293, `.pushWake` ~1330)
- Modify: `ReTiCAMsgrCore/Sources/ReTiCAMsgrCore/SendTrace.swift` or the diagnostics writer (find what the diagnostic file exports)
- Test: `ReTiCAMsgrCore/Tests/ReTiCAMsgrCoreTests/AppDialScenarioTests.swift`

**Interfaces:**
- Produces: `AppWorld.Hub.dials(from: Phone) -> [Dial]` where `Dial` has `at: Duration` and `accepted: Bool` (extend the harness; it already counts refused dials); a DIAL HISTORY in the diagnostics export: one line per dial with wall-clock time, node, reason (`launch`, `foreground`, `pushWake`, `reconnect`, `settings`), outcome (`online` with time to connect, `failed` with reason, or `superseded`), and the network type at the time (`wifi`, `cellular`, `wired`, `other`, `none`, from the app's path monitor). The history is persisted (bounded: the last 200 dials) so it survives a relaunch, and is exported in its own section. Why (field report 2026-11-18, "The diagnostic file"): a snapshot taken after recovery could not tell a stuck dial from a network with no route to the hub, because iOS had relaunched the app; this history would have decided it.

- [ ] **Step 1:** Failing scenarios: `aColdLaunchDialsEachNodeOnce` (launch, then `.foregrounded` within the same second and again 1 s later: exactly one accepted dial); `aForegroundWhileConnectingDoesNotDialAgain`; `aForegroundAfterADialStuckConnectingRedials` (the slot has been `.connecting` longer than `stuckDialTimeout`, 20 s: a foreground dials again); `aForegroundAfterADropDialsOnce`; `aPushWakeWhileConnectedDoesNotDial`; `twentyForegroundBackgroundCyclesMakeTwentyDialsNotForty`.
- [ ] **Step 2:** Run; record which fail on unmodified sources (the hub log says the first should).
- [ ] **Step 3:** Implement: `redialDownNodes` dials a node whose TCP slot is `.disconnected`, or `.connecting` for longer than `stuckDialTimeout` (20 s); never one that is `.online` or `.connecting` more recently than that. The foreground redial is today the user's only way out of a stuck `.connecting` slot (field report H1), so it must not be removed outright. Read `TCPClientInterface.swift:157-182` first: a second `.connect` while `.connecting` replaces the dial in flight, and its effect is `cancelInFlight` (see memory `tca-cancel-in-flight-race`); do not change the library here, only stop issuing the second `.connect` while the first is young.
- [ ] **Step 4:** Add the dial history; assert it in two scenarios by reading the exported diagnostics text: the lines of a launch, a foreground and a reconnect with their reasons, outcomes and network type; and that the history written before a simulated relaunch is still exported after it.
- [ ] **Step 5:** Mutation check (restore the unconditional redial → the launch scenario fails); run the app scenario suites; commit.

### Task 4: Library — the announce governor

**Files:**
- Modify: `Sources/ReTiCANode/LXMFNode.swift` (`.announceDelivery` ~1036, `.announceDeliveryOnInterface` ~1044, `registerDelivery` ~984, the probe's repair ~2000-2013)
- Test: `Tests/ReTiCANodeTests/LXMFNodeAnnounceGovernorTests.swift`, `Tests/ReTiCANodeTests/AnnounceRateScenarioTests.swift`
- Modify: `Tests/ReTiCANodeTests/MessagingWorld.swift` (announce counting), `docs/messaging-scenarios.md`

**Interfaces:**
- Consumes: Task 1's `quiet` parameter.
- Produces: `LXMFNode.fullAnnounceMinInterval: Duration` (30 minutes); state `lastFullAnnounce: [InterfaceID: Date]` (restorable: the host can read it out and hand it back at start, keyed by something stable for the hub such as host:port, so a relaunch does not re-flood; whether Atli's 50-an-hour reconnects were one process or many relaunches is unknown — Task 6 — and an in-memory-only governor would not help the latter) and `lastFullAnnounceContent: Data?` (a digest of display name, stamp cost and ratchet public key); `LXMFNode.Action.announceDeliveryOnInterface(InterfaceID)` keeps its signature and becomes governed; `LXMFNode.Action.announceDelivery` (the explicit one: tap, name change, ticker) stays FULL always; `MessagingWorld.floodedAnnounces(of: Node) -> Int` (announces for that node's delivery destination received by an observer client on another hub interface) and `MessagingWorld.hubPathInterface(for: Node)`.

Rule the governor implements for an unprompted per-interface announce:
0. FULL if the host has not allowed quiet announces on this interface (`LXMFNode.Action.setQuietAnnouncesAllowed(InterfaceID, Bool)`, default NOT allowed; ruling R9: a push hub that has not advertised `binds_path_responses` would push a quiet-announcing phone's packets through APNs while its socket is live).
1. FULL if this interface has never carried a full announce in this process, or the last one there is older than `fullAnnounceMinInterval`, or the content digest changed since it.
2. Otherwise QUIET.
3. A probe repair is always FULL (it means the hub does not know us) and counts as that interface's last full announce.
4. `InterfaceID`s are reused across TCP reconnects to the same node (routes are kept across a disconnect for that reason); a node the user re-points to another host gets a new slot and so a full announce. Verify both statements in the code before relying on them, and key the state by something stable for "this hub" if they do not hold.

- [ ] **Step 1:** Unit tests (non-exhaustive `TestStore`, assert outcomes): first announce on an interface is full; a reconnect 10 s later sends quiet; a reconnect after 31 minutes sends full; a display-name change makes the next per-interface announce full and `.announceDelivery` is full immediately; a probe repair is full and resets the clock; a second interface coming up inside the interval gets a full announce there and nothing on the first; quiet never rotates the ratchet (compare the ratchet in consecutive packets).
- [ ] **Step 2:** Scenario tests in `AnnounceRateScenarioTests` on `MessagingWorld` (production topology: two clients, a relay hub, a propagation node, plus an observer on a second relay): `twentyReconnectsInTenMinutesFloodOneAnnounce` (after EACH reconnect a short message from the peer is delivered over the live socket, and the hub's path interface is the new one); `aReconnectAfterAHubRestartIsRepairedByAFullAnnounce` (restart the relay inside the interval; the quiet announce re-teaches the hub; a peer on the second relay that asks for a path gets it; delivered); `aHubThatDropsQuietAnnouncesStillLearnsTheClientWithinTwoMinutes` (a harness fault: the hub's TRANSPORT drops path-response announces, so it holds no path and the probe gets no echo; the probe's full repair fixes it; assert the time — this models a non-reference hub, not rns-push, whose failure mode is Review Focus 2 and is proven in Task 0); `aPeerThatOnlyHeardTheFullAnnounceCanStillSendAfterQuietOnes` (ratchet); `aWeekOfUptimeStillAnnouncesEveryTenHours` stays green.
- [ ] **Step 3:** Run; all fail for the right reasons (the first: flooded count is 20).
- [ ] **Step 4:** Implement the governor.
- [ ] **Step 5:** Mutation check, one batch: governor always full → the count test fails; governor always quiet → the count of full announces on the drops-quiet scenario must be ≥ 1 and come from the probe's repair (if that scenario passes with no full announce at all, it is wrong: fix it); the hub-restart scenario passes on the quiet announce alone and is not part of this mutation; quiet rotates the ratchet → the ratchet test fails. Revert, pass.
- [ ] **Step 6:** Whole package once; update `docs/messaging-scenarios.md`; drive Task 0's live test through the real governor; commit.

### Task 5: App — adopt the governor; scenarios at app level

**Files:**
- Modify: `ReTiCAMsgrCore/Sources/ReTiCAMsgrCore/AppFeature.swift` (~1624-1632, comments at ~84-91)
- Modify: `ReTiCAMsgrCore/Tests/ReTiCAMsgrCoreTests/AppWorld.swift` (an observer that counts flooded announces; the hub model must not rebroadcast quiet announces — it is a ReTiCA relay, so Task 1 gives this)
- Test: `ReTiCAMsgrCore/Tests/ReTiCAMsgrCoreTests/AppAnnounceRateScenarioTests.swift`

- [ ] **Step 1:** Failing scenarios: `aConversationWithTwentyBackgroundingsFloodsOneAnnounce` (alice and bob exchange a message after every foreground; all delivered directly, none stored, no push needed while foregrounded; observer counts 1 flooded announce per phone); `aNameChangeAnnouncesAtOnce`; `theAnnounceTapAnnouncesAtOnce`; `aRegisteredPhoneIsReboundOnEveryForeground` (AppWorld's push model binds on what the real hub binds on after Task 2: a quiet announce with hops 1; add that to the model and say so in the header); `aPhoneBehindAHubWithoutTask2StillGetsItsMessages` (the model with binding on full announces only: messages arrive by push or after the probe's repair, never lost; assert the worst-case delay).
- [ ] **Step 2:** Run; record failures.
- [ ] **Step 3:** The app change should be small: it already calls `announceDeliveryOnInterface` on later interface-ups; make the first `registerDelivery` path governed the same way. Set `setQuietAnnouncesAllowed` per node (ruling R9): allowed on a node the phone is NOT push-registered with; on a node it IS registered with, allowed only if that node's last `/register` response carried `"binds_path_responses": true` (persist the flag with the registration). Scenarios: `aPushHubWithoutTheCapabilityGetsFullAnnounces` and `aPushHubWithTheCapabilityGetsQuietOnes` (AppWorld's push model must reproduce the repin: a registered phone's path returns to its bound interface within 10 s unless a hops-1 announce of the kind that hub binds on was heard on the live socket). Persist the governor's `lastFullAnnounce` (keyed by node host:port) with the app's other node state and hand it back at launch, so a relaunch inside the interval sends a quiet announce, not a full one; add `aRelaunchInsideTheIntervalDoesNotFlood` to Step 1. Update the comments that say every interface-up announces.
- [ ] **Step 4:** Mutation check; run all app scenario suites; commit.

### Task 6: The once-a-minute reconnect

**Files:**
- Test: `ReTiCAMsgrCore/Tests/ReTiCAMsgrCoreTests/AppDialScenarioTests.swift`

What is known (hub log + the user, 2026-11-18): the run began with a real push. `01:10:02 Pushed 1 packet(s) to <625fead2…>` (the user received messages then), a bind at 01:10:07, then a new connection about every 60 s until 02:00:04, each bound and reset 2-10 s later, with NO further push logged. A second run 06:50:40 (push) to 06:58:58 has the same shape. So a push starts it and something on the phone repeats it. rns-push commit `7b9e84f` describes a hub-side loop of this family (a wake's redial moved the path, sends fell back to the node, the "propagated arrival" push woke the app again) but that loop shows pushes each round and these runs show none. Candidates to test in the harness: a push wake leaves a 60 s timer or retry armed that redials while backgrounded (the path-request wait, a held retry, the sync from the node, the announce probe at +75 s on a socket that iOS already closed, the 5 s reconnect); the wake's background task ending without `.backgrounded` closing the socket and disarming timers.

- [ ] **Step 0:** `aPushWakeToALockedPhoneDialsOnceAndThenStaysQuiet`: a backgrounded phone receives one packet push (and, as a second case, one "propagated" push), the wake runs, the phone stays locked for an hour of virtual time: exactly one dial, zero after the wake ends. If this fails on unmodified sources it is the reproduction; diagnose it, record it wrapped, and stop for the user before fixing.
- [ ] **Step 1:** With Task 3's dial reasons, write `aLockedPhoneOnWiFiDoesNotDialEveryMinute`: a backgrounded phone for one hour of virtual time with nothing sent to it makes zero dials; with one push, one dial.
- [ ] **Step 2:** If it passes on unmodified sources (likely: the harness cannot produce what iOS did), do NOT invent a cause. Record in the ledger and the field report that the cause needs a diagnostic file from a phone that shows it (the dial-reason lines), and list the candidates to check there: push wakes with no push logged by the hub, background app refresh, a keepalive failure followed by the 5 s reconnect while iOS keeps the process briefly alive, a debugger or `devicectl` session holding the app awake after an install.
- [ ] **Step 3:** If it fails, diagnose, record as a known issue with one wrapped expectation, and stop for the user before fixing.

### Task 7: Whole-branch review and landing

- [ ] **Step 1:** Whole-branch review on the most capable model, with licence to write throwaway probes. Structural questions to put to it: who else consumes an announce and assumed every interface-up floods one (group dispatch, path learning by peers, the propagation node's peering, tunnels, the notification extension's ratchet ring)? What bounds the number of full announces per hour now, per interface and in total? Trace one reconnect through production wiring from `NWConnection.ready` to the hub's path table.
- [ ] **Step 2:** One fix dispatch for its findings, one scoped re-review.
- [ ] **Step 3:** Land ReTiCA, then the app, on `main` locally. Delete the build folders; report space freed. Update memory `announce-probe` with the governor's rule.
- [ ] **Step 4:** Report to the user: what is deployed nowhere yet (the rns-push change), the default interval, and what Task 6 could not determine.
