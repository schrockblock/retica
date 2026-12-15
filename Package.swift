// swift-tools-version: 6.3
import PackageDescription

let package = Package(
    name: "ReTiCA",
    platforms: [
        .iOS(.v17),
        .macOS(.v13),
        .macCatalyst(.v17),
    ],
    products: [
        .library(name: "ReTiCA", targets: ["ReTiCA"]),
        .library(name: "ReTiCAInterfaces", targets: ["ReTiCAInterfaces"]),
        .library(name: "ReTiCATransport", targets: ["ReTiCATransport"]),
        .library(name: "ReTiCANode", targets: ["ReTiCANode"]),
        .library(name: "ReTiCAKeychain", targets: ["ReTiCAKeychain"]),
        // The live Meshtastic driver (spec 2026-10-16 Contract 2). The ONLY ReTiCA code that
        // imports MeshtasticKit.
        .library(name: "ReTiCAMeshtasticLive", targets: ["ReTiCAMeshtasticLive"]),
        // The live MeshCore driver (spec 2026-11-07 Contract 2). The ONLY ReTiCA code that
        // imports MeshCoreKit.
        .library(name: "ReTiCAMeshCoreLive", targets: ["ReTiCAMeshCoreLive"]),
        // The live RNode driver (spec 2026-11-08 Contract 2). The ONLY ReTiCA library code
        // that imports RNodeKit (tests import it too).
        .library(name: "ReTiCARNodeLive", targets: ["ReTiCARNodeLive"]),
    ],
    dependencies: [
        // The branch of upstream PR #3972 (pointfreeco/swift-composable-architecture, open and
        // unmerged on 2026-12-15), which lives in its author's fork: TCA main as of 2026-10-27
        // (1.26.2 and two later commits) plus the fix. Stock 1.26.2 keeps the task of every action
        // a running effect has sent for as long as that effect lives, and copies the list on each
        // send, so an interface's receive loop or timer gets slower and larger with every packet.
        // Go back to the pointfreeco URL and a version once a release carries the fix. (1.26.2 is
        // the first TCA whose manifest requires swift-issue-reporting, from 2.1.0.)
        .package(url: "https://github.com/Reflow-AI/swift-composable-architecture", branch: "release-finished-effect-tasks"),
        // Test support only. 2.1.1 caches the "which test am I in?" lookup (#199), but only a
        // successful one, so the TCA test targets below also link IssueReportingTestSupport.
        .package(url: "https://github.com/pointfreeco/swift-issue-reporting", from: "2.1.1"),
        // No tagged releases yet, so these follow each repository's main branch. To work on one
        // alongside ReTiCA, add its checkout to your root package by path: a root path dependency
        // takes the place of the URL one with the same identity.
        .package(url: "https://github.com/schrockblock/fcb.git", branch: "main"),
        .package(url: "https://github.com/schrockblock/meshtastickit.git", branch: "main"),
        .package(url: "https://github.com/schrockblock/meshcorekit.git", branch: "main"),
        .package(url: "https://github.com/schrockblock/rnodekit.git", branch: "main"),
        .package(url: "https://github.com/NordicSemiconductor/IOS-CoreBluetooth-Mock.git", from: "1.0.0"),
        .package(url: "https://github.com/leif-ibsen/SwiftEdDSA", exact: "4.1.0"),
    ],
    targets: [
        .target(name: "ReTiCA"),
        .target(name: "Cbzip2"),
        .target(
            name: "ReTiCAInterfaces",
            dependencies: [
                "ReTiCA",
                .product(name: "ComposableArchitecture", package: "swift-composable-architecture"),
                .product(name: "FCBComposable", package: "FCB"),
            ]
        ),
        .target(
            name: "ReTiCAMeshtasticLive",
            dependencies: [
                "ReTiCAInterfaces",
                .product(name: "MeshtasticKit", package: "MeshtasticKit"),
                .product(name: "FCBComposable", package: "FCB"),
                .product(name: "ComposableArchitecture", package: "swift-composable-architecture"),
            ]
        ),
        .target(
            name: "ReTiCAMeshCoreLive",
            dependencies: [
                "ReTiCAInterfaces",
                .product(name: "MeshCoreKit", package: "MeshCoreKit"),
                .product(name: "FCBComposable", package: "FCB"),
                .product(name: "ComposableArchitecture", package: "swift-composable-architecture"),
            ]
        ),
        .target(
            name: "ReTiCARNodeLive",
            dependencies: [
                "ReTiCAInterfaces",
                .product(name: "RNodeKit", package: "RNodeKit"),
                .product(name: "FCBComposable", package: "FCB"),
                .product(name: "ComposableArchitecture", package: "swift-composable-architecture"),
            ]
        ),
        .testTarget(
            name: "ReTiCATests",
            dependencies: ["ReTiCA"],
            resources: [.process("Vectors/fixtures.json"), .process("Vectors/lxmf_fixtures.json"), .process("Vectors/lxmf_propagation_fixtures.json"), .process("Vectors/lxmf_rich_fixtures.json"), .process("Vectors/lxmf_stamp_fixtures.json"), .process("Vectors/lxmf_peering_fixtures.json"), .process("Vectors/lxmf_pn_announce_fixtures.json"), .process("Vectors/msgpack_signed_fixtures.json"), .process("Vectors/lxmf_signed_fixtures.json"), .process("Vectors/lxmf_announce_fixtures.json"), .process("Vectors/lxmf_stamped_announce_fixtures.json"), .process("Vectors/network_stamp_fixtures.json"), .process("Vectors/stamped_announce_packet_fixtures.json"), .process("Vectors/lxmf_ticket_fixtures.json"), .process("Vectors/lxmf_fractional_stamp_fixtures.json"), .process("Vectors/lxmf_fractional_cost_app_data_fixtures.json"), .process("Vectors/lxmf_pn_offer_limits_fixtures.json"), .process("Vectors/lxmf_non_expanded_stamp_fixtures.json")]
        ),
        .testTarget(
            name: "ReTiCAInterfacesTests",
            dependencies: [
                "ReTiCAInterfaces",
                // The live Meshtastic tests drive CoreBluetoothMock, which is process-global: they
                // live in THIS target, nested in the serialized `FCBDriverAdapterCBMTests`, so they
                // never overlap the BLE adapter's CBM tests.
                "ReTiCAMeshtasticLive",
                "ReTiCAMeshCoreLive",
                "ReTiCARNodeLive",
                .product(name: "RNodeKit", package: "RNodeKit"),
                .product(name: "RNodeMock", package: "RNodeKit"),
                .product(name: "MeshCoreKit", package: "MeshCoreKit"),
                .product(name: "MeshCoreMock", package: "MeshCoreKit"),
                .product(name: "MeshtasticKit", package: "MeshtasticKit"),
                .product(name: "MeshtasticMock", package: "MeshtasticKit"),
                .product(name: "MeshProto", package: "MeshtasticKit"),
                .product(name: "ComposableArchitecture", package: "swift-composable-architecture"),
                .product(name: "FCBComposable", package: "FCB"),
                .product(name: "CoreBluetoothMock", package: "IOS-CoreBluetooth-Mock"),
                .product(name: "IssueReportingTestSupport", package: "swift-issue-reporting"),
            ],
            resources: [.process("Vectors/ble_fixtures.json"), .process("Vectors/meshtastic_fixtures.json"), .process("Vectors/meshtastic_our_split.json"), .process("Vectors/meshcore_fixtures.json"), .process("Vectors/meshcore_our_split.json"), .process("Vectors/autointerface_fixtures.json"), .process("Vectors/autointerface_traces.json")]
        ),
        // The TCP writer race tests force a scheduling order by saturating the cooperative pool and
        // count the runs in which the order was forced. Next to the other interface suites, which
        // run in parallel in the same process, no run is forced and they fail; in a target of their
        // own they get the pool to themselves.
        .testTarget(
            name: "ReTiCAWriterRaceTests",
            dependencies: [
                "ReTiCAInterfaces",
                "ReTiCA",
                .product(name: "ComposableArchitecture", package: "swift-composable-architecture"),
                .product(name: "IssueReportingTestSupport", package: "swift-issue-reporting"),
            ]
        ),
        .target(
            name: "ReTiCATransport",
            dependencies: [
                "ReTiCA",
                "Cbzip2",
                .product(name: "ComposableArchitecture", package: "swift-composable-architecture"),
                .product(name: "SwiftEdDSA", package: "SwiftEdDSA"),
            ]
        ),
        .testTarget(
            name: "ReTiCATransportTests",
            dependencies: [
                "ReTiCATransport",
                .product(name: "ComposableArchitecture", package: "swift-composable-architecture"),
                .product(name: "IssueReportingTestSupport", package: "swift-issue-reporting"),
            ],
            resources: [.process("Vectors/transport_fixtures.json"), .process("Vectors/proof_fixtures.json"), .process("Vectors/stamped_announce_packet_fixtures.json"),
                        .process("Vectors/path_request_fixtures.json"), .process("Vectors/destination_stamp_fixtures.json"),
                        .process("Vectors/link_request_stamp_fixtures.json"), .process("Vectors/peer_ratchet_fixtures.json"),
                        .process("Vectors/own_ratchet_fixtures.json"), .process("Vectors/tunnel_synthesis_fixtures.json"),
                        .process("Vectors/channel_fixtures.json")]
        ),
        .target(
            name: "ReTiCANode",
            dependencies: [
                "ReTiCAInterfaces",
                "ReTiCATransport",
                .product(name: "ComposableArchitecture", package: "swift-composable-architecture"),
            ]
        ),
        .testTarget(
            name: "ReTiCANodeTests",
            dependencies: [
                "ReTiCANode",
                .product(name: "ComposableArchitecture", package: "swift-composable-architecture"),
                .product(name: "IssueReportingTestSupport", package: "swift-issue-reporting"),
            ],
            resources: [.process("Vectors/stamped_announce_packet_fixtures.json"),
                        .process("Vectors/lxmf_sync_state_fixtures.json"),
                        .process("Vectors/lxmf_pn_upload_signal_fixtures.json"),
                        .process("Vectors/lxmf_peer_state_fixtures.json"),
                        .process("Vectors/lxmf_offer_responder_fixtures.json")]
        ),
        // Shared per-device identity storage (Keychain access group). Depends only on the
        // dependency-free core so any app can adopt it without pulling in TCA or transports.
        .target(
            name: "ReTiCAKeychain",
            dependencies: ["ReTiCA"]
        ),
        .testTarget(
            name: "ReTiCAKeychainTests",
            dependencies: ["ReTiCAKeychain", "ReTiCA"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
