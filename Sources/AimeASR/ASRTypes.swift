import AVFoundation
import Foundation
@_exported import AimeXPC

/// 识别引擎。负责模型生命周期（下载/加载/卸载）与会话创建。
public protocol ASRBackend: AnyObject {
    var id: ASRBackendID { get }
    /// 模型准备进度文案（下载百分比等），nil 表示无进行中的准备。
    var onProgress: ((String?) -> Void)? { get set }
    /// 确保模型可用（可能触发下载）。幂等。
    func prepareModel(config: ASRSessionConfig) async throws
    func makeSession() -> ASRSession
}

/// 一次录音对应一个会话。会话自持音频采集（start 内启动麦克风，finish/cancel 停止），
/// 因此使用方进程需要麦克风权限。
public protocol ASRSession: AnyObject {
    /// 增量转写回调（已定稿 + 未定稿的合并文本），在 MainActor 上回调。
    var onUpdate: (@MainActor (String) -> Void)? { get set }
    /// 录音电平（0...1），在 MainActor 上回调。
    var onLevel: (@MainActor (Float) -> Void)? { get set }
    /// 采集真正就绪（首帧音频到达）时回调一次，参数为输入设备是否蓝牙。
    /// 参见 AudioRecorder.onCaptureReady。
    var onCaptureReady: (@MainActor (Bool) -> Void)? { get set }
    func start(config: ASRSessionConfig) async throws
    /// 会话启动后异步补充上下文与热词（不阻塞麦克风启动）。
    func updateContext(contextHint: String?, hotwords: [String]?)
    /// 结束输入并等待定稿。
    func finish() async throws -> ASRResult
    /// May run concurrently with start/finish. Stop capture before awaiting cleanup;
    /// cancellation is terminal, so late startup must never reacquire the microphone.
    func cancel() async
}

public extension ASRSession {
    func updateContext(contextHint: String?, hotwords: [String]?) {}
}

/// 后端注册表：按需创建并缓存（模型常驻在 backend 内），线程安全。
public final class ASRBackendRegistry {
    public static let shared = ASRBackendRegistry()
    private var cache: [ASRBackendID: ASRBackend] = [:]
    private let lock = NSLock()

    public init() {}

    public func backend(for id: ASRBackendID) -> ASRBackend {
        lock.lock()
        defer { lock.unlock() }
        if let existing = cache[id] { return existing }
        let backend: ASRBackend
        switch id {
        case .speechAnalyzer:
            backend = SpeechAnalyzerBackend()
        case .qwen3ASR:
            backend = Qwen3ASRBackend()
        }
        cache[id] = backend
        return backend
    }
}

/// aime 的模型目录布局：`<Application Support>/aime/models/<org>/<name>`。
/// 必须符合 HF Hub 布局——speech-swift 的下载器靠路径后缀反推 downloadBase。
public enum ModelStore {
    public static var baseDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("aime", isDirectory: true)
            .appendingPathComponent("models", isDirectory: true)
    }

    public static func modelDir(for modelID: String) -> URL {
        let dir = baseDir.appendingPathComponent(modelID, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 目录中已有权重（.safetensors/.mlmodelc）→ 可走离线模式，避免弱网下卡 HF 校验。
    public static func hasWeights(for modelID: String) -> Bool {
        let dir = modelDir(for: modelID)
        let contents = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return contents.contains { ["safetensors", "mlmodelc", "mlpackage"].contains($0.pathExtension) }
    }

    public static func diskUsage(for modelID: String) -> Int64 {
        let dir = modelDir(for: modelID)
        guard let enumerator = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey]) else {
            return 0
        }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }

    public static func delete(modelID: String) {
        try? FileManager.default.removeItem(at: modelDir(for: modelID))
    }
}
