// swift-tools-version: 6.1
// The sample app that gates.py runs. Kept out of the main package so `swift test` there never builds it.
import PackageDescription

let package = Package(
    name: "SharedFolderGates",
    platforms: [.macOS(.v15)],
    dependencies: [.package(path: "../..", traits: [])],
    targets: [
        .executableTarget(
            name: "sample-app",
            dependencies: [.product(name: "Wax", package: "Wax")],
            path: "Sources/SampleApp"
        ),
    ]
)
