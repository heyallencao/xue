// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "xue",
    platforms: [
        .iOS(.v18),
        .macOS(.v15)
    ],
    products: [
        .library(name: "XueCore", targets: ["XueCore"]),
        .library(name: "XueAgent", targets: ["XueAgent"]),
        .executable(name: "xue-core-checks", targets: ["XueCoreChecks"]),
        .executable(name: "xue-agent-checks", targets: ["XueAgentChecks"])
    ],
    dependencies: [
        .package(
            url: "https://github.com/xibbon/PiSwift.git",
            revision: "f8696524cf41ca0a7f42f5b230eafa443daececd"
        )
    ],
    targets: [
        .target(name: "XueCore"),
        .target(name: "XueAgent", dependencies: [
            "XueCore",
            .product(name: "PiSwiftAgent", package: "PiSwift"),
            .product(name: "PiSwiftAI", package: "PiSwift"),
            .product(name: "PiSwiftCodingAgent", package: "PiSwift")
        ]),
        .executableTarget(name: "XueCoreChecks", dependencies: ["XueCore"], path: "Checks/XueCoreChecks"),
        .executableTarget(
            name: "XueAgentChecks",
            dependencies: ["XueAgent"],
            path: "Checks/XueAgentChecks"
        )
    ]
)
