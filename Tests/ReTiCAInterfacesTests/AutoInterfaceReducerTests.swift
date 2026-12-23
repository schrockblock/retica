import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCAInterfaces

/// The AutoInterface reducer against a mock driver and a `TestClock` (spec 2026-11-10-autointerface
/// §5.4, §7.2 items 1-9). Reference: RNS 1.6.0 `Interfaces/AutoInterface.py` (`AI`).
@MainActor @Suite struct AutoInterfaceReducerTests {

    // MARK: §7.2.1 eligibility

    @Test func startBindsEligibleNICsInEnumerationOrderWithTheLastDescopedLinkLocal() async {
        let nics = [
            AutoNIC(name: "lo0", index: 1, linkLocals: ["fe80::1"]),
            AutoNIC(name: "awdl0", index: 9, linkLocals: ["fe80::9"]),
            AutoNIC(name: "en5", index: 10, linkLocals: ["fe80::10"]),
            AutoNIC(name: "utun3", index: 11, linkLocals: ["fe80::11"]),
            AutoNIC(name: "pdp_ip0", index: 12, linkLocals: ["fe80::12"]),
            AutoNIC(name: "en2", index: 6, linkLocals: ["fe80::a", "fe80:6::b"]),   // last, descoped
            AutoNIC(name: "en1", index: 5, linkLocals: ["fe80::2"]),                // ignored_devices
            AutoNIC(name: "bridge100", index: 13, linkLocals: []),                  // no address
            autoEn0,
        ]
        let config = AutoInterfaceConfig(ignoredDevices: ["en1"])
        let h = AutoHarness(nics: nics, config: config)
        await h.store.send(.start)
        await h.settle()
        #expect(h.calls.value.first == .run([autoBinding("en2", 6, "fe80::b"), autoBinding("en0", 4, "fe80::1")]))
        #expect(Set(h.store.state.nics.keys) == ["en2", "en0"])
        #expect(h.store.state.nics["en2"]?.linkLocal == "fe80::b")
        await h.finish()
    }

