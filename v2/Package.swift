// swift-tools-version: 6.2
import PackageDescription

// The Rust part has to be built first: cargo build --release -p wax-ffi
let library = "\(Context.packageDirectory)/target/release/libwax_ffi.a"

let package = Package(
    name: "Wax",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "Wax", targets: ["Wax"])],
    targets: [
        .systemLibrary(name: "CWax", path: "crates/wax-ffi/include"),
        .target(
            name: "Wax",
            dependencies: ["CWax"],
            path: "swift/Wax",
            linkerSettings: [
                .unsafeFlags([library]),
                .linkedLibrary("m", .when(platforms: [.linux])),
            ]
        ),
        .testTarget(name: "WaxTests", dependencies: ["Wax"], path: "swift/WaxTests"),
    ]
)
