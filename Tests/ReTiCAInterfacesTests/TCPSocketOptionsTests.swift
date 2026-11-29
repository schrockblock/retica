import Testing
import Foundation
@testable import ReTiCAInterfaces

#if canImport(Network)
import Network

// Reference's client socket options (RNS 1.4.2 Interfaces/TCPInterface.py:84-87): without them a
// connection whose far end vanished while the app was suspended stayed `.ready` for ever on resume.
@Test func tcpSocketOptionsProbeAndTimeOutLikeReference() throws {
    let parameters = TCPSocketOptions.parameters()
    let tcp = try #require(parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)
    #expect(tcp.enableKeepalive)
    #expect(tcp.keepaliveIdle == 5)
    #expect(tcp.keepaliveInterval == 2)
    #expect(tcp.keepaliveCount == 12)
    #expect(tcp.connectionDropTime == 24)
}

// A network that silently drops the SYN (a work or guest Wi-Fi blocking the hub's port) left the
// dial "connecting" for as long as the app stayed open: no event, so no retry (field report
// 2026-11-18, Qphone again 2026-11-19). A client dial now gives up after 15 s.
@Test func aClientDialGivesUpAfterFifteenSecondsAndKeepsTheReferenceOptions() throws {
    for route in [DialRoute.any, .avoidWiFi] {
        let parameters = TCPSocketOptions.clientParameters(route: route)
        let tcp = try #require(parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)
        #expect(tcp.connectionTimeout == 15)
        #expect(tcp.enableKeepalive)
        #expect(tcp.connectionDropTime == 24)
    }
}

@Test func aDialThatAvoidsWiFiProhibitsItAndAnOrdinaryDialDoesNot() {
    #expect(TCPSocketOptions.clientParameters(route: .avoidWiFi).prohibitedInterfaceTypes == [.wifi])
    #expect(TCPSocketOptions.clientParameters(route: .any).prohibitedInterfaceTypes?.isEmpty ?? true)
}
#endif

// After a dial over Wi-Fi fails before connecting, the next dial goes another way (cellular on a
// phone); the one after that tries Wi-Fi again, so a network that comes good is used again.
@Test func aDialOverWiFiThatNeverConnectedSendsTheNextDialAnotherWay() {
    #expect(DialRoute.next(after: .any, connected: false, overWiFi: true) == .avoidWiFi)
}

@Test func aDialThatConnectedOrDidNotUseWiFiLeavesTheNextDialOnAnyRoute() {
    #expect(DialRoute.next(after: .any, connected: true, overWiFi: true) == .any)
    #expect(DialRoute.next(after: .any, connected: false, overWiFi: false) == .any)
}

/// A failed Wi-Fi dial of a LAN address (private, link-local, loopback) does not send the next
/// dial off Wi-Fi: cellular cannot reach it (IS-33, ruling S42). Each class on both sides of its
/// edge, a public address and a hostname keep the avoidance.
@Test(arguments: [
    // IPv4 10/8
    ("10.0.0.1", true), ("10.255.255.255", true), ("9.255.255.255", false), ("11.0.0.0", false),
    // 172.16/12
    ("172.16.0.0", true), ("172.31.255.255", true), ("172.15.255.255", false), ("172.32.0.0", false),
    // 192.168/16
    ("192.168.0.49", true), ("192.168.255.255", true), ("192.167.255.255", false), ("192.169.0.0", false),
    // 169.254/16 (link-local)
    ("169.254.0.1", true), ("169.254.255.255", true), ("169.253.255.255", false), ("169.255.0.0", false),
    // 127/8 (loopback)
    ("127.0.0.1", true), ("127.255.255.255", true), ("126.255.255.255", false), ("128.0.0.0", false),
    // IPv6 fe80::/10 (link-local), with a zone and in brackets
    ("fe80::1", true), ("febf:ffff::1", true), ("fe80::1%en0", true), ("[fe80::2]", true),
    ("fe7f:ffff::1", false), ("fec0::1", false),
    // IPv6 fc00::/7 (unique local)
    ("fc00::1", true), ("fdff:ffff::1", true), ("fbff:ffff::1", false), ("fe00::1", false),
    // ::1 (loopback)
    ("::1", true), ("::2", false), ("::", false),
    // public, and hostnames (not literal addresses)
    ("8.8.8.8", false), ("2001:4860::8888", false), ("hub", false), ("rns.example.org", false),
    ("192.168.0.49.example.org", false),
])
func aFailedWiFiDialAvoidsWiFiNextOnlyForAHostCellularCanReach(_ host: String, _ local: Bool) {
    #expect(DialRoute.isLocalAddress(host) == local, "\(host)")
    #expect(DialRoute.next(after: .any, connected: false, overWiFi: true, host: host) == (local ? .any : .avoidWiFi),
            "\(host)")
    // Nothing else changes for a LAN address: a connected or non-Wi-Fi dial stays on any route.
    #expect(DialRoute.next(after: .any, connected: true, overWiFi: true, host: host) == .any)
    #expect(DialRoute.next(after: .avoidWiFi, connected: false, overWiFi: false, host: host) == .any)
}

@Test func aDialThatAvoidedWiFiIsFollowedByOneOnAnyRouteHoweverItEnded() {
    #expect(DialRoute.next(after: .avoidWiFi, connected: false, overWiFi: false) == .any)
    #expect(DialRoute.next(after: .avoidWiFi, connected: true, overWiFi: false) == .any)
}
