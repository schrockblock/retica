import Testing
import Foundation
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCAInterfaces
@testable import ReTiCATransport

// The interface transition matrix (library tier).
//
// The promise: a message alice sends to bob moves from a first interface that stopped working to a
// second one that still reaches him, arrives once, and alice is told. InterfaceSwitchingTests
// covers one pair (LAN ↔ hub) and is the reproduction; this file is the family (testing philosophy
// rule 4): every ordered pair of interface kinds, crossed with how the first one stops working, who
// the recipient is, and the message size.
//
// DIMENSIONS (the parameter lists below; the table is generated from them and checked by
// `theHeaderTableIsTheMatrix`):
//  - first × second: every ordered pair of distinct media in `TransitionMatrix.media`, which is
//    `Medium.everyKind` with Meshtastic on LongFast, the default preset. Plus `changeNetwork` as its
//    own rows (the route is on the Wi-Fi LAN or a LAN TCP listener; alice moves to cellular).
//  - transition along the first medium: `take` (it goes down cleanly at the sender), `silentRecently`
//    (bob went silent on it seconds ago), `silentLongAgo` (past the medium's own timeout,
//    `MessagingWorld.silentLifetime`), `moved` (bob moved from first to second), `comesBack` (bob is
//    back on the first 3 s after the send), `flapping` (bob off and on the first every 10 s for 60 s),
//    and the same two on the SENDER's side: `senderComesBack` (alice's interface taken before the
//    send, put back 3 s after it) and `senderFlapping` (taken and put back every 10 s for 60 s).
//  - recipient: `online` on the second; `asleepRegistered` (his app suspended, the push hub pushes
//    for him); `asleepUnregistered` (suspended, nothing pushes; he wakes and syncs later); `off`
//    (the phone is off; the message must be stored on the propagation node).
//  - size: `tiny` ("hi", one opportunistic packet), `linkPacket` (431 B packed, one link packet),
//    `resource` (2000 B packed of incompressible bytes, a Resource).
//
// PARAMETERS HELD FIXED, NOT CROSSED (each with its reason):
//  - Meshtastic preset: LongFast only. The preset changes only the fragment delay, so the timers
//    (retry wait, establishment timeout, airtime), which every bound here follows; covered by the
//    size radio rows (MessageSizeBoundaryRadioTests).
//  - `.tcpServer` roles: alice listens and bob dials her (`pair(onlyOn:)`'s roles). Alice's route is
//    then on a spawned `tcpserver:<conn>` interface. Alice dialing is a TCP client slot (not
//    spawned, `InterfaceProfile.spawned` false on `TCPEndpoint`), the same route-keeping class as
//    `.hub` and `.uplink`, which are crossed.
//  - Hosts: both announce on every interface that comes up (ReTiCAMsgr's `.interfaceConnected`,
//    `announcesOnReconnect`), and both redial a dropped socket (`reconnectingUplinks`).
//
// HOW EACH CELL IS BUILT (`TransitionScenario.run`): alice and bob on {first, second}, both online
// and introduced, a quiet minute, then bob announces on his FIRST-medium interfaces only
// (`.announceDeliveryFullOnInterface`), a newer emission alice adopts (`Transport.shouldReplace`),
// so the premise holds: alice's route to bob is on the first medium. (`.moved`: bob is taken off
// the second before that announce, and comes onto it as the transition.) On MeshCore that
// announce waits out the 600 s announce limiter (MeshCoreAnnounceLimiter.swift:86-90), as any
// re-announce must. For a recipient who is not online, a propagation node sits on the second
// medium (on `.tcpServer`, where a node cannot listen in this world, on `.uplink`, or `.hub` when
// the first is `.uplink`; alice and bob get that medium too), and both use it; alice sends with
// `fallbackToPropagation`. An online recipient has no node and alice sends without fallback, so a
// message that does not move is reported failed rather than rescued by the node.
//
// Asleep and off: bob is unplugged, his hub socket (if any) is closed as the app does in the
// background, and he is silenced on every other medium, so each of his connections dies by its own
// timeout. Asleep, he later comes back (pushed packets handed in if registered) and syncs. Off,
// he never does. Registered and pushed: his phone's notification service extension proves the
// pushed copy and the hub routes the proof back (`MessagingWorld.extensionProves`, whose model and
// limits are in its comment); the cell asserts that alice is told it was delivered by that proof,
// with no virtual time passing, not by a later retry.
//
// WHAT A STORED CELL TESTS (asleep or off): the hand-off to the node, not the move. Bob is
// unreachable on both media, so the transition along the first medium changes little: every copy
// fails the same way, and the cell's bound, outcome and "stored once" are about the third-attempt
// hand-off and the upload to the node.
//
// EVERY CELL ASSERTS: the premise (route on the first medium before the fault); the outcome the
// person sees; the inbox once; the medium it arrived by; a bound. The bound is composed from both
// media's timers (`TransitionTimers`): the retry wait and the link establishment timeout of the
// first medium's interface, which follow its bitrate (`LXMFDelivery.retryWait`,
// `LinkTiming.initiatorEstablishmentTimeout`; survey §Q1), reference LXMF's 4 s pass cadence and
// path wait (7 s, LXMRouter.py:38-40, or `path_request_wait()` where a radio is up:
// `referencePathWait`, :1978-1979), and the second medium's airtime for what has to cross it
// (Meshtastic one 200 B fragment per preset delay, MeshCore one 148 B fragment per 2.5 s, RNode
// bytes at its bitrate). Each `bound…` function's comment derives its sum.
//
// COST GUARD (every "arrives" cell): what the SENDER spends (the fix under test runs at alice):
// her path requests for bob and her full announces, from the fault to the confirmation, against the
// SAME cell with no fault over a window of the same length (cached per first, second, size; the
// no-fault run is sampled every 5 s and read at the next sample, so it is never the stricter side).
// Taken literally ("no more than with no fault") it cannot hold for path requests: with no fault
// the message goes on the held route with none, and every fault case needs at least one to find
// the second route (reference too, LXMRouter.py:2105-2108, :3113-3135). So the allowance on top of
// the no-fault count is reference's own rate for that cell: one request per destination per window
// (`request_path`, LXMRouter.py:1986-1999), ⌊took/window⌋ + 1, where the window is 60 s while an
// interface under 2000 bit/s is online and else max(7, medium_path_timeout)
// (`TransitionScenario.referenceDebounce`); a tiny (opportunistic) copy may also rediscover once,
// `path_request_wait()` after an earlier request (:3120-3135), so it is allowed 2 +
// ⌊(took − path wait)/window⌋ once took reaches the path wait (Task 11c,
// `TransitionScenario.referenceRequests`). Announces get one per interface that came up
// at alice during the case: the host announces on every `.interfaceConnected`, full unless it
// allowed quiet announces there (`LXMFNode.announcesQuietly`); bob's own announces are his host's
// reaction to his own moves, not a cost of alice's fix.
//
// BURST ROWS (fix round 2; `BurstCell`, `TransitionScenario.runBurst`): the guard above cannot see a
// debounce regression, because one message makes only 1-2 requests spaced by retry waits longer
// than 7 s (with no debounce, 0 of 438 online tiny cells broke). A burst sends several messages to
// bob at once, so several copies want his path in the same window: three tiny messages (`3tiny`),
// and a 431 B link copy with a tiny opportunistic copy (`431+tiny`), after `take` or
// `silentRecently` on every ordered pair. Each asserts every message's outcome, the inbox once each,
// the medium, a bound (`burstBound`), and two request guards WITHOUT the no-fault count: requests ≤
// ⌈took/window⌉ + 1, and consecutive requests at least one window apart (`spacing`: the count
// admits three requests in one second whenever took is over two windows; reference's rule is per
// window, LXMRouter.py:1986-1999 and :3129; a pair whose later request is a rediscovery is held to
// `path_request_wait()`, `referencePathWait`, since reference's rediscovery bypasses the debounce,
// :3133, gated by :2001-2005; fix round 3). The window is `referenceDebounce`: 60 s where a radio
// under 2000 bit/s is online, 8.6 s where the RNode is the slowest. Until Task 11c the library
// debounced at a flat 7 s and these clauses were IS-24 on slow media; it now uses reference's
// windows. With no debounce (mutation M5) 148 of the 219 passing burst cells fail.
//
// RUN TIME (restated in fix round 2, split in Task 11c by ruling S21): each suite must finish in
// under 45 minutes on this Mac. There are 27: three per first medium and three for changeNetwork,
// split by recipient (`…Online` with the burst rows, `…Asleep`, `…Off`; `TransitionMatrix.Part`).
// Scripts/transition-matrix/run.sh runs them as separate processes, at most 9 at a time, six cases
// at a time per process. Each can also run alone (`swift test --filter InterfaceTransitionsFromHubOff`),
// and the old per-medium filters still select all three of a medium's suites
// (`--filter InterfaceTransitionsFromHub`).
//
// N/A CELLS (legend below the table): PUSH, PUSH1, RT, AW, CN. Each reason can be checked in the code.
//
// WHAT THE HARNESS DOES NOT MODEL HERE (beyond the MessagingWorld header): the relay's end of an
// uplink is never told a client's socket died, so the relay keeps routing to a dead slot and keeps
// answering path requests for him from its cache, where a real hub's spawned connection would be
// culled (rows with `.uplink` first and a silent bob see this); a phone asleep is unplugged and
// silenced, not suspended by iOS (BLE background modes are not modelled); BLE throughput is
// unmodelled (fragments arrive at once), so BLE airtime is 0 in the bounds.
//
// Known issues found by this matrix are wrapped per clause (`TransitionKnownIssues`; none is open
// since Task 11c fixed IS-24); which (clause, cell) each wraps is generated from the runs into
// InterfaceTransitionKnownIssues.swift.
// IS-26 is ACCEPTED (reference does the same): its cells' bound holds reference's advertisement
// schedule into a half-open link (`halfOpenAdvertisement`, `is26Schedule`), asserted as `.accepted`.
//
// COST GUARD, LINKS, FRAMES AND UPLOADS (Task 11b fix round 1): beside path requests and announces,
// an online cell holds alice's link requests to bob to one per link the router asked for (+ 1), and
// the router's asks to one per establishment timeout or retry wait, the shorter (no-fault + 1); a
// node cell holds her link requests to one per ask (+ 2) and, for a Resource, the propagated copy to
// ONE upload. Mutation evidence (working tree only): the six LongFast node cells of Task 11b with
// the sender's rtt undone re-upload and fail `uploads`; two link requests per router ask fail
// `links` in online and node cells. Alice's frames on the cell's radio media are counted and printed
// on every CELL line (`frames`, compared run to run by Scripts/transition-matrix/compare-runs.py) but
// not bounded: no frame allowance tried failed under a mutation without the re-sent parts and
// retries reference also spends explaining it, or failing the outcome first.
// IS-21, IS-22 and IS-25 (one root: an rtt measured on an unqueued fragment fed to timers with no
// airtime or rate term) were fixed in Task 11b and their wrappers removed; with the fix undone their
// cells fail again (task-11b-report.md). IS-20 is ACCEPTED (reference does the same): its cells assert
// that behaviour plainly (`acceptedAsReference`). IS-23 was a harness artefact (pushed packets
// handed in while bob's hub slot was still connecting, so his proof was dropped), fixed in the
// harness by `extensionProves`.
//
// MUTATION EVIDENCE (working tree only, never committed; task-8-report.md has the tables). Round 1:
// undoing Task 1 (no cull of departed spawned interfaces) and Task 2 (no per-attempt path check)
// together broke 210 of the 2273 cells that passed, all but one tiny (Task 1 alone 39, Task 2 alone
// 209). Fix round 1 (3403 cells): the same undo with no path requests, no delivery retry and no node
// fallback, over the 1028 new sender-side cells and the 904 cells round 1's second batch had failed
// only in their premise, broke 1716 of 1932; adding "a known destination's culled route is never
// re-created" broke 75 of the 216 left. Fix round 2 closed the 141 that no mutation broke: "a direct
// link is requested once, never re-opened" (`T8_NO_RELINK`) broke 99 of the 216 (the link copies that
// recover when the first medium comes back); the harness mutation `T8_SILENT_HOST` (every host silent
// on reconnect, as `announcesOnReconnect: false`) with no announce probe broke 2 alone, and with the
// round-1 batch (Tasks 1-2 undone, no path request, no retry, no fallback) all 115 left (moved
// recipients, the hub and listener seconds reached by probe repair, sender-side link cells on a
// spawned first). Burst cells: no debounce (M5) broke 148 of the 219 that pass; that batch with
// `T8_NO_RELINK` broke the other 71. Passing cells broken by no mutation: 0. Push cells: all 41 fail without
// the extension's proof (harness mutation `T8_NO_EXTENSION_PROOF`). IS-20's 10 accepted cells all fail
// when a seen-blob path response is adopted over a live route.
//
// RADIO TIE ORDER (review N-1, fix round 2 of Task 11c): two frames alice writes at the same virtual
// instant on two radios may reach bob in either order, and the world breaks that tie by a fixed,
// named order (`RadioTieOrder`; `T8_RADIO_TIE_ORDER` picks it for a whole run, default
// `meshtasticMeshCoreRNode`). A cell whose result depends on it asserts what it does under each order
// (`TransitionTieCells`; `everyTieCellIsAssertedUnderEachRadioTieOrder` runs both in one process).
// Compare two matrix runs only under the same order.
//
// REPRODUCIBLE RUNS (Task 11e, review F-1): a step of the world ends only on quiet
// (WorldQuiet.swift), never after a pause in real time, so two runs under one tie order print the
// same CELL lines (`WorldDeterminismTests` checks it on the cell that used to vary). Before, the 23
// `meshCore→lan` stored cells varied from run to run, and a difference between two runs was
// evidence of nothing.
//
// Diagnosis hook: with `T8_ONLY` set (cells separated by ";", `testDescription` exactly), only those
// cells run and each prints what alice and bob sent and received (lines starting DEBUG).

