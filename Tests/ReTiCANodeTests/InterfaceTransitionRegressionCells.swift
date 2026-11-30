import Testing
@testable import ReTiCANode

// The interface transition matrix's cells that are the one scenario of a fixed regression whose only
// scenario is a matrix cell (testing philosophy rule 3), in the main run.
//
// The matrix itself is comprehensive (`.comprehensive`, docs/comprehensive-tests.md). These cells
// run there too, in their own suites, unchanged: here they are only also run by a plain `swift test`,
// one world at a time beside the other world suites. Each failed, in the clause named, with its fix
// undone (the wrappers of the matrix runs, `InterfaceTransitionKnownIssues.swift` before `80bdc3f`):
//
// - IS-21 (`e9aff6f`, the paced-radio rtt floor): `uplink→meshtastic(longFast) moved online 431`
//   (outcome and bound).
// - IS-22 (`990bdfc`, the receiver watchdog's rate term): `hub→meshCore take online 2000` (bound).
// - IS-25 (`e9aff6f`, the sync request's rtt floor): `hub→meshCore senderFlapping
//   asleepUnregistered tiny` (collected and inbox).
let transitionRegressionCells: [TransitionCell] = [
    ("IS-21", Medium.uplink, "uplink→meshtastic(longFast) moved online 431"),
    ("IS-22", Medium.hub, "hub→meshCore take online 2000"),
    ("IS-25", Medium.hub, "hub→meshCore senderFlapping asleepUnregistered tiny"),
].map { issue, first, description in
    guard let cell = TransitionMatrix.cells(first: first).first(where: { $0.testDescription == description }) else {
        preconditionFailure("\(issue): no matrix cell is \(description)")
    }
    return cell
}

@Suite(.worldExclusive(minutes: 15)) @MainActor struct InterfaceTransitionRegressionCells {
    @Test(arguments: transitionRegressionCells)
    func transition(_ cell: TransitionCell) async { await TransitionScenario.run(cell) }
}
