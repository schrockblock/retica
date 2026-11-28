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
    /// The id prefix of a BLE peer session (`bleInterfaceID`).
    public static let blePeerPrefix = "ble:"

    /// True when this id names a SPAWNED interface (`InterfaceProfile.spawned`): one the node makes
    /// for a peer while it runs, an AutoInterface peer, an accepted TCP-server connection or a BLE
    /// peer session. Such an interface never exists when a process starts, and its id can be issued
    /// again later to another peer (`tcpserver:N` is numbered from 1 in each process).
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