// MATRIX-BEGIN
// first → second                    transition     | online: tiny 431 2000 | asleepRegistered: tiny 431 2000 | asleepUnregistered: tiny 431 2000 | off: tiny 431 2000
// hub → uplink                      take           | run      run      run      | run      run      run      | run      run      run      | run      run      run
// hub → uplink                      silentRecently | run      run      run      | run      run      run      | run      run      run      | run      run      run
// hub → uplink                      silentLongAgo  | run      run      run      | run      run      run      | run      run      run      | run      run      run
// hub → uplink                      moved          | run      run      run      | run      run      run      | run      run      run      | run      run      run
// hub → uplink                      comesBack      | run      run      run      | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// hub → uplink                      flapping       | run      run      run      | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// hub → uplink                      senderComesBack| run      run      run      | run      run      run      | run      run      run      | run      run      run
// hub → uplink                      senderFlapping | run      run      run      | run      run      run      | run      run      run      | run      run      run
// hub → lan                         take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → lan                         silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → lan                         silentLongAgo  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → lan                         moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → lan                         comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// hub → lan                         flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// hub → lan                         senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → lan                         senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → tcpServer                   take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → tcpServer                   silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → tcpServer                   silentLongAgo  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → tcpServer                   moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → tcpServer                   comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// hub → tcpServer                   flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// hub → tcpServer                   senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → tcpServer                   senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → ble                         take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → ble                         silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → ble                         silentLongAgo  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → ble                         moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → ble                         comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// hub → ble                         flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// hub → ble                         senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → ble                         senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → meshtastic(longFast)        take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → meshtastic(longFast)        silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → meshtastic(longFast)        silentLongAgo  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → meshtastic(longFast)        moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → meshtastic(longFast)        comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// hub → meshtastic(longFast)        flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// hub → meshtastic(longFast)        senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → meshtastic(longFast)        senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → rnode                       take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → rnode                       silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → rnode                       silentLongAgo  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → rnode                       moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → rnode                       comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// hub → rnode                       flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// hub → rnode                       senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → rnode                       senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → meshCore                    take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → meshCore                    silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → meshCore                    silentLongAgo  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → meshCore                    moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → meshCore                    comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// hub → meshCore                    flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// hub → meshCore                    senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// hub → meshCore                    senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// uplink → hub                      take           | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → hub                      silentRecently | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → hub                      silentLongAgo  | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → hub                      moved          | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → hub                      comesBack      | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// uplink → hub                      flapping       | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// uplink → hub                      senderComesBack| run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → hub                      senderFlapping | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → lan                      take           | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → lan                      silentRecently | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → lan                      silentLongAgo  | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → lan                      moved          | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → lan                      comesBack      | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// uplink → lan                      flapping       | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// uplink → lan                      senderComesBack| run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → lan                      senderFlapping | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → tcpServer                take           | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → tcpServer                silentRecently | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → tcpServer                silentLongAgo  | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → tcpServer                moved          | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → tcpServer                comesBack      | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// uplink → tcpServer                flapping       | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// uplink → tcpServer                senderComesBack| run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → tcpServer                senderFlapping | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → ble                      take           | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → ble                      silentRecently | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → ble                      silentLongAgo  | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → ble                      moved          | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → ble                      comesBack      | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// uplink → ble                      flapping       | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// uplink → ble                      senderComesBack| run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → ble                      senderFlapping | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → meshtastic(longFast)     take           | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → meshtastic(longFast)     silentRecently | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → meshtastic(longFast)     silentLongAgo  | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → meshtastic(longFast)     moved          | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → meshtastic(longFast)     comesBack      | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// uplink → meshtastic(longFast)     flapping       | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// uplink → meshtastic(longFast)     senderComesBack| run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → meshtastic(longFast)     senderFlapping | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → rnode                    take           | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → rnode                    silentRecently | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → rnode                    silentLongAgo  | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → rnode                    moved          | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → rnode                    comesBack      | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// uplink → rnode                    flapping       | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// uplink → rnode                    senderComesBack| run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → rnode                    senderFlapping | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → meshCore                 take           | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → meshCore                 silentRecently | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → meshCore                 silentLongAgo  | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → meshCore                 moved          | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → meshCore                 comesBack      | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// uplink → meshCore                 flapping       | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// uplink → meshCore                 senderComesBack| run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// uplink → meshCore                 senderFlapping | run      run      run      | n/a:PUSH1 n/a:PUSH1 n/a:PUSH1 | run      run      run      | run      run      run
// lan → hub                         take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → hub                         silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → hub                         silentLongAgo  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → hub                         moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → hub                         comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// lan → hub                         flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// lan → hub                         senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → hub                         senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → uplink                      take           | run      run      run      | run      run      run      | run      run      run      | run      run      run
// lan → uplink                      silentRecently | run      run      run      | run      run      run      | run      run      run      | run      run      run
// lan → uplink                      silentLongAgo  | run      run      run      | run      run      run      | run      run      run      | run      run      run
// lan → uplink                      moved          | run      run      run      | run      run      run      | run      run      run      | run      run      run
// lan → uplink                      comesBack      | run      run      run      | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// lan → uplink                      flapping       | run      run      run      | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// lan → uplink                      senderComesBack| run      run      run      | run      run      run      | run      run      run      | run      run      run
// lan → uplink                      senderFlapping | run      run      run      | run      run      run      | run      run      run      | run      run      run
// lan → tcpServer                   take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → tcpServer                   silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → tcpServer                   silentLongAgo  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → tcpServer                   moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → tcpServer                   comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// lan → tcpServer                   flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// lan → tcpServer                   senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → tcpServer                   senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → ble                         take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → ble                         silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → ble                         silentLongAgo  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → ble                         moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → ble                         comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// lan → ble                         flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// lan → ble                         senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → ble                         senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → meshtastic(longFast)        take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → meshtastic(longFast)        silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → meshtastic(longFast)        silentLongAgo  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → meshtastic(longFast)        moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → meshtastic(longFast)        comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// lan → meshtastic(longFast)        flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// lan → meshtastic(longFast)        senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → meshtastic(longFast)        senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → rnode                       take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → rnode                       silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → rnode                       silentLongAgo  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → rnode                       moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → rnode                       comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// lan → rnode                       flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// lan → rnode                       senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → rnode                       senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → meshCore                    take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → meshCore                    silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → meshCore                    silentLongAgo  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → meshCore                    moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → meshCore                    comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// lan → meshCore                    flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// lan → meshCore                    senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → meshCore                    senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → hub                   take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → hub                   silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → hub                   silentLongAgo  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → hub                   moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → hub                   comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// tcpServer → hub                   flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// tcpServer → hub                   senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → hub                   senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → uplink                take           | run      run      run      | run      run      run      | run      run      run      | run      run      run
// tcpServer → uplink                silentRecently | run      run      run      | run      run      run      | run      run      run      | run      run      run
// tcpServer → uplink                silentLongAgo  | run      run      run      | run      run      run      | run      run      run      | run      run      run
// tcpServer → uplink                moved          | run      run      run      | run      run      run      | run      run      run      | run      run      run
// tcpServer → uplink                comesBack      | run      run      run      | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// tcpServer → uplink                flapping       | run      run      run      | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// tcpServer → uplink                senderComesBack| run      run      run      | run      run      run      | run      run      run      | run      run      run
// tcpServer → uplink                senderFlapping | run      run      run      | run      run      run      | run      run      run      | run      run      run
// tcpServer → lan                   take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → lan                   silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → lan                   silentLongAgo  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → lan                   moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → lan                   comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// tcpServer → lan                   flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// tcpServer → lan                   senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → lan                   senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → ble                   take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → ble                   silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → ble                   silentLongAgo  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → ble                   moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → ble                   comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// tcpServer → ble                   flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// tcpServer → ble                   senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → ble                   senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → meshtastic(longFast)  take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → meshtastic(longFast)  silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → meshtastic(longFast)  silentLongAgo  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → meshtastic(longFast)  moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → meshtastic(longFast)  comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// tcpServer → meshtastic(longFast)  flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// tcpServer → meshtastic(longFast)  senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → meshtastic(longFast)  senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → rnode                 take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → rnode                 silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → rnode                 silentLongAgo  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → rnode                 moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → rnode                 comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// tcpServer → rnode                 flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// tcpServer → rnode                 senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → rnode                 senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → meshCore              take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → meshCore              silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → meshCore              silentLongAgo  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → meshCore              moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → meshCore              comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// tcpServer → meshCore              flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// tcpServer → meshCore              senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → meshCore              senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// ble → hub                         take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// ble → hub                         silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// ble → hub                         silentLongAgo  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// ble → hub                         moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// ble → hub                         comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// ble → hub                         flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// ble → hub                         senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// ble → hub                         senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// ble → uplink                      take           | run      run      run      | run      run      run      | run      run      run      | run      run      run
// ble → uplink                      silentRecently | run      run      run      | run      run      run      | run      run      run      | run      run      run
// ble → uplink                      silentLongAgo  | run      run      run      | run      run      run      | run      run      run      | run      run      run
// ble → uplink                      moved          | run      run      run      | run      run      run      | run      run      run      | run      run      run
// ble → uplink                      comesBack      | run      run      run      | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// ble → uplink                      flapping       | run      run      run      | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// ble → uplink                      senderComesBack| run      run      run      | run      run      run      | run      run      run      | run      run      run
// ble → uplink                      senderFlapping | run      run      run      | run      run      run      | run      run      run      | run      run      run
// ble → lan                         take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// ble → lan                         silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// ble → lan                         silentLongAgo  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// ble → lan                         moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// ble → lan                         comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// ble → lan                         flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// ble → lan                         senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// ble → lan                         senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// ble → tcpServer                   take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// ble → tcpServer                   silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// ble → tcpServer                   silentLongAgo  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// ble → tcpServer                   moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// ble → tcpServer                   comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// ble → tcpServer                   flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// ble → tcpServer                   senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// ble → tcpServer                   senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// ble → meshtastic(longFast)        take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// ble → meshtastic(longFast)        silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// ble → meshtastic(longFast)        silentLongAgo  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// ble → meshtastic(longFast)        moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// ble → meshtastic(longFast)        comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// ble → meshtastic(longFast)        flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// ble → meshtastic(longFast)        senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// ble → meshtastic(longFast)        senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// ble → rnode                       take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// ble → rnode                       silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// ble → rnode                       silentLongAgo  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// ble → rnode                       moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// ble → rnode                       comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// ble → rnode                       flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// ble → rnode                       senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// ble → rnode                       senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// ble → meshCore                    take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// ble → meshCore                    silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// ble → meshCore                    silentLongAgo  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// ble → meshCore                    moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// ble → meshCore                    comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// ble → meshCore                    flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// ble → meshCore                    senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// ble → meshCore                    senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshtastic(longFast) → hub        take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshtastic(longFast) → hub        silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshtastic(longFast) → hub        silentLongAgo  | n/a:RT   n/a:RT   n/a:RT   | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:RT   n/a:RT   n/a:RT   | n/a:RT   n/a:RT   n/a:RT
// meshtastic(longFast) → hub        moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshtastic(longFast) → hub        comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// meshtastic(longFast) → hub        flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// meshtastic(longFast) → hub        senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshtastic(longFast) → hub        senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshtastic(longFast) → uplink     take           | run      run      run      | run      run      run      | run      run      run      | run      run      run
// meshtastic(longFast) → uplink     silentRecently | run      run      run      | run      run      run      | run      run      run      | run      run      run
// meshtastic(longFast) → uplink     silentLongAgo  | n/a:RT   n/a:RT   n/a:RT   | n/a:RT   n/a:RT   n/a:RT   | n/a:RT   n/a:RT   n/a:RT   | n/a:RT   n/a:RT   n/a:RT
// meshtastic(longFast) → uplink     moved          | run      run      run      | run      run      run      | run      run      run      | run      run      run
// meshtastic(longFast) → uplink     comesBack      | run      run      run      | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// meshtastic(longFast) → uplink     flapping       | run      run      run      | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// meshtastic(longFast) → uplink     senderComesBack| run      run      run      | run      run      run      | run      run      run      | run      run      run
// meshtastic(longFast) → uplink     senderFlapping | run      run      run      | run      run      run      | run      run      run      | run      run      run
// meshtastic(longFast) → lan        take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshtastic(longFast) → lan        silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshtastic(longFast) → lan        silentLongAgo  | n/a:RT   n/a:RT   n/a:RT   | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:RT   n/a:RT   n/a:RT   | n/a:RT   n/a:RT   n/a:RT
// meshtastic(longFast) → lan        moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshtastic(longFast) → lan        comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// meshtastic(longFast) → lan        flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// meshtastic(longFast) → lan        senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshtastic(longFast) → lan        senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshtastic(longFast) → tcpServer  take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshtastic(longFast) → tcpServer  silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshtastic(longFast) → tcpServer  silentLongAgo  | n/a:RT   n/a:RT   n/a:RT   | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:RT   n/a:RT   n/a:RT   | n/a:RT   n/a:RT   n/a:RT
// meshtastic(longFast) → tcpServer  moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshtastic(longFast) → tcpServer  comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// meshtastic(longFast) → tcpServer  flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// meshtastic(longFast) → tcpServer  senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshtastic(longFast) → tcpServer  senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshtastic(longFast) → ble        take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshtastic(longFast) → ble        silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshtastic(longFast) → ble        silentLongAgo  | n/a:RT   n/a:RT   n/a:RT   | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:RT   n/a:RT   n/a:RT   | n/a:RT   n/a:RT   n/a:RT
// meshtastic(longFast) → ble        moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshtastic(longFast) → ble        comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// meshtastic(longFast) → ble        flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// meshtastic(longFast) → ble        senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshtastic(longFast) → ble        senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshtastic(longFast) → rnode      take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshtastic(longFast) → rnode      silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshtastic(longFast) → rnode      silentLongAgo  | n/a:RT   n/a:RT   n/a:RT   | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:RT   n/a:RT   n/a:RT   | n/a:RT   n/a:RT   n/a:RT
// meshtastic(longFast) → rnode      moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshtastic(longFast) → rnode      comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// meshtastic(longFast) → rnode      flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// meshtastic(longFast) → rnode      senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshtastic(longFast) → rnode      senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshtastic(longFast) → meshCore   take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshtastic(longFast) → meshCore   silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshtastic(longFast) → meshCore   silentLongAgo  | n/a:RT   n/a:RT   n/a:RT   | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:RT   n/a:RT   n/a:RT   | n/a:RT   n/a:RT   n/a:RT
// meshtastic(longFast) → meshCore   moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshtastic(longFast) → meshCore   comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// meshtastic(longFast) → meshCore   flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// meshtastic(longFast) → meshCore   senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshtastic(longFast) → meshCore   senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// rnode → hub                       take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// rnode → hub                       silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// rnode → hub                       silentLongAgo  | n/a:RT   n/a:RT   n/a:RT   | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:RT   n/a:RT   n/a:RT   | n/a:RT   n/a:RT   n/a:RT
// rnode → hub                       moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// rnode → hub                       comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// rnode → hub                       flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// rnode → hub                       senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// rnode → hub                       senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// rnode → uplink                    take           | run      run      run      | run      run      run      | run      run      run      | run      run      run
// rnode → uplink                    silentRecently | run      run      run      | run      run      run      | run      run      run      | run      run      run
// rnode → uplink                    silentLongAgo  | n/a:RT   n/a:RT   n/a:RT   | n/a:RT   n/a:RT   n/a:RT   | n/a:RT   n/a:RT   n/a:RT   | n/a:RT   n/a:RT   n/a:RT
// rnode → uplink                    moved          | run      run      run      | run      run      run      | run      run      run      | run      run      run
// rnode → uplink                    comesBack      | run      run      run      | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// rnode → uplink                    flapping       | run      run      run      | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// rnode → uplink                    senderComesBack| run      run      run      | run      run      run      | run      run      run      | run      run      run
// rnode → uplink                    senderFlapping | run      run      run      | run      run      run      | run      run      run      | run      run      run
// rnode → lan                       take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// rnode → lan                       silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// rnode → lan                       silentLongAgo  | n/a:RT   n/a:RT   n/a:RT   | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:RT   n/a:RT   n/a:RT   | n/a:RT   n/a:RT   n/a:RT
// rnode → lan                       moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// rnode → lan                       comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// rnode → lan                       flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// rnode → lan                       senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// rnode → lan                       senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// rnode → tcpServer                 take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// rnode → tcpServer                 silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// rnode → tcpServer                 silentLongAgo  | n/a:RT   n/a:RT   n/a:RT   | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:RT   n/a:RT   n/a:RT   | n/a:RT   n/a:RT   n/a:RT
// rnode → tcpServer                 moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// rnode → tcpServer                 comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// rnode → tcpServer                 flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// rnode → tcpServer                 senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// rnode → tcpServer                 senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// rnode → ble                       take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// rnode → ble                       silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// rnode → ble                       silentLongAgo  | n/a:RT   n/a:RT   n/a:RT   | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:RT   n/a:RT   n/a:RT   | n/a:RT   n/a:RT   n/a:RT
// rnode → ble                       moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// rnode → ble                       comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// rnode → ble                       flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// rnode → ble                       senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// rnode → ble                       senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// rnode → meshtastic(longFast)      take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// rnode → meshtastic(longFast)      silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// rnode → meshtastic(longFast)      silentLongAgo  | n/a:RT   n/a:RT   n/a:RT   | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:RT   n/a:RT   n/a:RT   | n/a:RT   n/a:RT   n/a:RT
// rnode → meshtastic(longFast)      moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// rnode → meshtastic(longFast)      comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// rnode → meshtastic(longFast)      flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// rnode → meshtastic(longFast)      senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// rnode → meshtastic(longFast)      senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// rnode → meshCore                  take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// rnode → meshCore                  silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// rnode → meshCore                  silentLongAgo  | n/a:RT   n/a:RT   n/a:RT   | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:RT   n/a:RT   n/a:RT   | n/a:RT   n/a:RT   n/a:RT
// rnode → meshCore                  moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// rnode → meshCore                  comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// rnode → meshCore                  flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// rnode → meshCore                  senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// rnode → meshCore                  senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshCore → hub                    take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshCore → hub                    silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshCore → hub                    silentLongAgo  | n/a:RT   n/a:RT   n/a:RT   | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:RT   n/a:RT   n/a:RT   | n/a:RT   n/a:RT   n/a:RT
// meshCore → hub                    moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshCore → hub                    comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// meshCore → hub                    flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// meshCore → hub                    senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshCore → hub                    senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshCore → uplink                 take           | run      run      run      | run      run      run      | run      run      run      | run      run      run
// meshCore → uplink                 silentRecently | run      run      run      | run      run      run      | run      run      run      | run      run      run
// meshCore → uplink                 silentLongAgo  | n/a:RT   n/a:RT   n/a:RT   | n/a:RT   n/a:RT   n/a:RT   | n/a:RT   n/a:RT   n/a:RT   | n/a:RT   n/a:RT   n/a:RT
// meshCore → uplink                 moved          | run      run      run      | run      run      run      | run      run      run      | run      run      run
// meshCore → uplink                 comesBack      | run      run      run      | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// meshCore → uplink                 flapping       | run      run      run      | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// meshCore → uplink                 senderComesBack| run      run      run      | run      run      run      | run      run      run      | run      run      run
// meshCore → uplink                 senderFlapping | run      run      run      | run      run      run      | run      run      run      | run      run      run
// meshCore → lan                    take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshCore → lan                    silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshCore → lan                    silentLongAgo  | n/a:RT   n/a:RT   n/a:RT   | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:RT   n/a:RT   n/a:RT   | n/a:RT   n/a:RT   n/a:RT
// meshCore → lan                    moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshCore → lan                    comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// meshCore → lan                    flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// meshCore → lan                    senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshCore → lan                    senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshCore → tcpServer              take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshCore → tcpServer              silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshCore → tcpServer              silentLongAgo  | n/a:RT   n/a:RT   n/a:RT   | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:RT   n/a:RT   n/a:RT   | n/a:RT   n/a:RT   n/a:RT
// meshCore → tcpServer              moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshCore → tcpServer              comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// meshCore → tcpServer              flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// meshCore → tcpServer              senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshCore → tcpServer              senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshCore → ble                    take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshCore → ble                    silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshCore → ble                    silentLongAgo  | n/a:RT   n/a:RT   n/a:RT   | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:RT   n/a:RT   n/a:RT   | n/a:RT   n/a:RT   n/a:RT
// meshCore → ble                    moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshCore → ble                    comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// meshCore → ble                    flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// meshCore → ble                    senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshCore → ble                    senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshCore → meshtastic(longFast)   take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshCore → meshtastic(longFast)   silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshCore → meshtastic(longFast)   silentLongAgo  | n/a:RT   n/a:RT   n/a:RT   | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:RT   n/a:RT   n/a:RT   | n/a:RT   n/a:RT   n/a:RT
// meshCore → meshtastic(longFast)   moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshCore → meshtastic(longFast)   comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// meshCore → meshtastic(longFast)   flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// meshCore → meshtastic(longFast)   senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshCore → meshtastic(longFast)   senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshCore → rnode                  take           | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshCore → rnode                  silentRecently | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshCore → rnode                  silentLongAgo  | n/a:RT   n/a:RT   n/a:RT   | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:RT   n/a:RT   n/a:RT   | n/a:RT   n/a:RT   n/a:RT
// meshCore → rnode                  moved          | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshCore → rnode                  comesBack      | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// meshCore → rnode                  flapping       | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | n/a:AW   n/a:AW   n/a:AW   | n/a:AW   n/a:AW   n/a:AW
// meshCore → rnode                  senderComesBack| run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshCore → rnode                  senderFlapping | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → hub                         changeNetwork  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → uplink                      changeNetwork  | run      run      run      | run      run      run      | run      run      run      | run      run      run
// lan → tcpServer                   changeNetwork  | n/a:CN   n/a:CN   n/a:CN   | n/a:CN   n/a:CN   n/a:CN   | n/a:CN   n/a:CN   n/a:CN   | n/a:CN   n/a:CN   n/a:CN
// lan → ble                         changeNetwork  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → meshtastic(longFast)        changeNetwork  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → rnode                       changeNetwork  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// lan → meshCore                    changeNetwork  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → hub                   changeNetwork  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → uplink                changeNetwork  | run      run      run      | run      run      run      | run      run      run      | run      run      run
// tcpServer → lan                   changeNetwork  | n/a:CN   n/a:CN   n/a:CN   | n/a:CN   n/a:CN   n/a:CN   | n/a:CN   n/a:CN   n/a:CN   | n/a:CN   n/a:CN   n/a:CN
// tcpServer → ble                   changeNetwork  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → meshtastic(longFast)  changeNetwork  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → rnode                 changeNetwork  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// tcpServer → meshCore              changeNetwork  | run      run      run      | n/a:PUSH n/a:PUSH n/a:PUSH | run      run      run      | run      run      run
// meshCore (pairing row)            none           | bob sends to alice right after pairing on MeshCore alone: run
//
// BURST rows (bob online; several messages to him at once; requests guard without the no-fault count):
// first → second                    transition     | 3tiny 431+tiny
// hub → uplink                      take           | run      run
// hub → uplink                      silentRecently | run      run
// hub → lan                         take           | run      run
// hub → lan                         silentRecently | run      run
// hub → tcpServer                   take           | run      run
// hub → tcpServer                   silentRecently | run      run
// hub → ble                         take           | run      run
// hub → ble                         silentRecently | run      run
// hub → meshtastic(longFast)        take           | run      run
// hub → meshtastic(longFast)        silentRecently | run      run
// hub → rnode                       take           | run      run
// hub → rnode                       silentRecently | run      run
// hub → meshCore                    take           | run      run
// hub → meshCore                    silentRecently | run      run
// uplink → hub                      take           | run      run
// uplink → hub                      silentRecently | run      run
// uplink → lan                      take           | run      run
// uplink → lan                      silentRecently | run      run
// uplink → tcpServer                take           | run      run
// uplink → tcpServer                silentRecently | run      run
// uplink → ble                      take           | run      run
// uplink → ble                      silentRecently | run      run
// uplink → meshtastic(longFast)     take           | run      run
// uplink → meshtastic(longFast)     silentRecently | run      run
// uplink → rnode                    take           | run      run
// uplink → rnode                    silentRecently | run      run
// uplink → meshCore                 take           | run      run
// uplink → meshCore                 silentRecently | run      run
// lan → hub                         take           | run      run
// lan → hub                         silentRecently | run      run
// lan → uplink                      take           | run      run
// lan → uplink                      silentRecently | run      run
// lan → tcpServer                   take           | run      run
// lan → tcpServer                   silentRecently | run      run
// lan → ble                         take           | run      run
// lan → ble                         silentRecently | run      run
// lan → meshtastic(longFast)        take           | run      run
// lan → meshtastic(longFast)        silentRecently | run      run
// lan → rnode                       take           | run      run
// lan → rnode                       silentRecently | run      run
// lan → meshCore                    take           | run      run
// lan → meshCore                    silentRecently | run      run
// tcpServer → hub                   take           | run      run
// tcpServer → hub                   silentRecently | run      run
// tcpServer → uplink                take           | run      run
// tcpServer → uplink                silentRecently | run      run
// tcpServer → lan                   take           | run      run
// tcpServer → lan                   silentRecently | run      run
// tcpServer → ble                   take           | run      run
// tcpServer → ble                   silentRecently | run      run
// tcpServer → meshtastic(longFast)  take           | run      run
// tcpServer → meshtastic(longFast)  silentRecently | run      run
// tcpServer → rnode                 take           | run      run
// tcpServer → rnode                 silentRecently | run      run
// tcpServer → meshCore              take           | run      run
// tcpServer → meshCore              silentRecently | run      run
// ble → hub                         take           | run      run
// ble → hub                         silentRecently | run      run
// ble → uplink                      take           | run      run
// ble → uplink                      silentRecently | run      run
// ble → lan                         take           | run      run
// ble → lan                         silentRecently | run      run
// ble → tcpServer                   take           | run      run
// ble → tcpServer                   silentRecently | run      run
// ble → meshtastic(longFast)        take           | run      run
// ble → meshtastic(longFast)        silentRecently | run      run
// ble → rnode                       take           | run      run
// ble → rnode                       silentRecently | run      run
// ble → meshCore                    take           | run      run
// ble → meshCore                    silentRecently | run      run
// meshtastic(longFast) → hub        take           | run      run
// meshtastic(longFast) → hub        silentRecently | run      run
// meshtastic(longFast) → uplink     take           | run      run
// meshtastic(longFast) → uplink     silentRecently | run      run
// meshtastic(longFast) → lan        take           | run      run
// meshtastic(longFast) → lan        silentRecently | run      run
// meshtastic(longFast) → tcpServer  take           | run      run
// meshtastic(longFast) → tcpServer  silentRecently | run      run
// meshtastic(longFast) → ble        take           | run      run
// meshtastic(longFast) → ble        silentRecently | run      run
// meshtastic(longFast) → rnode      take           | run      run
// meshtastic(longFast) → rnode      silentRecently | run      run
// meshtastic(longFast) → meshCore   take           | run      run
// meshtastic(longFast) → meshCore   silentRecently | run      run
// rnode → hub                       take           | run      run
// rnode → hub                       silentRecently | run      run
// rnode → uplink                    take           | run      run
// rnode → uplink                    silentRecently | run      run
// rnode → lan                       take           | run      run
// rnode → lan                       silentRecently | run      run
// rnode → tcpServer                 take           | run      run
// rnode → tcpServer                 silentRecently | run      run
// rnode → ble                       take           | run      run
// rnode → ble                       silentRecently | run      run
// rnode → meshtastic(longFast)      take           | run      run
// rnode → meshtastic(longFast)      silentRecently | run      run
// rnode → meshCore                  take           | run      run
// rnode → meshCore                  silentRecently | run      run
// meshCore → hub                    take           | run      run
// meshCore → hub                    silentRecently | run      run
// meshCore → uplink                 take           | run      run
// meshCore → uplink                 silentRecently | run      run
// meshCore → lan                    take           | run      run
// meshCore → lan                    silentRecently | run      run
// meshCore → tcpServer              take           | run      run
// meshCore → tcpServer              silentRecently | run      run
// meshCore → ble                    take           | run      run
// meshCore → ble                    silentRecently | run      run
// meshCore → meshtastic(longFast)   take           | run      run
// meshCore → meshtastic(longFast)   silentRecently | run      run
// meshCore → rnode                  take           | run      run
// meshCore → rnode                  silentRecently | run      run
//
// cells: 5769, run: 3627, n/a: 2142
// legend:
//   n/a:PUSH: asleep and registered needs the push hub, which in this world is the relay (`.uplink`): `pushedPackets(for:)` is what the relay wrote for a client it could not reach. `.hub` is a shared segment with no relay, and no other medium has a push service.
//   n/a:PUSH1: excluded by the brief: push is crossed only where the SECOND medium is the hub (the relay, `.uplink`); here the hub is the first medium.
//   n/a:RT: a radio interface never times out a silent peer: `MessagingWorld.silentLifetime` is nil for radios and `RadioLink` reports offline only when taken, so 'past the timeout' is the same state as 'silent seconds ago', which is a cell.
//   n/a:AW: peer-side comesBack/flapping with the recipient asleep or off: his app is not running, so his first medium cannot come back to him mid-send; an asleep recipient's waking is that cell's own second half, an off one never wakes. The sender-side variants (senderComesBack, senderFlapping) are cells for every recipient.
//   n/a:CN: `MessagingWorld.changeNetwork` silences `.lan` and `.tcpServer` for good (and the first medium is one of them), so neither can be the medium that still reaches the recipient.
// MATRIX-END

