import Foundation

/// One of the two connection attempts a `DialRace` runs.
public enum DialLeg: Sendable, Equatable {
    /// The dial on any route, started at once.
    case primary
    /// The dial with Wi-Fi prohibited, started when the primary has not connected over Wi-Fi.
    case offWiFi
}

/// Races a dial kept off Wi-Fi against a dial over Wi-Fi that has not connected.
///
/// A Wi-Fi network that blocks the hub's port (work, school and guest networks) passes Apple push
/// notifications, so a phone on it shows the alert and never connects (field reports 2026-11-18,
/// 2026-11-19, and 2026-12-03 for the notification extension's proof). Waiting for the primary to
/// fail before trying cellular costs the whole connect timeout when the network drops the SYN, so
/// the off-Wi-Fi leg starts after a short delay (`RacingNWDial.fallbackDelay`) or as soon as the
/// primary fails over Wi-Fi, whichever comes first. The first leg to connect wins; the other is
/// cancelled.
///
/// Pure state: the driver (`RacingNWDial`) feeds it events and carries out the commands it returns.
public struct DialRace: Sendable, Equatable {
    public enum Event: Sendable, Equatable {
        /// The leg connected.
        case ready(DialLeg)
        /// The leg ended before connecting. `overWiFi`: its path used (or may have used) Wi-Fi.
        /// Meaningful only for `.primary`: the off-Wi-Fi leg's unsatisfied path still lists the
        /// prohibited Wi-Fi interface, so it reads true there, and nothing reads it.
        case failed(DialLeg, reason: String, overWiFi: Bool)
        /// The fallback delay elapsed. `primaryOverWiFi`: the primary's path uses, or may use, Wi-Fi.
        case fallbackTimerFired(primaryOverWiFi: Bool)
    }

    public enum Command: Sendable, Equatable {
        /// Start the off-Wi-Fi leg.
        case startOffWiFi
        /// Cancel the leg: the other one won.
        case cancel(DialLeg)
        /// The leg connected first: hand its connection to the caller.
        case won(DialLeg)
        /// Every started leg failed: the dial failed, for this reason.
        case failed(String)
    }

    enum Phase: Sendable, Equatable {
        case notStarted
        case pending
        case failed(String)
    }

    /// When false (a LAN address, which cellular cannot reach) the off-Wi-Fi leg never starts.
    public let fallbackAllowed: Bool
    private var primary: Phase = .pending
    private var offWiFi: Phase = .notStarted
    /// A leg won or the dial failed: every later event is ignored.
    private var done = false

    public init(fallbackAllowed: Bool) {
        self.fallbackAllowed = fallbackAllowed
    }

    public mutating func handle(_ event: Event) -> [Command] {
        guard !done else { return [] }
        switch event {
        case let .ready(leg):
            // Only a leg still racing can win: a stale `.ready` from a leg already counted as
            // failed (NWConnection retries a `.waiting` leg) or never started is ignored.
            guard phase(of: leg) == .pending else { return [] }
            done = true
            let other: DialLeg = leg == .primary ? .offWiFi : .primary
            let cancel: [Command] = phase(of: other) == .notStarted ? [] : [.cancel(other)]
            return cancel + [.won(leg)]

        case let .fallbackTimerFired(primaryOverWiFi):
            guard primaryOverWiFi, fallbackAllowed, primary == .pending, offWiFi == .notStarted else { return [] }
            offWiFi = .pending
            return [.startOffWiFi]

        case let .failed(.primary, reason, overWiFi):
            primary = .failed(reason)
            switch offWiFi {
            case .notStarted:
                if overWiFi, fallbackAllowed {
                    offWiFi = .pending
                    return [.startOffWiFi]
                }
                done = true
                return [.failed(reason)]
            case .pending:
                return []
            case let .failed(offReason):
                done = true
                return [.failed(Self.combined(primary: reason, offWiFi: offReason))]
            }

        case let .failed(.offWiFi, reason, _):
            offWiFi = .failed(reason)
            switch primary {
            case .pending:
                return []
            case let .failed(primaryReason):
                done = true
                return [.failed(Self.combined(primary: primaryReason, offWiFi: reason))]
            case .notStarted:   // the primary starts with the race; kept total
                done = true
                return [.failed("off Wi-Fi: \(reason)")]
            }
        }
    }

    private func phase(of leg: DialLeg) -> Phase {
        leg == .primary ? primary : offWiFi
    }

    private static func combined(primary: String, offWiFi: String) -> String {
        "\(primary); off Wi-Fi: \(offWiFi)"
    }

    /// `host` is a literal IP address only a local network reaches: IPv4 10/8, 172.16/12, 192.168/16,
    /// 169.254/16 (link-local) and 127/8 (loopback); IPv6 fe80::/10 (link-local), fc00::/7 (unique
    /// local) and ::1. Brackets and an IPv6 zone (`%en0`) are ignored. A hostname is not one.
    ///
    /// A dial to one never races an off-Wi-Fi leg: a cellular path cannot reach it.
    public static func isLocalAddress(_ host: String) -> Bool {
        var text = host
        if text.hasPrefix("["), text.hasSuffix("]") { text = String(text.dropFirst().dropLast()) }
        if let zone = text.firstIndex(of: "%") { text = String(text[..<zone]) }
        var v4 = in_addr()
        if inet_pton(AF_INET, text, &v4) == 1 {
            let b = withUnsafeBytes(of: v4.s_addr) { Array($0) }   // network byte order
            return b[0] == 10 || (b[0] == 172 && (b[1] & 0xF0) == 16) || (b[0] == 192 && b[1] == 168)
                || (b[0] == 169 && b[1] == 254) || b[0] == 127
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, text, &v6) == 1 {
            let b = withUnsafeBytes(of: v6) { Array($0) }
            let loopback = b[0..<15].allSatisfy { $0 == 0 } && b[15] == 1
            return (b[0] == 0xFE && (b[1] & 0xC0) == 0x80) || (b[0] & 0xFE) == 0xFC || loopback
        }
        return false
    }
}
