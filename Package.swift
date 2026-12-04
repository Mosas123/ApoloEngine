// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "ApoloEngine",
    platforms: [
        .iOS(.v18),
    ],
    products: [
        .library(
            name: "ApoloEngine",
            targets: ["ApoloEngine"]
        ),
    ],
    dependencies: [
        .package(
            url: "https://github.com/Mosas123/ApoloFFmpeg",
            revision: "1888b40e32b236b471a87d82595c14e7a9c96287"
        ),
    ],
    targets: [
        .target(
            name: "ApoloEngine",
            dependencies: [
                .product(name: "AetherFFmpegBuild", package: "ApoloFFmpeg"),
                .product(name: "AetherLibavcodec", package: "ApoloFFmpeg"),
                .product(name: "AetherLibavformat", package: "ApoloFFmpeg"),
                .product(name: "AetherLibavutil", package: "ApoloFFmpeg"),
                .product(name: "AetherLibswresample", package: "ApoloFFmpeg"),
            ],
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("MediaPlayer"),
            ]
        ),
        .testTarget(
            name: "ApoloEngineTests",
            dependencies: [
                "ApoloEngine",
                .product(name: "AetherLibavcodec", package: "ApoloFFmpeg"),
                .product(name: "AetherLibavfilter", package: "ApoloFFmpeg"),
                .product(name: "AetherLibavformat", package: "ApoloFFmpeg"),
                .product(name: "AetherLibavutil", package: "ApoloFFmpeg"),
            ],
            resources: [.copy("Fixtures")]
        ),
    ]
)
