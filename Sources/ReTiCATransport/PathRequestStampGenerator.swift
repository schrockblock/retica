import Foundation
import ComposableArchitecture
import ReTiCA

/// The search `Transport` runs for the stamp on one of our own path requests. Live, it is
/// `NetworkStamp.generate`. A test replaces it to hold a search open, or end it, deterministically.
/// `Transport` still races it against `NetworkStamp.pathStampTimeout` on the injected clock.
///
/// Contract: return a stamp valid for `cost` over `material`, or nil, and return promptly once the
/// enclosing task is cancelled.
public struct PathRequestStampGenerator: Sendable {
    public var generate: @Sendable (_ material: Data, _ cost: Double) async -> Data?

    public init(generate: @escaping @Sendable (_ material: Data, _ cost: Double) async -> Data?) {
        self.generate = generate
    }
}

extension PathRequestStampGenerator: DependencyKey {
    public static let liveValue = PathRequestStampGenerator { material, cost in
        await NetworkStamp.generate(material: material, cost: cost)?.stamp
    }
    /// No search: a test names the generator it wants, `PathRequestStampGenerator.liveValue` where
    /// the stamp is the subject and a controlled one where it is incidental. A test that reaches a
    /// search without naming one fails with an issue that says so: a real search would spend real
    /// seconds of CPU in a test that is not about it, and a quiet nil or fixed bytes would change
    /// what a receiver validates without telling anyone.
    public static let testValue = PathRequestStampGenerator(
        generate: unimplemented(
            "PathRequestStampGenerator.generate: this test names no path-request stamp generator. Set $0.pathRequestStampGenerator to .liveValue where the stamp is the subject, or to a controlled generator where it is incidental",
            placeholder: nil))
}

extension DependencyValues {
    /// The path-request stamp search `Transport` uses (see `PathRequestStampGenerator`).
    public var pathRequestStampGenerator: PathRequestStampGenerator {
        get { self[PathRequestStampGenerator.self] }
        set { self[PathRequestStampGenerator.self] = newValue }
    }
}
