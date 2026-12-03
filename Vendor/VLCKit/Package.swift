// swift-tools-version: 5.7
import PackageDescription

// VLCKit 4.0.0v4（来自 imxieyi/vlckit，基于官方 VLCKit master 用 Xcode 26 构建）。
// 二进制约 627MB 不进 git：首次编译前跑 `./scripts/fetch-vlckit.sh` 下载到本目录。
//
// 4.0 与 3.x 的差异（改代码时别踩）：
//   - 模块名从 MobileVLCKit 统一成 VLCKit
//   - VLCMediaPlayerState 重写：去掉 Buffering / Ended / ESAdded，新增 Paused / Stopping / NothingSpecial
//   - mediaPlayerStateChanged 回调签名从 (Notification) 变成 (VLCMediaPlayerState)
let package = Package(
    name: "VLCKit",
    platforms: [.iOS(.v15)],
    products: [.library(name: "VLCKitSPM", targets: ["VLCKitSPM"])],
    targets: [
        .binaryTarget(name: "VLCKit", path: "VLCKit.xcframework"),
        .target(
            name: "VLCKitSPM",
            dependencies: [.target(name: "VLCKit")],
            linkerSettings: [
                .linkedFramework("QuartzCore"), .linkedFramework("CoreText"), .linkedFramework("AVFoundation"),
                .linkedFramework("Security"), .linkedFramework("CFNetwork"), .linkedFramework("AudioToolbox"),
                // 4.0 的视频输出仍保留 GLES 路径，Metal 用于新版渲染，两个都链上
                .linkedFramework("OpenGLES"), .linkedFramework("Metal"), .linkedFramework("MetalKit"),
                .linkedFramework("CoreGraphics"), .linkedFramework("VideoToolbox"),
                .linkedFramework("CoreMedia"), .linkedLibrary("c++"), .linkedLibrary("xml2"), .linkedLibrary("z"),
                .linkedLibrary("bz2"), .linkedLibrary("iconv"),
            ]),
    ]
)
