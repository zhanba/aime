import Foundation

/// 可用的识别引擎。
public enum ASRBackendID: String, CaseIterable, Identifiable, Codable, Sendable {
    case speechAnalyzer
    case qwen3ASR

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .speechAnalyzer: return "系统（SpeechAnalyzer，零下载）"
        case .qwen3ASR: return "Qwen3-ASR（MLX 本地，中英混说更强）"
        }
    }
}

public struct ASRSegment: Codable, Sendable {
    public var text: String
    /// 0...1，nil 表示该后端不提供置信度
    public var confidence: Double?

    public init(text: String, confidence: Double?) {
        self.text = text
        self.confidence = confidence
    }
}

public struct ASRResult: Codable, Sendable {
    public var text: String
    public var segments: [ASRSegment]?
    /// Explicit rejection (silence/invalid recognition) must not revive a preview.
    /// Missing in older replies; nil preserves the existing empty-result fallback.
    public var discardPreview: Bool?

    public init(text: String, segments: [ASRSegment]?, discardPreview: Bool? = nil) {
        self.text = text
        self.segments = segments
        self.discardPreview = discardPreview
    }
}

/// 一次会话的完整配置。app 内直接构造；daemon 场景经 XPC 以 JSON 传递。
public struct ASRSessionConfig: Codable, Sendable {
    public var backend: ASRBackendID
    public var localeID: String
    public var qwen3ModelID: String
    /// 识别偏置上下文（光标前文本/用户词库）。支持的后端（Qwen3-ASR）注入模型
    /// system 槽位，不支持的后端忽略。
    public var contextHint: String?
    /// 识别热词（光标前文本里的术语 + 用户词库自动挑出的专有词）。SpeechAnalyzer
    /// 作为 contextualStrings 注入；Optional 以兼容旧版 JSON。
    public var hotwords: [String]?
    /// 蓝牙耳机收音策略。Optional 以兼容旧版 JSON（缺键解码为 nil），
    /// 读取方按 .quickRelease 处理。
    public var bluetoothMicStrategy: BluetoothMicStrategy?

    public init(
        backend: ASRBackendID,
        localeID: String,
        qwen3ModelID: String,
        contextHint: String? = nil,
        hotwords: [String]? = nil,
        bluetoothMicStrategy: BluetoothMicStrategy? = nil
    ) {
        self.backend = backend
        self.localeID = localeID
        self.qwen3ModelID = qwen3ModelID
        self.contextHint = contextHint
        self.hotwords = hotwords
        self.bluetoothMicStrategy = bluetoothMicStrategy
    }
}

/// 会话启动后异步补充的上下文与热词，避免读屏/词库提取阻塞麦克风启动。
public struct ASRSessionContext: Codable, Sendable {
    public var contextHint: String?
    public var hotwords: [String]?

    public init(contextHint: String? = nil, hotwords: [String]? = nil) {
        self.contextHint = contextHint
        self.hotwords = hotwords
    }
}

/// 默认输入是蓝牙耳机时的收音策略。蓝牙麦克风激活（A2DP→HFP）有提示音和
/// 约 1 秒延迟，激活期间耳机处于通话模式（底噪明显），两种策略取舍。
public enum BluetoothMicStrategy: String, CaseIterable, Identifiable, Codable, Sendable {
    /// 用耳机麦克风，录完立即归还（默认）：底噪只在录音期间存在
    case quickRelease
    /// 蓝牙时改用 Mac 内置麦克风：无延迟无提示音，不占用耳机
    case builtinMic

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .quickRelease: return "耳机麦克风"
        case .builtinMic: return "Mac 内置麦克风"
        }
    }

    /// 容错解码：历史/未知取值（如已下线的 alwaysOn）回落到默认策略，
    /// 避免新旧进程混跑时整个配置解码失败。
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = BluetoothMicStrategy(rawValue: raw) ?? .quickRelease
    }
}

public enum AimeError: LocalizedError {
    case microphoneUnavailable
    case localeUnsupported(String)
    case transcriberNotReady
    case llmHTTPError(Int, String)
    case llmEmptyResponse
    case daemonUnavailable(String)

    public var errorDescription: String? {
        switch self {
        case .microphoneUnavailable:
            return "麦克风不可用，请检查系统设置中的麦克风权限"
        case .localeUnsupported(let id):
            return "系统语音转写暂不支持语言 \(id)"
        case .transcriberNotReady:
            return "语音模型尚未就绪"
        case .llmHTTPError(let code, let body):
            return "LLM 请求失败（HTTP \(code)）：\(body.prefix(120))"
        case .llmEmptyResponse:
            return "LLM 返回了空结果"
        case .daemonUnavailable(let reason):
            return "后台服务不可用：\(reason)"
        }
    }
}
