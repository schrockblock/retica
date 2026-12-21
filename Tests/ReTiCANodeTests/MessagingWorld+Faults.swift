import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCANode
@testable import ReTiCA
@testable import ReTiCAInterfaces
@testable import ReTiCATransport

// MARK: Per-medium faults

extension MessagingWorld {
    /// From now on no multicast or unicast LAN datagram leaves `node` or reaches it. Its hub or uplink
    /// socket is untouched. Its AutoInterface stays up and the node is told nothing: no interface
    /// goes down at it. It learns each LAN peer is gone only when the peer's discovery packets stop,
    /// after the peering timeout (22-26 s), and every other node learns the same of it.
    /// On a node that is not on the LAN, nothing happens.
    func leaveLAN(_ node: Messenger) {
        if node.port.media.contains(.lan) { silence(node, on: .lan) }
    }

    /// `node` is on the LAN again. Datagrams written while it was away were lost, not queued.
    func rejoinLAN(_ node: Messenger) { restore(node, on: .lan) }

    /// From now on every LAN datagram `node` writes leaves from a link-local address other than the
    /// one its discovery token names, as a kernel choosing the source of an unbound socket on a NIC
    /// with two link-local addresses did before the driver bound its senders (2026-12-21). Every
    /// peer then rejects its announces (the token does not hash the source) and drops its data
    /// (unknown source), while `node` still hears them all: a one-way LAN. The node is told nothing.
    func sendFromAnotherLinkLocal(_ node: Messenger) {
        precondition(node.port.media.contains(.lan), "\(node.name) is not on the LAN")
        node.port.lanSourceOverride = newLinkLocal()
    }

    /// The node's connection to its relay fails: it is told, the relay's side is not, and nothing
    /// crosses until it dials again. The LAN is untouched. With `redialable`, the node must have been
    /// built with `reconnectingUplinks` and dials again 5 s later; without, it must not have been, and
    /// it stays down.
    func dropUplink(of node: Messenger, redialable: Bool) {
        precondition(node.reconnects == redialable,
                     "redialable: \(redialable) needs a node built with reconnectingUplinks: \(redialable)")
        precondition(node.port.media.contains(.uplink), "\(node.name) has no uplink")
        dropSocket(of: node.port)
    }

    /// The medium of `sender`'s learned route to `recipient` (`Messenger.medium(of:)`): `.lan` for an
    /// `auto:` id, `.uplink` for the sender's connection to its relay, `.hub` for its TCP slot on the
    /// shared segment, `.tcpServer` for an accepted connection (`tcpserver:`) or its dial to a
    /// listener, `.ble`, `.meshtastic(preset:)`, `.meshCore`, `.rnode` by their prefixes; nil with no
    /// route. An id that is none of the sender's media records an issue and returns nil (chosen over
    /// an extra case: a later task that meets such a route sees a failure, not an abort).
    func routeMedium(from sender: Messenger, to recipient: Messenger) -> Medium? {
        guard let route = sender.store.state.endpoint.transport.learned[recipient.address] else { return nil }
        if let medium = sender.medium(of: route.interfaceID) { return medium }
        // A route on an interface that is none of the sender's media (for example the "push" id that
        // `drainPushInbox` credits packets to): record it and answer nil, so a scenario that probes
        // such a state fails with a message instead of aborting the test process.
        let id = route.interfaceID.rawValue
        Issue.record("\(sender.name)'s route to \(recipient.name) is on \(id), which is no medium it has")
        return nil
    }

    /// DATA and LINKREQUEST packets for `destination` (what the push hub pushes) that the node wrote
    /// to any of its TCP connections at or after `since` (virtual time since the world began), lost
    /// frames included.
    func packetsWrittenToHub(by node: Messenger, to destination: Data, since: Duration) -> Int {
        var count = 0
        for socket in node.port.wiring.sockets.values {
            for (frame, at) in socket.out.value where at >= since {
                var deframer = HDLCDeframer()
                for raw in deframer.ingest(frame) {
                    guard let packet = Packet(raw: raw), packet.destinationHash == destination,
                          packet.packetType == .data || packet.packetType == .linkRequest else { continue }
                    count += 1
                }
            }
        }
        return count
    }

