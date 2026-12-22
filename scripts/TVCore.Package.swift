// swift-tools-version: 6.0
// Adapted from jo32/tvbox-silicon (GPL-3.0-only) for YuanyuanTV on iOS.
import PackageDescription

let package = Package(
    name: "TVCore",
    defaultLocalization: "en",
    platforms: [.iOS(.v17)],
    products: [.library(name: "TVCore", targets: ["TVCore"])],
    targets: [
        .target(
            name: "TVCore",
            dependencies: ["DexRuntime", "QuickJS", "TVMedia", "TVMPV", "SMBClient", "CArchive", "WidgetData"],
            resources: [.process("Resources"), .copy("ScriptAssets")]
        ),
        .target(
            name: "DexRuntime", path: "Vendor/DexRuntime",
            exclude: ["LICENSE", "UPSTREAM.md", "Core/Base/dx_fuzz.c", "Core/DEX/dx_verifier.c"],
            publicHeadersPath: "include", cSettings: [.define("NDEBUG")],
            linkerSettings: [.linkedLibrary("z")]
        ),
        .target(
            name: "QuickJS", path: "Vendor/QuickJS", exclude: ["LICENSE", "UPSTREAM.md"],
            sources: ["quickjs.c", "libregexp.c", "libunicode.c", "dtoa.c", "TVScript.c"],
            publicHeadersPath: "include",
            cSettings: [.define("_GNU_SOURCE"), .define("QUICKJS_NG_BUILD"), .define("NDEBUG")]
        ),
        .target(
            name: "SMBClient", path: "Vendor/SMBClient", exclude: ["LICENSE", "UPSTREAM.md"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .systemLibrary(name: "CArchive", path: "Sources/CArchive"),
        .binaryTarget(name: "FFmpeg", path: "Vendor/FFmpeg/FFmpeg.xcframework"),
        .binaryTarget(name: "LibASS", path: "Vendor/LibASS/LibASS.xcframework"),
        .binaryTarget(name: "MPV", path: "Vendor/MPV/MPV.xcframework"),
        .target(
            name: "TVMPV", dependencies: ["MPV", "FFmpeg", "LibASS"], publicHeadersPath: "include",
            linkerSettings: [
                .linkedLibrary("z"), .linkedLibrary("iconv"), .linkedLibrary("c++"),
                .linkedFramework("AVFoundation"), .linkedFramework("CoreMedia"), .linkedFramework("CoreVideo"),
                .linkedFramework("VideoToolbox"), .linkedFramework("AudioToolbox"), .linkedFramework("CoreImage"),
                .linkedFramework("CoreText"), .linkedFramework("Metal"), .linkedFramework("QuartzCore"),
                .linkedFramework("CoreFoundation"), .linkedFramework("Foundation"), .linkedFramework("UIKit"),
            ]
        ),
        .target(
            name: "TVMedia", dependencies: ["FFmpeg", "LibASS"], publicHeadersPath: "include",
            cSettings: [.define("NDEBUG")],
            linkerSettings: [
                .linkedLibrary("z"), .linkedLibrary("iconv"), .linkedLibrary("c++"), .linkedLibrary("hvf"),
                .linkedFramework("CoreText"), .linkedFramework("AudioToolbox"), .linkedFramework("VideoToolbox"),
                .linkedFramework("CoreMedia"), .linkedFramework("CoreVideo"), .linkedFramework("CoreFoundation"),
                .linkedFramework("Foundation"), .linkedFramework("Metal"),
            ]
        ),
        .target(name: "WidgetData"),
    ]
)