// MARK: - The matrix

enum Transition: String, CaseIterable, Sendable {
    /// `comesBack` and `flapping` are on bob's side (he is silenced and restored on the first medium);
    /// `senderComesBack` and `senderFlapping` on alice's (her interface is taken and put back).
    case take, silentRecently, silentLongAgo, moved, comesBack, flapping, senderComesBack, senderFlapping
}

enum TransitionRecipient: String, CaseIterable, Sendable {
    case online, asleepRegistered, asleepUnregistered, off
}

enum TransitionSize: String, CaseIterable, Sendable {
    case tiny, linkPacket, resource

    var label: String {
        switch self {
        case .tiny: "tiny"
        case .linkPacket: "431"
        case .resource: "2000"
        }
    }
}

/// One cell. `transition == nil` is a `changeNetwork` row: alice's route is on `first` (a Wi-Fi
/// medium) and alice changes network.
struct TransitionCell: Hashable, Sendable, CustomTestStringConvertible {
    let first: Medium
    let second: Medium
    let transition: Transition?
    let recipient: TransitionRecipient
    let size: TransitionSize

    var testDescription: String {
        "\(first.testDescription)→\(second.testDescription) \(transition?.rawValue ?? "changeNetwork") \(recipient.rawValue) \(size.label)"
    }
}

/// What a burst cell sends to bob at once, so that several path requests for him can fall inside one
/// debounce window. One message makes 1-2 requests spaced by retry waits longer than 7 s, so the
/// single-message cells cannot see a debounce regression (fix round 1: with no debounce, 0 of 438 online
/// tiny cells broke); a burst can.
enum BurstKind: String, CaseIterable, Sendable {
    /// Three tiny messages at once: three opportunistic copies.
    case threeTiny
    /// A 431 B message (a link copy) and a tiny one (an opportunistic copy) at once.
    case linkAndTiny

    var label: String {
        switch self {
        case .threeTiny: "3tiny"
        case .linkAndTiny: "431+tiny"
        }
    }

    var sizes: [TransitionSize] {
        switch self {
        case .threeTiny: [.tiny, .tiny, .tiny]
        case .linkAndTiny: [.linkPacket, .tiny]
        }
    }
}

/// One burst cell: bob online on the second medium, the route on the first, `transition` along it.
struct BurstCell: Hashable, Sendable, CustomTestStringConvertible {
    let first: Medium
    let second: Medium
    let transition: Transition
    let kind: BurstKind

    var testDescription: String {
        "\(first.testDescription)→\(second.testDescription) \(transition.rawValue) online \(kind.label)"
    }

    /// The single-message cell of one of the burst's sizes (its build, bound and reference debounce).
    func cell(_ size: TransitionSize) -> TransitionCell {
        TransitionCell(first: first, second: second, transition: transition, recipient: .online, size: size)
    }
}

/// Why a cell cannot apply.
enum NotApplicable: String, CaseIterable, Sendable {
    /// Push needs the push hub.
    case push = "PUSH"
    /// Push on a row whose FIRST medium is the hub: excluded by the brief.
    case pushFirst = "PUSH1"
    /// A radio never times out a silent peer.
    case radioTimeout = "RT"
    /// The recipient's app is not running, so nothing comes back to it mid-send.
    case asleepCannotComeBack = "AW"
    /// changeNetwork cuts this second medium too.
    case changeNetworkCuts = "CN"

    var reason: String {
        switch self {
        case .push:
            "asleep and registered needs the push hub, which in this world is the relay (`.uplink`): " +
            "`pushedPackets(for:)` is what the relay wrote for a client it could not reach. `.hub` is a " +
            "shared segment with no relay, and no other medium has a push service."
        case .pushFirst:
            "excluded by the brief: push is crossed only where the SECOND medium is the hub (the relay, " +
            "`.uplink`); here the hub is the first medium."
        case .radioTimeout:
            "a radio interface never times out a silent peer: `MessagingWorld.silentLifetime` is nil for " +
            "radios and `RadioLink` reports offline only when taken, so 'past the timeout' is the same " +
            "state as 'silent seconds ago', which is a cell."
        case .asleepCannotComeBack:
            "peer-side comesBack/flapping with the recipient asleep or off: his app is not running, so his " +
            "first medium cannot come back to him mid-send; an asleep recipient's waking is that cell's own " +
            "second half, an off one never wakes. The sender-side variants (senderComesBack, senderFlapping) " +
            "are cells for every recipient."
        case .changeNetworkCuts:
            "`MessagingWorld.changeNetwork` silences `.lan` and `.tcpServer` for good (and the first " +
            "medium is one of them), so neither can be the medium that still reaches the recipient."
        }
    }
}

enum TransitionMatrix {
    /// `Medium.everyKind`, with Meshtastic on LongFast (see the header).
    static let media: [Medium] = [.hub, .uplink, .lan, .tcpServer, .ble, .meshtastic(preset: .longFast), .rnode, .meshCore]
    /// The Wi-Fi media a `changeNetwork` row starts on.
    static let changeNetworkFirsts: [Medium] = [.lan, .tcpServer]

    static func notApplicable(_ cell: TransitionCell) -> NotApplicable? {
        if cell.transition == nil, [.lan, .tcpServer].contains(cell.second) { return .changeNetworkCuts }
        if cell.recipient == .asleepRegistered, cell.second != .uplink { return cell.first == .uplink ? .pushFirst : .push }
        if cell.transition == .silentLongAgo, cell.first.isRadio { return .radioTimeout }
        if [.comesBack, .flapping].contains(cell.transition), cell.recipient != .online { return .asleepCannotComeBack }
        return nil
    }

    /// Every cell of the transition rows from `first`, n/a ones included.
    static func allCells(first: Medium) -> [TransitionCell] {
        media.filter { $0 != first }.flatMap { second in
            Transition.allCases.flatMap { transition in
                TransitionRecipient.allCases.flatMap { recipient in
                    TransitionSize.allCases.map {
                        TransitionCell(first: first, second: second, transition: transition, recipient: recipient, size: $0)
                    }
                }
            }
        }
    }

    static func allChangeNetworkCells() -> [TransitionCell] {
        changeNetworkFirsts.flatMap { first in
            media.filter { $0 != first }.flatMap { second in
                TransitionRecipient.allCases.flatMap { recipient in
                    TransitionSize.allCases.map {
                        TransitionCell(first: first, second: second, transition: nil, recipient: recipient, size: $0)
                    }
                }
            }
        }
    }

    /// The transitions a burst is crossed with: the two where alice must find the second route while
    /// bob is online (a route taken, a route gone silent). Both make every copy ask, so the requests
    /// of the burst's copies fall together.
    static let burstTransitions: [Transition] = [.take, .silentRecently]

    /// Every burst cell from `first` (none is n/a: bob is online, the transition is one every pair has).
    static func burstCells(first: Medium) -> [BurstCell] {
        media.filter { $0 != first }.flatMap { second in
            burstTransitions.flatMap { transition in
                BurstKind.allCases.map { BurstCell(first: first, second: second, transition: transition, kind: $0) }
            }
        }
    }

    /// The cells that run.
    static func cells(first: Medium) -> [TransitionCell] { allCells(first: first).filter { notApplicable($0) == nil } }
    static func changeNetworkCells() -> [TransitionCell] { allChangeNetworkCells().filter { notApplicable($0) == nil } }

    /// Which suite of a first medium's (or changeNetwork's) rows a cell runs in, by recipient: the
    /// three parts take about the same time (Task 11c, ruling S21), so each suite of a first medium
    /// is a third of its rows. The online part also carries the burst rows (bob is online in them)
    /// and the no-fault baselines, which only online cells read.
    enum Part: CaseIterable {
        case online, asleep, off

        func contains(_ recipient: TransitionRecipient) -> Bool {
            switch self {
            case .online: recipient == .online
            case .asleep: recipient == .asleepRegistered || recipient == .asleepUnregistered
            case .off: recipient == .off
            }
        }
    }
    static func cells(first: Medium, _ part: Part) -> [TransitionCell] { cells(first: first).filter { part.contains($0.recipient) } }
    static func changeNetworkCells(_ part: Part) -> [TransitionCell] { changeNetworkCells().filter { part.contains($0.recipient) } }

    /// The header table: one row per (first, second, transition), one column per (recipient, size).
    static func table() -> [String] {
        func pad(_ s: String, _ n: Int) -> String { s.count >= n ? s : s + String(repeating: " ", count: n - s.count) }
        var lines: [String] = []
        let columns = TransitionRecipient.allCases.map { r in
            "\(r.rawValue): " + TransitionSize.allCases.map(\.label).joined(separator: " ")
        }
        lines.append(pad("first → second", 34) + pad("transition", 15) + "| " + columns.joined(separator: " | "))
        func row(_ label: String, _ transition: String, _ cells: [TransitionCell]) {
            var groups: [String] = []
            for recipient in TransitionRecipient.allCases {
                let marks = TransitionSize.allCases.map { size -> String in
                    let cell = cells.first { $0.recipient == recipient && $0.size == size }!
                    return pad(notApplicable(cell).map { "n/a:\($0.rawValue)" } ?? "run", 8)
                }
                groups.append(marks.joined(separator: " "))
            }
            lines.append(pad(label, 34) + pad(transition, 15) + "| " + groups.joined(separator: " | "))
        }
        for first in media {
            let all = allCells(first: first)
            for second in media where second != first {
                for transition in Transition.allCases {
                    row("\(first.testDescription) → \(second.testDescription)", transition.rawValue,
                        all.filter { $0.second == second && $0.transition == transition })
                }
            }
        }
        let cn = allChangeNetworkCells()
        for first in changeNetworkFirsts {
            for second in media where second != first {
                row("\(first.testDescription) → \(second.testDescription)", "changeNetwork",
                    cn.filter { $0.first == first && $0.second == second })
            }
        }
        lines.append(pad("meshCore (pairing row)", 34) + pad("none", 15) + "| bob sends to alice right after pairing on MeshCore alone: run")
        lines.append("")
        lines.append("BURST rows (bob online; several messages to him at once; requests guard without the no-fault count):")
        lines.append(pad("first → second", 34) + pad("transition", 15) + "| " + BurstKind.allCases.map(\.label).joined(separator: " "))
        for first in media {
            let bursts = burstCells(first: first)
            for second in media where second != first {
                for transition in burstTransitions {
                    let marks = BurstKind.allCases.map { kind in
                        pad(bursts.contains(BurstCell(first: first, second: second, transition: transition, kind: kind)) ? "run" : "none", 8)
                    }
                    lines.append(pad("\(first.testDescription) → \(second.testDescription)", 34) + pad(transition.rawValue, 15)
                                 + "| " + marks.joined(separator: " "))
                }
            }
        }
        lines.append("")
        let bursts = media.reduce(0) { $0 + burstCells(first: $1).count }
        let runs = media.reduce(0) { $0 + cells(first: $1).count } + changeNetworkCells().count + 1 + bursts
        let total = media.reduce(0) { $0 + allCells(first: $1).count } + allChangeNetworkCells().count + 1 + bursts
        lines.append("cells: \(total), run: \(runs), n/a: \(total - runs)")
        lines.append("legend:")
        for na in NotApplicable.allCases { lines.append("  n/a:\(na.rawValue): \(na.reason)") }
        return lines.map { line in
            var trimmed = line
            while trimmed.last == " " { trimmed.removeLast() }
            return trimmed
        }
    }
}

