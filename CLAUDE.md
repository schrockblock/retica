# ReTiCA

## Tests

- A plain `swift test` is the fast default run. Its target was 5 minutes; it measures about 640 s
  (2026-11-30), which the user accepted. Do not let it grow: gate new slow tests as below.
- The comprehensive scenario run is opt-in: `RETICA_COMPREHENSIVE=1`, normally through
  `Scripts/comprehensive/run.sh <log-dir>` (every gated suite as its own process, at most 9 at once).
  What it covers and when to run it: `docs/comprehensive-tests.md`.
- A new test that builds a `MessagingWorld`, or runs longer than about 10 s, carries the
  comprehensive trait (`@Suite`/`@Test(.comprehensive, .tags(.comprehensive))`), unless it is the
  single regression scenario for a fix, which stays in the main run.
- A regression scenario that costs more than about 30 s may be gated too, but only when a fast
  lower-level test that fails with the fix undone runs in the main run. Record it in
  `docs/comprehensive-tests.md` as "main-run guard: <test>; scenario: comprehensive".
- Check the time with `Scripts/check-main-run-time.sh <scratch-path>` after a
  `swift build --build-tests`: it prints the wall time and the 5 slowest suites, and fails over
  `BUDGET` seconds (default 300, the original target).
