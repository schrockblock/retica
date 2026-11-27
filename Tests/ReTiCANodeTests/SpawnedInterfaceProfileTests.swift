import Testing
import Foundation
@testable import ReTiCANode
@testable import ReTiCATransport

// The endpoints whose interfaces are spawned (one per LAN peer, per accepted connection, per BLE
// session) mark the profile they register `spawned`, whatever profile the host gives them, so their
// routes are culled at a departure (`InterfaceProfile.spawned`). A client and the radios do not.

private let custom = InterfaceProfile(name: "custom", bitrate: 1_000, mode: .roaming)

@Suite struct SpawnedInterfaceProfileTests {
    @Test func theSpawningEndpointsMarkAnyProfileTheyAreGivenSpawned() {
        #expect(custom.spawned == false)   // the premise: the host's profile says nothing
        #expect(AutoEndpoint.State(profile: custom).profile.spawned)
        #expect(BLEEndpoint.State(localIdentity: Data(repeating: 1, count: 16), profile: custom).profile.spawned)
        #expect(TCPServerEndpoint.State(port: 4242, profile: custom).profile.spawned)
        // The rest of the host's profile is kept.
        #expect(AutoEndpoint.State(profile: custom).profile.mode == .roaming)
        #expect(BLEEndpoint.State(localIdentity: Data(repeating: 1, count: 16), profile: custom).profile.bitrate == 1_000)
    }

    @Test func aClientEndpointDoesNotMarkItsProfileSpawned() {
        #expect(!TCPEndpoint.State(host: "h", port: 4242, profile: custom).profile.spawned)
        #expect(!TCPEndpoint.State(host: "h", port: 4242).profile.spawned)
    }
}