// MARK: - Timers and bounds

/// The timers a cell's bound is made of, read from alice's interfaces before the fault.
struct TransitionTimers {
    let first: Medium
    let second: Medium
    /// Retry wait and link establishment timeout of alice's interface on each medium.
    let retryFirst: Double, retrySecond: Double
    let establishFirst: Double, establishSecond: Double

    init(first: Medium, second: Medium, bitrates: [Medium: Int]) {
        self.first = first
        self.second = second
        retryFirst = Double(LXMFDelivery.retryWait(nextHopBitrate: bitrates[first]))
        retrySecond = Double(LXMFDelivery.retryWait(nextHopBitrate: bitrates[second]))
        establishFirst = LinkTiming.initiatorEstablishmentTimeout(bitrate: bitrates[first], wireHops: first == .uplink ? 1 : 0)
        establishSecond = LinkTiming.initiatorEstablishmentTimeout(bitrate: bitrates[second], wireHops: second == .uplink ? 1 : 0)
    }

    /// Reference LXMF's outbound pass cadence and path wait (LXMRouter.py:38, :40).
    static let pass = Double(LXMFDelivery.processingIntervalSeconds)
    static let pathWait = Double(LXMFDelivery.pathRequestWaitSeconds)

    /// Seconds `packets` (bytes each) take to go on the air of `medium`, one after another: Meshtastic
    /// one 200-byte fragment per preset delay (MeshtasticModemPreset.swift:9-18), MeshCore one 148-byte
    /// fragment per `MeshCoreLinkPacing.fragmentDelaySeconds`, RNode its bitrate
    /// (`WorldRadio.rnodeAirtime`). TCP, the LAN and BLE: 0 (BLE throughput is not modelled).
    static func air(_ medium: Medium, _ packets: [Int]) -> Double {
        switch medium {
        case let .meshtastic(preset):
            let delay = Double(MeshtasticModemPreset.fragmentDelayMilliseconds(preset.rawValue)) / 1000
            return packets.reduce(0) { $0 + Double(($1 + 199) / 200) * delay }
        case .meshCore:
            let delay = MeshCoreLinkPacing.fragmentDelaySeconds(WorldRadio.meshCoreParams)
            return packets.reduce(0) { $0 + Double(($1 + 147) / 148) * delay }
        case .rnode:
            return packets.reduce(0) {
                let c = WorldRadio.rnodeAirtime($1).components
                return $0 + Double(c.seconds) + Double(c.attoseconds) / 1e18
            }
        case .hub, .uplink, .lan, .tcpServer, .ble:
            return 0
        }
    }

    /// A link's keepalive on an interface of `bitrate`, from its floored rtt
    /// (`LinkSession.State.effectiveKeepalive`): 360 s on LongFast and MeshCore.
    static func keepalive(bitrate: Int) -> Double {
        let rtt = LinkTiming.handshakeAirtime(bytes: ResourceTransfer.Const.nominalEstablishmentCost, bitrate: bitrate)
        return min(max(rtt * LinkSession.keepaliveMaxRTTRatio, LinkSession.keepaliveMin), LinkSession.keepaliveMax)
    }

    // Packet sizes on the air (bytes), taken high so the airtime is not under-counted: a path request
    // (19 B header + 48 B), the announce answering it (keys 64 + name hash + random + signature 64 +
    // app data), a single-packet "hi" with its encryption, a packet proof (hash + signature), a link
    // request / proof / RTT, the 431 B link packet with its header and token, a Resource
    // advertisement, one part (`Link.mdu` 431 + header), its request and proof. The tiny message was
    // 200 until fix round 2, when a burst's frames showed "hi 1" goes on the air as 215 B (two
    // Meshtastic fragments, not one): the single-message cells had passed on slack.
    static let pathRequest = 80, announce = 300, tinyMessage = 230, proof = 120
    static let linkHandshake = [100, 120, 100]
    static let linkPacket = 491
    static let resourceAdvert = 250, resourcePart = 491, resourceParts = 6

    /// From alice holding a route on `medium` to her app being told it was delivered: the path request
    /// and its answer, the next pass (4 s), and what the message needs on the air.
    static func deliver(_ medium: Medium, _ size: TransitionSize) -> Double {
        let ask = air(medium, [pathRequest, announce])
        switch size {
        case .tiny:
            return ask + pass + air(medium, [tinyMessage, proof])
        case .linkPacket:
            return ask + pass + air(medium, linkHandshake) + air(medium, [linkPacket, proof])
        case .resource:
            return ask + pass + air(medium, linkHandshake)
                + air(medium, [resourceAdvert] + Array(repeating: resourcePart, count: resourceParts) + [proof, proof, proof])
        }
    }

    /// The route on the first medium is stale or stranded (alice's interface is up but bob is not
    /// there, or the interface went but the route was kept): reference's worst case.
    /// Opportunistic: attempts at 0 and in (W, W+4] go on the held path; the third, in (2W, 2W+8],
    /// drops and rediscovers it (LXMRouter.py:3120-3135); the answer comes over the second medium.
    /// Link copies: the first link times out (E), the router asks and retries after W on the next
    /// pass; the first answer may be a hub's cached copy that keeps a still-registered first route
    /// (Transport.swift:1904-1911), so a second link may time out on it too (InterfaceSwitchingTests
    /// measured 30 s on the LAN), and the third goes on the second medium.
    func stale(_ size: TransitionSize) -> Double {
        switch size {
        case .tiny: 2 * retryFirst + 2 * Self.pass + Self.deliver(second, size)
        case .linkPacket, .resource: 2 * (establishFirst + retryFirst + Self.pass) + Self.deliver(second, size)
        }
    }

    /// The route on the first medium was culled before the send (a spawned interface that went: a LAN
    /// peer, an accepted TCP connection, a BLE session): no path, so the send asks at once
    /// (LXMRouter.py:2105-2108) and goes on the answer.
    func culled(_ size: TransitionSize) -> Double { Self.deliver(second, size) }

    /// Bob is back on the first medium 3 s after the send: the first attempt is lost, the next goes
    /// after the retry wait (opportunistic, on the held path), or after one establishment timeout and
    /// the retry wait (a link; its path request may move the route to whichever medium answers).
    func comesBack(_ size: TransitionSize) -> Double {
        switch size {
        case .tiny: retryFirst + Self.pass + Self.deliver(first, size)
        case .linkPacket, .resource:
            establishFirst + retryFirst + Self.pass + max(Self.deliver(first, size), Self.deliver(second, size))
        }
    }

    /// Bob came onto the second medium 12 s before the send, then left the first. ReTiCAMsgr's host
    /// announces on the new interface, which can only make it sooner; a reference host does not
    /// announce on connect, so reference reaches him by the stale schedule (and MeshCore's limiter
    /// drops a repeat announce within 600 s anyway). The bound is reference's: `stale`.
    func moved(_ size: TransitionSize) -> Double { stale(size) }

    /// The node copy: handed off at the third counted attempt (`LXMFDelivery
    /// .propagationFallbackAfterAttempts`), each attempt at most a retry wait (or an establishment
    /// timeout and a retry wait for links) and a pass apart, plus one path wait for a send that
    /// found no path (`pathWait`: reference's `path_request_wait()` for the cell,
    /// `TransitionScenario.referencePathWait`, which a pathless try waits, LXMRouter.py:2017-2020; 7 s
    /// unless a radio is up, Task 11c); then the upload, one link to the node on `nodeMedium` and
    /// the message on it.
    func stored(_ size: TransitionSize, nodeMedium: Medium, pathWait: Double) -> Double {
        let retry = max(retryFirst, retrySecond)
        let establish = max(establishFirst, establishSecond)
        let handoff: Double = switch size {
        case .tiny: 3 * (retry + Self.pass) + pathWait
        case .linkPacket, .resource: 3 * (establish + retry + Self.pass) + pathWait
        }
        let upload = Self.deliver(nodeMedium, size == .resource ? .resource : .linkPacket)
        return handoff + upload
    }

    /// changeNetwork: the first (Wi-Fi) medium is cut at alice. The hub and uplink sockets die by
    /// their user timeout (24 s, alice wrote since) and redial 5 s later over cellular; a request
    /// made before that is lost, and the next one, at most a 7 s path wait later, is answered.
    /// A second medium that is not Wi-Fi is untouched: the stale bound applies.
    func changeNetwork(_ size: TransitionSize) -> Double {
        let redial = Double(WorldTCP.userTimeout + 5) + Self.pathWait + Self.pass
        let staleRecovery: Double = switch size {
        case .tiny: 2 * retryFirst + 2 * Self.pass
        case .linkPacket, .resource: 2 * (establishFirst + retryFirst + Self.pass)
        }
        let recovery = [.hub, .uplink].contains(second) ? max(redial, staleRecovery) : staleRecovery
        return recovery + Self.deliver(second, size)
    }
}

// MARK: - Known issues

/// The clauses a cell checks, for wrapping one that fails as a known issue.
enum TransitionClause: String, Sendable {
    case outcome, inbox, medium, bound, requests, announces, pushed, stored, collected, neverFailed, pushProof
    /// Burst cells: no two of alice's path requests for bob within one reference debounce window.
    case spacing
    /// IS-20 cells: the reference-equal behaviour (accepted), asserted plainly. IS-26 cells: their
    /// bound, with reference's advertisement schedule into a half-open link in it.
    case accepted
    /// Cost guard: alice's link requests (link churn).
    case links
    /// Cost guard, node cells of a Resource: the propagated copy was uploaded once.
    case uploads
    /// A cell whose result depends on the radio tie order: what it does under this run's order
    /// (`TransitionTieCells`).
    case tieOrder
}

enum TransitionKnownIssues {
    /// The known issue for this cell's clause, if it failed in the matrix runs
    /// (`TransitionKnownIssueCells`, generated from the runs' failure lists; progress.md has the ledger).
    static func issue(_ cell: TransitionCell, _ clause: TransitionClause) -> (text: String, intermittent: Bool)? {
        issue(cell.testDescription, clause)
    }

    /// The same, by a cell's `testDescription` (transition cells and burst cells share the table).
    static func issue(_ description: String, _ clause: TransitionClause) -> (text: String, intermittent: Bool)? {
        guard let entry = TransitionKnownIssueCells.table["\(clause.rawValue)|\(description)"] else { return nil }
        return (texts[entry.id] ?? "\(entry.id) (progress.md has the ledger)", entry.intermittent)
    }

    /// The mechanism of each open known issue, by id: the wrapper's message. None is open: IS-24,
    /// the last, was fixed in Task 11c (see its note below `is26`).
    static let texts: [String: String] = [:]

    /// IS-26, ACCEPTED: a Resource to a recipient flapping on LongFast, whose link can be left
    /// half-open (see `is26`). The cells where it can happen; the bound holds `is26Schedule` only
    /// in a run where it did: alice's Resource failed with its five advertisements unanswered
    /// (`halfOpenHappened`). Ruling S20: in the cells where it does not happen (the hub, the LAN or a
    /// TCP listener second confirm at about 32 s) the allowance would only loosen the bound. With
    /// MeshCore second the cell depends on the radio tie order (`TransitionTieCells`): MeshCore
    /// first, it confirms at 88 s with no half-open link; Meshtastic first, it meets IS-26 (488 s,
    /// one Resource unanswered).
    static func halfOpenAdvertisement(_ cell: TransitionCell) -> Bool {
        cell.first == .meshtastic(preset: .longFast) && cell.transition == .flapping
            && cell.recipient == .online && cell.size == .resource
    }

    /// Whether this run of an IS-26 cell met the half-open link: a Resource of alice's failed while
    /// still advertised, its five advertisements spent with no part asked for
    /// (`Messenger.resourcesFailedUnanswered`; Resource.py:132, :387, :590-600). A Resource failing
    /// any other way (a mid-transfer watchdog, a lost proof) is not IS-26 and gets no allowance
    /// (fix round 1, I-2).
    @MainActor static func halfOpenHappened(_ cell: TransitionCell, _ alice: Messenger) -> Bool {
        guard halfOpenAdvertisement(cell) else { return false }
        return alice.resourcesFailedUnanswered > 0
    }

    /// Reference's schedule of an advertisement into a half-open LongFast link: five sends (the
    /// first and MAX_ADV_RETRIES 4, Resource.py:132), each waiting `rtt · 6 + PROCESSING_GRACE`
    /// (Resource.py:387, :590) at the link's rtt there (the handshake's airtime, ≈ 8.08 s), unless the
    /// link's stale time (720 s, Link.py:883-884) ends it first: about 247 s.
    static var is26Schedule: Double {
        let longFast = MeshtasticModemPreset.pacedBitrate(MeshtasticPreset.longFast.rawValue)
        let rtt = LinkTiming.handshakeAirtime(bytes: ResourceTransfer.Const.nominalEstablishmentCost, bitrate: longFast)
        let sends = Double(1 + ResourceTransfer.Const.maxAdvRetries)
        let stale = 2 * TransitionTimers.keepalive(bitrate: longFast)
        return min(sends * (rtt * Double(ResourceTransfer.Const.trafficTimeoutFactor) + 1), stale)
    }

    /// IS-20, ACCEPTED: the cells whose reference-equal behaviour is asserted instead of the promise.
    static func acceptedAsReference(_ cell: TransitionCell) -> Bool {
        cell.recipient == .online && cell.size != .tiny && cell.second == .uplink
            && [.hub, .meshtastic(preset: .longFast), .rnode, .meshCore].contains(cell.first)
            && [.silentRecently, .silentLongAgo].contains(cell.transition)
    }

    /// Not a wrapper: what the accepted cells assert, and why.
    static let is20 = """
        IS-20, ACCEPTED (reference does the same): a message that needs a link (431 B, Resource) to a recipient \
        who went silent on a first route that never times out at the sender (the shared hub segment, a radio) \
        fails, although he is online on the uplink. Each link times out and the router asks; the hub (bob's \
        uplink is live, so this is what a real rnsd answers) answers from its cache with an announce alice \
        already took, and a path response with a seen blob for a route on a live interface is kept \
        (Transport.swift:1906-1911). Direct copies never drop the path (LXMFRouter.swift:1251-1268 is \
        opportunistic-only). Reference: its DIRECT branch only calls request_path (LXMRouter.py:3190-3200), and \
        RNS adopts a worse-hop older answer only when the path expired or is unresponsive (Transport.py:2533-2577).
        """
    // IS-21, IS-22 and IS-25 were FIXED in Task 11b (an rtt measured on an unqueued fragment fed to
    // timers with no airtime or rate term): the link's timers take an rtt floored at the handshake's
    // airtime (`LinkSession.State.timingRTT`), the Resource receiver's watchdog follows the expected
    // in-flight rate with reference's window tiers (`ResourceTransfer.receiverWatchdogWait`,
    // `ResourceWindow`), and a lost link-packet proof tears the delivery link down (`LXMFNode`).
    // Their 130 wrapped clauses on 89 cells were removed; task-11b-report.md has the ledger.
    /// Not a wrapper: why the IS-26 cells' bound holds `is26Schedule`, asserted as `.accepted`.
    static let is26 = """
        IS-26, ACCEPTED (reference does the same, read not run): a 2000 B message to a recipient flapping on \
        LongFast took ~20 s over the flapping bound. Alice's LRRTT goes out while bob is off, so bob's link never activates (ReTiCA drops it at its \
        45.6 s responder establishment timeout, LinkTiming.responderEstablishmentTimeout), while alice's is \
        active. Her advertisement is resent every 6·rtt + 1 = 49.5 s (Resource.py:387, :590) into the half-open \
        link and the Resource fails after five (~250 s); LXMF then tears the link down and the next link \
        delivers (confirmed at 488 s, bound 467.6 s). Reference does the same, read not run: a responder link \
        without its LRRTT keeps ACCEPT_NONE (RNS Link.py:250, :1152) and ignores the advertisement, and its \
        stale time on LongFast is 720 s. Before Task 11b the 60 s stale time of a ≈0 s rtt ended the half-open \
        link sooner (its keepalive every 5 s also put one 8 s fragment on the air every 5 s). These cells' \
        bound holds the schedule (`is26Schedule`: five sends of 6·rtt + 1, or the 720 s stale time if sooner), \
        so a change that departs from reference's schedule is seen.
        """
    // IS-24 was FIXED in Task 11c (ReTiCA asked for paths up to ~8.5× as often as reference on a slow
    // interface: a flat 7 s debounce and path wait). The router now takes reference's windows from the
    // slowest interface online (`LXMFDelivery.pathRequestDebounce` and `.pathRequestWait`; LXMRouter.py:
    // 41-42, :1978-1988; RNS Transport.py:3550-3553), and a link that fails on a route Transport has
    // since replaced keeps the new one (`LXMFNode`, `linkRequestRoutes`). Its 12 wrapped clauses on 10
    // cells were removed; with the debounce undone they fail again (task-11c-report.md).
}

// MARK: - Cells whose result depends on the radio tie order

