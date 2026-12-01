// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "OvertoneCore",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [.library(name: "OvertoneCore", targets: ["OvertoneCore"])],
    targets: [.target(name: "OvertoneCore")]
)
