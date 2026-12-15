// swift-tools-version:5.10
import PackageDescription

let package = Package(
  name: "FamiliarSignals",
  platforms: [.iOS(.v15), .macOS(.v12)],
  products: [.library(name: "FamiliarSignals", targets: ["FamiliarSignals"])],
  targets: [.target(name: "FamiliarSignals")]
)
