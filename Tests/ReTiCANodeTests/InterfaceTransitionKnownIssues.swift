// GENERATED from the matrix runs' failure lists (fix round 1: t8-gen-known.py; fix round 2 adds
// to it: t8r2-gen-known.py; Task 11b dropped the IS-21, IS-22 and IS-25 entries that no longer fail
// and added IS-26 from its full run, t11b-known.py; its fix round 1 removed IS-26, now asserted as
// accepted with reference's schedule in its bound; Task 11c removed IS-24's 12 entries, fixed): every
// (clause, cell) that failed, with its known issue. Do not edit by hand; regenerate from a run.

enum TransitionKnownIssueCells {
    /// "clause|cell" → (issue id, intermittent: it failed in some runs and passed in others).
    static let table: [String: (id: String, intermittent: Bool)] = [:]
}
