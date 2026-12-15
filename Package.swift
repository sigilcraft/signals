// swift-tools-version:6.0
import PackageDescription

let package = Package(
  name: "FamiliarSignals",
  platforms: [.iOS(.v18)],
  products: [.library(name: "FamiliarSignals", targets: ["FamiliarSignals"])],
  targets: [
    .target(name: "FamiliarSignals", path: "Sources/FamiliarSignals"),
    .testTarget(name: "FamiliarSignalsTests", dependencies: ["FamiliarSignals"], path: "Tests/FamiliarSignalsTests"),
  ],
  swiftLanguageModes: [.v5]
)