    /// DATA and LINKREQUEST packets for `destination` that the node wrote at or after `since`
    /// (virtual time since the world began), on any medium: to its TCP connections (as
    /// `packetsWrittenToHub`) and as LAN unicast data datagrams, lost ones included. For a message
    /// sent as one packet these are its copies; for one that needs a link, its link requests (the
    /// link's own packets are addressed to the link, not the destination).
    func packetsSent(by node: Messenger, to destination: Data, since: Duration) -> Int {
        var count = packetsWrittenToHub(by: node, to: destination, since: since)
        let datagrams = node.port.wiring.lanOut.value
        let times = node.port.wiring.lanOutAt.value
        for (datagram, at) in zip(datagrams, times) where at >= since {
            guard case let .unicast(_, port, payload) = datagram, port == AutoInterfaceWire.defaultDataPort,
                  let packet = Packet(raw: payload), packet.destinationHash == destination,
                  packet.packetType == .data || packet.packetType == .linkRequest else { continue }
            count += 1
        }
        return count
    }

    /// LAN datagrams that reached `node` from `sender`, ever: handed to a live AutoInterface session
    /// of `node`'s. A datagram sent while `node`'s AutoInterface is stopped (`stopLAN`) is not counted.
    func lanDatagramsReceived(by node: Messenger, from sender: Messenger) -> Int {
        heard(by: node, from: sender, on: .lan)
    }

    /// The host stops the node's AutoInterface cleanly. It sends `.auto(.stop)`, as ReTiCAMsgr does on
    /// iOS when it goes to the background, and stands for any clean LAN stop: turning the LAN setting
    /// off (`.removeAuto`) runs the same `disconnectAllAutoPeers` (TransportEndpoint.swift:855-866).
    /// Every LAN peer is reported down AT THE NODE at once
    /// (`TransportEndpoint` `.auto(.interface(.stop))` → `disconnectAllAutoPeers`), and it neither
    /// sends nor hears anything on the LAN from now on. Its TCP sockets are untouched. The OTHER
    /// nodes are told nothing and evict it after the peering timeout (22-26 s).
    func stopLAN(_ node: Messenger) async {
        await take(node, offOf: .lan)
    }

    /// Path requests for `destination` the node wrote at or after `since` (virtual time since the
    /// world began), to any of its TCP connections or as LAN unicast data datagrams, lost ones
    /// included.
    func pathRequestsSent(by node: Messenger, for destination: Data, since: Duration = .zero) -> Int {
        func isRequest(_ raw: Data) -> Bool {
            guard let packet = Packet(raw: raw) else { return false }
            return packet.destinationHash == Transport.pathRequestDestinationHash
                && Data(packet.payload.prefix(16)) == destination
        }
        var count = 0
        for socket in node.port.wiring.sockets.values {
            for (frame, at) in socket.out.value where at >= since {
                var deframer = HDLCDeframer()
                count += deframer.ingest(frame).filter(isRequest).count
            }
        }
        let datagrams = node.port.wiring.lanOut.value
        let times = node.port.wiring.lanOutAt.value
        for (datagram, at) in zip(datagrams, times) where at >= since {
            if case let .unicast(_, port, payload) = datagram, port == AutoInterfaceWire.defaultDataPort,
               isRequest(payload) { count += 1 }
        }
        return count
    }

    /// What `flap` saw: how many times the node was off the medium, and in how many of those
    /// windows nothing of its reached any node there (the fault really cut it off).
    struct FlapEvidence: Equatable { var offWindows: Int; var silentOffWindows: Int }

    /// `flap(node, on: .lan, …)`.
    func flapLAN(_ node: Messenger, every period: Int, for seconds: Int, step: Int = 5,
                 tick: (Int) async -> Void) async -> FlapEvidence {
        await flap(node, on: .lan, period: period, for: seconds, step: step, tick: tick)
    }
}

// MARK: Faults on every medium
//
// Three faults, the same on every medium, so a scenario names the medium and nothing else:
//  - `take(_:offOf:)` / `putBack(_:onto:)`: the node's interface on the medium goes down and the
//    node is told (its Transport deregisters it); `putBack` brings it up again.
//      hub, uplink: the host disconnects that TCP slot (`.disconnect`), and redials it (`.connect`).
//        The relay's end of an uplink is not told (see `dropSocket`).
//      lan: the host stops AutoInterface (`.auto(.stop)`), and starts it again.
//      tcpServer: a listening node stops its listener (every dialer is dropped and told; a
//        reconnecting dialer's redials are refused until it listens again); a dialing node
//        disconnects its slot (the listener sees the connection close).
//      ble: the host stops BLE (every channel closes at both ends), and starts it again.
//      meshtastic, rnode, meshCore: the phone loses its radio (the driver reports `.disconnected`),
//        and the radio comes back (`.connected`).
//  - `silence(_:on:)` / `restore(_:on:)`: the node is out of reach on the medium. Nothing it sends
//    there reaches anyone and nothing reaches it, and no interface goes down AT ONCE: the node and
//    its peers learn of it only the way production does (`silentLifetime`): TCP keepalive (24-29 s,
//    each end told; redials wait out the 15 s connect timeout), BLE supervision timeout, the LAN's
//    peering timeout (22-26 s); a radio never notices. What was sent meanwhile is lost, not
//    queued. `keepingConnections: true` keeps TCP and BLE connections up for as long as the silence
//    lasts (sockets without keepalive, the field state before a250d52).
//  - `flap(_:on:period:for:)`: silence and restore, alternately.
// Plus `changeNetwork`, the Wi-Fi to cellular change: every Wi-Fi connection of the node stops
// carrying; the hub and uplink sockets die by their keepalive and redial over cellular.

