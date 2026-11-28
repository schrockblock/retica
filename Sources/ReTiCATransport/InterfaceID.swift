import Foundation

/// Opaque handle identifying an interface, so Transport stays decoupled from the
/// concrete interface type.
public struct InterfaceID: Hashable, Sendable {
    public let rawValue: String
    public init(_ rawValue: String) { self.rawValue = rawValue }
}

extension InterfaceID {
    /// The id prefix of an AutoInterface peer (`AutoEndpoint.autoInterfaceID`).
    public static let autoPeerPrefix = "auto:"
    /// The id prefix of a connection accepted by the TCP server (`tcpServerInterfaceID`).
    public static let tcpServerConnectionPrefix = "tcpserver:"
    /// The id prefix of a BLE peer (`bleInterfaceID`, built from the peer's identity hash).
    public static let blePeerPrefix = "ble:"

    /// True when this id names a SPAWNED interface (`InterfaceProfile.spawned`): one the node
    /// registers for a peer while it runs, an AutoInterface peer, an accepted TCP-server connection
    /// or a BLE peer. Such an interface never exists when a process starts. An `auto:` or `ble:` id
    /// comes back for the same peer and is never another's; a `tcpserver:N` id can be issued to
    /// another peer (numbered from 1 in each process). Either way a restored route on it is dropped
    /// while the interface is absent, as reference drops an entry whose interface is absent
    /// (RNS 1.6.0 Transport.py:555, :565).
    ///
    /// Why an id test and not the profile: a route restored from storage names an interface that
    /// is usually not registered yet, so there is no profile to read. While an interface is
    /// registered, its profile decides (`Transport.restoredRouteUsable`). The three endpoints build
    /// their ids from these prefixes, so the two cannot drift apart.
    public var namesSpawnedInterface: Bool {
        rawValue.hasPrefix(Self.autoPeerPrefix)
            || rawValue.hasPrefix(Self.tcpServerConnectionPrefix)
            || rawValue.hasPrefix(Self.blePeerPrefix)
    }
}