/// Cells whose result depends on which of two radio frames alice wrote at the same virtual instant
/// reaches bob first (`RadioTieOrder`, `MessagingWorld.carryRadios`). The real world leaves that
/// order open: two radios transmit at once, over media of different airtime, so either copy can
/// arrive first, and reference behaves as ReTiCA does in each case. Each such cell asserts what it
/// does under EACH order, exactly, so a run is reproducible and a change in either mode is seen.
/// Found by review N-1 (fix round 2 of Task 11c): before it, `carryRadios` iterated a `Set<Medium>`
/// and the cell's mode followed the process's hash seed (12 runs: 4 fast, 8 slow).
enum TransitionTieCells {
    /// What a tie cell does under one order: confirmed exactly `took` s after the send (as read at the
    /// cell's step; the run is reproducible, so no tolerance), with exactly `requests` path requests for bob by the
    /// confirmation, and (when set) exactly `attempts` delivery attempts counted.
    struct Expectation {
        var took: Double
        var requests: Int
        var attempts: Int?
    }

    /// By cell, then by order.
    ///
    /// `meshCore→meshtastic(longFast) senderFlapping online tiny`: at t = 20 s (from the send) alice
    /// writes two copies of her path request in one step, 81 B on MeshCore and 69 B on LongFast, and
    /// her MeshCore goes down at that instant (the flap loop). Bob answers the copy he is handed first,
    /// on the interface it came in on, as reference does (RNS Transport.py:3806, `attached_interface`).
    ///  - Meshtastic first: bob answers on LongFast (175 B at 20 s), alice confirms at 36 s with 1
    ///    request (4 attempts).
    ///  - MeshCore first: bob answers on MeshCore (162 B at 20 s); that answer is lost, alice's
    ///    MeshCore being down. She rediscovers and confirms at 128 s with 2 requests and 6 attempts.
    ///    128 s is the cell's whole bound (`bound`, senderFlapping: stale(tiny) − deliver(second) +
    ///    max(deliver(first), deliver(second)) with the 34 s MeshCore retry wait): ZERO margin. It is
    ///    reference's schedule composed as for every senderFlapping cell, so no margin is added.
    ///
    /// The other seven were found by running the whole matrix once under each order and comparing
    /// cell by cell (fix round 2: 4690 CELL lines, 31 differed; these eight, each the same in 3 of 3
    /// reruns per order; the other 23 are `meshCore→lan` stored cells, which varied from run to run
    /// under one order too, so not by the tie: task-11c-report.md, Fix round 2; their cause was the
    /// world's real-time quiet, fixed in Task 11e, WorldQuiet.swift). Each is a MeshCore
    /// and LongFast pair with the mechanism above: alice's path request goes out on both radios at
    /// the same instant (81 B on MeshCore, 69 B on LongFast), bob answers on the interface of the copy
    /// he is handed first, and what follows (the copy, the link, the Resource) runs on that radio.
    /// Meshtastic first: on LongFast (8 s per fragment), slower. MeshCore first: on MeshCore. In the
    /// IS-26 cell (`meshtastic(longFast)→meshCore flapping online 2000`) only the LongFast path meets
    /// the half-open link (488 s, one Resource unanswered, so `halfOpenHappened`); on MeshCore it
    /// confirms at 88 s with none. Every one is inside its bound under both orders.
    static let table: [String: [RadioTieOrder: Expectation]] = [
        "meshCore→meshtastic(longFast) senderFlapping online tiny": [
            .meshtasticMeshCoreRNode: Expectation(took: 36, requests: 1, attempts: 4),
            .rnodeMeshCoreMeshtastic: Expectation(took: 128, requests: 2, attempts: 6),
        ],
        "meshCore→meshtastic(longFast) comesBack online 2000": [
            .meshtasticMeshCoreRNode: Expectation(took: 165, requests: 1, attempts: 1),
            .rnodeMeshCoreMeshtastic: Expectation(took: 79, requests: 1, attempts: 1),
        ],
        "meshCore→meshtastic(longFast) comesBack online 431": [
            .meshtasticMeshCoreRNode: Expectation(took: 61, requests: 1, attempts: 1),
            .rnodeMeshCoreMeshtastic: Expectation(took: 39, requests: 1, attempts: 1),
        ],
        "meshtastic(longFast)→meshCore comesBack online 2000": [
            .meshtasticMeshCoreRNode: Expectation(took: 177, requests: 1, attempts: 1),
            .rnodeMeshCoreMeshtastic: Expectation(took: 91, requests: 1, attempts: 1),
        ],
        "meshtastic(longFast)→meshCore comesBack online 431": [
            .meshtasticMeshCoreRNode: Expectation(took: 73, requests: 1, attempts: 1),
            .rnodeMeshCoreMeshtastic: Expectation(took: 51, requests: 1, attempts: 1),
        ],
        "meshtastic(longFast)→meshCore flapping online 2000": [
            .meshtasticMeshCoreRNode: Expectation(took: 488, requests: 1, attempts: 2),
            .rnodeMeshCoreMeshtastic: Expectation(took: 88, requests: 1, attempts: 1),
        ],
        "meshtastic(longFast)→meshCore flapping online 431": [
            .meshtasticMeshCoreRNode: Expectation(took: 140, requests: 1, attempts: 2),
            .rnodeMeshCoreMeshtastic: Expectation(took: 48, requests: 1, attempts: 1),
        ],
        "meshtastic(longFast)→meshCore senderFlapping online tiny": [
            .meshtasticMeshCoreRNode: Expectation(took: 108, requests: 1, attempts: 5),
            .rnodeMeshCoreMeshtastic: Expectation(took: 26, requests: 1, attempts: 4),
        ],
    ]

    static func expectation(_ cell: TransitionCell, _ order: RadioTieOrder) -> Expectation? {
        table[cell.testDescription]?[order]
    }

    /// Every cell of the table.
    static var cells: [TransitionCell] {
        let all = TransitionMatrix.media.flatMap { TransitionMatrix.cells(first: $0) } + TransitionMatrix.changeNetworkCells()
        return all.filter { table[$0.testDescription] != nil }
    }

    /// (cell, order) pairs whose expectation a run checked, so the test that runs every pair can see
    /// that none was skipped (a failed premise, `T8_ONLY`).
    @MainActor static var checked: Set<String> = []
}

// MARK: - The scenario

@MainActor
enum TransitionScenario {
    /// What one run measured.
    struct Measured {
        /// What a run had spent by one moment, counted from the fault point (a no-fault run's from
        /// the same point): alice's path requests for bob, full announces, link requests to bob,
        /// announces of any kind, and frames on the cell's radio media.
        struct Cost {
            var requests = 0, full = 0, links = 0, announces = 0, frames = 0
            /// Links to bob the router asked for (each should be one link request).
            var asks = 0
        }
        /// No-fault runs: the cost after each virtual second (index = seconds since that point).
        var series: [Cost] = []

        func at(_ seconds: Double) -> Cost {
            guard !series.isEmpty else { return Cost() }
            return series[min(series.count - 1, max(0, Int(seconds.rounded(.up))))]
        }
    }

    /// No-fault runs, by first, second and size: the cost guard's baseline.
    static var baselines: [String: Measured] = [:]

    static func check(_ condition: Bool, _ clause: TransitionClause, _ cell: TransitionCell,
                      _ comment: @autoclosure () -> String, sourceLocation: SourceLocation = #_sourceLocation) {
        check(condition, clause, cell.testDescription, comment(), sourceLocation: sourceLocation)
    }

    /// The same, for a cell named by its `testDescription` (a burst cell).
    static func check(_ condition: Bool, _ clause: TransitionClause, _ description: String,
                      _ comment: @autoclosure () -> String, sourceLocation: SourceLocation = #_sourceLocation) {
        if let issue = TransitionKnownIssues.issue(description, clause) {
            withKnownIssue(Comment(rawValue: issue.text), isIntermittent: issue.intermittent) {
                #expect(condition, Comment(rawValue: comment()), sourceLocation: sourceLocation)
            }
        } else {
            #expect(condition, Comment(rawValue: comment()), sourceLocation: sourceLocation)
        }
    }

    /// Let virtual time pass `step` seconds at a time until `done` holds, at most `seconds`; after
    /// `fineFor` seconds (past the cell's bound, where only a failing cell still waits) 5 s at a time.
    @discardableResult
    static func wait(_ world: MessagingWorld, upTo seconds: Int, step: Int = 1, fineFor: Int = .max,
                     until done: () -> Bool) async -> Bool {
        await world.settle()
        if done() { return true }
        var passed = 0
        while passed < seconds {
            let now = min(passed < fineFor ? step : max(step, 5), seconds - passed)
            await world.advance(seconds: now, step: now)
            passed += now
            if done() { return true }
        }
        return false
    }

    /// `MessagingWorld.bringOnline`, stepping without its per-second real-time wait.
    static func bringOnline(_ world: MessagingWorld, _ nodes: [Messenger]) async {
        for node in nodes { await node.comeOnline() }
        if nodes.contains(where: { $0.port.media.contains(.lan) }) { await world.advance(seconds: 5) }
        await world.introduce()
        let cap = nodes.map { MessagingWorld.introductionCap($0.port.media) }.max() ?? 0
        guard cap > 0 else { return }
        let pairs = nodes.flatMap { a in
            nodes.filter { b in a !== b && !a.port.media.intersection(b.port.media).filter(\.isPaced).isEmpty }.map { (a, $0) }
        }
        await wait(world, upTo: cap, until: { pairs.allSatisfy { $0.0.hasPath(to: $0.1) } })
    }

    static func nodeMedium(_ cell: TransitionCell) -> Medium? {
        guard cell.recipient != .online else { return nil }
        if cell.second != .tcpServer { return cell.second }
        return cell.first == .uplink ? .hub : .uplink
    }

    struct Network {
        let world: MessagingWorld
        let alice: Messenger
        let bob: Messenger
        let node: PropagationHost?
        let timers: TransitionTimers
    }