extension MessagingWorld {
    /// The node's interface on `medium` goes down, and the node is told (see the table above).
    func take(_ node: Messenger, offOf medium: Medium) async {
        precondition(node.port.media.contains(medium), "\(node.name) is not on \(medium)")
        node.port.taken.insert(medium)
        switch medium {
        case .hub:
            await node.store.send(.endpoint(.tcpClients(.element(id: InterfaceID("tcp:\(node.name)"), action: .disconnect))))
        case .uplink:
            await node.store.send(.endpoint(.tcpClients(.element(id: node.relaySlotID, action: .disconnect))))
        case .lan:
            await node.store.send(.endpoint(.auto(.stop)))
        case .tcpServer:
            if let listener = node.port.dialsListener {
                await node.store.send(.endpoint(.tcpClients(.element(id: InterfaceID("tcp:\(listener)"),
                                                                     action: .disconnect))))
            } else {
                await node.store.send(.endpoint(.tcpServer(.stop)))
            }
        case .ble:
            await node.store.send(.endpoint(.ble(.stop)))
        case .meshtastic:
            node.port.wiring.mesh.taken.setValue(true)
            node.port.wiring.mesh.deliver(node.port.wiring.mesh.offline)
        case .meshCore:
            node.port.wiring.core.taken.setValue(true)
            node.port.wiring.core.deliver(node.port.wiring.core.offline)
        case .rnode:
            node.port.wiring.rnode.taken.setValue(true)
            node.port.wiring.rnode.deliver(node.port.wiring.rnode.offline)
        }
        await settle()
    }

    /// The node's interface on `medium` comes up again after `take`.
    func putBack(_ node: Messenger, onto medium: Medium) async {
        precondition(node.port.media.contains(medium), "\(node.name) is not on \(medium)")
        node.port.taken.remove(medium)
        switch medium {
        case .hub:
            await node.store.send(.endpoint(.tcpClients(.element(id: InterfaceID("tcp:\(node.name)"), action: .connect))))
        case .uplink:
            await node.store.send(.endpoint(.tcpClients(.element(id: node.relaySlotID, action: .connect))))
        case .lan:
            await node.store.send(.endpoint(.auto(.start)))
        case .tcpServer:
            if let listener = node.port.dialsListener {
                await node.store.send(.endpoint(.tcpClients(.element(id: InterfaceID("tcp:\(listener)"),
                                                                     action: .connect))))
            } else {
                await node.store.send(.endpoint(.tcpServer(.start)))
            }
        case .ble:
            await node.store.send(.endpoint(.ble(.start)))
        case .meshtastic:
            node.port.wiring.mesh.taken.setValue(false)
            node.port.wiring.mesh.deliver(node.port.wiring.mesh.online)
        case .meshCore:
            node.port.wiring.core.taken.setValue(false)
            node.port.wiring.core.deliver(node.port.wiring.core.online)
        case .rnode:
            node.port.wiring.rnode.taken.setValue(false)
            node.port.wiring.rnode.deliver(node.port.wiring.rnode.online)
        }
        await settle()
    }

    /// From now on nothing `node` sends on `medium` reaches anyone and nothing reaches it there. It
    /// is told nothing; its interfaces there stay up until the medium's own timeout notices, as on
    /// a device (`silentLifetime`): each end of a TCP connection dies after 24 s (it wrote since) or
    /// 29 s (idle) and is told, and a redial waits out the 15 s connect timeout; a BLE link drops at
    /// the supervision timeout (`WorldRadio.bleSupervisionTimeout`) and both ends are told; the LAN
    /// evicts its peers after 22-26 s; a radio never notices.
    ///
    /// With `keepingConnections` (TCP and BLE), the connections outlive the silence: the field state
    /// before a250d52, when sockets ran without keepalive and a dead connection stayed "connected".
    func silence(_ node: Messenger, on medium: Medium, keepingConnections: Bool = false) {
        precondition(node.port.media.contains(medium), "\(node.name) is not on \(medium)")
        if node.port.silenced.insert(medium).inserted { node.port.silencedAt[medium] = elapsed }
        if keepingConnections {
            node.port.silenceKeepsConnections.insert(medium)
        } else {
            node.port.silenceKeepsConnections.remove(medium)
        }
    }

