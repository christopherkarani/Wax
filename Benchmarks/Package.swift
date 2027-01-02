// swift-tools-version: 6.1
// Benchmark runner for Wax. Kept out of the main package so `swift test` there never pulls it.
import PackageDescription

let package = Package(
    name: "WaxBenchmarks",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [
        .library(name: "WaxFMBenchCore", targets: ["WaxFMBenchCore"]),
    ],
    dependencies: [
        .package(name: "Wax", path: "..", traits: ["MiniLMEmbeddings", "ArcticEmbeddings", "E5Embeddings", "MiniLMReranker"]),
    ],
    targets: [
        .executableTarget(
            name: "wax-bench",
            dependencies: [.product(name: "Wax", package: "Wax")],
            path: "Sources/WaxBench"
        ),
        // What Wax 1 finds for the questions in OnDevice/.
        .executableTarget(
            name: "wax-ondevice-find",
            dependencies: [.product(name: "Wax", package: "Wax")],
            path: "Sources/WaxOnDeviceFind"
        ),
        // Needs macOS 27 and Xcode 27; builds to a stub elsewhere.
        .executableTarget(
            name: "wax-fm-bench",
            dependencies: ["WaxFMBenchCore"],
            path: "Sources/WaxFMBench"
        ),
        // Shared by wax-fm-bench and the iPhone app in FMBenchApp.
        .target(
            name: "WaxFMBenchCore",
            dependencies: [.product(name: "Wax", package: "Wax")],
            path: "Sources/WaxFMBenchCore"
        ),
    ]
)
