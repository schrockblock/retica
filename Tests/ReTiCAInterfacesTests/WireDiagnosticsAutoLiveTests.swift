import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCAInterfaces

#if canImport(Network) && canImport(Darwin)
import Darwin

// The AutoInterface lines of `WireDiagnostics`, driven through the LIVE driver on lo0. They answer
// what the 2026-12-21 field logs could not: on the home LAN the hub took the phone on as a peer in 2
// of 9 sessions, and nothing on the phone said whether its own discovery went out. Per binding the
// lines give the address sends leave from, whether its sender opened, each new send errno, and at
// the end what was sent and received, by kind.
//
// In an extension of `WireDiagnosticsLiveTests` so they share its `.serialized`: the sink is
// process-wide. The binding's NIC is named `lo0-diag` (index 1 is lo0), so the lines name only this
// test and no other AutoInterface test's sockets.
extension WireDiagnosticsLiveTests {

    private static let nic = "lo0-diag"

    private func diagBinding(linkLocal: String, discoveryPort: UInt16, dataPort: UInt16) -> AutoBinding {
        AutoBinding(
            nic: Self.nic, index: 1, linkLocal: linkLocal,
            group: AutoInterfaceWire.groupAddress(groupID: Data("retica-wire-diag".utf8), scope: .link, type: .temporary),
            linkScope: true, discoveryPort: discoveryPort, dataPort: dataPort)
    }

    /// Installs a sink keeping the lines that name `nic=lo0-diag`.
    private func collectAutoLines() -> LockIsolated<[String]> {
        let lines = LockIsolated<[String]>([])
        WireDiagnostics.setSink { line in
            if line.contains("nic=\(Self.nic) ") { lines.withValue { $0.append(line) } }
        }
        return lines
    }

    private func received(_ log: EventLog, _ plane: AutoPlane) -> Int {
        log.snapshot().filter { if case let .datagram(_, p, _, _, _) = $0 { return p == plane } else { return false } }.count
    }

    @Test func anAutoBindingLogsItsAddressItsSenderEachNewSendErrorAndItsCountsAtTheEnd() async throws {
        let lines = collectAutoLines()
        defer { WireDiagnostics.setSink(nil) }
        let driver = AutoInterfaceDriver.liveValue
        let b = diagBinding(linkLocal: "fe80::1", discoveryPort: 39_840, dataPort: 52_840)
        let log = EventLog(driver.run([b]))
        #expect(await log.waitFor { $0.contains(.bound(nic: Self.nic)) }, "never bound: \(log.snapshot())")

        let token = Data(repeating: 0x5A, count: 32)
        #expect(await driver.sendMulticast(Self.nic, token, b.discoveryPort) == .sent)
        #expect(await driver.sendMulticast(Self.nic, token, b.discoveryPort) == .sent)
        // Too big for one datagram: fails with EMSGSIZE, twice, which is ONE error line.
        let huge = Data(repeating: 0, count: 70_000)
        #expect(await driver.sendMulticast(Self.nic, huge, b.discoveryPort) == .failed(errno: EMSGSIZE))
        #expect(await driver.sendMulticast(Self.nic, huge, b.discoveryPort) == .failed(errno: EMSGSIZE))
        // To our own unicast discovery port (a reverse announce) and data port (a data packet).
        #expect(await driver.sendUnicast("fe80::1", 1, b.discoveryPort + 1, token) == .sent)
        #expect(await driver.sendUnicast("fe80::1", 1, b.dataPort, Data(repeating: 7, count: 100)) == .sent)

        // Everything looped back, so the end line's receive counts are known.
        #expect(await log.waitFor { _ in
            self.received(log, .multicastDiscovery) == 2 && self.received(log, .unicastDiscovery) == 1
                && self.received(log, .data) == 1
        }, "not all looped back: \(log.snapshot())")
        await driver.stop()

        #expect(lines.value == [
            "auto.bind nic=lo0-diag idx=1 src=fe80::1 planes=3/3",
            "auto.sender nic=lo0-diag src=fe80::1 open",
            "auto.sendError nic=lo0-diag kind=announce errno=\(EMSGSIZE)",
            "auto.end nic=lo0-diag src=fe80::1 announce=2/2 reverse=1/0 data=1/0"
                + " rx.multicast=2 rx.unicastDiscovery=1 rx.data=1 lastErrno=\(EMSGSIZE)",
        ])
    }

    /// A sender that cannot bind the adopted address sends nothing at all: one line says so, however
    /// many sends try it.
    @Test func aSenderThatCannotBindTheAdoptedAddressIsLoggedOnce() async throws {
        let lines = collectAutoLines()
        defer { WireDiagnostics.setSink(nil) }
        let driver = AutoInterfaceDriver.liveValue
        // Not an address of this host: the sender's bind fails EADDRNOTAVAIL.
        let b = diagBinding(linkLocal: "fe80::dead:beef", discoveryPort: 39_850, dataPort: 52_850)
        let log = EventLog(driver.run([b]))
        #expect(await log.waitFor { !$0.isEmpty }, "no bind outcome: \(log.snapshot())")

        let token = Data(repeating: 0x5A, count: 32)
        for _ in 0..<3 {
            #expect(await driver.sendMulticast(Self.nic, token, b.discoveryPort) == .failed(errno: EADDRNOTAVAIL))
        }
        await driver.stop()

        let senderLines = lines.value.filter { $0.hasPrefix("auto.sender") }
        #expect(senderLines == ["auto.senderFailed nic=lo0-diag src=fe80::dead:beef errno=\(EADDRNOTAVAIL)"])
        #expect(lines.value.last?.hasPrefix("auto.end nic=lo0-diag src=fe80::dead:beef announce=0/3 ") == true,
                "\(lines.value)")
    }
}
#endif
