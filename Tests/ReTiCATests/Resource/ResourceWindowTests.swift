import Testing
@testable import ReTiCA

@Test func windowDefaultsMatchRNSSlowStart() {
    let w = ResourceWindow()
    #expect(w.window == 4)
    #expect(w.windowMin == 2)
    #expect(w.windowMax == 10)
    #expect(w.flexibility == 4)
}

@Test func grownIncrementsWindowUpToMax() {
    var w = ResourceWindow()
    let sizes = (0..<10).map { _ -> Int in w = w.grown(); return w.window }
    // 4 -> 5,6,7,8,9,10 then capped at 10
    #expect(sizes == [5, 6, 7, 8, 9, 10, 10, 10, 10, 10])
    #expect(w.windowMax == 10)
}

@Test func grownRaisesWindowMinOnceSpreadExceedsFlexibility() {
    // spread = window - windowMin; windowMin rises when spread > flexibility-1 (== 3).
    var w = ResourceWindow()          // window 4, windowMin 2  (spread 2)
    w = w.grown()                     // window 5, spread 3 -> no bump
    #expect(w.window == 5); #expect(w.windowMin == 2)
    w = w.grown()                     // window 6, spread 4 > 3 -> windowMin 3
    #expect(w.window == 6); #expect(w.windowMin == 3)
    w = w.grown()                     // window 7, spread 4 > 3 -> windowMin 4
    #expect(w.window == 7); #expect(w.windowMin == 4)
}

@Test func shrunkDecrementsWindowAndCeiling() {
    // Start wide so shrink has room: window 8, min 2, max 10 (spread window-min = 6).
    var w = ResourceWindow(window: 8, windowMin: 2, windowMax: 10, flexibility: 4)
    w = w.shrunk()
    // window 7; windowMax 10>2 -> 9; (windowMax-window)=9-7=2, not > 3, so no second drop.
    #expect(w.window == 7); #expect(w.windowMax == 9)
}

@Test func shrunkAppliesSecondCeilingDropOnWideSpread() {
    // window 4, min 2, max 10: shrink -> window 3; max 10->9; (9-3)=6 > 3 -> max 8.
    var w = ResourceWindow(window: 4, windowMin: 2, windowMax: 10, flexibility: 4)
    w = w.shrunk()
    #expect(w.window == 3); #expect(w.windowMax == 8)
}

// MARK: - Rate tiers (RNS Resource.py:59-100, :871-875, :930-940)

@Test func tierConstantsAreReferences() {
    #expect(ResourceWindow.maxWindowFast == 75)            // WINDOW_MAX_FAST
    #expect(ResourceWindow.maxWindowVerySlow == 4)         // WINDOW_MAX_VERY_SLOW
    #expect(ResourceWindow.fastRateThreshold == 4)         // WINDOW_MAX_SLOW - WINDOW - 2
    #expect(ResourceWindow.verySlowRateThreshold == 2)     // VERY_SLOW_RATE_THRESHOLD
    #expect(ResourceWindow.rateFast == 6250)               // (50*1000)/8 bytes/s
    #expect(ResourceWindow.rateVerySlow == 250)            // (2*1000)/8 bytes/s
}

@Test func fourFastRoundsOpenTheFastCeiling() {
    var w = ResourceWindow()
    for _ in 0..<3 { w = w.notingRoundDataRate(6251) }
    #expect(w.windowMax == 10)                             // three rounds are not enough
    w = w.notingRoundDataRate(6251)
    #expect(w.windowMax == 75)                             // the fourth reaches FAST_RATE_THRESHOLD
    #expect(w.fastRateRounds == 4)
    // The window then grows past the slow cap.
    for _ in 0..<10 { w = w.grown() }
    #expect(w.window == 14)
}

@Test func theRequestResponseRateCountsTowardTheFastCeilingToo() {
    var w = ResourceWindow()
    w = w.notingRequestResponseRate(7000)
    w = w.notingRoundDataRate(7000)
    w = w.notingRequestResponseRate(7000)
    #expect(w.windowMax == 10)
    w = w.notingRoundDataRate(7000)
    #expect(w.windowMax == 75)
}

@Test func theFastRateIsStrictlyAboveFiftyKilobits() {
    var w = ResourceWindow()
    for _ in 0..<8 { w = w.notingRoundDataRate(6250); w = w.notingRequestResponseRate(6250) }
    #expect(w.windowMax == 10)
    #expect(w.fastRateRounds == 0)
}

@Test func twoVerySlowRoundsCapTheCeilingAtFourAndLeaveTheWindow() {
    var w = ResourceWindow().grown().grown()               // window 6, as after two rounds
    w = w.notingRoundDataRate(249)
    #expect(w.windowMax == 10)
    w = w.notingRoundDataRate(249)
    #expect(w.windowMax == 4)                              // Resource.py:940
    #expect(w.window == 6)                                 // reference sets only window_max
    #expect(w.verySlowRateRounds == 2)
    // A third very slow round changes nothing more.
    let after = w.notingRoundDataRate(10)
    #expect(after == w)
}

@Test func theVerySlowCeilingNeedsNoFastRoundAndARateUnderTwoKilobits() {
    var fastOnce = ResourceWindow().notingRequestResponseRate(9000)
    for _ in 0..<4 { fastOnce = fastOnce.notingRoundDataRate(100) }
    #expect(fastOnce.windowMax == 10)                      // fast_rate_rounds != 0: never very slow
    var atThreshold = ResourceWindow()
    for _ in 0..<4 { atThreshold = atThreshold.notingRoundDataRate(250) }
    #expect(atThreshold.windowMax == 10)                   // strictly below RATE_VERY_SLOW
}

@Test func theRequestResponseRateNeverCountsAsVerySlow() {
    var w = ResourceWindow()
    for _ in 0..<4 { w = w.notingRequestResponseRate(10) }
    #expect(w.windowMax == 10)
    #expect(w.verySlowRateRounds == 0)
}

@Test func shrunkStopsAtWindowMin() {
    var w = ResourceWindow(window: 2, windowMin: 2, windowMax: 10, flexibility: 4)
    w = w.shrunk()   // window == windowMin -> no change to window
    #expect(w.window == 2); #expect(w.windowMax == 10)
}
