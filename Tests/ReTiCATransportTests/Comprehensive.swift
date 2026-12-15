import Foundation
import Testing

// The comprehensive run's gate for this test target (docs/comprehensive-tests.md). The same trait
// is defined in ReTiCANodeTests and ReTiCAInterfacesTests: the targets share no support module.
// Here it gates only a slow unit suite, by the user's decision of 2026-11-30, not a scenario family,
// and the largest shapes of the Resource preparation cost guard (ResourcePreparationOffMainTests).
// In that same suite it gates one scenario family too: every cell but the regression scenario of
// "a split send is cancelled" (the fix for a cancel between segments), with its cost guard.

/// `RETICA_COMPREHENSIVE=1` turns the comprehensive tests on.
let comprehensiveEnabled = ProcessInfo.processInfo.environment["RETICA_COMPREHENSIVE"] == "1"

extension Trait where Self == ConditionTrait {
    /// Runs only in the comprehensive run (`RETICA_COMPREHENSIVE=1`); skipped in a plain `swift test`.
    static var comprehensive: Self {
        .enabled(if: comprehensiveEnabled, "comprehensive: set RETICA_COMPREHENSIVE=1 (Scripts/comprehensive/run.sh)")
    }
}

extension Tag {
    /// A test of the comprehensive run (`.comprehensive`).
    @Tag static var comprehensive: Self
}
