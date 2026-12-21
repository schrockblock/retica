import Foundation
import ComposableArchitecture

/// A diagnostic hook for what the live sockets did: one line per notable event, handed to a sink the
/// host installs (the app writes them into its send trace). Nothing is recorded while no sink is set.
///
/// Added after a field failure (2026-12-19): a hub connection came up, the hub accepted it, and
/// nothing passed in either direction for an hour. No log could tell whether the phone wrote bytes
/// that the hub never read, or never wrote them. These lines answer that per connection: bytes handed
/// to the socket, bytes the stack took, bytes received, send errors, and the local address the hub's
/// log names.
public enum WireDiagnostics {
    private static let sink = LockIsolated<(@Sendable (String) -> Void)?>(nil)

    /// Installs (or, with nil, removes) the sink. Lines arrive on whatever thread produced them.
    public static func setSink(_ newSink: (@Sendable (String) -> Void)?) {
        sink.setValue(newSink)
    }

    static var isEnabled: Bool { sink.value != nil }

    static func log(_ line: @autoclosure () -> String) {
        guard let write = sink.value else { return }
        write(line())
    }
}
