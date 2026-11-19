# Field report: Qphone silent after the 1.5.0 install (2026-11-18)

Status: H3 (no network path from where Qphone is) is now the leading explanation, from a second
diagnostic file taken DURING the failure on 2026-11-19 (see "Second occurrence" at the end). The
library now times a dial out after 15 s and tries the next one off Wi-Fi. Device-unconfirmed.

For the session that picks this up: read "What to do with the diagnostic file" first.

## What was reported

- Atli sent Qphone two messages in the morning. Both show "stored for pickup" on Atli instead of
  delivered by push.
- Qphone (out of the house, non-technical user) saw push notifications, probably for those two
  messages. Opening the app showed no new messages.
- Qphone cannot send: the send button is disabled. Turning Wi-Fi off did not help.
- Both phones run 1.5.0 (11), development-signed, installed from the Mac the night before / that
  morning (ReTiCAMsgr main 6df50fa, ReTiCA main 70db74a, ReTiCAPush main eceaad9).

## Identities and addresses

| Phone | Delivery hash | Home LAN | Away |
|---|---|---|---|
| Qphone | `ce12ebf79f4f8053cafb7e76c6c87a19` | 192.168.0.214 | Verizon (174.242.x on earlier days) |
| Atli | `625fead2d6e795e57caabb7b23f0d2fc` | 192.168.0.202 | T-Mobile 172.56.x, then 144.121.52.146 |

The Atli row is an inference from movement (home overnight, T-Mobile at 08:36, a fixed address
from 09:09, connected one second before the first push to Qphone). The Qphone row is from the
hub's registration at 07:36, minutes after the 1.5.0 install on it.

## Evidence from the hub (read-only, `root@192.168.0.49`, `/tmp/rnsd.log`, times EST)

Copies of the day's lines: `/tmp/ReTiCA/hublog/rnsd-2026-11-18.log` and `lxmd-2026-11-18.log`
(in `/tmp`, so they may be gone; re-create with `python3 /tmp/ReTiCA/hublog/fetch.py 2026-11-18`,
or grep the hub directly; `/tmp/rnsd.log` on the hub is lost if the hub reboots).

Qphone, every line of the day:

```
07:36:11 Spawned … 192.168.0.214:62901
07:36:11 Retiring … 192.168.0.214:52719            (yesterday's session)
07:36:11 Bound <ce12ebf7…> to … 192.168.0.214:62901
07:36:12 Spawned … 192.168.0.214:62902
07:36:12 … :62901 is dormant for <ce12ebf7…>
07:36:12 Bound <ce12ebf7…> to … 192.168.0.214:62902
07:36:12 Registered <ce12ebf7…> (lxmf.delivery) for push: sandbox token, co.lithobyte.ReTiCaMsgr
07:36:45 … :62902 Connection reset by peer; is dormant for <ce12ebf7…>
09:45:09 Pushed 1 packet(s) to <ce12ebf7…> (alert)      message A, attempt 1
09:45:19, :29, :39                                        A attempts 2-4
09:45:22, :32, :43, :53, 09:46:03                         message B attempts 1-5
09:45:50                                                  A attempt 5
09:45:40 Message arrived for <ce12ebf7…>; Pushed a propagated arrival (alert)
09:45:47 Message arrived for <ce12ebf7…>; Pushed a propagated arrival (alert)
```

Nothing for Qphone after 09:46:03 up to 13:00, when the log was read.

Facts this establishes:

1. The hub routed correctly. It knew Qphone was away and pushed all ten delivery attempts
   (2 messages × 5 attempts, `maxAttempts` 5, 10 s apart) and both "stored on the node" alerts.
   The pushes were "(alert)", so they were DATA packets (single-packet opportunistic messages),
   not link requests.
2. No delivery proof came back, so Atli's attempts ran out and the copies handed to the node at
   the third attempt (`propagationFallbackAfterAttempts`) became the outcome: "stored".
3. Between 09:45:06 and 09:46:26 the only new connections to the hub were Atli's (144.121.52.146)
   and one unrelated noisy client (99.240.15.39). Qphone's notification extension therefore never
   opened its proof connection (`ProofFrameSender`, a plain TCP connection to the hub).
4. Qphone has not had a session with the hub since 07:36:45: no `Bound <ce12ebf7…>` line. A
   session needs the hub to hear Qphone's announce (or its registration request) on a socket.
5. Qphone has not synced from the node, so both messages are still stored there.

For comparison, a healthy phone shows a connection and `Bound` 2-5 s after each push
(e.g. `08:49:44 Pushed 1 packet(s) to <625fead2…>` then `08:49:46 Bound <625fead2…>`).

