// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "CamSync",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "CamSync", targets: ["CamSync"]),
        .executable(name: "camsync-cli", targets: ["camsync-cli"]),
        .library(name: "CamSyncCore", targets: ["CamSyncCore"]),
    ],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0"),
    ],
    targets: [
        // 共享核心：设置模型、WAV 读写、对齐算法、响度、封装、NG 识别
        .target(
            name: "CamSyncCore",
            path: "Sources/CamSyncCore",
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("Accelerate"),
                .linkedFramework("Speech"),
                .linkedFramework("CoreAudio"),
            ]
        ),
        // 菜单栏 App：录音引擎、设置窗口、首次启动向导、电平表、快捷键、自动更新
        .executableTarget(
            name: "CamSync",
            dependencies: [
                "CamSyncCore",
                .product(name: "Sparkle", package: "Sparkle"),
            ],
            path: "Sources/CamSync",
            resources: [.process("Resources")],
            linkerSettings: [
                .linkedFramework("Cocoa"),
                .linkedFramework("Carbon"),
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"]),
            ]
        ),
        // 命令行：无界面对齐 / 自检，方便调试与脚本化
        .executableTarget(
            name: "camsync-cli",
            dependencies: ["CamSyncCore"],
            path: "Sources/camsync-cli"
        ),
        .testTarget(
            name: "CamSyncCoreTests",
            dependencies: ["CamSyncCore"],
            path: "Tests/CamSyncCoreTests"
        ),
    ]
)
