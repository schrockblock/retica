# Scenario Findings Fixes Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Fix the delivery defects the messaging scenario matrix found, so every `withKnownIssue` in the scenario suites is removed and the scenario passes as written.

**Architecture:** Production changes in `Sources/ReTiCANode` and `Sources/ReTiCATransport`, each driven by the scenario that already fails (marked `withKnownIssue`) plus a focused unit test at the reducer. Reference RNS 1.6 / LXMF 1.3 is the authority where the code and reference disagree; where reference has the same weakness, the fix is a bounded, documented divergence.

**Tech Stack:** Swift, TCA, Swift Testing; reference Python in conda env `rns-latest` for the live tier (`Scripts/run-live-tests.sh <python>`).

**Spec:** `docs/messaging-scenarios.md` (section "Known issues these scenarios record") and `docs/superpowers/plans/2026-11-17-messaging-scenario-matrix.md`. The findings, named as below, are the requirements.

## Global Constraints

- Worktree `/Users/ell/development/ios/pods/ReTiCA-worktrees/scenario-matrix`, branch `test/scenario-matrix`. Never touch the main checkout.
- TDD: the failing scenario exists already. Add the reducer-level test first, see it fail, implement, see both pass, then REMOVE the scenario's `withKnownIssue` wrapper (the assertion inside stays exactly as it is). A known-issue wrapper that still records an issue after the fix means the fix is incomplete.
- Three-step verification for every new or changed test: pass → mutate the new production code so it should fail → revert → pass. Record the runs.
- Every public enum case added: grep every consumer first, including the app at `/Users/ell/development/ios/apps/ReTiCAMsgr` (read-only here; list what will need a matching change in the report) and `QwenRemoticulum` if present under `/Users/ell/development/ios`.
- Narrowing conversions of wire values trap: never `Int(wireUInt64)` unguarded.
- TCA: `.cancel(id:)` cancels when constructed; build cancels inside the returned effect, never in a `let` at the top of a reduce.
- No new unbounded retry, timer or queue. Every loop added states its bound in a comment and has a test for the bound.
- Before each commit: the touched module's suites (`swift test --filter <Suite>` per affected suite), then all scenario suites: MessageSizeLadderTests, ProductionTopologyTests, SendAfterFailureTests, KeyAgeAndUptimeTests, HubFaultTests, PushedDeliveryTests, MessagingIntegrationTests, AnnounceAndPathIntegrationTests, RestartIntegrationTests. The last task runs the whole package (`swift test`) and the live tier.
- One shell command per invocation; no pipes, `&&`, `;`, inline scripts. Commit with a message file and `git commit -F`; trailers at column 0.
- `docs/messaging-scenarios.md`: when a known issue is fixed, delete its row from the known-issues table in the same commit.

## Review Focus

1. A fix that confirms a message the peer never received (F-A must confirm only on a validated proof of that exact packet). → Task 1 test "a proof for another packet confirms nothing".
2. A retry extension that never ends (F-B/F-D). → Task 3 test for the terminal failure and its time bound.
3. Announce traffic that trips a hub's announce rate limit (F-F). → Task 4: the probe sends no announce when the hub answers; test counts announces.
4. The last-heard fix (F-C) re-breaking today's `7a00261` fix. → Task 2 keeps `SendAfterFailureTests` tests 1, 7, 8 green and re-runs mutation (a).
5. App compile break from a changed delegate. → every task lists app call sites; Task 5 builds the app's core package against the branch.

---

### Task 1: F-A — a message sent as one link packet is confirmed

**Finding:** a direct message that fits one link packet (packed 400…431) is delivered but its sender is told `.failed` (or, with fallback, `.acceptedByPropagationNode` and the node stores a needless copy). `LXMFNode.swift` ~1571 sends it with `.sendOverLink` (no receipt); only `.sendPropagatedPacket` uses `.sendWithReceiptOverLink`, and `.packetDelivered` (~1584) hard-codes `leg: .propagated`. Confirmed live: the reference peer receives and proves these packets (LXMRouter.py:2263; `Link.py` proves on `prove_all`/app callback). Reference marks a direct message delivered on the link packet's receipt (LXMessage `__mark_delivered` via `receipt.set_delivery_callback`).

