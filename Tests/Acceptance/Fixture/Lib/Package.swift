// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "Lib",
  platforms: [.macOS(.v14)],
  products: [
    .library(name: "Lib", targets: ["Feature"]),
    .library(name: "LibDynamic", type: .dynamic, targets: ["Feature"]),
  ],
  targets: [
    .target(name: "Core"),
    .target(name: "Feature", dependencies: ["Core"]),
  ]
)
