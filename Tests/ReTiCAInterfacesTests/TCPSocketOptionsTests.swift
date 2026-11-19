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

@Test func aDialThatAvoidedWiFiIsFollowedByOneOnAnyRouteHoweverItEnded() {
    #expect(DialRoute.next(after: .avoidWiFi, connected: false, overWiFi: false) == .any)
    #expect(DialRoute.next(after: .avoidWiFi, connected: true, overWiFi: false) == .any)
}