    /// `node` is reachable on `medium` again. What was sent while it was silenced was lost. A BLE peer
    /// whose link dropped is discovered again; a TCP socket that died redials as its interface does.
    func restore(_ node: Messenger, on medium: Medium) {
        node.port.silenced.remove(medium)
        node.port.silencedAt[medium] = nil
        node.port.silenceKeepsConnections.remove(medium)
        node.port.silenceEndsWhenSocketDies.remove(medium)
    }

    /// How long a node silenced on `medium` (without `keepingConnections`) stays up there: still up
    /// at `stillUpAt` seconds after the silence began, down by `goneBy`. Nil on a radio (it never
    /// notices). TCP: 24-29 s (`WorldTCP`); LAN: peering timeout 22 s, found by a 4 s job, counted
    /// from the last discovery heard (at most 1.6 s before the silence); BLE: the supervision timeout.
    static func silentLifetime(_ medium: Medium) -> (stillUpAt: Int, goneBy: Int)? {
        switch medium {
        case .hub, .uplink, .tcpServer: (WorldTCP.userTimeout - 1, WorldTCP.keepaliveGivesUp + 1)
        case .lan: (20, 27)
        case .ble:
            (Int(WorldRadio.bleSupervisionTimeout.components.seconds) - 1,
             Int(WorldRadio.bleSupervisionTimeout.components.seconds) + 1)
        case .meshtastic, .rnode, .meshCore: nil
        }
    }

    /// The TCP slot through which `node` reaches `medium` (hub, uplink, or its dial to a listener).
    func tcpSlot(of node: Messenger, on medium: Medium) -> InterfaceID? {
        switch medium {
        case .hub: node.port.media.contains(.hub) ? InterfaceID("tcp:\(node.name)") : nil
        case .uplink: node.port.media.contains(.uplink) ? node.relaySlotID : nil
        case .tcpServer: node.port.dialsListener.map { InterfaceID("tcp:\($0)") }
        default: nil
        }
    }

    /// Dials of `node` that waited out the connect timeout: when each was made and when it failed.
    func dialTimeouts(of node: Messenger) -> [(dialedAt: Duration, failedAt: Duration)] {
        node.port.timedOutDials
    }

    /// For `seconds` of virtual time, `node` is silenced on `medium`, `period` seconds later restored,
    /// `period` seconds later silenced again, and so on (silenced for the first `period`). `tick` is
    /// called at the start of every `period`, with the seconds passed since the flapping began,
    /// before the time passes. Time passes in `step`-second steps.
    func flap(_ node: Messenger, on medium: Medium, period: Int, for seconds: Int, step: Int = 5,
              tick: (Int) async -> Void = { _ in }) async -> FlapEvidence {
        var evidence = FlapEvidence(offWindows: 0, silentOffWindows: 0)
        func heardFromNode() -> Int { ports.reduce(0) { $0 + ($1.heard[medium]?[node.name] ?? 0) } }
        var passed = 0
        var off = true
        while passed < seconds {
            if off { silence(node, on: medium) } else { restore(node, on: medium) }
            // Counted from before `tick`, so what it sends (carried at once) counts in the window.
            let heardBefore = heardFromNode()
            await tick(passed)
            await advance(seconds: period, step: step)
            if off {
                evidence.offWindows += 1
                if heardFromNode() == heardBefore { evidence.silentOffWindows += 1 }
            }
            passed += period
            off.toggle()
        }
        restore(node, on: medium)
        return evidence
    }

