// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "aime",
    platforms: [
        .macOS("26.0")
    ],
    dependencies: [
        // 锁精确版本：0.0.x API 不稳定，升级需过一遍 Qwen3ASRBackend.swift
        .package(url: "https://github.com/ivan-digital/qwen3-asr-swift", exact: "0.0.21"),
        // 自动更新（直接分发）：feed 挂 GitHub Releases，EdDSA 签名
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0")
    ],
    targets: [
        // 轻量 XPC 层：协议 + 客户端 + 数据类型。IME 进程只依赖它（不拖 MLX）。
        .target(
            name: "AimeXPC",
            path: "Sources/AimeXPC",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // 极轻 ObjC 异常捕获桥：包裹 AVAudioEngine / installTap 等可能抛 NSException 的系统调用。
        .target(
            name: "AimeObjCSupport",
            path: "Sources/AimeObjCSupport",
            publicHeadersPath: "include"
        ),
        // 共享核心：ASR 后端协议与实现、音频采集。app / daemon / bench 共用。
        .target(
            name: "AimeASR",
            dependencies: [
                "AimeObjCSupport",
                "AimeXPC",
                .product(name: "AudioCommon", package: "qwen3-asr-swift"),
                .product(name: "Qwen3ASR", package: "qwen3-asr-swift"),
                .product(name: "SpeechVAD", package: "qwen3-asr-swift")
            ],
            path: "Sources/AimeASR",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // 共享 UI：语音会话浮层（底部居中 pill）。app 与 IME 两个进程共用，保证语音反馈一致。
        .target(
            name: "AimeUI",
            path: "Sources/AimeUI",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .executableTarget(
            name: "aime",
            dependencies: [
                "AimeASR", "AimeLocalLLM", "AimePinyin", "AimeUI",
                .product(name: "Sparkle", package: "Sparkle")
            ],
            path: "Sources/aime",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                // 打包后 Sparkle.framework 在 Contents/Frameworks（开发运行走 SwiftPM artifact 的绝对 rpath）
                .unsafeFlags([
                    "-Xlinker", "-rpath",
                    "-Xlinker", "@executable_path/../Frameworks",
                ])
            ]
        ),
        // 拼音引擎：音节表 / 切分 lattice / 模糊音 / 键盘错误模型 / LLM 整句转换 / 用户词库。
        // 无重依赖（不含 MLX），IME 进程保持轻量。
        .target(
            name: "AimePinyin",
            path: "Sources/AimePinyin",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "AimePinyinTests",
            dependencies: ["AimePinyin"],
            path: "Tests/AimePinyinTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "AimeServiceTests", dependencies: ["AimeASR", "AimeObjCSupport", "AimeXPC"],
            path: "Tests/AimeServiceTests", swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "AimeIME",
            dependencies: ["AimePinyin", "AimeXPC", "AimeUI"],
            path: "Sources/AimeIME",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "AimeIMETests",
            dependencies: ["AimeIME", "AimePinyin"],
            path: "Tests/AimeIMETests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // IMKit 输入法（thin：按键状态机 + 组合区 + 候选窗，转换走 AimePinyin）
        .executableTarget(
            name: "aime-ime",
            dependencies: ["AimeIME"],
            path: "Sources/aime-ime",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // 语法模型离线工具：LMDG .gram（octagram/darts-clone 格式）→ 剪枝 → 自有 gram.bin。
        // 仅开发/发布流程使用，不进 app 包。
        .executableTarget(
            name: "aime-gram",
            dependencies: ["AimePinyin"],
            path: "Sources/aime-gram",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // 拼音评测 CLI：swift run aime-pinyin <input> / --suite testdata/pinyin_testset.tsv
        .executableTarget(
            name: "aime-pinyin",
            dependencies: ["AimePinyin"],
            path: "Sources/aime-pinyin",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // 推理服务：模型常驻 + 麦克风采集，LaunchAgent（SMAppService）+ XPC MachService。
        // __info_plist 段内嵌麦克风用途说明（无 bundle 的 launchd 可执行体需要）。
        .executableTarget(
            name: "aime-daemon",
            dependencies: ["AimeASR", "AimeLocalLLM", "AimePinyin"],
            path: "Sources/aime-daemon",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .unsafeFlags([
                    "-Xlinker", "-sectcreate",
                    "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist",
                    "-Xlinker", "Resources/daemon-Info.plist",
                ])
            ]
        ),
        // 本地拼音 LLM（形态 A）：Qwen3-0.6B 拼音约束 beam 解码。vendored 解码器
        // （修上游 MLXNN.RoPE batch bug）+ 可复用封装，daemon 与评测 CLI 共用。
        .target(
            name: "AimeLocalLLM",
            dependencies: [
                "AimePinyin",
                .product(name: "Qwen3ASR", package: "qwen3-asr-swift")
            ],
            path: "Sources/AimeLocalLLM",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // 本地拼音 LLM 评测 CLI：swift run aime-llm --suite testdata/pinyin_testset_large.tsv
        .executableTarget(
            name: "aime-llm",
            dependencies: [
                "AimePinyin", "AimeLocalLLM",
                .product(name: "Qwen3ASR", package: "qwen3-asr-swift")
            ],
            path: "Sources/aime-llm",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        // ASR 评测 CLI：swift run aime-bench <wav...>；--suite 跑测试集出 CER 报告
        .executableTarget(
            name: "aime-bench",
            dependencies: [
                "AimeASR",
                .product(name: "AudioCommon", package: "qwen3-asr-swift"),
                .product(name: "SpeechVAD", package: "qwen3-asr-swift")
            ],
            path: "Sources/aime-bench",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
