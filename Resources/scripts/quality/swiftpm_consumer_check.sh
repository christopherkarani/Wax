#!/usr/bin/env bash
set -euo pipefail

# Builds HEAD the way an app consumes it: as a versioned SwiftPM dependency, for iOS.
# SwiftPM applies stricter rules to versioned dependencies than to a root package
# (no unsafe flags, no reachable branch or revision pins), and the other gates only
# build for macOS. Needs Xcode with the iOS SDK. Checks committed files only.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
VERSION="$(sed -nE 's/.*static let version = "([^"]+)".*/\1/p' "$ROOT_DIR/Sources/Wax/WaxReleaseInfo.swift")"
[[ -n "$VERSION" ]] || { echo "FAIL: cannot read WaxReleaseInfo.version" >&2; exit 1; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/wax-consumer.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# A fresh repository holding only HEAD works from shallow CI checkouts too.
mkdir -p "$WORK/Wax" "$WORK/Consumer/Sources/Consumer"
git -C "$ROOT_DIR" archive HEAD | tar -x -C "$WORK/Wax"
git -C "$WORK/Wax" init -q
git -C "$WORK/Wax" add -A -f
git -C "$WORK/Wax" -c user.name=wax-ci -c user.email=wax-ci@localhost -c commit.gpgsign=false \
  commit -q -m "Wax $VERSION"
git -C "$WORK/Wax" -c tag.gpgSign=false tag "$VERSION"

cat > "$WORK/Consumer/Package.swift" <<SWIFT
// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Consumer",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "Consumer", targets: ["Consumer"])],
    dependencies: [.package(url: "file://$WORK/Wax", exact: "$VERSION")],
    targets: [.target(name: "Consumer", dependencies: [
        .product(name: "Wax", package: "Wax"), .product(name: "WaxUI", package: "Wax"),
    ])]
)
SWIFT

cat > "$WORK/Consumer/Sources/Consumer/Consumer.swift" <<'SWIFT'
import Foundation
import SwiftUI
import Wax
import WaxUI

@MainActor
public func screen(for memory: Memory) -> some View {
    MemoryScreen(memory)
}

public func firstMatch(at url: URL) async throws -> String? {
    let memory = try await Memory(at: url)
    try await memory.save("The user is building a habit tracker in SwiftUI.")
    let results = try await memory.search("What is the user building?")
    try await memory.close()
    return results.items.first?.text
}
SWIFT

cd "$WORK/Consumer"
swift package resolve
xcodebuild -scheme Consumer -destination 'generic/platform=iOS' \
  -derivedDataPath "$WORK/DerivedData" CODE_SIGNING_ALLOWED=NO -quiet build

echo "swiftpm_consumer_check: ok ($VERSION)"