    @Test func lo0StaysSkippedWhenListedInDevicesButTheDarwinIgnoreListDoesNot() async {
        let nics = [AutoNIC(name: "lo0", index: 1, linkLocals: ["fe80::1"]),
                    AutoNIC(name: "awdl0", index: 9, linkLocals: ["fe80::9"]),
                    AutoNIC(name: "utun3", index: 11, linkLocals: ["fe80::11"]),
                    autoEn0, autoEn1]
        let config = AutoInterfaceConfig(scope: .site, discoveryPort: 2000, dataPort: 3000,
                                         devices: ["lo0", "awdl0", "utun3", "en0"])
        let h = AutoHarness(nics: nics, config: config)
        await h.store.send(.start)
        await h.settle()
        #expect(h.calls.value.first == .run([
            autoBinding("awdl0", 9, "fe80::9", config: config),
            autoBinding("utun3", 11, "fe80::11", config: config),
            autoBinding("en0", 4, "fe80::1", config: config),
        ]))
        if case let .run(b) = h.calls.value.first { #expect(b.allSatisfy { !$0.linkScope && $0.group[1] == 0x15 }) }
        await h.finish()
    }

    // MARK: §7.2.2 announces

    @Test func announcesAtZeroAndEvery1_6SecondsPerNICWithTheExactToken() async {
        let h = AutoHarness()
        await h.store.send(.start)
        await h.settle()
        // Spec §4.2 vector: SHA-256(b"reticulum" + b"fe80::1").
        let en0Token = Data(hex: "97b25576749ea936b0d8a8536ffaf442d157cf47d460dcf13c48b7bd18b6c163")
        let round: [AutoCall] = [.multicast(nic: "en0", token: en0Token, port: 29716),
                                 .multicast(nic: "en1", token: autoToken("fe80::2"), port: 29716)]
        #expect(h.multicasts == round, "the first announce goes out at t = 0")
        await h.advance(to: 1.5)
        #expect(h.multicasts.count == 2)
        await h.advance(to: 1.6)
        #expect(h.multicasts == round + round)
        await h.advance(to: 4.7)
        #expect(h.multicasts == round + round + round)
        await h.finish()
    }

    // MARK: §7.2.3 inbound discovery

    @Test func discoveryAndEchoesBefore1_92SecondsAreDropped() async {
        let h = AutoHarness()
        await h.store.send(.start)
        await h.advance(to: 1.9)
        #expect(!h.store.state.accepting)
        await h.discovery(autoEn0, from: "fe80::aa")
        await h.discovery(autoEn0, from: "fe80::1")
        #expect(h.store.state.peers.isEmpty)
        #expect(h.store.state.nics["en0"]?.firstEcho == nil)
        await h.advance(to: 1.92)
        #expect(h.store.state.accepting)
        #expect(h.store.state.status == .running)
        await h.discovery(autoEn0, from: "fe80::aa", plane: .unicastDiscovery)
        #expect(h.delegates.value == [.peerAdded(addr: "fe80::aa", nic: "en0")])
        await h.finish()
    }

    @Test func validTokenAddsOnePeerRepeatsOnlyRefreshAndBadTokensAreDropped() async {
        let h = AutoHarness()
        await h.startAndAccept()
        await h.advance(to: 2)
        await h.discovery(autoEn0, from: "fe80::aa")
        #expect(h.store.state.peers["fe80::aa"] == AutoInterface.Peer(nic: "en0", index: 4, lastHeard: h.at(2), lastOutbound: h.at(2)))
        #expect(h.delegates.value == [.peerHeard(addr: "fe80::aa", nic: "en0")],
                "heard on multicast only: reported as heard, not added")
        await h.advance(to: 3)
        // Heard again on the other NIC and the other plane: refresh only, the first NIC stays.
        await h.discovery(autoEn1, from: "fe80::aa", plane: .unicastDiscovery)
        #expect(h.store.state.peers["fe80::aa"] == AutoInterface.Peer(nic: "en0", index: 4, lastHeard: h.at(3), lastOutbound: h.at(2), confirmedAt: h.at(3)))
        await h.discovery(autoEn0, from: "fe80::bb", payload: autoToken("fe80::cc"))                     // bad hash
        await h.discovery(autoEn0, from: "fe80::bb", payload: autoToken("fe80::bb").prefix(31))          // short
        await h.discovery(autoEn0, from: "fe80::bb", payload: autoToken("fe80::bb", group: Data("othergroup".utf8)))
        await h.discovery(autoEn0, from: "fe80::bb", payload: Data())
        #expect(h.store.state.peers["fe80::bb"] == nil)
        await h.discovery(autoEn1, from: "fe80::bb", payload: autoToken("fe80::bb") + Data([1, 2, 3]), plane: .unicastDiscovery)   // trailing bytes
        #expect(h.store.state.peers["fe80::bb"]?.nic == "en1")
        // A peer first heard on the unicast plane is confirmed at once: no `peerHeard`.
        #expect(h.delegates.value == [.peerHeard(addr: "fe80::aa", nic: "en0"), .peerAdded(addr: "fe80::aa", nic: "en0"),
                                      .peerAdded(addr: "fe80::bb", nic: "en1")])
        await h.finish()
    }

    @Test func aSourceScopeMatchingNoNICIsDroppedAndThePeerCapHolds() async {
        let h = AutoHarness(config: AutoInterfaceConfig(peerCap: 1))
        await h.startAndAccept()
        await h.discovery(autoEn0, from: "fe80::aa", scope: 99)
        #expect(h.store.state.peers.isEmpty)
        await h.discovery(autoEn0, from: "fe80::aa", plane: .unicastDiscovery)
        await h.discovery(autoEn0, from: "fe80::bb", plane: .unicastDiscovery)
        #expect(Array(h.store.state.peers.keys) == ["fe80::aa"])
        #expect(h.delegates.value == [.peerAdded(addr: "fe80::aa", nic: "en0")])
        await h.finish()
    }

    @Test func theSourceIsDescopedBeforeTheTokenCheck() async {
        let h = AutoHarness()
        await h.startAndAccept()
        // An embedded-scope source (`fe80:4::aa`) hashes as `fe80::aa`, the sender's own text (§4.3).
        await h.discovery(autoEn0, from: "fe80:4::aa", payload: autoToken("fe80::aa"), plane: .unicastDiscovery)
        #expect(h.delegates.value == [.peerAdded(addr: "fe80::aa", nic: "en0")])
        await h.finish()
    }

    // MARK: confirmation (field failure 2026-12-19)

    /// A peer we hear on multicast may not hear us: a reference peer drops data from an address it
    /// has not peered with (`AI:613-615`). The host is told of it only when it sends a reverse
    /// announce, which a reference peer sends only to peers it holds (`AI:399-405`).
    @Test func aPeerHeardOnlyOnMulticastIsNotOfferedToTheHostUntilItReverseAnnounces() async {
        let h = AutoHarness()
        await h.startAndAccept()
        for t in [2.0, 3.6, 5.2, 6.8] {
            await h.advance(to: t)
            await h.discovery(autoEn0, from: "fe80::aa")
        }
        #expect(h.store.state.peers["fe80::aa"] != nil, "it is in the table, as in the reference")
        let heard = AutoInterface.Action.Delegate.peerHeard(addr: "fe80::aa", nic: "en0")
        #expect(h.delegates.value == [heard], "but the host is told only that it was heard, once")
        await h.discovery(autoEn0, from: "fe80::aa", plane: .unicastDiscovery)
        #expect(h.delegates.value == [heard, .peerAdded(addr: "fe80::aa", nic: "en0")])
        await h.discovery(autoEn0, from: "fe80::aa", plane: .unicastDiscovery)
        await h.discovery(autoEn0, from: "fe80::aa")
        #expect(h.delegates.value == [heard, .peerAdded(addr: "fe80::aa", nic: "en0")], "told once")
        await h.finish()
    }

    /// `peerHeard` is once per peer created: a peer that goes quiet is evicted without a word (the
    /// host never had it), and heard again it is reported again. So an unconfirmed peer we keep
    /// hearing is one line per session, and one heard on and off is one line per return.
    @Test func anUnconfirmedPeerIsReportedHeardAgainOnlyAfterItWasEvicted() async {
        let h = AutoHarness()
        await h.startAndAccept()
        await h.advance(to: 2)
        await h.discovery(autoEn0, from: "fe80::aa")
        await h.advance(to: 20)
        await h.discovery(autoEn0, from: "fe80::aa")
        let heard = AutoInterface.Action.Delegate.peerHeard(addr: "fe80::aa", nic: "en0")
        #expect(h.delegates.value.filter { $0 == heard } == [heard])
        await h.advance(to: 45)
        #expect(h.store.state.peers["fe80::aa"] == nil, "evicted 22 s after it was last heard")
        await h.discovery(autoEn0, from: "fe80::aa")
        #expect(h.delegates.value.filter { $0 == heard } == [heard, heard])
        #expect(!h.delegates.value.contains { if case .peersRemoved = $0 { true } else { false } },
                "the host never had it, so it is not told it left")
        await h.finish()
    }

    /// A data packet confirms its sender too (a peer sends data only to peers it holds), and the host
    /// hears of the peer before the packet, so the packet arrives on a registered interface.
    @Test func aDataPacketConfirmsItsPeerBeforeItIsDelivered() async {
        let h = AutoHarness()
        await h.startAndAccept()
        await h.discovery(autoEn0, from: "fe80::aa")
        #expect(h.delegates.value == [.peerHeard(addr: "fe80::aa", nic: "en0")],
                "the multicast alone confirms nothing")
        let packet = blob("first")
        await h.data(autoEn0, from: "fe80::aa", packet)
        #expect(h.delegates.value == [.peerHeard(addr: "fe80::aa", nic: "en0"),
                                      .peerAdded(addr: "fe80::aa", nic: "en0"),
                                      .packetReceived(addr: "fe80::aa", data: packet)])
        #expect(h.store.state.peers["fe80::aa"]?.confirmed == true)
        await h.finish()
    }

    /// A peer that once held us and has dropped us (it evicted us after we went quiet, or it no longer
    /// accepts our address) still announces, so we still hear it; it no longer reverse-announces.
    /// `AutoInterfaceWire.confirmationTimeout` (31.2 s) after its last reverse announce the host is
    /// told it is gone, and nothing more is routed to it; its next reverse announce offers it again.
    @Test func aPeerThatStopsReverseAnnouncingIsWithdrawnFromTheHostThoughStillHeard() async {
        let h = AutoHarness()
        await h.startAndAccept()
        await h.advance(to: 2)
        await h.discovery(autoEn0, from: "fe80::aa", plane: .unicastDiscovery)
        #expect(peerDelegates(h) == [.peerAdded(addr: "fe80::aa", nic: "en0")])
        // Its reverse announces stop at 2; its multicast goes on every 1.6 s.
        var t = 3.6
        while t < 33 {
            await h.advance(to: t)
            await h.discovery(autoEn0, from: "fe80::aa")
            t += 1.6
        }
        #expect(peerDelegates(h) == [.peerAdded(addr: "fe80::aa", nic: "en0")], "the job at 32 is not past 2 + 31.2")
        while t < 38 {
            await h.advance(to: t)
            await h.discovery(autoEn0, from: "fe80::aa")
            t += 1.6
        }
        #expect(h.store.state.peers["fe80::aa"] != nil, "still heard, still in the table")
        #expect(peerDelegates(h) == [.peerAdded(addr: "fe80::aa", nic: "en0"), .peersRemoved(addrs: ["fe80::aa"])],
                "withdrawn at the first peer job past 2 + 31.2 (36)")
        await h.discovery(autoEn0, from: "fe80::aa", plane: .unicastDiscovery)
        #expect(peerDelegates(h) == [.peerAdded(addr: "fe80::aa", nic: "en0"), .peersRemoved(addrs: ["fe80::aa"]),
                                      .peerAdded(addr: "fe80::aa", nic: "en0")], "offered again")
        await h.finish()
    }

    /// A peer that falls silent altogether goes on the peering timeout, not earlier because its
    /// confirmation lapsed first. The worst case: its last reverse announce 9.2 s (5.2 s plus a peer
    /// job) before its last multicast. With a 22 s confirmation it went at the peer job at 28, under
    /// 17 s after it was last heard (app scenario
    /// `aSilencedPhoneIsNotHeardAndGoesDownOnlyAtTheMediumsTimeout(lan)`).
    @Test func aPeerThatFallsSilentGoesOnThePeeringTimeoutNotBefore() async {
        let h = AutoHarness()
        await h.startAndAccept()
        await h.advance(to: 2)
        await h.discovery(autoEn0, from: "fe80::aa", plane: .unicastDiscovery)
        for k in 0...5 {   // multicast at 3.2, 4.8, … 11.2
            await h.advance(to: 3.2 + 1.6 * Double(k))
            await h.discovery(autoEn0, from: "fe80::aa")
        }
        // Silent from 11.2: the peering timeout passes at 33.2, so the peer job at 36 evicts it.
        await h.advance(to: 33)
        #expect(peerDelegates(h) == [.peerAdded(addr: "fe80::aa", nic: "en0")],
                "not withdrawn while it is within the peering timeout (last heard 11.2)")
        await h.advance(to: 37)
        #expect(peerDelegates(h) == [.peerAdded(addr: "fe80::aa", nic: "en0"), .peersRemoved(addrs: ["fe80::aa"])],
                "removed once, at the eviction")
        #expect(h.store.state.peers["fe80::aa"] == nil)
        await h.finish()
    }

    /// A peer that keeps reverse-announcing, as a reference peer does every 5.2 s, is never withdrawn.
    @Test func aPeerThatKeepsReverseAnnouncingStaysOffered() async {
        let h = AutoHarness()
        await h.startAndAccept()
        var t = 2.0
        while t < 60 {
            await h.advance(to: t)
            await h.discovery(autoEn0, from: "fe80::aa", plane: .unicastDiscovery)
            t += 5.2
        }
        #expect(peerDelegates(h) == [.peerAdded(addr: "fe80::aa", nic: "en0")])
        await h.finish()
    }

    /// The host is told of no peer it was never told of: an unconfirmed peer that times out, or whose
    /// NIC goes, leaves silently.
    @Test func anUnconfirmedPeerLeavesWithoutTellingTheHost() async {
        let h = AutoHarness()
        await h.startAndAccept()
        await h.advance(to: 2.5)
        await h.discovery(autoEn0, from: "fe80::aa")
        await h.discovery(autoEn1, from: "fe80::bb")
        await h.discovery(autoEn1, from: "fe80::cc", plane: .unicastDiscovery)
        await h.advance(to: 20)
        await h.discovery(autoEn1, from: "fe80::bb")        // fresh at 28, so it goes with its NIC
        await h.discovery(autoEn1, from: "fe80::cc")
        h.nics.setValue([autoEn0])
        await h.advance(to: 28)
        #expect(h.store.state.peers.isEmpty)
        let removals = h.delegates.value.filter { if case .peersRemoved = $0 { true } else { false } }
        #expect(removals == [.peersRemoved(addrs: ["fe80::cc"])], "aa (timed out) and bb (NIC gone) were never offered")
        await h.finish()
    }

    // MARK: Review Focus 1 / §7.2.4 echoes

    @Test func ourOwnEchoNeverCreatesAPeerEvenOnAnotherNICOrFromASecondAddress() async {
        let en2 = AutoNIC(name: "en2", index: 6, linkLocals: ["fe80::a", "fe80::b", "fe80::c"])   // adopts fe80::c
        let h = AutoHarness(nics: [autoEn0, autoEn1, en2])
        await h.startAndAccept()
        await h.advance(to: 2)
        await h.discovery(autoEn0, from: "fe80::1")
        #expect(h.store.state.nics["en0"]?.firstEcho == h.at(2))
        await h.advance(to: 3)
        // en0's echo arriving on en1 (the other NIC's socket and scope): it is en0's echo.
        await h.discovery(autoEn1, from: "fe80::1")
        #expect(h.store.state.nics["en0"]?.lastEcho == h.at(3))
        #expect(h.store.state.nics["en0"]?.firstEcho == h.at(2))
        #expect(h.store.state.nics["en1"]?.firstEcho == nil)
        // A NIC's non-adopted fe80 address (spec R6: the kernel may source multicast from it):
        // ours, so never a peer.
        await h.discovery(en2, from: "fe80::b")
        // Our address with someone else's token: dropped, and not an echo either.
        await h.discovery(autoEn1, from: "fe80::2", payload: autoToken("fe80::aa"))
        #expect(h.store.state.nics["en1"]?.firstEcho == nil)
        #expect(h.store.state.peers.isEmpty)
        #expect(h.delegates.value.isEmpty)
        await h.finish()
    }

    @Test func watchdogReportsLostAtTheSecondTickUnavailableOnceAndRecoveredAfterAnEcho() async {
        let h = AutoHarness()
        await h.startAndAccept()
        await h.advance(to: 3)
        await h.discovery(autoEn0, from: "fe80::1")         // en0 echoes once, at 3
        await h.advance(to: 4)
        #expect(h.delegates.value.isEmpty, "the first evaluation sets state silently")
        await h.advance(to: 8)
        #expect(h.delegates.value == [.carrierLost(nic: "en1"), .multicastUnavailable(nic: "en1")])
        await h.advance(to: 12)
        // en0 last echoed at 3: lost at 12, but it has echoed, so it is not "unavailable".
        #expect(h.delegates.value == [.carrierLost(nic: "en1"), .multicastUnavailable(nic: "en1"), .carrierLost(nic: "en0")])
        await h.advance(to: 13)
        await h.discovery(autoEn1, from: "fe80::2")
        await h.advance(to: 16)
        #expect(h.delegates.value == [.carrierLost(nic: "en1"), .multicastUnavailable(nic: "en1"), .carrierLost(nic: "en0"),
                                      .carrierRecovered(nic: "en1")])
        await h.advance(to: 24)
        // en1 last echoed at 13: lost again at 20. Its echo means no second "unavailable".
        #expect(h.delegates.value == [.carrierLost(nic: "en1"), .multicastUnavailable(nic: "en1"), .carrierLost(nic: "en0"),
                                      .carrierRecovered(nic: "en1"), .carrierLost(nic: "en1")])
        await h.finish()
    }

    // MARK: §7.2.5 eviction, Review Focus 2

    @Test func aPeerIsEvictedAtTheFirstTickPast22SecondsAndDataKeepsItAlive() async {
        let h = AutoHarness()
        await h.startAndAccept()
        await h.advance(to: 2.5)
        await h.discovery(autoEn0, from: "fe80::aa", plane: .unicastDiscovery)
        await h.discovery(autoEn1, from: "fe80::bb")
        await h.advance(to: 20)
        await h.data(autoEn1, from: "fe80::bb", blob("keepalive"))
        await h.advance(to: 24)
        #expect(Set(h.store.state.peers.keys) == ["fe80::aa", "fe80::bb"], "24 is not past 2.5 + 22")
        await h.advance(to: 28)
        #expect(Set(h.store.state.peers.keys) == ["fe80::bb"])
        #expect(h.delegates.value.contains(.peersRemoved(addrs: ["fe80::aa"])))
        await h.advance(to: 40)
        #expect(h.store.state.peers["fe80::bb"] != nil)
        await h.advance(to: 44)
        #expect(h.store.state.peers.isEmpty)
        #expect(h.delegates.value.filter { if case .peersRemoved = $0 { true } else { false } }
                == [.peersRemoved(addrs: ["fe80::aa"]), .peersRemoved(addrs: ["fe80::bb"])])
        await h.finish()
    }

    /// Every peer one tick removes, by eviction AND with a vanished NIC, is reported in ONE delegate,
    /// sorted: a host checking "was that my last interface?" must see them leave together.
    @Test func everyPeerOneTickRemovesIsReportedInOnePeersRemoved() async {
        let h = AutoHarness()
        await h.startAndAccept()
        await h.advance(to: 2.5)
        await h.discovery(autoEn1, from: "fe80::bb", plane: .unicastDiscovery)
        await h.discovery(autoEn0, from: "fe80::aa", plane: .unicastDiscovery)
        await h.advance(to: 20)
        await h.discovery(autoEn1, from: "fe80::cc", plane: .unicastDiscovery)       // fresh, so not evicted at 28
        await h.advance(to: 24)                             // 24 is not past 2.5 + 22: nothing goes
        #expect(h.store.state.peers.count == 3)
        h.nics.setValue([autoEn0])                          // en1 vanishes at the 28 s tick
        await h.advance(to: 28)
        let removals = h.delegates.value.filter { if case .peersRemoved = $0 { true } else { false } }
        #expect(removals == [.peersRemoved(addrs: ["fe80::aa", "fe80::bb", "fe80::cc"])],
                "aa evicted, bb evicted, cc with its NIC: one delegate")
        #expect(h.store.state.peers.isEmpty)
        await h.finish()
    }

    @Test func aDedupedDatagramDoesNotRefreshItsPeer() async {
        let h = AutoHarness()
        await h.startAndAccept()
        await h.advance(to: 2.5)
        await h.discovery(autoEn0, from: "fe80::aa")
        await h.discovery(autoEn1, from: "fe80::ab")
        await h.advance(to: 20)
        let p = blob("broadcast")
        await h.data(autoEn1, from: "fe80::ab", p)
        await h.advance(to: 20.5)
        await h.data(autoEn0, from: "fe80::aa", p)       // the same packet via the remote's other NIC
        #expect(h.store.state.peers["fe80::aa"]?.lastHeard == h.at(2.5))
        #expect(h.delegates.value.filter { if case .packetReceived = $0 { true } else { false } }
                == [.packetReceived(addr: "fe80::ab", data: p)])
        await h.advance(to: 28)
        #expect(Array(h.store.state.peers.keys) == ["fe80::ab"])
        await h.finish()
    }

    // MARK: §7.2.6 reverse announce

    @Test func reverseAnnounceAtTheFirstTickPast5_2SecondsCarriesOurTokenForThePeersNIC() async {
        let h = AutoHarness()
        await h.startAndAccept()
        await h.advance(to: 2.5)
        await h.discovery(autoEn1, from: "fe80::aa")
        let reverse = AutoCall.unicast(addr: "fe80::aa", index: 5, port: 29717, datagram: autoToken("fe80::2"))
        await h.settle()
        // The handshake: one at once when the peer is first heard (`AutoInterface.handshake`).
        #expect(h.unicasts == [reverse])
        await h.advance(to: 4)
        #expect(h.unicasts == [reverse], "4 is not past 2.5 + 5.2")
        await h.advance(to: 8)
        #expect(h.unicasts == [reverse, reverse])
        await h.advance(to: 12)
        #expect(h.unicasts == [reverse, reverse], "12 is not past 8 + 5.2")
        await h.advance(to: 16)
        #expect(h.unicasts == [reverse, reverse, reverse])
        await h.finish()
    }

    // MARK: §7.2.7 data plane

    @Test func dataFromAnUnknownAddressAndOversizeDataAreDropped() async {
        let h = AutoHarness()
        await h.startAndAccept()
        await h.discovery(autoEn0, from: "fe80::aa")
        await h.data(autoEn0, from: "fe80::cc", blob("x"))
        await h.data(autoEn0, from: "fe80::aa", blob("big", 1213))
        await h.data(autoEn0, from: "fe80::aa", Data())
        let max = blob("max", 1212)     // HW_MTU 1196 + IFAC 16 (TP:2017-2018)
        await h.data(autoEn0, from: "fe80::aa", max)
        #expect(h.delegates.value == [.peerHeard(addr: "fe80::aa", nic: "en0"), .peerAdded(addr: "fe80::aa", nic: "en0"),
                                      .packetReceived(addr: "fe80::aa", data: max)])
        await h.finish()
    }

    @Test func dedupeWindowIs0_75SecondsAndTheRingEvictsAt49Entries() async {
        let h = AutoHarness()
        await h.startAndAccept()
        await h.advance(to: 2)
        await h.discovery(autoEn0, from: "fe80::aa")
        let p = blob("p")
        func received() -> [Data] {
            h.delegates.value.compactMap { if case let .packetReceived(_, d) = $0 { d } else { nil } }
        }
        await h.advance(to: 3)
        await h.data(autoEn0, from: "fe80::aa", p)
        await h.advance(to: 3.5)
        await h.data(autoEn0, from: "fe80::aa", p)        // hit
        await h.advance(to: 3.75)
        await h.data(autoEn0, from: "fe80::aa", p)        // 3 + 0.75: miss (strict <, AI:658)
        #expect(received() == [p, p])
        await h.advance(to: 5)
        let q = (0..<49).map { blob("q\($0)") }
        for i in 0..<48 { await h.data(autoEn0, from: "fe80::aa", q[i]) }
        await h.data(autoEn0, from: "fe80::aa", q[0])     // 48 entries: still held, hit
        #expect(received().count == 2 + 48)
        await h.data(autoEn0, from: "fe80::aa", q[48])    // the 49th evicts q0
        await h.data(autoEn0, from: "fe80::aa", q[0])
        #expect(received() == [p, p] + q[0..<48] + [q[48], q[0]])
        await h.finish()
    }

    // MARK: §7.2.6 send

    /// The handshake's answer (`AutoInterface.handshake`): a reverse announce from a peer is answered
    /// at once, so the peer confirms us within a round trip instead of after up to ~8 s, but never
    /// within `handshakeReplyGap` of our last one. That bound stops two ReTiCA nodes answering each
    /// other's answers, and caps a peer that floods us at one answer a second.
    @Test func aReverseAnnounceIsAnsweredAtOnceButAtMostOnceASecond() async {
        let h = AutoHarness()
        await h.startAndAccept()
        await h.advance(to: 2)
        await h.discovery(autoEn1, from: "fe80::aa")
        let ours = AutoCall.unicast(addr: "fe80::aa", index: 5, port: 29717, datagram: autoToken("fe80::2"))
        await h.settle()
        #expect(h.unicasts == [ours], "the handshake when first heard")
        // Its answer arrives within the gap: not answered back (no ping-pong).
        await h.advance(to: 2.5)
        await h.discovery(autoEn1, from: "fe80::aa", plane: .unicastDiscovery)
        await h.settle()
        #expect(h.unicasts == [ours])
        #expect(h.store.state.peers["fe80::aa"]?.confirmed == true)
        // Its next one, from its own schedule, past the gap: answered at once, before our peer job.
        await h.advance(to: 3.5)
        await h.discovery(autoEn1, from: "fe80::aa", plane: .unicastDiscovery)
        await h.settle()
        #expect(h.unicasts == [ours, ours])
        // A flood within the gap gets nothing more.
        for _ in 0..<20 { await h.discovery(autoEn1, from: "fe80::aa", plane: .unicastDiscovery) }
        await h.settle()
        #expect(h.unicasts == [ours, ours])
        // Multicast never draws an answer from a peer we already hold.
        await h.advance(to: 4.9)
        await h.discovery(autoEn1, from: "fe80::aa")
        await h.settle()
        #expect(h.unicasts == [ours, ours])
        await h.finish()
    }

    @Test func sendGoesToThePeersNICOnTheDataPortAndUnknownAddressesAreDropped() async {
        let h = AutoHarness()
        await h.startAndAccept()
        await h.discovery(autoEn1, from: "fe80::aa")
        await h.store.send(.send(addr: "fe80::aa", data: blob("out")))
        await h.store.send(.send(addr: "fe80::zz", data: blob("nowhere")))
        await h.settle()
        #expect(h.unicasts == [
            .unicast(addr: "fe80::aa", index: 5, port: 29717, datagram: autoToken("fe80::2")),   // the handshake
            .unicast(addr: "fe80::aa", index: 5, port: 42671, datagram: blob("out")),
        ])
        await h.finish()
    }

    // MARK: §7.2.8 address change, D1-D3, R11

    @Test func anAddressChangeRebindsUsesTheNewTokenAndKeepsTheExistingPeer() async {
        let h = AutoHarness()
        await h.startAndAccept()
        await h.discovery(autoEn0, from: "fe80::aa")
        h.nics.setValue([AutoNIC(name: "en0", index: 4, linkLocals: ["fe80::9"]), autoEn1])
        await h.advance(to: 4)
        #expect(h.rebinds == [.rebind(autoBinding("en0", 4, "fe80::9"))])
        let before = h.multicasts.count
        await h.advance(to: 4.85)   // the third 1.6 s sleep ends a few attoseconds past 4.8
        #expect(Array(h.multicasts.dropFirst(before)) == [.multicast(nic: "en0", token: autoToken("fe80::9"), port: 29716),
                                                          .multicast(nic: "en1", token: autoToken("fe80::2"), port: 29716)])
        await h.store.send(.send(addr: "fe80::aa", data: blob("still")))
        await h.settle()
        #expect(h.unicasts.last == .unicast(addr: "fe80::aa", index: 4, port: 42671, datagram: blob("still")))
        // The old address's late echo is still ours.
        await h.discovery(autoEn0, from: "fe80::1")
        #expect(Array(h.store.state.peers.keys) == ["fe80::aa"])
        await h.advance(to: 8)
        #expect(h.rebinds.count == 1, "an unchanged address is not rebound again")
        await h.finish()
    }

    @Test func aVanishedNICIsUnboundWithItsPeersEvictedAndANewOneIsAdopted() async {
        let h = AutoHarness(nics: [])
        await h.store.send(.start)
        await h.settle()
        #expect(h.calls.value.first == .run([]))
        #expect(h.store.state.status == .noUsableInterfaces)
        #expect(h.delegates.value == [.noUsableInterfaces])
        h.nics.setValue([autoEn0])
        await h.advance(to: 4)
        #expect(h.rebinds == [.rebind(autoBinding("en0", 4, "fe80::1"))])
        #expect(h.store.state.status == .running)
        await h.discovery(autoEn0, from: "fe80::aa", plane: .unicastDiscovery)
        await h.advance(to: 4.85)
        #expect(h.multicasts.last == .multicast(nic: "en0", token: autoToken("fe80::1"), port: 29716))
        h.nics.setValue([])
        await h.advance(to: 8)
        #expect(h.calls.value.contains(.unbind("en0")))
        #expect(h.store.state.peers.isEmpty)
        #expect(h.store.state.status == .noUsableInterfaces)
        #expect(h.delegates.value == [.noUsableInterfaces, .peerAdded(addr: "fe80::aa", nic: "en0"),
                                      .peersRemoved(addrs: ["fe80::aa"]), .noUsableInterfaces])
        await h.finish()
    }

    @Test func aDataPortClashSurfacesOnlyDataPortInUseRetriesEveryTickAndTheWatchdogResumesOnceBound() async {
        let h = AutoHarness()
        await h.store.send(.start)
        await h.settle()
        let clash = AutoSocketEvent.bindFailed(nic: "en0", plane: .data, errno: EADDRINUSE)
        await h.store.send(.socketEvent(clash))
        await h.store.send(.socketEvent(.bound(nic: "en1")))
        await h.advance(to: 1.6)
        #expect(h.multicasts.suffix(1) == [.multicast(nic: "en1", token: autoToken("fe80::2"), port: 29716)],
                "en0 does not announce while its data plane is down")
        // The clash persists: every retry fails again. Three ticks, past the 6.5 s echo timeout.
        for (i, t) in [4.0, 8.0, 12.0].enumerated() {
            await h.advance(to: t)
            #expect(h.rebinds.count == i + 1, "retried at \(t)")
            await h.store.send(.socketEvent(clash))
        }
        #expect(h.delegates.value.filter { nicOf($0) == "en0" } == [.dataPortInUse(nic: "en0")],
                "a down NIC reports only the clash, never carrierLost / multicastUnavailable")
        #expect(h.delegates.value.contains(.carrierLost(nic: "en1")), "the healthy NIC is still watched")
        // The clash clears on the next retry.
        await h.advance(to: 12.5)
        await h.store.send(.socketEvent(.bound(nic: "en0")))
        await h.advance(to: 14.5)
        #expect(h.multicasts.suffix(2) == [.multicast(nic: "en0", token: autoToken("fe80::1"), port: 29716),
                                           .multicast(nic: "en1", token: autoToken("fe80::2"), port: 29716)])
        await h.advance(to: 16)
        #expect(h.rebinds.count == 3, "no retry once bound")
        #expect(h.delegates.value.filter { nicOf($0) == "en0" } == [.dataPortInUse(nic: "en0")],
                "the echo clock restarted at the bind (12.5): 16 is the silent first pass")
        await h.advance(to: 20)
        #expect(h.delegates.value.filter { nicOf($0) == "en0" }
                == [.dataPortInUse(nic: "en0"), .carrierLost(nic: "en0"), .multicastUnavailable(nic: "en0")])
        await h.finish()
    }

    /// A down NIC announces nothing, so the run of denied announces stops while it is down. The
    /// announces that failed before the gap do not count toward the 6.5 s after it.
    @Test func aRunOfDeniedAnnouncesInterruptedByADownNICStartsOver() async {
        let h = AutoHarness(nics: [autoEn0])
        h.multicastResult.setValue(.failed(errno: EHOSTUNREACH))
        await h.startAndAccept()
        await h.store.send(.socketEvent(.bound(nic: "en0")))
        await h.advance(to: 5)                          // announces at 0, 1.6, 3.2, 4.8 failed
        await h.store.send(.socketEvent(.readFailed(nic: "en0", plane: .data, errno: EBADF)))
        await h.advance(to: 12)
        #expect(!h.delegates.value.contains(.localNetworkDenied), "a down NIC is silent, not denied")
        #expect(!h.delegates.value.contains(.carrierLost(nic: "en0")))
        await h.advance(to: 12.5)
        await h.store.send(.socketEvent(.bound(nic: "en0")))
        await h.advance(to: 19.5)                       // announces from 12.8 to 19.2: a 6.4 s run
        #expect(!h.delegates.value.contains(.localNetworkDenied), "the 5 s before the gap were counted")
        await h.advance(to: 21)                         // 20.8: the run has lasted 8 s
        #expect(h.delegates.value.filter { $0 == .localNetworkDenied }.count == 1)
        await h.finish()
    }

    @Test func aJoinThatFailsOnALaterRebindIsRetriedNotSkipped() async {
        let h = AutoHarness()
        await h.store.send(.start)
        await h.settle()
        await h.store.send(.socketEvent(.bound(nic: "en0")))
        await h.store.send(.socketEvent(.bound(nic: "en1")))
        h.nics.setValue([AutoNIC(name: "en0", index: 4, linkLocals: ["fe80::9"]), autoEn1])
        await h.advance(to: 4)
        #expect(h.rebinds == [.rebind(autoBinding("en0", 4, "fe80::9"))])
        // A transient join failure during the address change.
        await h.store.send(.socketEvent(.bindFailed(nic: "en0", plane: .multicastDiscovery, errno: EADDRNOTAVAIL)))
        await h.settle()
        #expect(!h.calls.value.contains(.unbind("en0")))
        #expect(h.store.state.nics["en0"]?.failed == [.multicastDiscovery])
        #expect(!h.delegates.value.contains(.multicastUnavailable(nic: "en0")))
        await h.advance(to: 8)
        #expect(h.rebinds == [.rebind(autoBinding("en0", 4, "fe80::9")), .rebind(autoBinding("en0", 4, "fe80::9"))])
        await h.store.send(.socketEvent(.bound(nic: "en0")))
        let before = h.multicasts.count
        await h.advance(to: 9.65)
        #expect(Array(h.multicasts.dropFirst(before)).first == .multicast(nic: "en0", token: autoToken("fe80::9"), port: 29716))
        await h.finish()
    }

    @Test func aDeniedSendFromAStoppedSessionDoesNotMarkTheNextOne() async {
        let h = AutoHarness()
        h.holdFirstSessionMulticast.setValue(true)     // session 1's announce returns EHOSTUNREACH, late
        await h.store.send(.start)
        await h.settle()
        #expect(h.multicasts.first == .multicast(nic: "en0", token: autoToken("fe80::1"), port: 29716))
        await h.store.send(.stop)
        for _ in 0..<200 where !h.store.state.isIdle { await h.settle() }
        await h.store.send(.start)                      // session 2: every send succeeds
        await h.settle()
        h.holdFirstSessionMulticast.setValue(false)     // the stale failure arrives now
        await h.settle()
        await h.advance(to: 12)
        #expect(!h.delegates.value.contains(.localNetworkDenied), "\(h.delegates.value)")
        await h.finish()
    }

    @Test func aFailedMulticastJoinSkipsTheNICForTheSession() async {
        let h = AutoHarness()
        await h.store.send(.start)
        await h.settle()
        await h.store.send(.socketEvent(.bindFailed(nic: "en0", plane: .multicastDiscovery, errno: EADDRNOTAVAIL)))
        await h.settle()
        #expect(h.calls.value.contains(.unbind("en0")))
        #expect(h.store.state.nics["en0"] == nil)
        #expect(h.delegates.value == [.multicastUnavailable(nic: "en0")])
        await h.advance(to: 4)
        #expect(h.rebinds.isEmpty, "not re-adopted while it is still present")
        await h.finish()
    }

    // MARK: §8.4 local network denied

    @Test func localNetworkDeniedIsEmittedOnceAfterDeniedSendsAndNoEcho() async {
        let h = AutoHarness()
        h.multicastResult.setValue(.failed(errno: EHOSTUNREACH))
        await h.store.send(.start)
        await h.advance(to: 4)
        #expect(!h.delegates.value.contains(.localNetworkDenied), "not before 6.5 s without an echo")
        await h.advance(to: 8)
        await h.advance(to: 16)
        #expect(h.delegates.value.filter { $0 == .localNetworkDenied }.count == 1)
        await h.finish()
    }

    @Test func localNetworkDeniedNeedsADeniedErrnoAndNoEcho() async {
        let a = AutoHarness()
        a.multicastResult.setValue(.failed(errno: ENXIO))
        await a.store.send(.start)
        await a.advance(to: 12)
        #expect(!a.delegates.value.contains(.localNetworkDenied))
        await a.finish()

        let b = AutoHarness()
        b.multicastResult.setValue(.failed(errno: EPERM))
        await b.startAndAccept()
        await b.discovery(autoEn0, from: "fe80::1")
        await b.advance(to: 12)
        #expect(!b.delegates.value.contains(.localNetworkDenied))
        await b.finish()
    }

    /// The network coming up (Wi-Fi joining, an address still tentative) fails a few announces with
    /// the same errno as a denial. Announces that then succeed end the run: denial fails every one.
    @Test func aRunOfDeniedAnnouncesThatEndsIsNotDenial() async {
        let h = AutoHarness()
        h.multicastResult.setValue(.failed(errno: EHOSTUNREACH))
        await h.store.send(.start)
        await h.advance(to: 4)                          // announces at 0, 1.6, 3.2 failed
        h.multicastResult.setValue(.sent)
        await h.advance(to: 20)                         // they succeed from 4.8 on, with no echo
        #expect(!h.delegates.value.contains(.localNetworkDenied), "\(h.delegates.value)")
        await h.finish()
    }

    /// An echo proves the permission for the whole session. A NIC that leaves and comes back (Wi-Fi
    /// dropping) is adopted anew with no echo of its own, and its first announces may fail.
    @Test func deniedAnnouncesAfterAnEchoThisSessionAreNotDenial() async {
        let h = AutoHarness(nics: [autoEn0])
        await h.startAndAccept()
        await h.store.send(.socketEvent(.bound(nic: "en0")))
        await h.discovery(autoEn0, from: "fe80::1")     // our own echo
        #expect(h.store.state.echoHeard)
        h.nics.setValue([])
        await h.advance(to: 4)
        #expect(h.store.state.nics.isEmpty)
        h.nics.setValue([autoEn0])
        h.multicastResult.setValue(.failed(errno: EHOSTUNREACH))
        await h.advance(to: 8)
        #expect(h.store.state.nics["en0"] != nil)
        #expect(h.store.state.nics["en0"]?.firstEcho == nil, "adopted anew")
        await h.advance(to: 24)
        #expect(!h.delegates.value.contains(.localNetworkDenied), "\(h.delegates.value)")
        await h.finish()
    }

    /// A peer that left the network answers `EHOSTUNREACH` too. Only announces are evidence.
    @Test func aFailedSendToAPeerIsNotEvidenceOfDenial() async {
        let h = AutoHarness(nics: [autoEn0])
        h.unicastResult.setValue(.failed(errno: EHOSTUNREACH))
        await h.startAndAccept()
        await h.store.send(.socketEvent(.bound(nic: "en0")))
        await h.discovery(autoEn0, from: "fe80::aa")
        await h.store.send(.send(addr: "fe80::aa", data: blob("gone")))
        await h.advance(to: 12)                         // reverse announces to the peer fail as well
        #expect(h.unicasts.count >= 2)
        #expect(!h.delegates.value.contains(.localNetworkDenied), "\(h.delegates.value)")
        await h.finish()
    }

    @Test func aNewSessionForgetsTheEcho() async {
        let h = AutoHarness(nics: [autoEn0])
        await h.startAndAccept()
        await h.discovery(autoEn0, from: "fe80::1")
        #expect(h.store.state.echoHeard)
        await h.store.send(.stop)
        for _ in 0..<200 where !h.store.state.isIdle { await h.settle() }
        await h.store.send(.start)
        await h.settle()
        #expect(!h.store.state.echoHeard)
        await h.finish()
    }

    // MARK: §7.2.9 / Review Focus 3 stop

    @Test func afterStopLateSocketEventsAndTicksSurfaceNothing() async throws {
        let h = AutoHarness()
        await h.startAndAccept()
        let session = try #require(h.sessions.value.first)
        session.yield(.datagram(nic: "en0", plane: .unicastDiscovery, source: "fe80::aa", sourceScope: 4, payload: autoToken("fe80::aa")))
        for _ in 0..<200 where h.store.state.peers.isEmpty { await Task.megaYield() }
        #expect(h.delegates.value == [.peerAdded(addr: "fe80::aa", nic: "en0")], "the stream reaches the reducer")
        await h.store.send(.stop)
        await h.settle()
        #expect(h.calls.value.last == .stop)
        #expect(h.store.state.peers.isEmpty && h.store.state.nics.isEmpty && !h.store.state.accepting)
        let callsAtStop = h.calls.value.count
        session.yield(.datagram(nic: "en0", plane: .multicastDiscovery, source: "fe80::bb", sourceScope: 4, payload: autoToken("fe80::bb")))
        await h.settle()
        // Late events that did get queued, and late ticks, reach a stopped reducer and do nothing.
        await h.store.send(.socketEvent(.datagram(nic: "en0", plane: .multicastDiscovery, source: "fe80::cc", sourceScope: 4, payload: autoToken("fe80::cc"))))
        await h.store.send(.socketEvent(.datagram(nic: "en0", plane: .data, source: "fe80::aa", sourceScope: 4, payload: blob("late"))))
        await h.store.send(.socketEvent(.bindFailed(nic: "en0", plane: .data, errno: EADDRINUSE)))
        await h.store.send(.announceTick)
        await h.store.send(.peerJobTick)
        await h.store.send(.peeringWaitElapsed)
        await h.advance(to: 40)
        #expect(h.store.state.peers.isEmpty && !h.store.state.accepting)
        #expect(h.delegates.value == [.peerAdded(addr: "fe80::aa", nic: "en0")])
        #expect(h.calls.value.count == callsAtStop, "no driver call after stop: \(h.calls.value.dropFirst(callsAtStop))")
        #expect(h.ended.value == 1)
        await h.finish()
    }

    @Test func aStartDuringAStopInFlightWaitsForTheStopToReturn() async {
        let h = AutoHarness()
        await h.store.send(.start)
        await h.settle()
        h.holdStop.setValue(true)
        await h.store.send(.stop)
        await h.store.send(.start)
        await h.settle()
        #expect(h.calls.value.filter { if case .run = $0 { true } else { false } }.count == 1, "deferred")
        h.holdStop.setValue(false)
        for _ in 0..<400 where h.calls.value.filter({ if case .run = $0 { true } else { false } }).count < 2 { await Task.megaYield() }
        let kinds = h.calls.value.compactMap { c -> String? in
            switch c { case .run: "run"; case .stop: "stop"; default: nil }
        }
        #expect(kinds == ["run", "stop", "run"])
        await h.advance(to: 1.92)
        #expect(h.store.state.status == .running)
        await h.finish()
    }
}

