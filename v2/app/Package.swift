// swift-tools-version: 6.2
import PackageDescription

let wax = Target.Dependency.product(name: "Wax", package: "v2")

let package = Package(
    name: "WaxApp",
    platforms: [.macOS(.v15)],
    dependencies: [.package(path: "..")],
    targets: [
        .target(name: "Checks", dependencies: [wax], path: "Checks"),
        .executableTarget(name: "wax-check", dependencies: [wax, "Checks"], path: "wax-check"),
    ]
)

#if os(macOS)
package.targets.append(
    .executableTarget(name: "WaxApp", dependencies: [wax, "Checks"], path: "WaxApp"))
#endif
