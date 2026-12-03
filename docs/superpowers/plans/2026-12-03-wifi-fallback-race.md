# Wi-Fi fallback race Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A dial to the hub from a Wi-Fi network that blocks the hub's port reaches the hub over cellular within about 2 s, in the app and in the notification service extension, and the dial history says which interface the connection came up on.

**Architecture:** One TCA-free race in the `ReTiCA` core target: a pure state machine (`DialRace`) plus a thin `NWConnection` driver (`RacingNWDial`). The first leg dials on any interface. If it is not connected after 2 s, or fails sooner, and its path is (or may be) Wi-Fi, a second leg dials with Wi-Fi prohibited. The first leg to be ready wins and the other is cancelled. ReTiCA's `NWConnectionActor` and ReTiCAPush's `ProofFrameSender` both dial through it. The existing `DialRoute` alternation stays as it is (the app's `AppWorld` models it), and the race sits inside it.

**Tech Stack:** Swift 6, Network.framework, swift-testing, TCA (only outside the core target).

**Spec:** the field diagnosis of 2026-12-03 (no separate doc). Qphone on the work Wi-Fi: port 4242 is blocked. The app's dials reached the hub from Verizon 8–12 s after they were issued (iOS's own fallback), and were recorded `net=wifi`. The extension's `ProofFrameSender` (plain `.tcp`, 10 s timeout) never reached the hub: 12 pushes 11:34–11:38 hub time, no connection. A dial closed by the app before the 15 s timeout skips `endOfDial`, so `DialRoute.avoidWiFi` has never fired in 200 recorded dials.

## Global Constraints

