import Foundation
import Testing

// The comprehensive scenario run (docs/comprehensive-tests.md).
//
// The main run (a plain `swift test`) keeps every unit and component test and ONE scenario per fixed
// user-visible regression, the one that fails without the fix (testing philosophy rule 3). The rest
// of each regression's family (rule 4: every interface-transition permutation, every size edge on
// every route and recipient state, every medium after the first, the ladders) carries
// `.comprehensive`, which skips it unless `RETICA_COMPREHENSIVE=1`. A skipped test is still listed,
// as skipped, in the main run. `Scripts/comprehensive/run.sh` sets the variable and runs every gated
// suite in its own process.
//
// Apply it with its tag, at suite level where a whole suite is comprehensive:
//   @Suite(.comprehensive, .tags(.comprehensive), ...)
// and per test where a suite mixes both kinds. A parameterized test whose first case is the
// regression scenario is split in two: the kept case under the original name, the rest in a
// `…Family` test that calls it.

/// `RETICA_COMPREHENSIVE=1` turns the comprehensive scenarios on.
let comprehensiveEnabled = ProcessInfo.processInfo.environment["RETICA_COMPREHENSIVE"] == "1"

extension Trait where Self == ConditionTrait {
    /// Runs only in the comprehensive run (`RETICA_COMPREHENSIVE=1`); skipped in a plain `swift test`.
    static var comprehensive: Self {
        .enabled(if: comprehensiveEnabled, "comprehensive scenario: set RETICA_COMPREHENSIVE=1 (Scripts/comprehensive/run.sh)")
    }
}

extension Tag {
    /// A test of the comprehensive run (`.comprehensive`).
    @Tag static var comprehensive: Self
}

/// A parameterized scenario's cases, split between the main run and the rest of its family.
struct MainRunSplit<Case: Sendable>: Sendable {
    /// The regression case(s) the main run keeps, under the test's own name.
    let main: [Case]
    /// Every other case, in the original order, for the test's `…Family` twin (`.comprehensive`).
    let family: [Case]
}

/// Splits `all` by test description: the cases named in `keep` go to the main run, the rest to the
/// family. Every name must match a case, so a renamed case cannot drop out of the main run unseen.
func mainRunSplit<Case: CustomTestStringConvertible & Sendable>(_ all: [Case], keep: [String]) -> MainRunSplit<Case> {
    for name in keep where !all.contains(where: { $0.testDescription == name }) {
        preconditionFailure("mainRunSplit: no case is described \(name)")
    }
    return MainRunSplit(main: all.filter { keep.contains($0.testDescription) },
                        family: all.filter { !keep.contains($0.testDescription) })
}
