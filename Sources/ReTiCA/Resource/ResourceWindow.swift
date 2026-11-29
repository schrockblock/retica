import Foundation

/// Adaptive send-window sizing for a Reticulum resource transfer (receiver side).
/// Pure value type mirroring the reference window arithmetic (RNS 1.6.0 Resource.py:59-100), including
/// its rate tiers: the ceiling starts at the SLOW cap (10), opens to the FAST cap (75) after
/// `fastRateThreshold` rounds measured above `rateFast`, and closes to the VERY SLOW cap (4) after
/// `verySlowRateThreshold` rounds measured below `rateVerySlow` with no fast round at all
/// (Resource.py:871-875, :930-940).
public struct ResourceWindow: Equatable, Sendable {
    public var window: Int
    public var windowMin: Int
    public var windowMax: Int
    public var flexibility: Int
    /// Rounds measured above `rateFast` (reference `fast_rate_rounds`), counted up to the threshold.
    public var fastRateRounds: Int = 0
    /// Rounds measured below `rateVerySlow` (reference `very_slow_rate_rounds`).
    public var verySlowRateRounds: Int = 0

    public static let initialWindow = 4          // WINDOW
    public static let minWindow = 2              // WINDOW_MIN
    public static let maxWindowSlow = 10         // WINDOW_MAX_SLOW
    public static let maxWindowVerySlow = 4      // WINDOW_MAX_VERY_SLOW
    public static let maxWindowFast = 75         // WINDOW_MAX_FAST
    public static let defaultFlexibility = 4     // WINDOW_FLEXIBILITY
    /// FAST_RATE_THRESHOLD = WINDOW_MAX_SLOW - WINDOW - 2 (Resource.py:79).
    public static let fastRateThreshold = maxWindowSlow - initialWindow - 2
    /// VERY_SLOW_RATE_THRESHOLD (Resource.py:83).
    public static let verySlowRateThreshold = 2
    /// RATE_FAST, 50 kbit/s in BYTES per second, as reference stores it (Resource.py:89).
    public static let rateFast: Double = 50_000.0 / 8
    /// RATE_VERY_SLOW, 2 kbit/s in bytes per second (Resource.py:95).
    public static let rateVerySlow: Double = 2_000.0 / 8

    public init(window: Int = initialWindow, windowMin: Int = minWindow,
                windowMax: Int = maxWindowSlow, flexibility: Int = defaultFlexibility) {
        self.window = window
        self.windowMin = windowMin
        self.windowMax = windowMax
        self.flexibility = flexibility
    }

    /// One completed round: grow the window, raising the floor once the spread is wide enough.
    public func grown() -> ResourceWindow {
        var w = self
        if w.window < w.windowMax {
            w.window += 1
            if (w.window - w.windowMin) > (w.flexibility - 1) {
                w.windowMin += 1
            }
        }
        return w
    }

    /// One timeout: shrink the window and ceiling, tightening the ceiling again on a wide spread.
    public func shrunk() -> ResourceWindow {
        var w = self
        if w.window > w.windowMin {
            w.window -= 1
            if w.windowMax > w.windowMin {
                w.windowMax -= 1
                if (w.windowMax - w.window) > (w.flexibility - 1) {
                    w.windowMax -= 1
                }
            }
        }
        return w
    }

    /// The first part of a round arrived, and `rate` (bytes/s) is that request and part over their
    /// round trip, reference `req_resp_rtt_rate` (Resource.py:867-875). Only the fast tier is checked.
    public func notingRequestResponseRate(_ rate: Double) -> ResourceWindow {
        var w = self
        w.countFastRound(rate)
        return w
    }

    /// A round completed, and `rate` (bytes/s) is the part data it brought over the time since its
    /// request, reference `req_data_rtt_rate` (Resource.py:921-940): the fast tier, then the very
    /// slow tier, which applies only while no round has been fast. Like reference, the very slow cap
    /// sets only the ceiling; a window already above it is left where it is.
    public func notingRoundDataRate(_ rate: Double) -> ResourceWindow {
        var w = self
        w.countFastRound(rate)
        if w.fastRateRounds == 0, rate < Self.rateVerySlow, w.verySlowRateRounds < Self.verySlowRateThreshold {
            w.verySlowRateRounds += 1
            if w.verySlowRateRounds == Self.verySlowRateThreshold {
                w.windowMax = Self.maxWindowVerySlow
            }
        }
        return w
    }

    private mutating func countFastRound(_ rate: Double) {
        guard rate > Self.rateFast, fastRateRounds < Self.fastRateThreshold else { return }
        fastRateRounds += 1
        if fastRateRounds == Self.fastRateThreshold {
            windowMax = Self.maxWindowFast
        }
    }
}
