// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "OvertoneTagLib",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [.library(name: "OvertoneTagLib", targets: ["OvertoneTagLib"])],
    targets: [
        .target(
            name: "OvertoneTagLib",
            cxxSettings: [
                .define("HAVE_CONFIG_H"),
                .define("TAGLIB_STATIC"),
                .headerSearchPath("taglib"),
                .headerSearchPath("taglib/toolkit"),
                .headerSearchPath("taglib/mpeg"),
                .headerSearchPath("taglib/mpeg/id3v1"),
                .headerSearchPath("taglib/mpeg/id3v2"),
                .headerSearchPath("taglib/mpeg/id3v2/frames"),
                .headerSearchPath("taglib/flac"),
                .headerSearchPath("taglib/ogg"),
                .headerSearchPath("taglib/ogg/flac"),
                .headerSearchPath("taglib/ogg/opus"),
                .headerSearchPath("taglib/ogg/speex"),
                .headerSearchPath("taglib/ogg/vorbis"),
                .headerSearchPath("taglib/mp4"),
                .headerSearchPath("taglib/riff"),
                .headerSearchPath("taglib/riff/aiff"),
                .headerSearchPath("taglib/riff/wav"),
                .headerSearchPath("utfcpp")
            ],
            linkerSettings: [.linkedLibrary("z")]
        )
    ],
    cxxLanguageStandard: .cxx17
)
