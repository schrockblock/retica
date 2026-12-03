import Foundation
import ComposableArchitecture
import ReTiCA

/// The search `Transport` runs for a destination stamp on our own announces. Live, it is
/// `NetworkStamp.generate`. A test replaces it to hold a search open, or end it, deterministically:
/// a real search's duration is random, so asserting "still searching" against one is a race.
///
/// Contract: return a stamp valid for `cost` over `material`, or nil, and return promptly once the
/// enclosing task is cancelled.
public struct DestinationStampGenerator: Sendable {
    public var generate: @Sendable (_ material: Data, _ cost: Double) async -> (stamp: Data, value: Double)?

    public init(generate: @escaping @Sendable (_ material: Data, _ cost: Double) async -> (stamp: Data, value: Double)?) {
        self.generate = generate
    }
}

extension DestinationStampGenerator: DependencyKey {
    public static let liveValue = DestinationStampGenerator { material, cost in
        await NetworkStamp.generate(material: material, cost: cost)
    }
    /// No search: a test names the generator it wants, `DestinationStampGenerator.liveValue` where
    /// the stamp is the subject and a controlled one where it is incidental. A test that reaches a
    /// search without naming one fails with an issue that says so: a real search would spend real
    /// seconds of CPU in a test that is not about it, and a quiet nil or fixed bytes would change
    /// what a receiver validates without telling anyone.
    public static let testValue = DestinationStampGenerator(
        generate: unimplemented(
            "DestinationStampGenerator.generate: this test names no destination stamp generator. Set $0.destinationStampGenerator to .liveValue where the stamp is the subject, or to a controlled generator where it is incidental",
            placeholder: nil))
}

extension DependencyValues {
    /// The destination stamp search `Transport` uses (see `DestinationStampGenerator`).
    public var destinationStampGenerator: DestinationStampGenerator {
        get { self[DestinationStampGenerator.self] }
        set { self[DestinationStampGenerator.self] = newValue }
    }
}