    /// The phone moves from Wi-Fi to cellular. Every connection it made over Wi-Fi stops carrying at
    /// once, and nothing tells it:
    ///  - the LAN: silenced from now on (restore with `restore(_:on: .lan)`);
    ///  - its hub and uplink sockets: silent until each one's keepalive gives up (24 s if the node
    ///    wrote since, else 29 s, `WorldTCP`), when the node is told it dropped; the redial 5 s later
    ///    goes over cellular and succeeds (the hub is on the internet). Needs `reconnectingUplinks`.
    ///  - `.tcpServer`: silenced from now on, as a LAN peer's listener is not reachable over
    ///    cellular and its own listener is not reachable from LAN dialers. Its dials die by their
    ///    keepalive and their redials wait out the connect timeout; the connections its listener
    ///    accepted die at both ends by their keepalives, and dialers' redials time out. Restore with
    ///    `restore(_:on: .tcpServer)` when it is back on that Wi-Fi.
    ///
    /// NOT modelled: `DialRoute` (no dial here goes over a particular network, so nothing fails on
    /// Wi-Fi and moves to cellular), a new address on another network, AutoInterface losing its
    /// interface address, the relay's end of the old uplink noticing, a listener the node dials that
    /// is on the internet rather than the LAN (it would be reached over cellular), and BLE or radios
    /// (not Wi-Fi; untouched).
    func changeNetwork(_ node: Messenger) {
        precondition(node.reconnects, "changeNetwork needs a node built with reconnectingUplinks")
        for medium in [Medium.lan, .tcpServer, .hub, .uplink] where node.port.media.contains(medium) {
            silence(node, on: medium)
        }
        for medium in [Medium.hub, .uplink] where node.port.media.contains(medium) {
            node.port.silenceEndsWhenSocketDies.insert(medium)
        }
    }

    /// What reached `node` on `medium` from `sender` so far (frames, datagrams, BLE packets, radio
    /// frames), counted as it is handed to the node's live interface.
    func heard(by node: Messenger, from sender: Messenger, on medium: Medium) -> Int {
        node.port.heard[medium]?[sender.name] ?? 0
    }

    /// Everything that reached `node` on `medium` so far, from anyone (a relay included).
    func heard(by node: Messenger, on medium: Medium) -> Int {
        node.port.heard[medium]?.values.reduce(0, +) ?? 0
    }

    /// What the node wrote on `medium` at or after `since` (virtual time since the world began),
    /// lost writes included: TCP frames, LAN datagrams, BLE sends (one per packet or keepalive),
    /// radio frames.
    func framesWritten(by node: Messenger, on medium: Medium, since: Duration = .zero) -> Int {
        let wiring = node.port.wiring
        switch medium {
        case .hub, .uplink:
            return wiring.sockets.values.filter { $0.medium == medium }
                .reduce(0) { $0 + $1.out.value.filter { $0.at >= since }.count }
        case .tcpServer:
            let dialed = wiring.sockets.values.filter { $0.medium == .tcpServer }
                .reduce(0) { $0 + $1.out.value.filter { $0.at >= since }.count }
            return dialed + wiring.listener.sends.value.filter { $0.at >= since }.count
        case .lan:
            return wiring.lanOutAt.value.filter { $0 >= since }.count
        case .ble:
            return wiring.ble.calls.value.filter {
                if case .send = $0.call { $0.at >= since } else { false }
            }.count
        case .meshtastic:
            return wiring.mesh.out.value.filter { $0.at >= since }.count
        case .meshCore:
            return wiring.core.out.value.filter { $0.at >= since }.count
        case .rnode:
            return wiring.rnode.out.value.filter { $0.at >= since }.count
        }
    }

    /// The virtual times (since the world began) of every frame the node put on a radio medium.
    func radioFrameTimes(of node: Messenger, on medium: Medium) -> [(bytes: Int, at: Duration)] {
        let wiring = node.port.wiring
        let out: [(frame: Data, at: Duration)] = switch medium {
        case .meshtastic: wiring.mesh.out.value
        case .meshCore: wiring.core.out.value
        case .rnode: wiring.rnode.out.value
        default: []
        }
        return out.map { ($0.frame.count, $0.at) }
    }

    /// The interfaces of `node`'s Transport on `medium` now.
    func interfaces(of node: Messenger, on medium: Medium) -> Set<InterfaceID> {
        Set(node.store.state.endpoint.transport.interfaces.keys.filter { node.medium(of: $0) == medium })
    }

    /// Two clients on `medium` alone, online and introduced (the relay too for `.uplink`). On
    /// `.tcpServer` alice listens and bob dials her. On a radio the introductions are given time to
    /// cross (`introductionSeconds`).
    func pair(onlyOn medium: Medium, reconnectingUplinks: Bool = false)
        async -> (alice: Messenger, bob: Messenger, relay: RelayHub?) {
        let alice = messenger("alice", on: [medium], reconnectingUplinks: reconnectingUplinks)
        let bob = messenger("bob", on: [medium], dialing: medium == .tcpServer ? "alice" : nil,
                            reconnectingUplinks: reconnectingUplinks)
        var hub: RelayHub?
        if medium == .uplink {
            let node = relay()
            await node.comeOnline()
            hub = node
        }
        await bringOnline(alice, bob)
        return (alice, bob, hub)
    }
}