    /// Alice and bob on {first, second} (plus the node's medium), online and introduced, a quiet
    /// minute, and bob's announce on the first medium only. Returns nil (after recording why) when
    /// the premise does not hold.
    static func build(_ cell: TransitionCell, radioTieOrder: RadioTieOrder) async -> Network? {
        let world = MessagingWorld(radioTieOrder: radioTieOrder)
        var media: Set<Medium> = [cell.first, cell.second]
        let nodeMedium = nodeMedium(cell)
        if let nodeMedium { media.insert(nodeMedium) }
        let alice = world.messenger("alice", on: media, reconnectingUplinks: true)
        let bob = world.messenger("bob", on: media, dialing: media.contains(.tcpServer) ? "alice" : nil,
                                  reconnectingUplinks: true)
        let node = nodeMedium.map { world.propagationHost("node", on: [$0], reconnectingUplinks: true) }
        if media.contains(.uplink) {
            let relay = world.relay()
            await relay.comeOnline()
        }
        await bringOnline(world, [alice, bob])
        if let node {
            await node.comeOnline()
            await wait(world, upTo: MessagingWorld.introductionCap([nodeMedium!]) + 10, until: {
                alice.store.state.endpoint.learned[node.address] != nil && bob.store.state.endpoint.learned[node.address] != nil
            })
            await alice.usePropagationNode(node)
            await bob.usePropagationNode(node)
        }
        await world.quiet()

        if cell.transition == .moved {
            // Bob is not on the second medium yet; he comes onto it as the transition.
            await world.take(bob, offOf: cell.second)
            await world.advance(seconds: 30, step: 5)
        }
        // MeshCore holds a repeat announce of a destination for 600 s (MeshCoreAnnounceLimiter.swift:86-90).
        if cell.first == .meshCore { await world.advance(seconds: 600, step: 30) }
        for id in world.interfaces(of: bob, on: cell.first).sorted(by: { $0.rawValue < $1.rawValue }) {
            await bob.store.send(.announceDeliveryFullOnInterface(id))
        }
        await wait(world, upTo: MessagingWorld.introductionCap([cell.first]) + 15, until: {
            world.routeMedium(from: alice, to: bob) == cell.first
        })
        let route = world.routeMedium(from: alice, to: bob)
        guard route == cell.first else {
            Issue.record("premise: alice's route to bob is on \(cell.first.testDescription) before the fault, not \(route?.testDescription ?? "none")")
            await world.shutDown()
            return nil
        }
        var bitrates: [Medium: Int] = [:]
        // By id, so a medium with two interfaces (two accepted connections) reads the same one in
        // every process, not the one a hash-seeded Dictionary order ends on.
        for (id, profile) in alice.store.state.endpoint.transport.interfaces.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            if let medium = alice.medium(of: id) { bitrates[medium] = profile.bitrate }
        }
        // `.moved`: alice's second-medium interface to bob is down now; it is the same kind as before.
        if bitrates[cell.second] == nil { bitrates[cell.second] = bitrate(cell.second) }
        return Network(world: world, alice: alice, bob: bob, node: node,
                       timers: TransitionTimers(first: cell.first, second: cell.second, bitrates: bitrates))
    }

    /// The bitrate an interface of `medium` declares (InterfaceProfile and the radio profiles).
    static func bitrate(_ medium: Medium) -> Int {
        switch medium {
        case .hub, .uplink, .tcpServer: InterfaceProfile.tcp.bitrate
        case .lan: InterfaceProfile.auto.bitrate
        case .ble: InterfaceProfile.ble.bitrate
        case let .meshtastic(preset): MeshtasticModemPreset.pacedBitrate(preset.rawValue)
        case .meshCore: 473
        case .rnode: WorldRadio.rnodeParams.bitrate
        }
    }

    /// How long a no-fault baseline counts: past the longest window a fault cell of this pair can have
    /// (the slowest transition setup, 35 s, plus twice the largest bound).
    static func baselineSeconds(_ timers: TransitionTimers) -> Int {
        let largest = [timers.stale(.resource), timers.comesBack(.resource), timers.changeNetwork(.resource)].max() ?? 0
        return min(3600, 35 + Int(largest * 2) + 120)
    }

    /// Bob's app stops running: unplugged, his hub socket closed (as the app does in the
    /// background), silenced on every other medium so each connection dies by its own timeout.
    static func putToSleep(_ world: MessagingWorld, _ bob: Messenger, closingHubSocket: Bool) async {
        world.unplug(bob.port)
        if closingHubSocket, bob.port.media.contains(.uplink) {
            await bob.store.send(.endpoint(.tcpClients(.element(id: bob.relaySlotID, action: .disconnect))))
        }
        for medium in bob.port.media where !(closingHubSocket && medium == .uplink) && !bob.port.silenced.contains(medium) {
            world.silence(bob, on: medium)
        }
        await world.settle()
    }

    /// Bob's app comes back: every medium restored, the hub socket redialed with `pushed` handed in.
    static func wake(_ world: MessagingWorld, _ bob: Messenger, pushed: [Data]) async {
        for medium in bob.port.media { world.restore(bob, on: medium) }
        if bob.port.media.contains(.uplink) {
            await bob.foreground(injecting: pushed)
        } else {
            world.plug(bob.port)
            await world.settle()
        }
    }

    static func send(_ size: TransitionSize, from alice: Messenger, to bob: Messenger, fallback: Bool) async -> Data {
        switch size {
        case .tiny: await alice.send("hi", to: bob, fallbackToPropagation: fallback)
        case .linkPacket: await alice.send(alice.text(.fillsALinkPacket, to: bob), to: bob, fallbackToPropagation: fallback)
        case .resource: await alice.send(content: alice.content(packing: 2000, .incompressible, to: bob), to: bob,
                                         fallbackToPropagation: fallback)
        }
    }

    static func seconds(_ d: Duration) -> Double {
        Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }

    /// Reference's path-request debounce for this cell (LXMF 1.3.0 `request_path`, LXMRouter.py:1986-1988):
    /// `PATH_REQUEST_DEBOUNCE` 60 s while an interface under `SLOW_INTERFACE_BITRATE` 2000 bit/s is online
    /// (:41-42, `slow_interface_online` :1981-1984), else `path_request_wait()` = max(7,
    /// `medium_path_timeout`) (:1978-1979), which is 2·MTU·8/lowest + 6 (RNS Transport.py:3550-3553).
    /// The interfaces online at alice: the cell's media, without the first when the transition takes
    /// alice's interface down (counted as down throughout, the shorter window: never the stricter side).
    static func referenceDebounce(_ cell: TransitionCell) -> Double {
        var media: Set<Medium> = [cell.first, cell.second]
        if let node = nodeMedium(cell) { media.insert(node) }
        if [.take, .senderComesBack, .senderFlapping].contains(cell.transition) { media.remove(cell.first) }
        let lowest = media.map(bitrate).min() ?? InterfaceProfile.tcp.bitrate
        if lowest < 2000 { return 60 }
        return referencePathWait(cell)
    }

    /// Reference's `path_request_wait()` for this cell (LXMRouter.py:1978-1979): max(7,
    /// `medium_path_timeout`) = max(7, 2·MTU·8/lowest + 6) (RNS Transport.py:3550-3553), over the same
    /// interfaces as `referenceDebounce`. It is the window of `path_request_pending` (:2001-2005), the
    /// only gate on a rediscovery, which calls `RNS.Transport.request_path` directly (:3129-3134), not
    /// the debounced `request_path`: about 46 s on LongFast, 23 s on MeshCore.
    static func referencePathWait(_ cell: TransitionCell) -> Double {
        var media: Set<Medium> = [cell.first, cell.second]
        if let node = nodeMedium(cell) { media.insert(node) }
        if [.take, .senderComesBack, .senderFlapping].contains(cell.transition) { media.remove(cell.first) }
        let lowest = media.map(bitrate).min() ?? InterfaceProfile.tcp.bitrate
        return max(7, 2 * Double(Packet.mtu * 8) / Double(lowest) + 6)
    }

    /// The most path requests reference makes for one message's copy in `took` seconds (Task 11c).
    /// Every request through `request_path` is at least `debounce` after the last (LXMRouter.py:
    /// 1986-1999). An opportunistic copy also rediscovers once, at its third attempt
    /// (`delivery_attempts == MAX_PATHLESS_TRIES + 1`, :3120), with `RNS.Transport.request_path`
    /// directly (:3133), gated only by `path_request_pending` (:2001-2005), so it may come as little
    /// as `pathWait` after an earlier request; requests after it are debounced from it (:3129). So
    /// ⌊took/debounce⌋ + 1 without a rediscovery, and 2 + ⌊(took − pathWait)/debounce⌋ with one
    /// once took ≥ pathWait. Where pathWait ≤ debounce (above about 148 bit/s) the second is never
    /// fewer than the first. Below it (LongSlow, LongModerate: wait 80.8 s, 65.7 s) the wait exceeds
    /// the 60 s debounce, every gap is at least the debounce, and the first bound holds, so `max`
    /// takes it. A link copy never rediscovers
    /// (its DIRECT branch only calls `request_path`, :3190-3200, :3229).
    static func referenceRequests(took: Double, debounce: Double, pathWait: Double, rediscovers: Bool) -> Int {
        let debounced = Int(took / debounce) + 1
        guard rediscovers, took >= pathWait else { return debounced }
        return max(debounced, Int((took - pathWait) / debounce) + 2)
    }

    /// The bound for this cell (see `TransitionTimers`).
    static func bound(_ cell: TransitionCell, _ timers: TransitionTimers) -> Double {
        let spawned: Set<Medium> = [.lan, .ble, .tcpServer]
        guard let transition = cell.transition else { return timers.changeNetwork(cell.size) }
        if cell.recipient == .asleepRegistered, [.senderComesBack, .senderFlapping].contains(transition) {
            // Bob is asleep, so not on the first medium when alice's interface comes back: the copy
            // reaches the hub only once alice holds the hub's route, at once for a spawned first
            // (culled at the take, the send asks) and by the stale schedule for a kept one.
            return spawned.contains(cell.first) ? timers.culled(cell.size) : timers.stale(cell.size)
        }
        switch transition {
        case .take: return spawned.contains(cell.first) ? timers.culled(cell.size) : timers.stale(cell.size)
        case .silentRecently: return timers.stale(cell.size)
        case .flapping:
            // Reference reaches the second by rediscovery whatever the first does; the message may
            // also go on the first in an on window, so it is given the slower medium's delivery.
            // IS-26 cells add reference's advertisement schedule into a half-open link (the most a
            // run can take; `run` checks a run that met no half-open link without it, ruling S20).
            return timers.stale(cell.size) - TransitionTimers.deliver(cell.second, cell.size)
                + max(TransitionTimers.deliver(cell.first, cell.size), TransitionTimers.deliver(cell.second, cell.size))
                + (TransitionKnownIssues.halfOpenAdvertisement(cell) ? TransitionKnownIssues.is26Schedule : 0)
        case .silentLongAgo:
            // Past the timeout a spawned interface at alice is gone (LAN eviction, BLE supervision,
            // the accepted connection's keepalive) and its route culled. On `.hub` and `.uplink`
            // alice's own socket is fine: the route is stale.
            return spawned.contains(cell.first) ? timers.culled(cell.size) : timers.stale(cell.size)
        case .moved: return timers.moved(cell.size)
        case .comesBack: return timers.comesBack(cell.size)
        case .senderComesBack:
            // Alice's interface is down for 3 s from the send. Reference: the first attempt finds no
            // way out (a spawned route culled: it asks at once and the answer may come over either
            // medium; a client or radio route kept: the packet is dropped at the offline interface),
            // the retry after W (or a link after E and W) goes on whichever route alice then holds.
            return timers.comesBack(cell.size) - TransitionTimers.deliver(cell.first, cell.size)
                + max(TransitionTimers.deliver(cell.first, cell.size), TransitionTimers.deliver(cell.second, cell.size))
        case .senderFlapping:
            // As `flapping`: reference reaches the second by rediscovery whatever the first does.
            return timers.stale(cell.size) - TransitionTimers.deliver(cell.second, cell.size)
                + max(TransitionTimers.deliver(cell.first, cell.size), TransitionTimers.deliver(cell.second, cell.size))
        }
    }

    /// Run one cell. `fault: false` runs the same cell with no transition and returns its
    /// measurements (the cost guard's baseline; online cells only). `radioTieOrder`: how the world
    /// breaks a tie between two radio frames alice wrote at the same instant (`RadioTieOrder`); a
    /// cell whose result depends on it checks that order's expectation (`TransitionTieCells`).
    @discardableResult
    static func run(_ cell: TransitionCell, fault: Bool = true,
                    radioTieOrder: RadioTieOrder = .processDefault) async -> Measured? {
        // Diagnosis only: `T8_ONLY` (cells separated by ";") runs just those cells; unset, every cell runs.
        if fault, let only = ProcessInfo.processInfo.environment["T8_ONLY"],
           !only.split(separator: ";").contains(where: { cell.testDescription == $0 }) { return nil }
        guard let net = await build(cell, radioTieOrder: radioTieOrder) else { return nil }
        let (world, alice, bob, node, timers) = (net.world, net.alice, net.bob, net.node, net.timers)
        let first = cell.first, second = cell.second
        let faultAt = world.elapsed
        let wallStart = ContinuousClock.now
        defer {
            print("WALL \(fault ? "" : "baseline ")\(cell.testDescription) \(ContinuousClock.now - wallStart) serialFoundOff \(MainSerial.timesFoundOff) longestUnseen \(world.activity.longestUnseen)")
        }
        /// Let `seconds` pass in steps of 5 s while within 240 s of the premise announce (the plan's step
        /// rule), `coarse` after it (the world never steps across a pending announce probe).
        func calm(_ seconds: Int, coarse: Int) async {
            var left = seconds
            while left > 0 {
                let size = min(left, Self.seconds(world.elapsed - faultAt) < 240 ? 5 : coarse)
                await world.advance(seconds: size, step: size)
                left -= size
            }
        }
        /// The window after the outcome, in which a duplicate or a late failure would show.
        func onceWindow() async { await calm(90, coarse: 15) }
        let marks = (alice: alice.controlMark, bob: bob.controlMark, links: alice.linkRequestMark,
                     asks: alice.routerLinkAskMark)
        let ups0 = (alice: alice.interfaceUps, bob: bob.interfaceUps)
        // The cost guard's radio media (frames are counted on these) and what alice spent so far.
        let radios = Set([first, second] + [nodeMedium(cell)].compactMap { $0 }).filter(\.isRadio)
        func spent() -> Measured.Cost {
            Measured.Cost(requests: alice.pathRequestsSent(for: bob.address, since: marks.alice),
                          full: alice.fullAnnouncesSent(since: marks.alice),
                          links: alice.linkRequestsSent(to: bob.address, since: marks.links),
                          announces: alice.announcesSent(since: marks.alice),
                          frames: radios.reduce(0) { $0 + world.framesWritten(by: alice, on: $1, since: faultAt) },
                          asks: alice.routerLinkAsks(to: bob.address, since: marks.asks))
        }
        /// A Resource's propagated copy goes to the node once: a second upload means the first
        /// transfer was given up while reference's would still be running.
        func checkOneUpload() {
            guard cell.size == .resource else { return }
            let uploads = alice.propagatedUploads(resources: true)
            check(uploads == 1, .uploads, cell, "the propagated copy was uploaded once: \(uploads)")
        }

        // The transition, up to the send.
        if fault {
            switch cell.transition {
            case nil:
                world.changeNetwork(alice)
            case .take?:
                await world.take(alice, offOf: first)
            case .silentRecently?, .comesBack?:
                world.silence(bob, on: first)
            case .silentLongAgo?:
                world.silence(bob, on: first)
                await world.advance(seconds: MessagingWorld.silentLifetime(first)!.goneBy + 5, step: 5)
            case .moved?:
                await world.putBack(bob, onto: second)
                await world.advance(seconds: 10, step: 5)
                await world.take(bob, offOf: first)
                await world.advance(seconds: 2)
            case .flapping?:
                // The first off window starts with the send.
                world.silence(bob, on: first)
            case .senderComesBack?, .senderFlapping?:
                // Alice's interface on the first goes down cleanly; it comes back after the send.
                await world.take(alice, offOf: first)
            }
        }
        switch cell.recipient {
        case .online: break
        case .asleepRegistered, .asleepUnregistered: await putToSleep(world, bob, closingHubSocket: true)
        case .off: await putToSleep(world, bob, closingHubSocket: false)
        }

        // The send.
        let mark = bob.arrivalMark
        let fallback = cell.recipient != .online
        let start = world.elapsed
        let hash = await send(cell.size, from: alice, to: bob, fallback: fallback)
        let bound = bound(cell, timers)
        let waitCap = min(3600, Int(bound * 2) + 120)
        // 2 s steps where Meshtastic LongFast is involved (8 s per fragment, its bounds are minutes),
        // else 1 s. Not on RNode: its driver's airtime sleep ends only at a step boundary, so a
        // coarser step stretches every packet to the step (measured: 4 s with 1 s steps, 8 s with 2 s).
        // A time is read to within its step, so a bound is compared with `took - step`.
        let usesMeshtastic = [first, second].contains { if case .meshtastic = $0 { true } else { false } }
        let step = usesMeshtastic ? 2 : 1
        let resolution = Double(step)
        // Fine steps up to the larger bound and its resolution; beyond it only a failing cell waits,
        // and a time read there fails its bound however coarsely it is read.
        let fineFor = Int(max(bound, timers.stored(cell.size, nodeMedium: nodeMedium(cell) ?? second,
                                                   pathWait: referencePathWait(cell)))) + step + 2
        func since(_ d: Duration) -> Double { seconds(d - start) }
        // When alice was first told it was delivered (sampled after every step from here on).
        var confirmedAt: Duration?
        // What reaching it cost, counted at that moment: alice's path requests for bob, both sides'
        // full announces, both sides' interface ups.
        var costAtConfirmation = (requests: 0, full: 0, ups: 0)
        var spentAtConfirmation = Measured.Cost()
        // When the node took it, and when the hub was first handed a packet for bob to push (sampled
        // the same way, so a time inside the flap loop is read where it happened).
        var storedAt: Duration?
        var pushedAt: Duration?
        func note() {
            if storedAt == nil, alice.outcomes(of: hash).contains(.acceptedByPropagationNode(hash)) { storedAt = world.elapsed }
            if pushedAt == nil, cell.recipient == .asleepRegistered, !world.pushedPackets(for: bob).isEmpty { pushedAt = world.elapsed }
            guard confirmedAt == nil, alice.outcomes(of: hash).contains(.confirmed(hash)) else { return }
            confirmedAt = world.elapsed
            costAtConfirmation = (alice.pathRequestsSent(for: bob.address, since: marks.alice),
                                  alice.fullAnnouncesSent(since: marks.alice),
                                  alice.interfaceUps - ups0.alice)
            spentAtConfirmation = spent()
        }
        // Registered and asleep: the phone's extension proves a pushed copy the moment it is pushed
        // (`MessagingWorld.extensionProves`), whenever that is, a flap loop included.
        var proofs = 0
        var attemptsAtPush = 0
        var confirmedByPush: Bool?
        func observe() async {
            note()
            guard cell.recipient == .asleepRegistered, cell.size == .tiny, pushedAt != nil, confirmedByPush == nil
            else { return }
            attemptsAtPush = alice.attemptsCounted(for: hash)
            proofs = await world.extensionProves(bob, world.pushedPackets(for: bob))
            // No virtual time passes: a confirmation now follows the pushed copy's receipt.
            confirmedByPush = alice.outcomes(of: hash).contains(.confirmed(hash))
        }
        if fault, cell.transition == .comesBack {
            await world.advance(seconds: 3)
            await observe()
            world.restore(bob, on: first)
        }
        if fault, cell.transition == .senderComesBack {
            await world.advance(seconds: 3)
            await observe()
            await world.putBack(alice, onto: first)
        }
        if fault, cell.transition == .flapping || cell.transition == .senderFlapping {
            // Off for 10 s, on for 10 s, three times; the send was at the start of the first off window.
            // Peer side: bob silenced and restored. Sender side: alice's interface taken and put back.
            let senderSide = cell.transition == .senderFlapping
            for second in 0..<60 {
                if second > 0, second % 10 == 0 {
                    let off = (second / 10) % 2 == 0
                    switch (senderSide, off) {
                    case (false, true): world.silence(bob, on: first)
                    case (false, false): world.restore(bob, on: first)
                    case (true, true): await world.take(alice, offOf: first)
                    case (true, false): await world.putBack(alice, onto: first)
                    }
                }
                await world.advance(seconds: 1)
                await observe()
            }
            if senderSide {
                if alice.port.taken.contains(first) { await world.putBack(alice, onto: first) }
            } else {
                world.restore(bob, on: first)
            }
        }

        switch cell.recipient {
        case .online:
            if !fault {
                // The baseline: counts after every second from the fault point, up to the cap.
                var series: [Measured.Cost] = []
                func sample() { series.append(spent()) }
                // Sampled every 5 s; a window reads the next sample at or after it (`at`), which
                // counts up to 5 s more of the baseline than the fault case had: lenient, never strict.
                sample()
                for _ in 0..<(baselineSeconds(timers) / 5 + 1) {
                    await world.advance(seconds: 5, step: 5)
                    for _ in 0..<5 { sample() }
                }
                await world.shutDown()
                return Measured(series: series)
            }
            let decided = await wait(world, upTo: waitCap, step: step, fineFor: fineFor, until: {
                note()
                let outcomes = alice.outcomes(of: hash)
                return outcomes.contains(.confirmed(hash)) || outcomes.contains(.failed(hash))
            })
            note()
            let took = decided ? confirmedAt.map(since) : nil
            let window = confirmedAt.map { seconds($0 - faultAt) } ?? 0
            // Counted up to the confirmation (the guard bounds what reaching it cost).
            let (requests, full, ups) = costAtConfirmation
            if ProcessInfo.processInfo.environment["T8_ONLY"] != nil {
                print("DEBUG \(cell.testDescription) alice: \(alice.controlLog(since: marks.alice))")
                print("DEBUG \(cell.testDescription) bob: \(bob.controlLog(since: marks.bob))")
                print("DEBUG \(cell.testDescription) events: \(alice.events.map { "\($0)" }.suffix(5))")
                print("DEBUG alice links: \(alice.store.state.endpoint.linkPlane.links.map { "\($0.linkID.prefix(4).hexString) \($0.destinationHash == bob.address ? "bob" : "other") \($0.status)" })")
                print("DEBUG alice proofs in: \(alice.proofsReceived.suffix(8))")
                print("DEBUG bob links: \(bob.store.state.endpoint.linkPlane.links.map { "\($0.linkID.prefix(4).hexString) \($0.status)" })")
                print("DEBUG alice router: \(String(describing: alice.store.state.router.directLinks[bob.address])) route \(String(describing: alice.store.state.endpoint.learned[bob.address]?.interfaceID))")
                for medium in [first, second] where medium.isRadio {
                    for (who, node) in [("alice", alice), ("bob", bob)] {
                        let frames = world.radioFrameTimes(of: node, on: medium).filter { $0.at >= start }
                        print("DEBUG \(who) \(medium.testDescription) frames: \(frames.map { "\($0.bytes)@\(Int(seconds($0.at - start)))" })")
                    }
                }
            }
            let media = bob.arrivalMedia(since: mark)
            await onceWindow()
            cellLine("CELL \(cell.testDescription) took \(took.map { String(format: "%.1f", $0) } ?? "never") bound \(String(format: "%.1f", bound)) outcomes \(alice.outcomes(of: hash).map(Self.name)) media \(media.map(\.testDescription).sorted()) inbox \(bob.inbox.count) requests \(requests) full \(full) ups \(ups) window \(Int(window)) links \(spentAtConfirmation.links) frames \(spentAtConfirmation.frames) attempts \(alice.attemptsCounted(for: hash)) unanswered \(alice.resourcesFailedUnanswered)")
            if TransitionKnownIssues.acceptedAsReference(cell) {
                // IS-20, ACCEPTED: reference does the same (see `TransitionKnownIssues.is20`). The cell
                // asserts that behaviour, so a change that departs from it is seen.
                check(alice.outcomes(of: hash) == [.failed(hash)], .accepted, cell,
                      "accepted (IS-20, reference does the same): alice is told it failed: \(alice.outcomes(of: hash).map(Self.name))")
                check(bob.inbox.isEmpty && media.isEmpty, .accepted, cell,
                      "accepted (IS-20, reference does the same): nothing reached bob: inbox \(bob.inbox.count), media \(media.map(\.testDescription).sorted())")
                await world.shutDown()
                return nil
            }
            check(alice.outcomes(of: hash) == [.confirmed(hash)], .outcome, cell,
                  "alice is told it was delivered, and nothing else: \(alice.outcomes(of: hash).map(Self.name))")
            check(bob.inbox.count == 1, .inbox, cell, "bob's inbox holds it once: \(bob.inbox.count)")
            let expectedMedia: String
            let mediaOK: Bool
            switch cell.transition {
            case .comesBack?, .flapping?, .senderComesBack?, .senderFlapping?:
                // Both reach bob again: the retry goes on whichever route alice holds then (the held
                // first, LXMRouter.py:3137-3141, or one a newer announce or answer moved to the
                // second), and a link request may reach bob on one medium whose link then fails.
                // What may not happen: a medium that is neither, or nothing at all.
                expectedMedia = "the first or the second (\(first.testDescription), \(second.testDescription))"
                mediaOK = !media.isEmpty && media.isSubset(of: [first, second])
            default:
                expectedMedia = "{\(second.testDescription)}"
                mediaOK = media == [second]
            }
            check(mediaOK, .medium, cell, "it arrived by \(expectedMedia): \(media.map(\.testDescription).sorted())")
            // IS-26, ACCEPTED (reference does the same): the bound holds reference's advertisement
            // schedule into a half-open link (`TransitionKnownIssues.is26`), only in a run that met one
            // (ruling S20).
            let halfOpen = TransitionKnownIssues.halfOpenHappened(cell, alice)
            let timeBound = TransitionKnownIssues.halfOpenAdvertisement(cell) && !halfOpen
                ? bound - TransitionKnownIssues.is26Schedule : bound
            check((took ?? .infinity) - resolution <= timeBound, halfOpen ? .accepted : .bound, cell,
                  "\(halfOpen ? "accepted (IS-26, reference does the same, its advertisement schedule in the bound): " : "")confirmed within \(String(format: "%.1f", timeBound)) s of the send: \(took.map { String(format: "%.1f", $0) } ?? "never")")
            // A tie cell: exactly what it does under this order (`TransitionTieCells`).
            if let tie = TransitionTieCells.expectation(cell, radioTieOrder) {
                TransitionTieCells.checked.insert("\(cell.testDescription)|\(radioTieOrder.rawValue)")
                let attempts = alice.attemptsCounted(for: hash)
                // Exact, not "within": the other order's mode is faster in some cells, and an upper
                // bound alone let it pass for the slower mode's expectation (fix round 2, mutation H1).
                check(abs((took ?? .infinity) - tie.took) < 0.001 && requests == tie.requests
                          && (tie.attempts == nil || attempts == tie.attempts), .tieOrder, cell,
                      "tie order \(radioTieOrder.rawValue): confirmed at \(String(format: "%.1f", tie.took)) s with \(tie.requests) requests\(tie.attempts.map { " and \($0) attempts" } ?? ""): took \(took.map { String(format: "%.1f", $0) } ?? "never"), \(requests) requests, \(attempts) attempts")
            }
            // Cost guard: against the same cell with no fault.
            let key = "\(first.testDescription)|\(second.testDescription)|\(cell.size.rawValue)|\(radioTieOrder.rawValue)"
            var baseline = baselines[key]
            if baseline == nil {
                baseline = await run(TransitionCell(first: first, second: second, transition: .silentRecently,
                                                    recipient: .online, size: cell.size), fault: false,
                                     radioTieOrder: radioTieOrder)
                if let baseline { baselines[key] = baseline }
            }
            if let baseline, let took {
                let base = baseline.at(window)
                let debounce = referenceDebounce(cell)
                let pathWait = referencePathWait(cell)
                let schedule = referenceRequests(took: took, debounce: debounce, pathWait: pathWait,
                                                 rediscovers: cell.size == .tiny)
                let allowed = base.requests + schedule
                check(requests <= allowed, .requests, cell,
                      "path requests for bob \(requests) ≤ no-fault \(base.requests) over the same \(Int(window)) s + \(schedule) (reference's schedule over \(Int(took)) s: one per \(String(format: "%.1f", debounce)) s debounce\(cell.size == .tiny ? ", and one rediscovery \(String(format: "%.1f", pathWait)) s after the last" : ""))")
                let allowedAnnounces = base.full + ups
                check(full <= allowedAnnounces, .announces, cell,
                      "full announces \(full) ≤ no-fault \(base.full) over the same \(Int(window)) s + \(ups) of alice's interface ups (one host announce each)")
                // Link churn, two ways. Each link the router asks for is one link request (a second
                // means links multiplied below the router); and the router holds one link to bob at a
                // time and asks for the next only after the last failed, at most once per
                // establishment timeout or retry wait, the shorter.
                let spent = spentAtConfirmation
                check(spent.links <= spent.asks + 1, .links, cell,
                      "link requests to bob \(spent.links) ≤ the router's \(spent.asks) asks + 1 (one link request per ask)")
                let spacing = [timers.establishFirst, timers.establishSecond, timers.retryFirst, timers.retrySecond].min()!
                let allowedAsks = base.asks + Int(took / spacing) + 1
                check(spent.asks <= allowedAsks, .links, cell,
                      "link requests: the router asked for \(spent.asks) links to bob ≤ no-fault \(base.asks) + ⌊\(Int(took))/\(String(format: "%.1f", spacing))⌋ + 1 (one link at a time)")
                // Frames are printed on the CELL line, not bounded here: an allowance relative to the
                // no-fault run moves with it, and no production mutation tried (a 2 s keepalive, two
                // links per request) failed one before it failed the outcome (fix round 1 report).
            }
            await world.shutDown()
            return nil

        case .asleepRegistered where cell.size == .tiny:
            await world.settle()
            await observe()
            var waited = 0
            while pushedAt == nil, waited < waitCap {
                let size = waited < fineFor ? step : max(step, 5)
                await world.advance(seconds: size, step: size)
                waited += size
                await observe()
            }
            let pushed = pushedAt != nil
            let took = pushedAt.map(since)
            cellLine("CELL \(cell.testDescription) pushed \(took.map { String(format: "%.1f", $0) } ?? "never") bound \(String(format: "%.1f", bound)) outcomes \(alice.outcomes(of: hash).map(Self.name))")
            check(pushed, .pushed, cell, "the hub was handed a packet for bob to push")
            check((took ?? .infinity) - resolution <= bound, .bound, cell,
                  "pushed within \(String(format: "%.1f", bound)) s: \(took.map { String(format: "%.1f", $0) } ?? "never")")
            // The phone's notification service extension proved the pushed copy when it was pushed,
            // and the hub routed the proof back (`observe`, `MessagingWorld.extensionProves`). No
            // virtual time passed between, so a confirmation then followed that copy's receipt.
            check(confirmedByPush == true, .pushProof, cell,
                  "alice is told it was delivered by the extension's proof of the pushed copy (\(proofs) proved, attempt \(attemptsAtPush)), before any retry: \(alice.outcomes(of: hash).map(Self.name))")
            await wake(world, bob, pushed: world.pushedPackets(for: bob, includingLinkRequests: true))
            // No virtual time has passed since the pushed packets were handed in, so nothing else
            // (a retry over a medium coming back) can have delivered it yet.
            let byPush = bob.inbox.count
            if ProcessInfo.processInfo.environment["T8_ONLY"] != nil {
                print("DEBUG push: bob hub slot at injection \(String(describing: bob.store.state.endpoint.tcpClients[id: bob.relaySlotID]?.interface.status)) alice attempts \(alice.attemptsCounted(for: hash)) pending \(alice.store.state.router.pendingDeliveries.keys.filter { $0.messageHash == hash }.map { "\($0.leg)" })")
            }
            await wait(world, upTo: 60, until: { alice.outcomes(of: hash).contains(.confirmed(hash)) })
            if ProcessInfo.processInfo.environment["T8_ONLY"] != nil {
                print("DEBUG push after: alice proofs \(alice.proofsReceived.suffix(4)) pending \(alice.store.state.router.pendingDeliveries.keys.filter { $0.messageHash == hash }.map { "\($0.leg)" }) events \(alice.outcomes(of: hash).map(Self.name))")
            }
            await onceWindow()
            check(byPush == 1, .medium, cell, "the hub's push delivered it, before any medium came back: \(byPush)")
            check(bob.inbox.count == 1, .inbox, cell, "once: \(bob.inbox.count)")
            check(alice.outcomes(of: hash).contains(.confirmed(hash)) && !alice.outcomes(of: hash).contains(.failed(hash)),
                  .outcome, cell, "alice is told it was delivered, never failed: \(alice.outcomes(of: hash).map(Self.name))")
            await world.shutDown()
            return nil

        case .asleepRegistered, .asleepUnregistered, .off:
            let node = node!
            let decided = await wait(world, upTo: waitCap, step: step, fineFor: fineFor, until: {
                note()
                return !alice.outcomes(of: hash).isEmpty
            })
            note()
            let took = decided ? storedAt.map(since) : nil
            let storedBound = timers.stored(cell.size, nodeMedium: nodeMedium(cell)!, pathWait: referencePathWait(cell))
            // Link requests to bob and to the node, up to the outcome.
            let linksToStore = alice.linkRequestsSent(since: marks.links)
            cellLine("CELL \(cell.testDescription) stored \(took.map { String(format: "%.1f", $0) } ?? "never") bound \(String(format: "%.1f", storedBound)) outcomes \(alice.outcomes(of: hash).map(Self.name)) storedCount \(node.storedCount) links \(linksToStore) frames \(spent().frames)")
            check(took != nil, .stored, cell, "the node took it: \(alice.outcomes(of: hash).map(Self.name))")
            check((took ?? .infinity) - resolution <= storedBound, .bound, cell,
                  "stored within \(String(format: "%.1f", storedBound)) s: \(took.map { String(format: "%.1f", $0) } ?? "never")")
            if let took {
                // Each link the router asked for (to bob or the node) is one link request; two more
                // allowed for links opened outside the router (none expected).
                let asks = alice.routerLinkAsks(since: marks.asks)
                check(linksToStore <= asks + 2, .links, cell,
                      "link requests \(linksToStore) ≤ the router's \(asks) asks + 2 (one link request per ask)")
                // Frames are printed on the CELL line, not bounded (see the header).
            }
            if cell.recipient == .off {
                // Past the delivery copy's last attempt (six opportunistic attempts, LXMRouter.py:3108;
                // five link establishments) on the slowest medium.
                let watch = Int(6 * (max(timers.retryFirst, timers.retrySecond) + max(timers.establishFirst, timers.establishSecond)
                                     + TransitionTimers.pass)) + 60
                await calm(watch, coarse: 60)
                check(!alice.outcomes(of: hash).contains(.failed(hash)) && alice.outcomes(of: hash).contains(.acceptedByPropagationNode(hash)),
                      .neverFailed, cell, "never failed: \(alice.outcomes(of: hash).map(Self.name))")
                check(node.storedCount == 1, .outcome, cell, "stored on the node once: \(node.storedCount)")
                check(bob.inbox.isEmpty, .inbox, cell, "nothing reached bob's phone, which is off: \(bob.inbox.count)")
                checkOneUpload()
            } else {
                await wake(world, bob, pushed: cell.recipient == .asleepRegistered
                           ? world.pushedPackets(for: bob, includingLinkRequests: true) : [])
                await bob.sync()
                let collected = await wait(world, upTo: 900, fineFor: 120, until: { bob.inbox.count >= 1 })
                if ProcessInfo.processInfo.environment["T8_ONLY"] != nil {
                    print("DEBUG collect: bob sent \(bob.controlLog(since: marks.bob).suffix(12)) path to node \(String(describing: bob.store.state.endpoint.learned[node.address]?.interfaceID)) sync \(bob.syncReports.suffix(4)) stored \(node.storedCount) served \(node.servedCount)")
                }
                await onceWindow()
                cellLine("CELL \(cell.testDescription) collected \(collected) inbox \(bob.inbox.map(\.method)) outcomes \(alice.outcomes(of: hash).map(Self.name)) storedCount \(node.storedCount)")
                check(collected, .collected, cell, "bob gets it after he wakes")
                check(bob.inbox.count == 1, .inbox, cell, "once: \(bob.inbox.map(\.method))")
                check(!alice.outcomes(of: hash).contains(.failed(hash)), .neverFailed, cell,
                      "never failed: \(alice.outcomes(of: hash).map(Self.name))")
                check(node.storedCount == 1, .outcome, cell, "stored on the node once: \(node.storedCount)")
                checkOneUpload()
            }
            await world.shutDown()
            return nil
        }
    }

    /// A burst's bound: the largest single-message bound of its sizes (the copies are sent together
    /// and recover together, `bound`), plus each further copy's own airtime on the second medium: its
    /// `deliver` less the path request, the answer and the pass, which the copies share. The sizes are
    /// listed largest first (`BurstKind.sizes`), so the further copies are the rest.
    static func burstBound(_ burst: BurstCell, _ timers: TransitionTimers) -> Double {
        let sizes = burst.kind.sizes
        let largest = sizes.map { bound(burst.cell($0), timers) }.max() ?? 0
        let shared = TransitionTimers.air(burst.second, [TransitionTimers.pathRequest, TransitionTimers.announce])
            + TransitionTimers.pass
        return largest + sizes.dropFirst().map { TransitionTimers.deliver(burst.second, $0) - shared }.reduce(0, +)
    }

    /// Run one burst cell: alice sends every message of the burst to bob at once, right after the
    /// transition. Asserts each message's outcome (a link copy of an IS-20 cell is accepted as failed,
    /// as its single-message cell is), bob's inbox once each, the medium, a bound, and the requests
    /// guard: alice's path requests for bob from the send to the last outcome ≤ ⌈took/debounce⌉ + 1,
    /// with NO no-fault allowance (reference asks once per destination per window however many copies
    /// want the path, LXMRouter.py:1986-1999; the window is `referenceDebounce`).
    static func runBurst(_ burst: BurstCell) async {
        if let only = ProcessInfo.processInfo.environment["T8_ONLY"],
           !only.split(separator: ";").contains(where: { burst.testDescription == $0 }) { return }
        let name = burst.testDescription
        let sizes = burst.kind.sizes
        // Built as its largest size's cell: the premise and the timers do not depend on the size.
        guard let net = await build(burst.cell(sizes[0]), radioTieOrder: .processDefault) else { return }
        let (world, alice, bob, timers) = (net.world, net.alice, net.bob, net.timers)
        let first = burst.first, second = burst.second
        let wallStart = ContinuousClock.now
        defer { print("WALL \(name) \(ContinuousClock.now - wallStart)") }
        switch burst.transition {
        case .take:
            await world.take(alice, offOf: first)
        case .silentRecently:
            world.silence(bob, on: first)
        default:
            Issue.record("a burst cell crosses take and silentRecently only: \(name)")
            await world.shutDown()
            return
        }
        let mark = bob.arrivalMark
        let control = alice.controlMark
        let start = world.elapsed
        var hashes: [Data] = []
        for (index, size) in sizes.enumerated() {
            // Distinct texts: identical content sent in the same second is one message (one hash).
            if size == .tiny {
                hashes.append(await alice.send("hi \(index + 1)", to: bob, fallbackToPropagation: false))
            } else {
                hashes.append(await send(size, from: alice, to: bob, fallback: false))
            }
        }
        // IS-20, accepted: the copies of a burst whose link copy's single-message cell asserts
        // reference's failure (see the assertions below).
        let accepted = sizes.map { TransitionKnownIssues.acceptedAsReference(burst.cell($0)) }
        let bound = burstBound(burst, timers)
        let usesMeshtastic = [first, second].contains { if case .meshtastic = $0 { true } else { false } }
        let step = usesMeshtastic ? 2 : 1
        let resolution = Double(step)
        let waitCap = min(3600, Int(bound * 2) + 120)
        var decidedAt: Duration?
        var requests = 0
        // When each of alice's path requests for bob was first seen (sampled after every step, so
        // each time is read to within the step).
        var requestTimes: [Duration] = []
        let decided = await wait(world, upTo: waitCap, step: step, fineFor: Int(bound) + step + 2, until: {
            let sent = alice.pathRequestKinds(for: bob.address, since: control).count
            while requestTimes.count < sent { requestTimes.append(world.elapsed) }
            let all = hashes.allSatisfy { hash in
                let outcomes = alice.outcomes(of: hash)
                return outcomes.contains(.confirmed(hash)) || outcomes.contains(.failed(hash))
            }
            if all, decidedAt == nil {
                decidedAt = world.elapsed
                requests = alice.pathRequestsSent(for: bob.address, since: control)
            }
            return all
        })
        let took = decided ? decidedAt.map { seconds($0 - start) } : nil
        if !decided { requests = alice.pathRequestsSent(for: bob.address, since: control) }
        if ProcessInfo.processInfo.environment["T8_ONLY"] != nil {
            print("DEBUG \(name) alice: \(alice.controlLog(since: control))")
            print("DEBUG \(name) confirmed at: \(hashes.map { alice.outcomes(of: $0).map(Self.name) })")
            for medium in [first, second] where medium.isRadio {
                for (who, node) in [("alice", alice), ("bob", bob)] {
                    let frames = world.radioFrameTimes(of: node, on: medium).filter { $0.at >= start }
                    print("DEBUG \(who) \(medium.testDescription) frames: \(frames.map { "\($0.bytes)@\(Int(seconds($0.at - start)))" })")
                }
            }
        }
        let media = bob.arrivalMedia(since: mark)
        for _ in 0..<18 { await world.advance(seconds: 5, step: 5) }
        let debounce = referenceDebounce(burst.cell(.tiny))
        cellLine("CELL \(name) took \(took.map { String(format: "%.1f", $0) } ?? "never") bound \(String(format: "%.1f", bound)) outcomes \(hashes.map { alice.outcomes(of: $0).map(Self.name) }) media \(media.map(\.testDescription).sorted()) inbox \(bob.inbox.count) requests \(requests) debounce \(debounce)")
        if accepted.contains(true) {
            // IS-20, accepted, and the tiny copy with it: the link copy's park asked for the path
            // within the wait, so at its third attempt the tiny copy waits for that answer and keeps
            // the path instead of dropping it (LXMFRouter.swift:1257-1263; reference does the same,
            // LXMRouter.py:3125-3126, `path_request_pending`), and the answer keeps the dead route
            // (Transport.swift:1906-1911). Every copy goes into the dead route, as reference's would.
            for (index, hash) in hashes.enumerated() {
                let outcomes = alice.outcomes(of: hash)
                check(outcomes == [.failed(hash)], .accepted, name,
                      "accepted (IS-20, reference does the same): alice is told message \(index + 1) (\(sizes[index].label)) failed: \(outcomes.map(Self.name))")
            }
            check(bob.inbox.isEmpty && media.isEmpty, .accepted, name,
                  "accepted (IS-20, reference does the same): nothing reached bob: inbox \(bob.inbox.count), media \(media.map(\.testDescription).sorted())")
        } else {
            for (index, hash) in hashes.enumerated() {
                let outcomes = alice.outcomes(of: hash)
                check(outcomes == [.confirmed(hash)], .outcome, name,
                      "alice is told it was delivered, and nothing else: message \(index + 1) (\(sizes[index].label)): \(outcomes.map(Self.name))")
            }
            check(bob.inbox.count == hashes.count, .inbox, name,
                  "bob's inbox holds it once (each message): \(bob.inbox.count) for \(hashes.count)")
            check(media == [second], .medium, name,
                  "it arrived by {\(second.testDescription)}: \(media.map(\.testDescription).sorted())")
            check((took ?? .infinity) - resolution <= bound, .bound, name,
                  "confirmed within \(String(format: "%.1f", bound)) s of the send (every message): \(took.map { String(format: "%.1f", $0) } ?? "never")")
        }
        if let took {
            let allowed = Int((took / debounce).rounded(.up)) + 1
            check(requests <= allowed, .requests, name,
                  "path requests for bob \(requests) ≤ ⌈\(String(format: "%.1f", took))/\(String(format: "%.1f", debounce))⌉ + 1 = \(allowed) (reference's debounce: one per window, however many copies ask; no no-fault allowance)")
        }
        // The count above admits a bunch: three requests in the same second pass it whenever took
        // is over 2 windows (a 20 s recovery on TCP allows 4). Reference's rule is per window, and
        // the window depends on the later request of a pair: a debounced `request_path` asks only
        // when the last request is `referenceDebounce` old (LXMRouter.py:1986-1999); a rediscovery
        // calls `RNS.Transport.request_path` directly (:3133), gated only by `path_request_pending`,
        // whose window is `path_request_wait()` (:2001-2005, :1978-1979; `referencePathWait`). Both
        // record their time (:1995, :3129). Times are read to within the step.
        let kinds = alice.pathRequestKinds(for: bob.address, since: control)
        let pathWait = referencePathWait(burst.cell(.tiny))
        let gaps = zip(requestTimes.dropFirst(), requestTimes).map { seconds($0 - $1) }
        let required = gaps.indices.map { i in kinds.indices.contains(i + 1) && kinds[i + 1] ? pathWait : debounce }
        let spaced = zip(gaps, required).allSatisfy { $0 + resolution >= $1 }
        check(spaced, .spacing, name,
              "request spacing: consecutive path requests for bob at least a reference window apart (\(String(format: "%.1f", debounce)) s, or \(String(format: "%.1f", pathWait)) s before a rediscovery): gaps \(gaps.map { String(format: "%.0f", $0) }) s against \(required.map { String(format: "%.0f", $0) }) s, at \(requestTimes.map { String(format: "%.0f", seconds($0 - start)) }) s, rediscovery \(kinds)")
        await world.shutDown()
    }

    static func name(_ event: MessagingEvent) -> String {
        switch event {
        case .received: "received"
        case .confirmed: "confirmed"
        case .acceptedByPropagationNode: "stored"
        case .failed: "failed"
        case .rejected: "rejected"
        case .cancelled: "cancelled"
        }
    }
}

