import Combine
import ComposableArchitecture
import Foundation
@testable import ReTiCATransport

// The same gate is defined in ReTiCATransportTests: the test targets share no support module.

/// An outbound Resource's preparation, held open until the test ends it: the thread hop of
/// `ResourcePreparer.offMain`, with the test deciding when the work is done.
///
/// Live, a Resource is prepared on another thread and the reducer is handed the result in a later
/// action. Everything that can happen in between (the link closes, the send is cancelled, another
/// send is asked for, a timer runs out) is a race against a real thread and against how long bzip2
/// takes. Here nothing is prepared until `release()`, which makes the oldest held preparation on the
/// caller's thread and hands it to the store before it returns, so a scenario states exactly what
/// happens in the gap. A preparation the reducer cancels first is counted in `cancelled` at the
/// moment of the cancel and is never made.
final class PreparationGate: Sendable {
    private enum Outcome: Sendable { case waiting, released, cancelled }
    private struct Held: @unchecked Sendable {
        let request: ResourcePreparation.Request
        let subject = PassthroughSubject<ResourcePreparation, Never>()
        var outcome = Outcome.waiting
    }
    private let held = LockIsolated<[Held]>([])

    /// What was asked to be prepared, in the order asked.
    var started: [ResourcePreparation.Request] { held.value.map(\.request) }
    /// Preparations the reducer cancelled before the test released them.
    var cancelled: Int { held.value.filter { $0.outcome == .cancelled }.count }
    /// Preparations neither released nor cancelled.
    var waiting: Int { held.value.filter { $0.outcome == .waiting }.count }

    var preparer: ResourcePreparer {
        ResourcePreparer { request in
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

    /// Finish the oldest preparation still waiting: make it here and hand it over. False when none
    /// is waiting.
    @discardableResult
    func release() -> Bool {
        let next = held.withValue { all -> Held? in
            guard let index = all.firstIndex(where: { $0.outcome == .waiting }) else { return nil }
            all[index].outcome = .released
            return all[index]
        }
        guard let next else { return false }
        next.subject.send(ResourcePreparation.make(next.request))
        return true
    }
}
