import Combine
import ComposableArchitecture
import Foundation
@testable import ReTiCA
@testable import ReTiCANode

/// An incoming batch's stamp validation, held open until the test ends it: the thread hop of
/// `PropagationIntakeValidator.offMain`, with the test deciding when the work is done.
///
/// Live, a batch is validated on another thread and the reducer is handed the result in a later
/// action. Everything that can happen in between (another batch arrives, a peer offers the same ids,
/// an entry is purged, node mode goes off, the link closes) is a race against a real thread and
/// against how long the workblocks take. Here nothing is validated until `release()`, which judges
/// the oldest held batch on the caller's thread and hands the result to the store before it
/// returns, so a scenario states exactly what happens in the gap. A validation the store cancels
/// first is counted in `cancelled` and is never made.
final class IntakeGate: Sendable {
    private enum Outcome: Sendable { case waiting, released, cancelled }
    private struct Held: @unchecked Sendable {
        let request: PropagationIntake.Request
        let subject = PassthroughSubject<PropagationIntake.Result, Never>()
        var outcome = Outcome.waiting
    }
    private let held = LockIsolated<[Held]>([])

    /// What was handed over to be validated, in the order asked.
    var started: [PropagationIntake.Request] { held.value.map(\.request) }
    /// Validations cancelled before the test released them.
    var cancelled: Int { held.value.filter { $0.outcome == .cancelled }.count }
    /// Validations neither released nor cancelled.
    var waiting: Int { held.value.filter { $0.outcome == .waiting }.count }

    var validator: PropagationIntakeValidator {
        PropagationIntakeValidator { request in
            let entry = Held(request: request)
            let index = self.held.withValue { all -> Int in
                all.append(entry)
                return all.count - 1
            }
            return .publisher {
                entry.subject.first().handleEvents(receiveCancel: {
                    self.held.withValue { if $0[index].outcome == .waiting { $0[index].outcome = .cancelled } }
                })
            }
        }
    }

    /// Finish the oldest validation still waiting: judge it here and hand the result over. False
    /// when none is waiting.
    @discardableResult
    func release() -> Bool {
        let next = held.withValue { all -> Held? in
            guard let index = all.firstIndex(where: { $0.outcome == .waiting }) else { return nil }
            all[index].outcome = .released
            return all[index]
        }
        guard let next else { return false }
        // Counted apart from the caller's own counter, so a test that binds one around `release()`
        // counts only what the reducer derives when it is handed the result.
        let counter = LXStamper.WorkblockCounter()
        let result = LXStamper.$workblockCounter.withValue(counter) { PropagationIntake.make(next.request) }
        derived.withValue { $0 += counter.count }
        next.subject.send(result)
        return true
    }

    private let derived = LockIsolated(0)
    /// Stamp workblocks derived by the validations released so far: the validator's work, none of
    /// it the reducer's.
    var workblocks: Int { derived.value }
}
