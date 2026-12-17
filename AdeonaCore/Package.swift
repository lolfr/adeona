// swift-tools-version: 6.0
// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — logique métier testable sans UI (CDC §6, §6.2).

import PackageDescription

let package = Package(
    name: "AdeonaCore",
    defaultLocalization: "fr",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "AdeonaCore", targets: ["AdeonaCore"]),
    ],
    targets: [
        .target(name: "AdeonaCore", resources: [.process("Resources")]),
        .testTarget(name: "AdeonaCoreTests", dependencies: ["AdeonaCore"]),
    ]
)
