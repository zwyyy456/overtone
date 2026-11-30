// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "OvertoneOpus",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [.library(name: "OvertoneOpus", targets: ["OvertoneOpus"])],
    targets: [
        .target(name: "COgg", sources: ["src"]),
        .target(name: "COpus", sources: ["src", "celt", "silk"], cSettings: [
            .define("OPUS_BUILD"),
            .define("VAR_ARRAYS"),
            .define("PACKAGE_VERSION", to: "\"1.6.1\""),
            .headerSearchPath("celt"),
            .headerSearchPath("silk"),
            .headerSearchPath("silk/float")
        ]),
        .target(name: "OvertoneOpus", dependencies: ["COgg", "COpus"], sources: ["src"])
    ]
)