**Files:** `Sources/ReTiCANode/LXMFNode.swift`, `Sources/ReTiCANode/LXMFRouter.swift` (only if the router needs a new input); tests in `Tests/ReTiCANodeTests/LXMFNodeDirectTests.swift` (or a new `LXMFNodeDirectReceiptTests.swift`); scenario wrappers in `MessageSizeLadderTests.swift`, `ProductionTopologyTests.swift` (test 3), `SendAfterFailureTests.swift` (test 4), `LiveMessagingLadderTests.swift`.

- [ ] Step 1: reducer tests (new file): (a) a direct non-Resource send asks the link plane for a receipt; (b) the receipt's delivery reports `.deliveryConfirmed` once and stops the retry timer; (c) a receipt for a different token confirms nothing; (d) the link closing before the receipt leaves the message to the normal retry path (no confirm, no double outcome); (e) the propagated-packet receipt path still maps to the propagated leg.
- [ ] Step 2: run, expect (a)–(d) to fail.
- [ ] Step 3: implement: the direct single-packet send uses the receipted link send; the receipt maps back to the right leg by token (keep one table of outstanding link-packet receipts keyed by token → leg + message hash; bounded by the router's outbound set, cleared on outcome and on link close).
- [ ] Step 4: run reducer tests and the four scenario files; remove every F-A `withKnownIssue` wrapper (search the message text "sent as one link packet"); all pass.
- [ ] Step 5: mutation: make the receipt handler ignore direct-leg tokens → ladder sizes 400/407/408/431 fail on all topologies and reducer test (b) fails. Revert, pass.
- [ ] Step 6: live: `Scripts/run-live-tests.sh <python>`; the ladder passes with no known issue.
- [ ] Step 7: commit `fix(lxmf): a message sent as one link packet is confirmed by its receipt`.

### Task 2: F-C — a failed send does not make a contact look freshly heard

**Finding:** `Transport.swift` ~1525 (`7a00261`) reports a hub's replayed cached announce (a path response for a route we hold) as `.pathLearned` + `.announceReceived`; `LXMFNode.swift` ~1355 stamps `learnedPeers[h].learnedAt = date.now` on it. `fb96b76` had removed exactly this symptom.

**Files:** `Sources/ReTiCATransport/Transport.swift`, `Sources/ReTiCANode/TransportEndpoint.swift` (delegate mirror), `Sources/ReTiCANode/LXMFNode.swift`; tests in `Tests/ReTiCATransportTests/TransportTests.swift`, `Tests/ReTiCANodeTests/LXMFNodeParkedPathTests.swift`; scenario `SendAfterFailureTests.swift` test 5.

- [ ] Step 1: tests: (a) Transport: a path-response replay for a held route emits a delegate that says the route was CONFIRMED, distinguishable from a fresh announce (decide the shape by reading the consumers: either a new case `.pathConfirmed(destinationHash:hops:)` in place of `.pathLearned` for this branch, or a flag on the existing cases — choose the one that changes fewer consumers and cannot be mistaken for a fresh announce by a host; list app call sites); (b) LXMFNode: that delegate releases the parked router exactly as today (the `7a00261` node test keeps passing) and leaves `learnedPeers[h].learnedAt`, display name and stamp cost untouched; (c) a genuinely fresh announce still updates `learnedAt`.
- [ ] Step 2: run, expect (b) to fail on `learnedAt`.
- [ ] Step 3: implement.
- [ ] Step 4: remove the F-C wrapper in `SendAfterFailureTests` test 5; run the suite; tests 1, 7, 8 still pass.
- [ ] Step 5: mutations: (i) make the node treat the confirmation like a fresh announce → test 5 and (b) fail; (ii) mutation (a) of the matrix plan (drop the Transport block) → tests 1, 7, 8 fail. Revert, pass.
- [ ] Step 6: commit `fix(lxmf): a hub's replayed path answer confirms a route without refreshing last-heard`.

### Task 3: F-B / F-D — a short propagation-node outage does not fail a stored send for good

**Findings:** with the node unreachable ≥15 s while its link is being opened (`ProductionTopologyTests.aLinkToTheNodeThatDiesWhileOpening…`) or 40–60 s mid-upload (`…DiesMidUpload…`), the propagated copy ends `.failed` and is never stored though the node returns. Suspected: the shared budget of 5 attempts (10 s retry wait, 7 s path wait; `LXMFRouter.swift` ~125-150, ~772-799 `giveUp`, ~845-849, ~1416) is spent in under a minute. The diagnoses were inferred, and made before the harness's path-request tag fix.

- [ ] Step 1 (diagnose, no code): instrument (temporary prints) and record the exact action sequence for both scenarios from send to `.failed`: which timer, which counter, which `giveUp` caller. Then read reference LXMF 1.3 `LXMRouter.process_outbound` for `PROPAGATED` (and `fail_message`, `MAX_DELIVERY_ATTEMPTS`, `DELIVERY_RETRY_WAIT`, `PATH_REQUEST_WAIT`) in the `rns-latest` env's site-packages and state how long reference keeps trying a propagated message whose node is unreachable, and what it does when the outbound propagation link is established late. Write both in the task report before changing anything.
- [ ] Step 2 (decide): if ReTiCA gives up EARLIER or differently than reference, match reference. If reference gives up on the same schedule, apply this bounded divergence for the PROPAGATED leg only: after the attempt budget is spent, the copy is not failed; it is held and retried with exponential backoff (20, 40, 80, 160, 300 s; then every 300 s) until `propagatedRetryCeiling = 30 min` after the send, then failed. A held copy is released at once when the node's path is learned/confirmed or an interface connects. The direct leg is unchanged. Document the divergence where the constant lives and in README's divergence list if one exists.
- [ ] Step 3: reducer tests in `Tests/ReTiCANodeTests/LXMFRouterFallbackTests.swift` (or a new file): held-not-failed after the budget; each backoff step; release on path learned; release on interface connect; terminal `.failed` at the ceiling and nothing after it; a cancel while held reports `.cancelled` once; the host's existing "hold on background expiry" behaviour (`LXMFRouterHoldTests`) unchanged.
- [ ] Step 4: implement; remove both wrappers in `ProductionTopologyTests`; run.
- [ ] Step 5: mutations: (i) fail at the old budget → both scenarios fail; (ii) remove the ceiling → the ceiling test fails. Revert, pass.
- [ ] Step 6: commit `fix(lxmf): a stored send outlives a short propagation-node outage`.

### Task 4: F-F — an announce the hub missed is noticed and re-sent

**Finding:** a hub that is deaf when a client's connect-time announce goes out (reference `rnsd` for up to a minute after accepting the socket) never learns the client; nothing re-sends the announce, so the client is unreachable through that hub until the host's next announce (`HubFaultTests.aPhoneWhoseLaunchAnnounceTheHubMissedCanStillBeMessaged`, `…AndIsDeafForItsFirstMinuteMessagesFlowAgain`). Re-announcing blindly is wrong: hubs rate-limit announces.

**Design (ruling):** verify, then repair. `LXMFNode`, 75 s after an interface connects and the delivery announce has gone out on it, sends ONE path request for its own delivery destination on that interface. A hub that learned the announce answers with a path response (its cached copy of our announce). If that answer arrives on that interface within 10 s: done, nothing sent. If not: re-announce the delivery destination on that interface once, and probe once more 75 s later; at most 2 repair announces per connection. Everything is cancelled when the interface disconnects. No effect on interfaces whose profile says they have no transport peer to ask (check the interface profile/mode seam for what distinguishes a hub uplink from a LAN/BLE peer link; if nothing does, apply to TCP client interfaces only and say so).

- [ ] Step 1 (verify the premise, no code): in reference RNS 1.6 `Transport.path_request` (in the `rns-latest` env), confirm a transport node answers a path request for a destination whose next hop is the requesting client itself on a non-roaming TCP interface, and find what ReTiCA's `Transport` does today with an inbound announce/path response for one of its OWN local destinations (it must not learn a path to itself or relay it). Record both with file:line. If reference would NOT answer, stop and report BLOCKED with the evidence.
- [ ] Step 2: tests. Transport: a path response for a local destination arriving on interface X emits a delegate (`.ownAnnounceEchoed(destinationHash:interfaceID:)` or the name the codebase suggests) and changes no table. LXMFNode: probe is sent 75 s after connect; an echo within 10 s sends nothing more; no echo → exactly one announce on that interface and one more probe; still no echo → one more announce, then silence; disconnect cancels the timers; an interface that connected before delivery was registered is probed from registration.
- [ ] Step 3: implement.
- [ ] Step 4: remove both F-F wrappers in `HubFaultTests`; run. Check `HubFaultTests` strict silent-host variant: it uses a host that does not announce on reconnect — decide from its comment whether the library's repair now legitimately changes its expected result (the library no longer relies only on its host); if so update that test's assertions and name to say what is now true, and say so in the report.
- [ ] Step 5: live: add `aClientWhoseAnnounceTheHubMissedIsReachableAfterTheProbe` to `LiveMessagingLadderTests` only if `network.py` can make the reference hub miss one announce cheaply (e.g. the supervisor restarts the hub process; the reference hub is then genuinely deaf while it loads); otherwise record why not.
- [ ] Step 6: mutations: (i) never probe → both scenarios fail; (ii) always re-announce without probing → the "echo within 10 s sends nothing more" test fails. Revert, pass.
- [ ] Step 7: commit `fix(lxmf): a connect-time announce the hub missed is detected and re-sent`.

### Task 5: F-E as a documented limit, document sweep, whole-package and live runs

- [ ] Step 1: `KeyAgeAndUptimeTests.afterAWeekOfSilenceASendFindsTheContactAgain`: this is a limit of the library's own relay (no recursive path requests by default, no path-response relay), not something production hits (peers re-announce; sibling test passes). Replace the known-issue wrappers with assertions of what happens (`.failed`, inbox empty), rename to `afterAWeekOfTotalSilenceThroughOurOwnRelayASendFails`, and state the limit in its comment. Check whether Task 4's probe changes this scenario (bob is connected the whole week; the probe only runs after a connect) and say so.
- [ ] Step 2: `git grep -n withKnownIssue -- Tests` must return nothing in the scenario suites; `docs/messaging-scenarios.md` known-issues table is empty or lists only documented limits, each naming its test; matrix cells updated.
- [ ] Step 3: README: add or update the description of (a) direct single-packet confirmation, (b) the stored-send retry ceiling, (c) the announce probe, where README describes delivery behaviour.
- [ ] Step 4: run `swift test` (whole package) and `Scripts/run-live-tests.sh <python>`; record totals. Any failure is fixed here if it is caused by Tasks 1–4, otherwise reported.
- [ ] Step 5: build the app's core package against this branch to list compile breaks: from `/Users/ell/development/ios/apps/ReTiCAMsgr/ReTiCAMsgrCore`, find how it references ReTiCA (relative path to the main checkout); do NOT edit the app; report the call sites that will need changes once this lands on main.
- [ ] Step 6: commit `test(lxmf): scenario suites carry no known issues; docs`.
