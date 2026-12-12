// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "BroVisionCore",
  platforms: [.macOS(.v14), .iOS(.v18)],
  targets: [
    .target(
      name: "BroVisionCore",
      path: "Sources/BroVisionCore",
      swiftSettings: [.swiftLanguageMode(.v5)]
    ),
    .testTarget(
      name: "BroVisionCoreTests",
      dependencies: ["BroVisionCore"],
      path: "Tests/BroVisionCoreTests",
      swiftSettings: [.swiftLanguageMode(.v5)]
    ),
  ]
)
