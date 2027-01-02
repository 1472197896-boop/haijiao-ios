// swift-tools-version:5.9
import PackageDescription

// 这个 Package **只为在 Linux / CI 上跑纯逻辑单测**（UrlSanitizer / PostContentParser / HomeHtmlParser）。
// iOS App 本体用 XcodeGen + Xcode 工程构建（见 project.yml），不使用 SwiftPM。
//
// Linux 上跑：
//   docker run --rm -v "$PWD:/w" -w /w swift:5.9 swift test
//
// 源码**直接引用 HaiJiaoPlayer/ 下的真实文件**（不是复制一份），
// 这样测的就是 App 真正编译的那份代码，不会出现"测试和实现分叉"。
let package = Package(
    name: "HaiJiaoCore",
    platforms: [.macOS(.v12)],
    products: [
        .library(name: "HaiJiaoCore", targets: ["HaiJiaoCore"])
    ],
    targets: [
        .target(
            name: "HaiJiaoCore",
            path: "HaiJiaoPlayer",
            sources: [
                "Core/PlaybackSpeedMachine.swift",
                "Core/PlayerTeardownPlan.swift",
                "Core/DailyPostResolver.swift",
                // 1.1.0 新增的纯逻辑（只 import Foundation，Linux 可测）
                "Core/ViewHistoryMath.swift",
                "Core/HomeCatalog.swift",
                "Core/ReaderMath.swift",
                "Core/PlayerGestureState.swift",
                // 1.3.0 新增的纯逻辑（只 import Foundation，Linux 可测）
                "Core/MediaPolicy.swift",
                "Core/HomeSnapshot.swift",
                "Core/Player130Rules.swift",
                "Core/Reader130Rules.swift",
                "Core/ImageAspectRules.swift",
                "Networking/UrlSanitizer.swift",
                "Networking/PostContentParser.swift",
                "Networking/APIClient.swift",
                "Networking/HTMLScanner.swift",
                "Models/Models.swift",
            ]
        ),
        .testTarget(
            name: "HaiJiaoCoreTests",
            dependencies: ["HaiJiaoCore"],
            path: "Tests/HaiJiaoCoreTests",
            resources: [
                // 服务端真实抓下来的数据（bug 1 回归用）
                .copy("Fixtures")
            ]
        )
    ]
)
