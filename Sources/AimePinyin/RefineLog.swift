import Foundation

/// 追加式诊断日志：~/Library/Logs/<name>.log，超 1MB 时从头重写。
/// AimePinyin 不依赖 AimeASR（避免拖 MLX），故不复用 DiagLog，实现同款。
struct FileLog {
    let queue: DispatchQueue
    let url: URL
    let maxBytes = 1 << 20

    init(name: String) {
        queue = DispatchQueue(label: "aime.filelog.\(name)", qos: .utility)
        url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/\(name).log")
    }

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss.SSS"
        return f
    }()

    func log(_ message: String) {
        let line = "\(Self.formatter.string(from: Date())) [\(ProcessInfo.processInfo.processName)] \(message)\n"
        queue.async {
            let fm = FileManager.default
            if let size = (try? fm.attributesOfItem(atPath: url.path)[.size]) as? Int, size > maxBytes {
                try? fm.removeItem(at: url)
            }
            if !fm.fileExists(atPath: url.path) {
                try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                fm.createFile(atPath: url.path, contents: nil)
            }
            guard let handle = try? FileHandle(forWritingTo: url) else { return }
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
        }
    }
}

/// 精修链路耗时日志：~/Library/Logs/aime-refine.log。
public enum RefineLog {
    private static let file = FileLog(name: "aime-refine")

    public static func log(_ message: String) { file.log(message) }
}

/// 拼音链路日志：~/Library/Logs/aime-pinyin.log。上下文读取是跨应用的黑盒
/// （终端/Electron 各返回各的），出错时必须能回看当次解码实际吃到了什么前文，
/// 故与精修分文件常开——每次组合最多一条，1MB 轮转。
public enum PinyinLog {
    private static let file = FileLog(name: "aime-pinyin")

    public static func log(_ message: String) { file.log(message) }
}
