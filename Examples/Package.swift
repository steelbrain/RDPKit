// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "RDPKitExamples",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .executable(
            name: "RDPClient",
            targets: ["RDPClient"]
        ),
        .executable(
            name: "RDPFirstFrameCapture",
            targets: ["RDPFirstFrameCapture"]
        ),
        .executable(
            name: "RDPFrameBenchmark",
            targets: ["RDPFrameBenchmark"]
        ),
        .executable(
            name: "RDPPreflight",
            targets: ["RDPPreflight"]
        ),
        .executable(
            name: "RDPAVDProbe",
            targets: ["RDPAVDProbe"]
        ),
        .executable(
            name: "RDPRemoteAppCapture",
            targets: ["RDPRemoteAppCapture"]
        ),
    ],
    dependencies: [
        .package(name: "RDPKit", path: ".."),
    ],
    targets: [
        .executableTarget(
            name: "RDPClient",
            dependencies: [
                .product(name: "RDPKit", package: "RDPKit"),
                .product(name: "RDPKitAppKit", package: "RDPKit"),
            ],
            path: "RDPClient/Sources"
        ),
        .target(
            name: "RDPCommandLineSupport",
            dependencies: [
                .product(name: "RDPKit", package: "RDPKit"),
            ],
            path: "RDPCommandLineSupport"
        ),
        .executableTarget(
            name: "RDPFirstFrameCapture",
            dependencies: [
                .product(name: "RDPKit", package: "RDPKit"),
                "RDPCommandLineSupport",
            ],
            path: "RDPFirstFrameCapture"
        ),
        .executableTarget(
            name: "RDPFrameBenchmark",
            dependencies: [
                .product(name: "RDPKit", package: "RDPKit"),
                "RDPCommandLineSupport",
            ],
            path: "RDPFrameBenchmark"
        ),
        .executableTarget(
            name: "RDPPreflight",
            dependencies: [
                .product(name: "RDPKit", package: "RDPKit"),
                "RDPCommandLineSupport",
            ],
            path: "RDPPreflight"
        ),
        .executableTarget(
            name: "RDPAVDProbe",
            dependencies: [
                .product(name: "RDPKit", package: "RDPKit"),
                .product(name: "RDPKitAVD", package: "RDPKit"),
            ],
            path: "RDPAVDProbe"
        ),
        .executableTarget(
            name: "RDPRemoteAppCapture",
            dependencies: [
                .product(name: "RDPKit", package: "RDPKit"),
                "RDPCommandLineSupport",
            ],
            path: "RDPRemoteAppCapture"
        ),
        .testTarget(
            name: "RDPCommandLineToolTests",
            dependencies: [
                "RDPCommandLineSupport",
                "RDPFirstFrameCapture",
                "RDPFrameBenchmark",
                "RDPPreflight",
                "RDPRemoteAppCapture",
            ],
            path: "Tests/RDPCommandLineToolTests"
        ),
        .testTarget(
            name: "RDPClientTests",
            dependencies: [
                "RDPClient",
                .product(name: "RDPKitTesting", package: "RDPKit"),
            ],
            path: "Tests/RDPClientTests"
        ),
    ]
)