// MARK: - Suites, three per first medium (so they can run as separate processes)
//
// Ruling S21 (Task 11c): one suite per first medium took up to 79 min with all nine running at once,
// so each first medium's rows are split by recipient into three suites of about the same length:
// `…Online` (online cells, their no-fault baselines and the burst rows), `…Asleep` (asleep, registered
// or not) and `…Off`. No cell was dropped or moved between media: `everyCellRunsInExactlyOneSuite`
// checks the parts against the full lists. A suite name is its medium's old name plus the part, so
// `--filter InterfaceTransitionsFromHub` still runs all of the hub's rows (three suites), and
// `--filter InterfaceTransitionsFromHubOff` one of them.
//
// Every matrix suite is comprehensive (`.comprehensive`, docs/comprehensive-tests.md): a plain
// `swift test` lists them as skipped, and `RETICA_COMPREHENSIVE=1` (set by
// `Scripts/transition-matrix/run.sh` and `Scripts/comprehensive/run.sh`) runs them. The cells that are
// the one scenario of a fixed regression run in the main run too, in `InterfaceTransitionRegressionCells`.

@Suite(.comprehensive, .tags(.comprehensive), .timeLimit(.minutes(15))) @MainActor struct InterfaceTransitionsFromHubOnline {
    @Test(arguments: TransitionMatrix.cells(first: .hub, .online))
    func transition(_ cell: TransitionCell) async { await TransitionScenario.run(cell) }

    @Test(arguments: TransitionMatrix.burstCells(first: .hub))
    func burst(_ cell: BurstCell) async { await TransitionScenario.runBurst(cell) }
}

