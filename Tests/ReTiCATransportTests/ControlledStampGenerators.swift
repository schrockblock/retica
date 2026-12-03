import Testing
import Foundation
import ComposableArchitecture
@testable import ReTiCATransport
@testable import ReTiCA

// Stamp searches a test controls, for tests where the stamp is incidental: what Transport does
// before, after or around a search. A real search's duration is random and costs real CPU, so
// asserting "still searching" against one is a race. Tests where the stamp is the subject (it
// validates, it is 64 bytes) name the live generator.

/// Destination and path-request stamp searches, held open until the test ends one: `finish(material)`
/// makes the search over `material` return `stamp` (now, or the moment it starts). A search returns
/// nil once cancelled. `started` lists the materials in the order the searches began, `cancelled` the
/// materials of searches that ended by cancellation. A gate the test never finishes is a search that
/// never finds anything.
final class SearchGate: Sendable {
    let started = LockIsolated<[Data]>([])
    let cancelled = LockIsolated<[Data]>([])
    let finished = LockIsolated<Set<Data>>([])
    let stamp: Data
    let value: Double

    /// `stamp` and `value` are what a finished search returns.
    init(stamp: Data = Data(repeating: 7, count: NetworkStamp.stampLength), value: Double = 100) {
        self.stamp = stamp
        self.value = value
    }

    func finish(_ material: Data) { finished.withValue { _ = $0.insert(material) } }

    private func hold(_ material: Data) async -> Data? {
        started.withValue { $0.append(material) }
        while !Task.isCancelled {
            if finished.value.contains(material) { return stamp }
            try? await Task.sleep(for: .milliseconds(2))
        }
        cancelled.withValue { $0.append(material) }
        return nil
    }

    var destination: DestinationStampGenerator {
        DestinationStampGenerator { material, _ in await self.hold(material).map { ($0, self.value) } }
    }
    var pathRequest: PathRequestStampGenerator {
        PathRequestStampGenerator { material, _ in await self.hold(material) }
    }

    /// Waits (real time, bounded) until `count` searches have started: for something that must happen.
    func waitForStarts(_ count: Int) async {
        for _ in 0..<2500 where started.value.count < count { try? await Task.sleep(for: .milliseconds(2)) }
    }

    /// Waits (real time, bounded) until `count` searches have been cancelled: for something that must happen.
    func waitForCancels(_ count: Int) async {
        for _ in 0..<2500 where cancelled.value.count < count { try? await Task.sleep(for: .milliseconds(2)) }
    }
}

extension DestinationStampGenerator {
    /// Each search over a material in `stamps` ends at once with that stamp and its real value. The
    /// stamps are mined by the test beforehand, at a low value; a material not in `stamps` reports an
    /// issue. Each search's material is appended to `searches`, when given.
    static func mined(_ stamps: [Data: Data], searches: LockIsolated<[Data]>? = nil) -> DestinationStampGenerator {
        DestinationStampGenerator { material, _ in
            searches?.withValue { $0.append(material) }
            guard let stamp = stamps[material] else {
                Issue.record("a destination stamp search over material the test did not mine for")
                return nil
            }
            return (stamp, NetworkStamp.value(stamp: stamp, material: material))
        }
    }
}
