import Testing
import Foundation
import ReTiCA

/// One race: the events fed in order and the commands each one must return. Every row ends with
/// at least one event after the outcome where that applies, so "every event after a winner or a
/// failure returns []" is checked on each path, not on one.
struct DialRaceRow: Sendable, CustomTestStringConvertible {
    let name: String
    let fallbackAllowed: Bool
    let steps: [(DialRace.Event, [DialRace.Command])]
    var testDescription: String { name }
}

private let viaWiFi = true
private let notViaWiFi = false

let dialRaceRows: [DialRaceRow] = [
    DialRaceRow(name: "primary readies alone; later events do nothing", fallbackAllowed: true, steps: [
        (.ready(.primary), [.won(.primary)]),
        (.fallbackTimerFired(primaryOverWiFi: viaWiFi), []),
        (.failed(.primary, reason: "late", overWiFi: viaWiFi), []),
        (.ready(.primary), []),
    ]),
    DialRaceRow(name: "timer over Wi-Fi starts the off-Wi-Fi leg once, which wins", fallbackAllowed: true, steps: [
        (.fallbackTimerFired(primaryOverWiFi: viaWiFi), [.startOffWiFi]),
        (.fallbackTimerFired(primaryOverWiFi: viaWiFi), []),
        (.ready(.offWiFi), [.cancel(.primary), .won(.offWiFi)]),
    ]),
    DialRaceRow(name: "timer not over Wi-Fi starts nothing; primary failure then ends it", fallbackAllowed: true, steps: [
        (.fallbackTimerFired(primaryOverWiFi: notViaWiFi), []),
        (.failed(.primary, reason: "refused", overWiFi: notViaWiFi), [.failed("refused")]),
        (.fallbackTimerFired(primaryOverWiFi: viaWiFi), []),
    ]),
    DialRaceRow(name: "fallback disallowed, timer over Wi-Fi starts nothing", fallbackAllowed: false, steps: [
        (.fallbackTimerFired(primaryOverWiFi: viaWiFi), []),
        (.failed(.primary, reason: "refused", overWiFi: viaWiFi), [.failed("refused")]),
        (.ready(.primary), []),
    ]),
    DialRaceRow(name: "fallback disallowed, primary failing over Wi-Fi fails the dial", fallbackAllowed: false, steps: [
        (.failed(.primary, reason: "refused", overWiFi: viaWiFi), [.failed("refused")]),
        (.fallbackTimerFired(primaryOverWiFi: viaWiFi), []),
        (.ready(.primary), []),
    ]),
    DialRaceRow(name: "fallback disallowed, primary readies", fallbackAllowed: false, steps: [
        (.ready(.primary), [.won(.primary)]),
        (.ready(.primary), []),
    ]),
    DialRaceRow(name: "primary failing not over Wi-Fi fails the dial at once", fallbackAllowed: true, steps: [
        (.failed(.primary, reason: "refused", overWiFi: notViaWiFi), [.failed("refused")]),
        (.fallbackTimerFired(primaryOverWiFi: viaWiFi), []),
    ]),
    DialRaceRow(name: "both ready back to back, off-Wi-Fi first wins, primary cancelled", fallbackAllowed: true, steps: [
        (.fallbackTimerFired(primaryOverWiFi: viaWiFi), [.startOffWiFi]),
        (.ready(.offWiFi), [.cancel(.primary), .won(.offWiFi)]),
        (.ready(.primary), []),
    ]),
    DialRaceRow(name: "both ready back to back, primary first wins, off-Wi-Fi cancelled", fallbackAllowed: true, steps: [
        (.fallbackTimerFired(primaryOverWiFi: viaWiFi), [.startOffWiFi]),
        (.ready(.primary), [.cancel(.offWiFi), .won(.primary)]),
        (.ready(.offWiFi), []),
    ]),
    DialRaceRow(name: "primary fails over Wi-Fi before the timer, off-Wi-Fi leg starts and wins", fallbackAllowed: true, steps: [
        (.failed(.primary, reason: "refused", overWiFi: viaWiFi), [.startOffWiFi]),
        (.fallbackTimerFired(primaryOverWiFi: viaWiFi), []),
        (.ready(.offWiFi), [.cancel(.primary), .won(.offWiFi)]),
    ]),
    DialRaceRow(name: "a failed primary that then readies does not win", fallbackAllowed: true, steps: [
        (.failed(.primary, reason: "refused", overWiFi: viaWiFi), [.startOffWiFi]),
        (.ready(.primary), []),
        (.ready(.offWiFi), [.cancel(.primary), .won(.offWiFi)]),
    ]),
    DialRaceRow(name: "primary fails over Wi-Fi after the fallback started, wait for it", fallbackAllowed: true, steps: [
        (.fallbackTimerFired(primaryOverWiFi: viaWiFi), [.startOffWiFi]),
        (.failed(.primary, reason: "refused", overWiFi: viaWiFi), []),
        (.ready(.offWiFi), [.cancel(.primary), .won(.offWiFi)]),
    ]),
    DialRaceRow(name: "primary fails not over Wi-Fi while the fallback is pending, wait for it", fallbackAllowed: true, steps: [
        (.fallbackTimerFired(primaryOverWiFi: viaWiFi), [.startOffWiFi]),
        (.failed(.primary, reason: "refused", overWiFi: notViaWiFi), []),
        (.failed(.offWiFi, reason: "no route", overWiFi: notViaWiFi), [.failed("refused; off Wi-Fi: no route")]),
        (.ready(.primary), []),
    ]),
    DialRaceRow(name: "off-Wi-Fi fails at once and primary then readies", fallbackAllowed: true, steps: [
        (.fallbackTimerFired(primaryOverWiFi: viaWiFi), [.startOffWiFi]),
        (.failed(.offWiFi, reason: "no route", overWiFi: notViaWiFi), []),
        (.ready(.primary), [.cancel(.offWiFi), .won(.primary)]),
        (.failed(.primary, reason: "late", overWiFi: viaWiFi), []),
    ]),
    DialRaceRow(name: "both fail, primary first", fallbackAllowed: true, steps: [
        (.failed(.primary, reason: "refused", overWiFi: viaWiFi), [.startOffWiFi]),
        (.failed(.offWiFi, reason: "no route", overWiFi: notViaWiFi), [.failed("refused; off Wi-Fi: no route")]),
        (.ready(.offWiFi), []),
    ]),
    DialRaceRow(name: "both fail, off-Wi-Fi first", fallbackAllowed: true, steps: [
        (.fallbackTimerFired(primaryOverWiFi: viaWiFi), [.startOffWiFi]),
        (.failed(.offWiFi, reason: "no route", overWiFi: notViaWiFi), []),
        (.failed(.primary, reason: "refused", overWiFi: viaWiFi), [.failed("refused; off Wi-Fi: no route")]),
        (.ready(.primary), []),
    ]),
]

@Test(arguments: dialRaceRows)
func dialRaceReturnsTheCommandsForEachEvent(_ row: DialRaceRow) {
    var race = DialRace(fallbackAllowed: row.fallbackAllowed)
    for (index, (event, expected)) in row.steps.enumerated() {
        #expect(race.handle(event) == expected, "step \(index): \(event)")
    }
}

/// The same table as `TCPSocketOptionsTests` asserts for `DialRoute.isLocalAddress`, which now
/// forwards here. Each class on both sides of its edge; a public address and a hostname are not
/// local.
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
func dialRaceIsLocalAddressMatchesOnlyLANLiterals(_ host: String, _ local: Bool) {
    #expect(DialRace.isLocalAddress(host) == local, "\(host)")
}
