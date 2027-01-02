// swift-tools-version:5.9
// One executable. The background bridge depends only on Core: it cannot reach the
// visual fallback (Pointer) or the simulator route (Simulator), which take the
// pointer or drive another device and are reached only from the command line.
import PackageDescription

let package = Package(
    name: "open-computer-use",
    platforms: [.macOS(.v13)],
    products: [.executable(name: "open-computer-use", targets: ["open-computer-use"])],
    targets: [
        .target(name: "Core"),
        .target(name: "Bridge", dependencies: ["Core"]),
        .target(name: "Pointer"),
        .target(name: "Simulator", dependencies: ["Core"]),
        .target(name: "Device", dependencies: ["Core"]),
        .executableTarget(name: "open-computer-use", dependencies: ["Core", "Bridge", "Pointer", "Simulator", "Device"]),
        .testTarget(name: "ContractTests", dependencies: ["Core", "Bridge", "Simulator", "Device"], path: "tests/ContractTests"),
    ]
)