- The `ReTiCA` core target and `ReTiCAPushExtension` stay free of TCA and every non-system dependency.
- Fallback delay: 2 s (`RacingNWDial.fallbackDelay`). At most two legs per dial.
- No off-Wi-Fi leg toward a LAN address (`isLocalAddress`, ruling S42 / IS-33), and none when the dial's route is already `.avoidWiFi`.
- The client connect timeout stays 15 s per leg (`TCPSocketOptions.connectTimeout`). `ProofFrameSender`'s overall 10 s timeout stays.
- `TCPEvent.connected` keeps its shape; existing mocks that yield `.connected` must compile unchanged.
- Work happens in worktrees: ReTiCA `/Users/ell/development/ios/pods/ReTiCA-worktrees/wifi-race` (branch `fix/wifi-race`); ReTiCAPush `/Users/ell/development/ios/pods/ReTiCAPush-worktrees/wifi-race`; app `/Users/ell/development/ios/apps/ReTiCAMsgr-wifi-race` (that depth makes the app's `../../../pods/...` paths resolve to the main checkouts). ReTiCA lands on main before the ReTiCAPush and app tasks start.
- Commit trailers start at column 0.

## Review Focus

1. Both legs become ready in the same instant: exactly one `won`, the other connection is cancelled and is never handed to the caller.
2. `cancel()` (the app backgrounds, the extension times out) while one or both legs are pending: no callback fires afterwards and both connections are cancelled.
3. The first leg fails over Wi-Fi *after* the off-Wi-Fi leg has started: no failure is reported while the second leg is still pending.
4. A device with no cellular (or cellular data denied for the app): the off-Wi-Fi leg goes `.waiting` at once. The dial must still succeed if the first leg comes up later, and must report one failure if both end.
5. A stale callback from a cancelled leg arrives after the winner is handed over: it must not touch the winner or the caller.

---

### Task 1: `DialRace` state machine and `RacingNWDial` driver (ReTiCA core)

**Files:**
- Create: `Sources/ReTiCA/Dial/DialRace.swift` (pure, no imports beyond Foundation)
- Create: `Sources/ReTiCA/Dial/RacingNWDial.swift` (`#if canImport(Network)`)
- Modify: `Sources/ReTiCAInterfaces/TCPConnection.swift:96-113`: `DialRoute.isLocalAddress` forwards to `DialRace.isLocalAddress` (move the body; keep the `DialRoute` name working, since the app's tests cite it)
- Test: `Tests/ReTiCATests/DialRaceTests.swift`, `Tests/ReTiCATests/RacingNWDialLoopbackTests.swift`

**Interfaces:**
- Produces:
  - `public enum DialLeg: Sendable, Equatable { case primary, offWiFi }`
  - `public struct DialRace: Sendable, Equatable` with `public init(fallbackAllowed: Bool)`, `public mutating func handle(_ event: Event) -> [Command]`, `public static func isLocalAddress(_ host: String) -> Bool`
  - `DialRace.Event`: `.ready(DialLeg)`, `.failed(DialLeg, reason: String, overWiFi: Bool)`, `.fallbackTimerFired(primaryOverWiFi: Bool)`
  - `DialRace.Command`: `.startOffWiFi`, `.cancel(DialLeg)`, `.won(DialLeg)`, `.failed(String)`
  - `public final class RacingNWDial: @unchecked Sendable` with `public static let fallbackDelay: Duration = .seconds(2)`, `public init(makeConnection: @escaping @Sendable (DialLeg) -> NWConnection, fallbackAllowed: Bool, fallbackDelay: Duration = RacingNWDial.fallbackDelay, isOverWiFi: @escaping @Sendable (NWConnection) -> Bool = RacingNWDial.pathMayBeWiFi, queue: DispatchQueue)`, `public func start(onWon: @escaping @Sendable (NWConnection, DialLeg) -> Void, onFailed: @escaping @Sendable (String) -> Void)`, `public func cancel()`, `public static func pathMayBeWiFi(_ c: NWConnection) -> Bool` (true when `currentPath` is nil or uses `.wifi`)

**State machine rules** (each one is a test):
- `.ready(x)` with no winner yet: `[.cancel(other)]` if the other leg was started, then `.won(x)`. Every event after a winner or a failure returns `[]`.
- `.fallbackTimerFired(primaryOverWiFi: true)` with the primary pending, fallback allowed and the off-Wi-Fi leg not started: `[.startOffWiFi]`. Otherwise `[]`.
- `.failed(.primary, reason, overWiFi: true)` with fallback allowed and the off-Wi-Fi leg not started: `[.startOffWiFi]`. If the off-Wi-Fi leg is pending: `[]`. Otherwise `[.failed(reason)]`.
- `.failed(.offWiFi, reason, _)` while the primary is pending: `[]`. Otherwise `[.failed("<primary reason>; off Wi-Fi: <reason>")]`.
- `.failed(.primary, …)` after the off-Wi-Fi leg already failed: `[.failed("<primary reason>; off Wi-Fi: <off reason>")]`.
- `fallbackAllowed: false` never emits `.startOffWiFi`.

- [ ] **Step 1: Write `DialRaceTests`.** A parameterized test over a table of `(fallbackAllowed, [Event], expected [[Command]])` rows covering every rule above, including Review Focus 1, 3 and 4 as rows (both ready back to back; primary fails over Wi-Fi after the fallback started; off-Wi-Fi fails at once and primary then readies; both fail in either order). Move the existing `isLocalAddress` table from `Tests/ReTiCAInterfacesTests/TCPSocketOptionsTests.swift:~60-80` to also assert `DialRace.isLocalAddress`.
- [ ] **Step 2: Run** `swift test --filter DialRaceTests` in the worktree. Expected: fails to compile (`DialRace` missing).
- [ ] **Step 3: Implement `DialRace`.** Track per-leg phase (`notStarted`, `pending`, `failed(reason)`) and `done: Bool`. The primary is `pending` from init.
- [ ] **Step 4: Run** the same filter. Expected: PASS.
- [ ] **Step 5: Write `RacingNWDialLoopbackTests`** (real sockets on 127.0.0.1, an `NWListener` on `.any` port as in ReTiCAPush `ProofFrameSenderTests.swift:9-37`):
  - `primaryConnectsWithoutStartingFallback`: primary to a live listener, `fallbackAllowed: true`, `isOverWiFi: { _ in true }`. Expect `onWon(_, .primary)` once and `makeConnection` called only for `.primary`, also after waiting 2.5 s (the cost guard).
  - `refusedPrimaryOverWiFiFallsToOffWiFiLeg`: `makeConnection(.primary)` dials a closed loopback port, `makeConnection(.offWiFi)` dials the live listener, `isOverWiFi: { _ in true }`. Expect `onWon(_, .offWiFi)` and the listener to have accepted exactly one connection.
  - `refusedPrimaryWithoutFallbackFailsOnce`: same, `fallbackAllowed: false`. Expect one `onFailed` and `makeConnection` never called for `.offWiFi`.
  - `cancelBeforeReadyFiresNothing`: start toward a closed port, call `cancel()` immediately, wait 1 s. Expect no `onWon`/`onFailed` (Review Focus 2).
  - Refused on loopback surfaces as `.waiting`. Treat `.waiting(error)` and `.failed(error)` alike as a leg failure (as `NWConnectionActor.handleState` does today, TCPConnection.swift:224-238).
- [ ] **Step 6: Implement `RacingNWDial`.** All state on `queue`; every `stateUpdateHandler` closure carries its leg and hops onto `queue`; after `done`, callbacks are ignored (Review Focus 5). The fallback timer is `queue.asyncAfter`. Before calling `onWon`, set the winner's `stateUpdateHandler` to nil so the caller installs its own. `cancel()` cancels every started leg and marks done.
- [ ] **Step 7: Run** `swift test --filter "DialRaceTests|RacingNWDialLoopbackTests|TCPSocketOptionsTests"`. Expected: PASS. Then do the three-step mutation check from the user's CLAUDE.md: invert the `overWiFi` guard, drop the `done` check, and emit `.won` without `.cancel`, all in one batch. Every new test must fail. Revert, and all pass again.
- [ ] **Step 8: Commit** `feat: DialRace — race an off-Wi-Fi leg after 2 s when a dial over Wi-Fi has not connected`.

### Task 2: `NWConnectionActor` dials through the race; `TCPEvent.path`

**Files:**
- Modify: `Sources/ReTiCAInterfaces/TCPConnection.swift` (`TCPEvent`, `NWConnectionActor.start/handleState/endOfDial/close`)
- Modify: `Sources/ReTiCAInterfaces/TCPClientInterface.swift:196-207` (new case)
- Test: `Tests/ReTiCAInterfacesTests/TCPConnectionReconnectTests.swift` (add), `Tests/ReTiCAInterfacesTests/TCPClientInterfaceTests.swift` (add)

**Interfaces:**
- Consumes: `RacingNWDial`, `DialRace.isLocalAddress` (Task 1).
- Produces: `TCPEvent.path(TCPPath)`, yielded by the live value right after `.connected`; `public struct TCPPath: Sendable, Equatable { public var interface: String; public var viaFallback: Bool }`, where `interface` is one of `"wifi"`, `"cellular"`, `"wired"`, `"loopback"`, `"other"` from the winner's `currentPath`. `TCPClientInterface.State.connectedPath: TCPPath?` is set on `.path`, cleared on `.connect`, `.disconnect` and `.disconnected`. It returns no effect.

- [ ] **Step 1: Write the tests.**
  - `TCPConnectionReconnectTests.liveDialYieldsConnectedThenPath`: live value to a loopback listener. Expect events `.connected` then `.path(TCPPath(interface: "loopback", viaFallback: false))`.
  - `TCPConnectionReconnectTests.closeWhileDialingYieldsNothingFurther`: dial a closed port and `close()` at once. Expect no event after the close and the stream finished.
  - `TCPClientInterfaceTests.pathEventRecordsConnectedPath`: a TestStore (`.off` exhaustivity, per [[tca-tests-non-exhaustive]]). `.connectionEvent(.connected)` then `.connectionEvent(.path(p))`: `connectedPath == p`. Then `.connectionEvent(.disconnected(reason: nil))`: `connectedPath == nil`.
- [ ] **Step 2: Run** `swift test --filter "TCPConnectionReconnectTests|TCPClientInterfaceTests"`. Expected: compile failure (`.path` missing).
- [ ] **Step 3: Implement.** In `start`, build a `RacingNWDial` whose `makeConnection(.primary)` uses `clientParameters(route: route)` and whose `makeConnection(.offWiFi)` uses `clientParameters(route: .avoidWiFi)`, with `fallbackAllowed: route == .any && !DialRace.isLocalAddress(host)`. On `onWon`, hop to the actor and check the generation. Then adopt the connection: install the actor's `stateUpdateHandler` (post-ready `.failed`/`.cancelled` as today), set `connected = true`, yield `.connected` then `.path`, and start `receiveNext`. On `onFailed(reason)`, yield `.disconnected(reason: endOfDial(reason))` and finish. `endOfDial`'s `overWiFi` for a race failure is true when the primary leg's path may be Wi-Fi. `close()` and a superseding `start` call `race.cancel()`. Add the `.path` case to `TCPClientInterface`'s switch. Fix any other exhaustive `switch` over `TCPEvent` that the compiler flags in ReTiCA, ReTiCAPush and the app (grep `connectionEvent(` and `TCPEvent` in all three repos and list what you changed in the report).
- [ ] **Step 4: Run** `swift test --filter "TCPConnection|TCPClientInterface|TCPSocketOptions|DialRace|RacingNWDial"`. Expected: PASS. Mutation check: don't yield `.path`; skip the generation check in `onWon`; don't clear `connectedPath` on `.disconnected`. The new tests fail; revert; they pass.
- [ ] **Step 5: Full run.** `swift build --build-tests` then `Scripts/check-main-run-time.sh <scratch-path>` and a plain `swift test`. Expected: all green, and main-run time not above the 2026-11-30 figure of about 640 s by more than noise.
- [ ] **Step 6: Commit** `feat: TCP client dials race off Wi-Fi after 2 s; TCPEvent.path says where the connection came up`.

### Task 3: `ProofFrameSender` races too (ReTiCAPush, after ReTiCA lands)

**Files:**
- Modify: `Sources/ReTiCAPushExtension/ProofFrameSender.swift`
- Test: `Tests/ReTiCAPushExtensionTests/ProofFrameSenderTests.swift`

**Interfaces:**
- Consumes: `RacingNWDial`, `DialRace.isLocalAddress` (Task 1, from product `ReTiCA`, already a dependency of `ReTiCAPushExtension` through `ReTiCAPushCore`).
- Produces: `ProofFrameSender.send(host:port:frames:timeout:)` unchanged, plus an internal `send(frames:timeout:dial:)` overload taking a `RacingNWDial` factory so tests can inject legs.

- [ ] **Step 1: Write tests.** Keep `proofFrameSenderWritesFramesOverLoopback`. Add `proofsGoOverOffWiFiLegWhenWiFiRefuses`: the injected dial's primary goes to a closed loopback port, its off-Wi-Fi leg to the `Collector`, with `isOverWiFi: { _ in true }`. Expect the collector to receive `a + b` exactly once. Add `noOffWiFiLegTowardLANHub`: `send(host: "192.168.0.49", …)` builds its race with `fallbackAllowed == false` (assert through the factory's arguments).
- [ ] **Step 2: Run** `swift test --filter ProofFrameSenderTests`. Expected: fail.
- [ ] **Step 3: Implement.** Dial with `RacingNWDial(makeConnection: { leg in NWConnection(host:port:using: leg == .offWiFi ? params-with-wifi-prohibited : .tcp) }, fallbackAllowed: !DialRace.isLocalAddress(host), queue:)`. Write the frames on the winner, keep the overall timeout, and call `race.cancel()` plus `connection.cancel()` on exit.
- [ ] **Step 4: Run** the full `swift test` in the ReTiCAPush worktree. Expected: PASS. Mutation check: `fallbackAllowed: false` always; write to the primary even when the off-Wi-Fi leg won. Both new tests fail; revert; they pass.
- [ ] **Step 5: Commit** `fix: the extension's proofs race an off-Wi-Fi leg so a port-blocking Wi-Fi does not swallow them`.

### Task 4: the dial history records where the connection came up (app, after ReTiCA lands)

**Files:**
- Modify: `ReTiCAMsgrCore/Sources/ReTiCAMsgrCore/DialHistory.swift` (`DialRecord`, `reduceDialHistory`)
- Modify: the DIALS line renderer in `ReTiCAMsgrCore/Sources/ReTiCAMsgrCore/DiagnosticsSnapshot.swift`
- Test: the existing dial-history tests (find with `grep -rln "reason=launch outcome" ReTiCAMsgrCore/Tests`)

**Interfaces:**
- Consumes: `TCPEvent.path(TCPPath)` (Task 2).
- Produces: `DialRecord.via: TCPPath?` (optional, so stored histories still decode). The DIALS line appends ` via=<interface>` plus ` (fallback)` when `viaFallback`, e.g. `outcome=online(8.3s) net=wifi via=cellular (fallback)`.

- [ ] **Step 1: Write tests.** Reducer: a recorded dial that ends `.connected` and then gets `.path(TCPPath(interface: "cellular", viaFallback: true))` has `via` set on *that* record. A `.path` with no just-ended dial changes nothing. Decoding a stored record JSON without `via` gives `via == nil`. Renderer: the exact line above.
- [ ] **Step 2: Run** the filtered tests. Expected: fail.
- [ ] **Step 3: Implement.** Keep the serial of the dial that just went online (e.g. `lastOnlineDial[id]`) until the next `.connect` or `.disconnected` on that slot, and set `via` on `.path`. Add `.path` to any `switch` over `TCPEvent` in app sources that the compiler flags.
- [ ] **Step 4: Run** the app's main test run (`swift test` in `ReTiCAMsgrCore`). Expected: PASS. Mutation check: drop the `via` assignment; render without the fallback suffix. Both new tests fail; revert; they pass.
- [ ] **Step 5: Commit** `feat: DIALS records the interface the connection came up on`.

## Gaps this plan leaves (publish with the result)

- The off-Wi-Fi leg starting on a real *silent* Wi-Fi (SYN dropped, not refused) is exercised only by the state machine and on the device. Loopback cannot drop a SYN. The live check is Qphone at work: expect `via=cellular (fallback)` on dials and a hub connection 2–5 s after each push.
- Background pushes that iOS declines to deliver (no `pushWake` dial on 2026-12-03) are not addressed. iOS throttles them, and only the extension path is under our control.
- `AppWorld` and `MessagingWorld` model `DialRoute`, not the race. Their headers should say so (Task 2 adds one line to the `MessagingWorld` "not modelled" list).
- A fallback (cellular) connection stays on cellular for its life: the winning leg prohibits Wi-Fi, so it does not return to Wi-Fi until it drops. At home this costs little. Foreground dials there connected in 0.1–0.3 s. The 1.5–1.8 s figures seen in the field were launch dials, whose time includes the launch's reads before the dial reached the interface. Still, a home connect slower than 2 s can start a cellular leg that wins. Follow-up option: redial over Wi-Fi when a fallback connection is up and Wi-Fi becomes viable. Task 4's `via=` field will show how often a fallback wins.
- The `DialRoute` alternation was frozen as it stood. After a race fails, the next dial is `.avoidWiFi`, which repeats an off-Wi-Fi leg that has just failed (when the race ran one), instead of racing again.
- `ProofFrameSender` ends at once when every leg reports `.waiting` (refused, or a briefly unsatisfied path), where it used to wait out its timeout (10 s). The app's drain retries the proofs, so the cost is small.
- The main run was measured only under load from other sessions (857 s, load 24–33; failures were wall-clock bounds, one of them `RehydrationScaleTests` learned peers, which fails alone and is outside this change). Re-measure on an idle machine.
