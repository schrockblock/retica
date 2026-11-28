import Foundation

/// LXMF outbound delivery timing (RNS LXMRouter). Kept in core so the wire/behavior cross-validation
/// (which lives in the ReTiCA test target) can pin them against genuine LXMF; the LXMFRouter reducer
/// (ReTiCANode) references them.
public enum LXMFDelivery {
    /// Link-request stamp cost the delivery destination announces (LXMF 1.3.0
    /// `LXMRouter.DELIVERY_LINK_COST`, set at LXMRouter.py:422).
    public static let deliveryLinkCost = 3.25

    /// Seconds between outbound delivery retries (RNS `LXMRouter.DELIVERY_RETRY_WAIT`).
    public static let retryWaitSeconds = 10

    /// The retry wait for a copy whose destination's next hop runs at `nextHopBitrate` bits/s:
    /// `max(retryWaitSeconds, ⌈4 · MTU·8 / b⌉)` — four MTU packets of airtime (2026-10-16
    /// Meshtastic spec, Contract 4). Rounded UP because router timers take whole seconds; never
    /// below the reference's fixed 10 s, so TCP and BLE are unchanged. `nil` or `≤ 0` (no path, no
    /// profile) → `retryWaitSeconds`.
    ///
    /// DELIBERATE DEVIATION from reference, which keeps `DELIVERY_RETRY_WAIT` fixed: at ~200 bps a
    /// 391-byte packet is ~24 s of airtime, so a fixed 10 s retry stacks duplicates on the medium.
    public static func retryWait(nextHopBitrate: Int?) -> Int {
        guard let bitrate = nextHopBitrate, bitrate > 0 else { return retryWaitSeconds }
        let airtime = (4.0 * Double(Packet.mtu * 8) / Double(bitrate)).rounded(.up)
        return max(retryWaitSeconds, Int(airtime))
    }
    /// Max delivery attempts before a message is failed (RNS `LXMRouter.MAX_DELIVERY_ATTEMPTS`).
    /// ReTiCA also reuses this as the ceiling on consecutive link-ESTABLISHMENT attempts per
    /// destination (`LXMFRouter.establish`), which has no counterpart in the reference constant —
    /// do not infer reference parity for that second use.
    public static let maxAttempts = 5
    /// The delivery-copy attempt at which a fallback-eligible message hands off to the propagation
    /// node (2026-10-21 propagation push spec, Amendment A2: about 20 s on TCP). Counts both the
    /// copy's retry attempts and its destination's link-establishment attempts. No reference
    /// counterpart: LXMF sends a message one way only.
    public static let propagationFallbackAfterAttempts = 3
    /// Seconds to wait after requesting a path before the next opportunistic delivery attempt (RNS
    /// `LXMRouter.PATH_REQUEST_WAIT`; distinct from `retryWaitSeconds`).
    public static let pathRequestWaitSeconds = 7
    /// Seconds within which a destination's path is not requested again while an interface slower
    /// than `slowInterfaceBitrate` is online (LXMF 1.3.0 `LXMRouter.PATH_REQUEST_DEBOUNCE`,
    /// LXMRouter.py:41, applied in `request_path`, :1986-1988).
    public static let pathRequestDebounceSeconds = 60
    /// Bits per second below which an online interface makes the path-request debounce
    /// `pathRequestDebounceSeconds` (LXMF 1.3.0 `LXMRouter.SLOW_INTERFACE_BITRATE`, LXMRouter.py:42,
    /// `slow_interface_online`, :1981-1984).
    public static let slowInterfaceBitrate = 2000

    /// A full round trip for an MTU on the slowest online interface plus the per-hop grace: RNS 1.6.0
    /// `Transport.medium_path_timeout()` = 2·(MTU·8 / max(b, MINIMUM_BITRATE)) + DEFAULT_PER_HOP_TIMEOUT
    /// (Transport.py:3550-3553; MINIMUM_BITRATE 5 and DEFAULT_PER_HOP_TIMEOUT 6, Reticulum.py:134,
    /// :142). `nil` (no interface online with a bitrate) is 0, as reference returns.
    public static func mediumPathTimeout(lowestInterfaceBitrate bitrate: Int?) -> Double {
        guard let bitrate, bitrate > 0 else { return 0 }
        return 2 * (Double(Packet.mtu * 8) / Double(max(bitrate, 5))) + 6
    }

    /// Seconds a path request is waited for: max(`PATH_REQUEST_WAIT`, `medium_path_timeout`) (LXMF
    /// 1.3.0 `path_request_wait()`, LXMRouter.py:1978-1979). The wait of a pathless try
    /// (`schedule_attempt(path_request=True)`, :2017-2020) and of a rediscovery (:3135), and the window
    /// of `path_request_pending` (:2001-2005). 7 s on TCP, BLE and the LAN; about 45.6 s on a
    /// Meshtastic LongFast interface (its paced bitrate, `MeshtasticModemPreset.pacedBitrate`) and
    /// 22.9 s on MeshCore (473 bit/s).
    public static func pathRequestWait(lowestInterfaceBitrate bitrate: Int?) -> Double {
        max(Double(pathRequestWaitSeconds), mediumPathTimeout(lowestInterfaceBitrate: bitrate))
    }

    /// Seconds within which `request_path` does not ask for the same destination again (LXMF 1.3.0
    /// LXMRouter.py:1986-1988): `pathRequestDebounceSeconds` while an interface under
    /// `slowInterfaceBitrate` is online, else `pathRequestWait`.
    public static func pathRequestDebounce(lowestInterfaceBitrate bitrate: Int?) -> Double {
        if let bitrate, bitrate < slowInterfaceBitrate { return Double(pathRequestDebounceSeconds) }
        return pathRequestWait(lowestInterfaceBitrate: bitrate)
    }

    /// `bitrate` as the router keeps it (`LXMFRouter.State.lowestInterfaceBitrate`): itself when it
    /// moves either window above off its default (`pathRequestWaitSeconds`), else `nil`, so on TCP,
    /// BLE and the LAN the router's state does not change.
    public static func pathTimingBitrate(_ bitrate: Int?) -> Int? {
        guard let bitrate,
              pathRequestDebounce(lowestInterfaceBitrate: bitrate) != Double(pathRequestWaitSeconds)
        else { return nil }
        return bitrate
    }
    /// Attempts an opportunistic copy makes before a missing path makes it ask for one instead of
    /// sending; the attempt after that many sent on a path drops the path and rediscovers it (LXMF
    /// 1.3.0 `LXMRouter.MAX_PATHLESS_TRIES`, LXMRouter.py:44; used at :3113 and :3120).
    public static let maxPathlessTries = 1
    /// Counted attempts an opportunistic copy may make before it fails: reference processes
    /// `delivery_attempts` 0 through `MAX_DELIVERY_ATTEMPTS` (`<= attempt_limit`, LXMF 1.3.0
    /// LXMRouter.py:3108, failing at :3147-3149), six in all. Link copies keep `maxAttempts`.
    public static let opportunisticAttemptLimit = maxAttempts + 1
    /// Seconds between reference's outbound passes (`LXMRouter.PROCESSING_INTERVAL`, LXMRouter.py:38):
    /// the latest a copy waiting for a path that is held is attempted (`attempt_due`, :2014).
    public static let processingIntervalSeconds = 4
    /// Seconds a direct link may carry no LXMF traffic before the router tears it down — a higher GC
    /// than the Link-level keepalive watchdog (RNS `LXMRouter.LINK_MAX_INACTIVITY`).
    public static let linkMaxInactivitySeconds = 600
}