What the hub can NOT tell:

- Whether Qphone reached the hub at TCP level at all. A Verizon address (174.224.156.110) opened
  nine connections between 09:14:52 and 09:44:03 that never bound (three in the same second at
  09:14:52, timed out together at 09:15:24; four opened 09:33:56-09:38:29 and stayed open until
  09:42:41 / 09:56:37; two more at 09:43:57 and 09:44:03). I first took these for Qphone. The
  same shape (several parallel unbound connections from one Verizon address) appears on 11-16 and
  11-17 from other Verizon addresses while Qphone was bound at home on Wi-Fi, so it is probably
  another client of this public hub. Unattributed. If the diagnostic file shows Qphone's public
  address or dial times, compare.
- Whether the pushes were shown by the extension or as the hub's original alert.

## Why "stored" instead of "delivered", and what 1.5.0 changed

ReTiCAPush `eceaad9` (in 1.5.0): the extension proves only packets that (a) it stashed and (b) a
key of ours opened (`PushServiceHandler.process`, `frames` filter). It connects to the hub only
when there is at least one proof to send. Before 1.5.0 it proved every stashed packet, so a packet
the phone could not open still showed "delivered" on the sender and the message was lost. So the
same underlying failure on 1.4.x would probably have looked like "delivered, never shown".

The extension produces no proof and no connection when any of these holds:

