// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MuxHaven",
    defaultLocalization: "en",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "MuxHavenCore", targets: ["MuxHavenCore"]),
        .library(name: "MuxHavenHost", targets: ["MuxHavenHost"]),
        .library(name: "MuxHavenIngress", targets: ["MuxHavenIngress"]),
        .executable(name: "MuxHavenMac", targets: ["MuxHavenMac"]),
        .executable(name: "muxhaven-hook", targets: ["MuxHavenHook"]),
        .executable(name: "muxhaven-agent", targets: ["MuxHavenAgent"]),
        .executable(name: "muxhaven-host", targets: ["MuxHavenHostService"])
    ],
    dependencies: [
        // Canonical terminal emulator (MIT), pinned to the revision inspected in the G1 probes.
        .package(
            url: "https://github.com/bigtomcat6/SwiftTerm",
            revision: "2f757cbc0ead70a690fcf8c9776a32ed679314f1"
        ),
        // X.509 construction for the device TLS identity; macOS-only use in MuxHavenHost.
        .package(url: "https://github.com/apple/swift-certificates.git", exact: "1.21.1")
    ],
    targets: [
        .systemLibrary(name: "CSQLite", path: "Packages/CSQLite",
                       providers: [.apt(["libsqlite3-dev"])]),
        .target(name: "MuxHavenCore", path: "Packages/MuxHavenCore/Sources/MuxHavenCore"),
        .target(
            name: "MuxHavenIngress",
            dependencies: ["MuxHavenCore"],
            path: "Packages/MuxHavenIngress/Sources/MuxHavenIngress",
            resources: [.process("Resources")]
        ),
        .target(
            name: "MuxHavenHost",
            dependencies: [
                "MuxHavenCore",
                "MuxHavenIngress",
                "CSQLite",
                .product(name: "SwiftTerm", package: "SwiftTerm"),
                .product(name: "X509", package: "swift-certificates", condition: .when(platforms: [.macOS]))
            ],
            path: "Packages/MuxHavenHost/Sources/MuxHavenHost"
        ),
        .executableTarget(
            name: "MuxHavenMac",
            dependencies: [
                "MuxHavenCore",
                "MuxHavenHost",
                .product(name: "SwiftTerm", package: "SwiftTerm", condition: .when(platforms: [.macOS]))
            ],
            path: "Apps/MuxHavenMac",
            resources: [.process("Resources")]
        ),
        .executableTarget(name: "MuxHavenHostService", dependencies: ["MuxHavenCore", "MuxHavenHost", "MuxHavenIngress"],
                          path: "Apps/MuxHavenHostService"),
        .executableTarget(
            name: "MuxHavenHook",
            dependencies: ["MuxHavenIngress", "MuxHavenCore"],
            path: "Apps/MuxHavenHook"
        ),
        .executableTarget(
            name: "MuxHavenAgent",
            dependencies: ["MuxHavenCore", "MuxHavenHost"],
            path: "Apps/MuxHavenAgent"
        ),
        .testTarget(
            name: "MuxHavenCoreTests",
            dependencies: ["MuxHavenCore"],
            path: "Packages/MuxHavenCore/Tests/MuxHavenCoreTests"
        ),
        .testTarget(
            name: "MuxHavenIngressTests",
            dependencies: ["MuxHavenIngress", "MuxHavenCore"],
            path: "Packages/MuxHavenIngress/Tests/MuxHavenIngressTests"
        ),
        .testTarget(
            name: "MuxHavenHostTests",
            dependencies: [
                "MuxHavenHost",
                "MuxHavenCore",
                "MuxHavenIngress",
                .product(name: "SwiftTerm", package: "SwiftTerm")
            ],
            path: "Packages/MuxHavenHost/Tests/MuxHavenHostTests"
        ),
        .testTarget(
            name: "MuxHavenAgentTests",
            dependencies: ["MuxHavenAgent", "MuxHavenCore"],
            path: "Tests/MuxHavenAgentTests"
        )
    ],
    swiftLanguageModes: [.v6]
)

#if os(macOS)
package.targets.append(.testTarget(
    name: "MuxHavenMacTests",
    dependencies: ["MuxHavenMac", "MuxHavenHostService", "MuxHavenCore", "MuxHavenHost"],
    path: "Tests/MuxHavenMacTests"
))
#endif
