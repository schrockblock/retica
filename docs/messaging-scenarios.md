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
| 2000 resource | Ladder; `MessageSizeLadderTests.twoLongMessagesSentTogetherBothArrive`, `.longMessagesCrossingInBothDirectionsBothArrive` | Ladder; same two | Ladder; same two | Off, On; `ProductionTopologyTests.aLinkToTheNodeThatDiesMidUploadIsRetriedAndTheMessageIsStoredOnce` | `PushedDeliveryTests.aLongMessageToASleepingPhoneGoesToTheNodeNotThePush` (nothing pushed opens to it; the woken phone collects it from the node while the sender is unplugged) | Live; `LiveMessagingLadderTests.afterTheReferencePeerDropsItsLinksTheNextLongMessageStillArrives` (the second message arrives over a new link) |

Single packets are the only thing a push carries, so "none" in the pushed column for 399 to 432 is a
gap in the scenarios, not a claim that those sizes cannot be pushed: 399 is one packet and could be.

## History: the fix each scenario reproduces

Each of these fails with its fix undone. "Added in" names the commits that added and revised the
scenario. The mutation that undoes each fix is spelled out in the plan,
`docs/superpowers/plans/2026-11-17-messaging-scenario-matrix.md` (each task's "Mutation" step).

| Fix | What went wrong | Scenario | Added in |
|---|---|---|---|
| `3d74fe8` opportunistic only up to RNS `ENCRYPTED_MDU` | a 384 to 391 byte payload never sent behind a relay: the relay's header made the packet too large | `MessageSizeLadderTests.aMessageOfThisSizeArrivesOnceAndIsConfirmed`, sizes 400 and 407 on `.throughRelay`; live: `LiveMessagingLadderTests.aMessageOfThisSizeReachesAReferencePeerAndItsEchoComesBack`, sizes 400 and 407 through the reference hub | `eea70c1`; live `4407bf5` |
| `0ea2a3f` a relay returns single-packet proofs | a message through a relay arrived but its sender was never told | `ProductionTopologyTests.aMessageToAPhoneThatIsOnGoesStraightThere`, sizes tiny and 399 | `9fda83c` |
| `7a00261` a hub's path answer for a held route is reported | after a link to the node died, the next stored message never left | `SendAfterFailureTests.afterTheLinkToTheNodeDiesTheNextStoredMessageStillReachesIt` (fails with this fix alone undone) | `7a458de` |
| `4d1d775` parked destinations connect once Transport holds a route; `1b7cbd3` the router knows restored paths | after a relaunch, a node named before the saved paths loaded, or a contact, was never reached | `SendAfterFailureTests.aNodeNamedBeforeTheSavedPathsLoadIsStillReached` (fails with `7a00261`, `4d1d775` and `1b7cbd3` all undone), `SendAfterFailureTests.afterARelaunchASendGoesOutWithoutLooking` (fails with `4d1d775` and `1b7cbd3` undone). Each of the two covers the other's case, so neither alone is observable here | `7a458de`, `2e1ae70` |
| `d4fb807` bound the inbound own-ratchet decrypt cost (the deep scan) | a sender holding an old key of ours could not get through | `KeyAgeAndUptimeTests.aSenderHoldingAnOldKeyOfOursStillGetsThrough`, `.moreOldKeyMessagesThanTheBurstAllArriveEventually`, `.aRelaunchAfterManyRotationsStillOpensAMessageToAnOldKey` | `218ea12`, `5db4804` |
| `822a3ef` one decrypt per download with the whole ring | a message waiting on the node did not open after many key rotations | `KeyAgeAndUptimeTests.aMessageWaitingOnTheNodeOpensAfterManyKeyRotations` | `218ea12`, `5db4804` |
| `1d2ec1b` pushed packets decrypt with the whole ratchet ring | a pushed message to an old key was not shown | `PushedDeliveryTests.aPushedMessageToAnOldKeyIsShown` | `d1611e3`, `21d8969` |
| app `63833f1` ten-hour re-announce | a hub that missed a phone's launch announce never learned it | `HubFaultTests.aPhoneWhoseLaunchAnnounceTheHubMissedCanStillBeMessaged` and `.afterTheHubRestartsAndIsDeafForItsFirstMinuteMessagesFlowAgain` record that the library alone still loses it (see below) | `2362a5f`, `adb1bd9` |
| `fb96b76` revert: cached path responses do not report `.pathLearned` | a vanished contact showed as just heard | `SendAfterFailureTests.aContactWhoIsGoneFailsEvenThoughTheHubStillRemembersThem` records that `7a00261` brought it back (see below) | `7a458de` |

## Known issues these scenarios record

Each is a `withKnownIssue` around exactly the expectation that fails on current sources. When the
defect is fixed the wrapper reports "known issue was not recorded", and comes out with the fix.

| Known issue | Test |
|---|---|
| a direct message sent as one link packet is delivered but never confirmed; the sender is told it failed | `MessageSizeLadderTests.aMessageOfThisSizeArrivesOnceAndIsConfirmed` (400, 407, 408, 431) |
| a direct message sent as one link packet is never confirmed, so the sender retries | `MessageSizeLadderTests.aMessageOfThisSizeArrivesOnceAndIsConfirmed` (400, 407, 408, 431) |
| a message sent as one link packet is delivered but never confirmed (LXMFNode.swift:1572) | `ProductionTopologyTests.aMessageToAPhoneThatIsOnGoesStraightThere` (400, 407, 408, 431); `SendAfterFailureTests.afterARelaunchASendGoesOutWithoutLooking` (400) |
| the unconfirmed one-link-packet copy falls back to the node, which stores it (LXMFNode.swift:1572) | `ProductionTopologyTests.aMessageToAPhoneThatIsOnGoesStraightThere` (400, 407, 408, 431) |
| a propagated send fails for good when the node is away while its link is being opened (LXMFRouter giveUp; mechanism to be established) | `ProductionTopologyTests.aLinkToTheNodeThatDiesWhileOpeningIsRetriedAndTheMessageIsStoredOnce` |
| a propagated upload that loses its node for longer than the retry budget (about 40 s) fails for good although the node comes back (LXMFRouter.swift:1416 retry ceiling; mechanism inferred from 20 s passing and 40 s failing) | `ProductionTopologyTests.aLinkToTheNodeThatDiesMidUploadIsRetriedAndTheMessageIsStoredOnce` |
| a propagated upload that loses its node for longer than the retry budget is never stored (LXMFRouter.swift:1416) | `ProductionTopologyTests.aLinkToTheNodeThatDiesMidUploadIsRetriedAndTheMessageIsStoredOnce` |
| the hub's answer to the path requests of a send to a vanished contact is reported as an announce, so the contact list shows them as just heard (Transport.swift:1525 re-reports the replayed announce; LXMFNode.swift:1355 stamps learnedAt) | `SendAfterFailureTests.aContactWhoIsGoneFailsEvenThoughTheHubStillRemembersThem` |
| a send to a contact silent for a week fails: the library's relay, its route expired too, neither searches for an unknown destination by default nor relays the path response back | `KeyAgeAndUptimeTests.afterAWeekOfSilenceASendFindsTheContactAgain` |
| a hub that missed a phone's launch announce never learns her and does not search for unknown destinations (Transport.swift:1713: recursivePathRequests is off and set nowhere, as for rnsd's full-mode interfaces); the library has no re-announce of its own, so the host is unreachable through that hub until its next announce, which in the app means the ten-hour tick, a reconnect or a relaunch | `HubFaultTests.aPhoneWhoseLaunchAnnounceTheHubMissedCanStillBeMessaged` |
| an announce lost while the hub was deaf is never re-sent: the host is unreachable through that hub until its next announce (the app's ten-hour tick, a reconnect or a relaunch) | `HubFaultTests.afterTheHubRestartsAndIsDeafForItsFirstMinuteMessagesFlowAgain` |
| a direct message sent as one link packet is delivered but never confirmed; the sender is told it failed | `LiveMessagingLadderTests.aMessageOfThisSizeReachesAReferencePeerAndItsEchoComesBack` (400, 407, 408, 431). Seen against reference LXMF 1.3: its peer delivers each of these sizes and echoes it, and ReTiCA reports `.failed` |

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

## The rule

A fix for a message that did not arrive, or did not send, adds a `MessagingWorld` scenario that fails
without the fix, in addition to its unit test.