/// A host that puts a `.stop` in the SAME burst as the `.start` that builds the stream and timer
/// effects, before any of their tasks has registered its cancel id (see `DriverEpoch`).
private struct AutoBurstHost: Reducer {
    struct State: Equatable { var auto: AutoInterface.State }
    @CasePathable
    enum Action: Equatable {
        case auto(AutoInterface.Action)
        case startThenStop
    }
    var body: some ReducerOf<Self> {
        Reduce { _, action in
            if case .startThenStop = action { return .concatenate(.send(.auto(.start)), .send(.auto(.stop))) }
            return .none
        }
        Scope(state: \.auto, action: \.auto) { AutoInterface() }
    }
}

@MainActor @Suite struct AutoInterfaceStartEpochTests {
    @Test func aStopInTheStartsBurstLeavesNothingRunning() async {
        for run in 0..<5 {
            let calls = LockIsolated<[AutoCall]>([])
            let clock = TestClock<Duration>()
            let store = TestStore(initialState: AutoBurstHost.State(auto: AutoInterface.State())) {
                AutoBurstHost()
            } withDependencies: {
                $0.autoInterfaceDriver = AutoInterfaceDriver(
                    interfaces: { [autoEn0] },
                    run: { b in calls.withValue { $0.append(.run(b)) }; return AsyncStream { _ in } },
                    rebind: { b in calls.withValue { $0.append(.rebind(b)) } },
                    unbind: { n in calls.withValue { $0.append(.unbind(n)) } },
                    sendMulticast: { n, t, p in calls.withValue { $0.append(.multicast(nic: n, token: t, port: p)) }; return .sent },
                    sendUnicast: { a, i, p, d in calls.withValue { $0.append(.unicast(addr: a, index: i, port: p, datagram: d)) }; return .sent },
                    stop: { calls.withValue { $0.append(.stop) } })
                $0.continuousClock = clock
                $0.date = DateGenerator { Date(timeIntervalSince1970: 1_000_000) }
            }
            store.exhaustivity = .off
            await store.send(.startThenStop)
            for _ in 0..<50 { await Task.megaYield() }
            await clock.advance(by: .seconds(30))
            for _ in 0..<50 { await Task.megaYield() }
            await store.skipReceivedActions(strict: false)
            #expect(calls.value == [.stop], "run \(run): \(calls.value)")
            #expect(store.state.auto.isIdle, "run \(run)")
        }
    }
}

/// The NIC a NIC-scoped delegate names.
func nicOf(_ d: AutoInterface.Action.Delegate) -> String? {
    switch d {
    case let .carrierLost(n), let .carrierRecovered(n), let .multicastUnavailable(n), let .dataPortInUse(n): n
    case let .peerAdded(_, n): n
    default: nil
    }
}

extension Data {
    init(hex: String) {
        var out = Data()
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            out.append(UInt8(hex[i..<j], radix: 16)!)
            i = j
        }
        self = out
    }
}

/// The peer delegates only: a long test that feeds no echoes also sees each NIC's no-echo reports.
@MainActor private func peerDelegates(_ h: AutoHarness) -> [AutoInterface.Action.Delegate] {
    h.delegates.value.filter {
        switch $0 {
        case .peerAdded, .peersRemoved: true
        default: false
        }
    }
}
