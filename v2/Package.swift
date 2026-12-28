// swift-tools-version: 6.2
import PackageDescription

// The Rust part has to be built first: cargo build --release -p wax-ffi
let library = "\(Context.packageDirectory)/target/release/libwax_ffi.a"
// Or for all kinds of devices, with swift/build-framework.sh. That is the way for iPhone and iPad.
let isFramework = Context.environment["WAX_FRAMEWORK"] != nil

let package = Package(
    name: "Wax",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "Wax", targets: ["Wax"])],
    targets: [
        isFramework
            ? .binaryTarget(name: "CWax", path: "target/CWax.xcframework")
            : .systemLibrary(name: "CWax", path: "crates/wax-ffi/include"),
        .target(
            name: "Wax",
            dependencies: ["CWax"],
            path: "swift/Wax",
            // The first ones know which servers this device trusts.
            linkerSettings: [
                .linkedFramework("Security", .when(platforms: [.macOS, .iOS])),
                .linkedFramework("CoreFoundation", .when(platforms: [.macOS, .iOS])),
            ] + (isFramework ? [] : [.unsafeFlags([library]), .linkedLibrary("m", .when(platforms: [.linux]))])
        ),
        .testTarget(name: "WaxTests", dependencies: ["Wax"], path: "swift/WaxTests"),
    ]
)