- it cannot load the identity (Keychain locked before first unlock, or the item is not readable
  by this build's access group);
- no key opens the packet (the sender used a ratchet that is not in the ring the extension reads);
- it cannot reach the hub (no connection would be logged by the hub in that case either);
- the extension did not run at all (the system showed the original alert).

## Why the send button is disabled

`ChatView.canSend` requires `store.reachablePeers.contains(peer)` (ChatView.swift:76-85). Peers
enter `reachablePeers` when an interface is connected and a path is usable (AppFeature.swift
~1600, ~2405, ~4444). So a disabled button means the app has no connected interface with a usable
route to that peer. That fits "no hub session".

## Hypotheses

H1. The app's hub connection is stuck: the TCP interface never reaches `.online`, so the app never
announces, never registers, never syncs, and no peer is reachable. Candidate mechanism: the
`.connect` effect in `TCPClientInterface.swift:167-181` is `.run { … }.cancellable(id:
CancelID.connection, cancelInFlight: true)`, and the live socket's `open` starts the dial in a
detached `Task` (`TCPConnection.swift:39-43`), so two `.connect`s close together (cold launch
issues them: `.onLaunch` → `.endpoint(.start)`, and the first `.foregrounded` →
`redialDownNodes`) can register and dial out of order. I traced the two orderings I could think
of and both recover through "connection stream ended" → reconnect after 5 s, so I have NOT shown
a permanent wedge. This is the first unswept site in memory `tca-cancel-in-flight-race`. Note the
hub shows a double dial on every launch (two connections about a second apart, both bound), on
1.5.0 and on earlier builds. H1 alone does not explain the extension proving nothing.

H2. Qphone cannot use its keys, or the app's networking never started: the extension opens
nothing (no proof), and the app either has no identity loaded or its endpoint did not start. It
did work at 07:36 (it announced and registered as `ce12ebf7…`), so this would need something that
changed after: a reboot before first unlock (extension only), a damaged ratchet ring, or a
development-signed build reading a different Keychain access group or app-group container than
the build it replaced. 1.5.0 changed `OwnRatchetRing` (the reader withholds the oldest key at the
512 cap).

H3. Qphone has no network path to the hub where it is. Verizon reached the hub on earlier days.
Under H3 the extension would still stash and (if it can open them) show the messages' sender, and
I expected the app to show stashed messages on open; I did not verify whether the replay of
`PushInbox` needs a connected interface. If it does not, "no new messages on open" argues against
H3 and for H2.

H1 and H2 can both be true.

## What to do with the diagnostic file

Ask for it BEFORE the app is force-quit (a relaunch destroys a stuck state). Then:

1. Interface state for the Gaefu node: `.connecting` / `.online` / `.disconnected`, and the dial
   and connect times around 09:14-09:56 and whenever the user opened the app. Stuck `.connecting`
   with dials happening → H1. Compare dial times with the 174.224.156.110 connection times above.
2. Did the app announce after 07:36? Any `interfaceConnected` after 07:36:12? Any announce-probe
   lines (probe at +75 s, repair announces)?
3. Identity: does the app report its delivery hash as `ce12ebf7…`? Any Keychain error? Ratchet
   ring size (near 512?) and whether the ring loaded.
4. Push extension: did `PushInbox` receive ten packets around 09:45? Were they opened by the app
   (`pushedPacketIgnored`, undecryptable counts, `SendTrace` lines)? If the inbox is empty the
   extension did not run or could not write; if it holds ten packets the app could not open, it
   is a key problem (H2).
5. Node sync: any sync attempt after the two "propagated" pushes, and its result.
6. Network: reachability / path status and the app's public address if recorded.

Then have the user force-quit and reopen, and record whether the messages arrive and sending
works. Yes → H1 (and the two stored messages arrive by sync). No → H2 or H3.

If the phone comes home: pull the app database and container before anything else
(`xcrun devicectl device copy from --domain-type appDataContainer`, see memory
`field-failures-2026-10-19`), and check the hub log for `Bound <ce12ebf7…>` when it joins Wi-Fi.

## Announce noise seen in the same log (separate issue, has its own plan)

Not the cause here: the hub sets no `announce_rate_target`; RNS 1.6 holds bursts of announces
only for destinations not in the path table (Transport.py ~2056-2068), and rns-push keeps
registered phones in it. But:

- every app launch dials twice about a second apart and each connection is bound (so each
  carried an announce);
- Atli, locked on home Wi-Fi, made about 50 connections between 01:10 and 02:00 (and again
  06:50-06:58), one a minute, each bound and each reset 2-10 s later. Cause unknown.

Plan: `docs/superpowers/plans/2026-11-18-announce-rate-limiting.md`.

## The diagnostic file (received 2026-11-18, taken 18:55:22Z = 13:55:22 EST)

Taken at home, 30 s after Qphone rejoined home Wi-Fi, so it shows the recovered state. The export
is a snapshot: it has no dial history, announce history, push-inbox counts, ratchet-ring size or
public address, so questions 1, 2, 4 and 6 above cannot be answered from it.

What it shows:

- SOCKET: connected, node `gaefu.ddns.net:4242` online. The app was never pointed at the LAN
  address (a hypothesis raised in chat, now ruled out).
- IDENTITY: address `ce12ebf7…`, delivery registered. Display name unset (not yet confirmed whether
  Qphone had one before the 1.5.0 install).
- LINKS / DELIVERY: a link to the node `467d55db…` up 29 s (opened 13:54:53, one second after the
  connect), sync request sent, no transfer in flight.
- PATHS: 3553 known; Atli (Ember, `625fead2…`) hops 1, reachable. 5 paths name a gone AutoInterface
  peer (`fe80::48bb:6aff:fe8d:8bbe`, next hop `b4be86bc…`).
- PEERS: Ember last heard 47 h before the snapshot although Atli announced on every bind while
  Qphone was connected at home on 11-17. Unexplained; not checked how "heard" is updated.

Hub, same window: `13:54:52 Spawned … 192.168.0.214:61039`, `Retiring … :62902` (the 07:36
interface, Qphone's binding all day), `Bound <ce12ebf7…>`; dormant 13:55:29, re-bound 13:55:36,
dormant 13:55:54. No Qphone connection of any kind between 07:36:45 and 13:54:52, and no Verizon
connection after 09:56:37 (so the Wi-Fi-off attempt reached nothing). Qphone has bound from Verizon
before (174.242.64.173, 174.242.69.161 on earlier days) and from other outside networks. Neither
ReTiCA nor ReTiCAMsgr restricts NWConnection interface types (grep for `prohibit`,
`requiredInterfaceType`, `isExpensive`, `isConstrained`: none).

From the user afterwards: the two stored messages appeared (so the node held them and the app
could open them: the app half of H2 is ruled out); the user believes iOS relaunched the app before
it recovered.

Conclusions:

- H2 (app): ruled out. H2 (extension) remains possible but H3 explains the extension too: it
  connects only to send a proof, and an unreachable hub logs nothing either way.
- H1 versus H3 is undecided. A relaunch would clear an H1 wedge, so recovery at home does not
  distinguish them. H3 needs Qphone's own cellular path to fail: check Settings → ReTiCAMsgr →
  Cellular Data first (location-independent).
- `959b5db` (quadratic launch restores) was considered: at 3553 paths its measured scaling gives
  about a second, not hours. Not the cause.

What would have decided it from this one file: a timestamped dial history (time, node, reason,
outcome, and the network type at the time: Wi-Fi, cellular or none) that survives relaunches and is
in the export. Added to the plan's Task 3.

## The once-a-minute reconnect (Task 6, 2026-11-18)

The app scenarios do not reproduce it. AppWorld's stores keep every timer running while
"backgrounded", which errs towards exposing a leftover timer. Even so, a push wake to a locked
phone dials the hub once, for a packet push and for a bare "propagated" wake alike, and nothing more
in the hour after. A locked hour with nothing sent dials nothing (`AppDialScenarioTests`, app
`a19676b`). The cause needs a diagnostic file from a phone that shows it, read through its DIALS
lines (time, reason, outcome, network).

What the DIALS lines can and cannot show: every dial is recorded, and a dial the app did not issue
itself (the library's reconnect, or anything unknown) reads `reason=reconnect`. A dial that connects
ends `online(...)`; `failed(...)` appears only for a dial that never connected. A later drop of a
connected socket, and a foreground or background, leave no line of their own. A foreground shows
only as a `reason=foreground` dial, and only when a node was down.

Check there, in order:

1. One `reason=pushWake` dial, then `reason=reconnect` dials about a minute apart, each
   `online(...)`, with no `reason=foreground` dial between them. That is "the socket dropped and the
   library redialed", and these lines cannot tell why it dropped: iOS reclaiming a suspended app's
   socket (the phone's resets 2-10 s after each bind would fit), or a keepalive failure while iOS
   kept the process alive. A probe (not committed) showed the app half: after a push wake the app
   keeps its hub socket open in the background (no `.backgrounded` follows a wake), and a drop of
   that socket while backgrounded makes the library redial 5 s later, and the new socket stays open
   too. After `.backgrounded`, a drop dials nothing. Not shown: what gives the suspended app CPU
   time each minute. If BLE (or a Meshtastic radio over BLE) was enabled on that phone, BLE events
   could; the file shows whether BLE was enabled. A live bound socket would also explain why the hub
   pushed nothing more.
2. `reason=pushWake` dials each minute: push wakes the hub did not log.
3. `reason=launch` dials: relaunches in the background (a cold push wake launches the app).
4. A debugger or `devicectl` session holding the app awake after an install (the 01:10 run followed
   the overnight install): the process is never suspended, so any reconnect fires at once.

Related, already open in the app's backlog (`docs/superpowers/backlog-retica-followups.md`, "after a
content-available background wake the re-dialled socket is left open"): nothing closes the wake's
hub socket when the 20 s hold ends. The connection is bound at the hub, so until iOS or the network
tears it down the hub writes into a socket the suspended app does not read, and sends no push. Mostly
a delayed message and a missed notification; loss only for a sender with no propagation-node
fallback. Task 6's probe is further evidence for it. Not fixed in this plan; fixed afterwards in app
1.5.1 (12): on iOS the end of the last running hold closes the hub socket unless the app came to the
foreground meanwhile (`AppDialScenarioTests.aPushWakeEnding…`). The same release went out with
rns-push 0.2.5 deployed on Gaefu (2026-11-19), so a registered phone's quiet announces bind.

## Second occurrence (2026-11-19, app 1.5.1 (12), file taken 14:27:27Z = 09:27:27 EST)

Same symptom: notifications, nothing in the app. This file was taken while it was happening.

- DIALS, all on Wi-Fi: 08:36:57 launch, `failed(closed by the app)`; 09:26:20 foreground, same;
  09:27:18 foreground, `connecting(9s)`. SOCKET `connecting`, no interface, delivery not
  registered (the app registers only at `interfaceConnected`, so this follows from the socket).
- Hub: Qphone's last connection was 06:28:24 from 192.168.0.214. It pushed ten delivery attempts
  and one propagated-arrival alert to `ce12ebf7…` at 09:21:27-09:23:14. NO connection of any kind
  arrived at the three dial times (the only clients then were the all-day unrelated ones), and no
  extension proof connection either.
- The hub was reachable from the home LAN by the public name at the time (Mac, 09:35:30). Qphone
  was not on the home LAN (no ping, not visible to devicectl). So Qphone sat on a Wi-Fi that
  never completes a TCP connection to port 4242, while APNs still reached it.
- Library defect this exposed: no connect timeout. A probe (`/tmp/ReTiCA/blackhole-probe.swift`,
  not committed) dialled an unrouted address: with no timeout NWConnection stayed `.preparing` with
  no event for 42 s (the "connecting" for ever); with `connectionTimeout = 15` it reported
  `.waiting(ETIMEDOUT)` at +15.0 s with `currentPath` still on Wi-Fi.

Fix (ReTiCA `TCPConnection`): client dials time out after 15 s; after a dial over Wi-Fi fails
before connecting, the next dial prohibits Wi-Fi (cellular on a phone), and the one after that may
use Wi-Fi again (`DialRoute`). The drop reason in DIALS says `next dial avoids Wi-Fi` / `(off
Wi-Fi)`. Not yet confirmed on a device; it also needs Cellular Data allowed for the app.