@Suite(.comprehensive, .tags(.comprehensive), .timeLimit(.minutes(15))) @MainActor struct InterfaceTransitionsFromHubAsleep {
    @Test(arguments: TransitionMatrix.cells(first: .hub, .asleep))
    func transition(_ cell: TransitionCell) async { await TransitionScenario.run(cell) }
}

@Suite(.comprehensive, .tags(.comprehensive), .timeLimit(.minutes(15))) @MainActor struct InterfaceTransitionsFromHubOff {
    @Test(arguments: TransitionMatrix.cells(first: .hub, .off))
    func transition(_ cell: TransitionCell) async { await TransitionScenario.run(cell) }
}

@Suite(.comprehensive, .tags(.comprehensive), .timeLimit(.minutes(15))) @MainActor struct InterfaceTransitionsFromUplinkOnline {
    @Test(arguments: TransitionMatrix.cells(first: .uplink, .online))
    func transition(_ cell: TransitionCell) async { await TransitionScenario.run(cell) }

    @Test(arguments: TransitionMatrix.burstCells(first: .uplink))
    func burst(_ cell: BurstCell) async { await TransitionScenario.runBurst(cell) }
}

@Suite(.comprehensive, .tags(.comprehensive), .timeLimit(.minutes(15))) @MainActor struct InterfaceTransitionsFromUplinkAsleep {
    @Test(arguments: TransitionMatrix.cells(first: .uplink, .asleep))
    func transition(_ cell: TransitionCell) async { await TransitionScenario.run(cell) }
}

@Suite(.comprehensive, .tags(.comprehensive), .timeLimit(.minutes(15))) @MainActor struct InterfaceTransitionsFromUplinkOff {
    @Test(arguments: TransitionMatrix.cells(first: .uplink, .off))
    func transition(_ cell: TransitionCell) async { await TransitionScenario.run(cell) }
}

@Suite(.comprehensive, .tags(.comprehensive), .timeLimit(.minutes(15))) @MainActor struct InterfaceTransitionsFromLANOnline {
    @Test(arguments: TransitionMatrix.cells(first: .lan, .online))
    func transition(_ cell: TransitionCell) async { await TransitionScenario.run(cell) }

    @Test(arguments: TransitionMatrix.burstCells(first: .lan))
    func burst(_ cell: BurstCell) async { await TransitionScenario.runBurst(cell) }
}

@Suite(.comprehensive, .tags(.comprehensive), .timeLimit(.minutes(15))) @MainActor struct InterfaceTransitionsFromLANAsleep {
    @Test(arguments: TransitionMatrix.cells(first: .lan, .asleep))
    func transition(_ cell: TransitionCell) async { await TransitionScenario.run(cell) }
}

@Suite(.comprehensive, .tags(.comprehensive), .timeLimit(.minutes(15))) @MainActor struct InterfaceTransitionsFromLANOff {
    @Test(arguments: TransitionMatrix.cells(first: .lan, .off))
    func transition(_ cell: TransitionCell) async { await TransitionScenario.run(cell) }
}

@Suite(.comprehensive, .tags(.comprehensive), .timeLimit(.minutes(15))) @MainActor struct InterfaceTransitionsFromTCPServerOnline {
    @Test(arguments: TransitionMatrix.cells(first: .tcpServer, .online))
    func transition(_ cell: TransitionCell) async { await TransitionScenario.run(cell) }

    @Test(arguments: TransitionMatrix.burstCells(first: .tcpServer))
    func burst(_ cell: BurstCell) async { await TransitionScenario.runBurst(cell) }
}

@Suite(.comprehensive, .tags(.comprehensive), .timeLimit(.minutes(15))) @MainActor struct InterfaceTransitionsFromTCPServerAsleep {
    @Test(arguments: TransitionMatrix.cells(first: .tcpServer, .asleep))
    func transition(_ cell: TransitionCell) async { await TransitionScenario.run(cell) }
}

@Suite(.comprehensive, .tags(.comprehensive), .timeLimit(.minutes(15))) @MainActor struct InterfaceTransitionsFromTCPServerOff {
    @Test(arguments: TransitionMatrix.cells(first: .tcpServer, .off))
    func transition(_ cell: TransitionCell) async { await TransitionScenario.run(cell) }
}

@Suite(.comprehensive, .tags(.comprehensive), .timeLimit(.minutes(15))) @MainActor struct InterfaceTransitionsFromBLEOnline {
    @Test(arguments: TransitionMatrix.cells(first: .ble, .online))
    func transition(_ cell: TransitionCell) async { await TransitionScenario.run(cell) }

    @Test(arguments: TransitionMatrix.burstCells(first: .ble))
    func burst(_ cell: BurstCell) async { await TransitionScenario.runBurst(cell) }
}

@Suite(.comprehensive, .tags(.comprehensive), .timeLimit(.minutes(15))) @MainActor struct InterfaceTransitionsFromBLEAsleep {
    @Test(arguments: TransitionMatrix.cells(first: .ble, .asleep))
    func transition(_ cell: TransitionCell) async { await TransitionScenario.run(cell) }
}

@Suite(.comprehensive, .tags(.comprehensive), .timeLimit(.minutes(15))) @MainActor struct InterfaceTransitionsFromBLEOff {
    @Test(arguments: TransitionMatrix.cells(first: .ble, .off))
    func transition(_ cell: TransitionCell) async { await TransitionScenario.run(cell) }
}

@Suite(.comprehensive, .tags(.comprehensive), .timeLimit(.minutes(15))) @MainActor struct InterfaceTransitionsFromMeshtasticOnline {
    @Test(arguments: TransitionMatrix.cells(first: .meshtastic(preset: .longFast), .online))
    func transition(_ cell: TransitionCell) async { await TransitionScenario.run(cell) }

    @Test(arguments: TransitionMatrix.burstCells(first: .meshtastic(preset: .longFast)))
    func burst(_ cell: BurstCell) async { await TransitionScenario.runBurst(cell) }
}

@Suite(.comprehensive, .tags(.comprehensive), .timeLimit(.minutes(15))) @MainActor struct InterfaceTransitionsFromMeshtasticAsleep {
    @Test(arguments: TransitionMatrix.cells(first: .meshtastic(preset: .longFast), .asleep))
    func transition(_ cell: TransitionCell) async { await TransitionScenario.run(cell) }
}

@Suite(.comprehensive, .tags(.comprehensive), .timeLimit(.minutes(15))) @MainActor struct InterfaceTransitionsFromMeshtasticOff {
    @Test(arguments: TransitionMatrix.cells(first: .meshtastic(preset: .longFast), .off))
    func transition(_ cell: TransitionCell) async { await TransitionScenario.run(cell) }
}

@Suite(.comprehensive, .tags(.comprehensive), .timeLimit(.minutes(15))) @MainActor struct InterfaceTransitionsFromRNodeOnline {
    @Test(arguments: TransitionMatrix.cells(first: .rnode, .online))
    func transition(_ cell: TransitionCell) async { await TransitionScenario.run(cell) }

    @Test(arguments: TransitionMatrix.burstCells(first: .rnode))
    func burst(_ cell: BurstCell) async { await TransitionScenario.runBurst(cell) }
}

@Suite(.comprehensive, .tags(.comprehensive), .timeLimit(.minutes(15))) @MainActor struct InterfaceTransitionsFromRNodeAsleep {
    @Test(arguments: TransitionMatrix.cells(first: .rnode, .asleep))
    func transition(_ cell: TransitionCell) async { await TransitionScenario.run(cell) }
}

@Suite(.comprehensive, .tags(.comprehensive), .timeLimit(.minutes(15))) @MainActor struct InterfaceTransitionsFromRNodeOff {
    @Test(arguments: TransitionMatrix.cells(first: .rnode, .off))
    func transition(_ cell: TransitionCell) async { await TransitionScenario.run(cell) }
}

@Suite(.comprehensive, .tags(.comprehensive), .timeLimit(.minutes(15))) @MainActor struct InterfaceTransitionsFromMeshCoreOnline {
    @Test(arguments: TransitionMatrix.cells(first: .meshCore, .online))
    func transition(_ cell: TransitionCell) async { await TransitionScenario.run(cell) }

    @Test(arguments: TransitionMatrix.burstCells(first: .meshCore))
    func burst(_ cell: BurstCell) async { await TransitionScenario.runBurst(cell) }
}

@Suite(.comprehensive, .tags(.comprehensive), .timeLimit(.minutes(15))) @MainActor struct InterfaceTransitionsFromMeshCoreAsleep {
    @Test(arguments: TransitionMatrix.cells(first: .meshCore, .asleep))
    func transition(_ cell: TransitionCell) async { await TransitionScenario.run(cell) }
}

@Suite(.comprehensive, .tags(.comprehensive), .timeLimit(.minutes(15))) @MainActor struct InterfaceTransitionsFromMeshCoreOff {
    @Test(arguments: TransitionMatrix.cells(first: .meshCore, .off))
    func transition(_ cell: TransitionCell) async { await TransitionScenario.run(cell) }
}

@Suite(.comprehensive, .tags(.comprehensive), .timeLimit(.minutes(15))) @MainActor struct InterfaceTransitionsChangeNetworkOnline {
    @Test(arguments: TransitionMatrix.changeNetworkCells(.online))
    func transition(_ cell: TransitionCell) async { await TransitionScenario.run(cell) }
}

@Suite(.comprehensive, .tags(.comprehensive), .timeLimit(.minutes(15))) @MainActor struct InterfaceTransitionsChangeNetworkAsleep {
    @Test(arguments: TransitionMatrix.changeNetworkCells(.asleep))
    func transition(_ cell: TransitionCell) async { await TransitionScenario.run(cell) }
}

@Suite(.comprehensive, .tags(.comprehensive), .timeLimit(.minutes(15))) @MainActor struct InterfaceTransitionsChangeNetworkOff {
    @Test(arguments: TransitionMatrix.changeNetworkCells(.off))
    func transition(_ cell: TransitionCell) async { await TransitionScenario.run(cell) }
}

@Suite(.worldExclusive(minutes: 5)) @MainActor struct InterfaceTransitionMatrixTests {
    /// The header table is the one these parameter lists generate.
    @Test func theHeaderTableIsTheMatrix() throws {
        let source = try String(contentsOfFile: #filePath, encoding: .utf8)
        let lines = source.components(separatedBy: "\n")
        let begin = try #require(lines.firstIndex(of: "// MATRIX-BEGIN"))
        let end = try #require(lines.firstIndex(of: "// MATRIX-END"))
        let inFile = lines[(begin + 1)..<end].map { $0.hasPrefix("// ") ? String($0.dropFirst(3)) : String($0.dropFirst(2)) }
        let generated = TransitionMatrix.table()
        if inFile != generated {
            print("MATRIX-TABLE-BEGIN")
            for line in generated { print(line.isEmpty ? "//" : "// " + line) }
            print("MATRIX-TABLE-END")
        }
        #expect(inFile == generated, "the header table is stale: paste the MATRIX-TABLE block printed above")
    }

    /// Ruling S21: splitting the suites dropped no cell and ran none twice. The parts of each first
    /// medium (and of changeNetwork) together are its full list, each cell in exactly one part.
    @Test func everyCellRunsInExactlyOneSuite() {
        for first in TransitionMatrix.media {
            let parts = TransitionMatrix.Part.allCases.map { TransitionMatrix.cells(first: first, $0) }
            let joined = parts.flatMap { $0 }
            #expect(joined.count == TransitionMatrix.cells(first: first).count, "\(first.testDescription): \(joined.count) in the parts")
            #expect(Set(joined) == Set(TransitionMatrix.cells(first: first)), "\(first.testDescription): the parts are its cells")
            #expect(parts.allSatisfy { !$0.isEmpty }, "\(first.testDescription): no part is empty")
        }
        let parts = TransitionMatrix.Part.allCases.map { TransitionMatrix.changeNetworkCells($0) }
        let joined = parts.flatMap { $0 }
        #expect(joined.count == TransitionMatrix.changeNetworkCells().count)
        #expect(Set(joined) == Set(TransitionMatrix.changeNetworkCells()))
        #expect(parts.allSatisfy { !$0.isEmpty })
    }

    /// Review N-1 (fix round 2 of Task 11c): a cell whose result depends on which of two radio frames
    /// alice wrote at the same instant is carried first is asserted under EACH tie order, in one
    /// process, whatever `T8_RADIO_TIE_ORDER` the matrix run uses (`TransitionTieCells`). Each run must
    /// reach its order's check (a failed premise would skip it).
    @Test(.comprehensive, .tags(.comprehensive), arguments: RadioTieOrder.allCases)
    func everyTieCellIsAssertedUnderEachRadioTieOrder(_ order: RadioTieOrder) async {
        let cells = TransitionTieCells.cells
        #expect(cells.count == TransitionTieCells.table.count, "every tie cell names a matrix cell that runs")
        for cell in cells {
            await TransitionScenario.run(cell, radioTieOrder: order)
            #expect(TransitionTieCells.checked.contains("\(cell.testDescription)|\(order.rawValue)"),
                    "\(cell.testDescription) reached its \(order.rawValue) check")
        }
    }

    /// The MeshCore pairing row: bob sends to alice right after the two are introduced on MeshCore
    /// alone. Bob has no path to alice then (her introduction announce falls within 600 s of her
    /// launch announce, which bob was not yet online to hear, and the limiter drops it,
    /// MeshCoreAnnounceLimiter.swift:86-90). The send asks at once (LXMRouter.py:2105-2108); alice's
    /// answer to a request she heard passes the limiter (`answering`, :87), and the message goes.
    /// Bound: the request and the answer on the air, a pass, the message and its proof.
    @Test(.comprehensive, .tags(.comprehensive)) func bobSendsRightAfterPairingOnMeshCore() async throws {
        let world = MessagingWorld()
        let alice = world.messenger("alice", on: [.meshCore], reconnectingUplinks: true)
        let bob = world.messenger("bob", on: [.meshCore], reconnectingUplinks: true)
        await TransitionScenario.bringOnline(world, [alice, bob])
        try #require(alice.hasPath(to: bob), "premise: alice heard bob's launch announce")
        let mark = alice.arrivalMark
        let start = world.elapsed
        let hash = await bob.send("hi", to: alice)
        let bound = TransitionTimers.deliver(.meshCore, .tiny)
        await TransitionScenario.wait(world, upTo: 600, until: { !bob.outcomes(of: hash).isEmpty })
        let took = bob.outcomes(of: hash).contains(.confirmed(hash)) ? TransitionScenario.seconds(world.elapsed - start) : nil
        cellLine("CELL meshCore pairing took \(took.map { String(format: "%.1f", $0) } ?? "never") bound \(bound) outcomes \(bob.outcomes(of: hash).map(TransitionScenario.name))")
        #expect(bob.outcomes(of: hash) == [.confirmed(hash)])
        await world.advance(seconds: 90, step: 5)
        #expect(alice.inbox.count == 1)
        #expect(alice.arrivalMedia(since: mark) == [.meshCore])
        #expect((took ?? .infinity) <= bound, "confirmed within \(bound) s: \(String(describing: took))")
        await world.shutDown()
    }
}
