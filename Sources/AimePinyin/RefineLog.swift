import Darwin
import Foundation

/// 追加式诊断日志：~/Library/Logs/<name>.log。
/// - 时间戳采用线程安全的 `localtime_r`，避免共享 `DateFormatter` 跨线程竞态；
/// - 写入使用 `O_APPEND` 原子追加，多进程（aime / aime-ime）并发写同一文件不撕裂；
/// - 超过 `maxBytes` 时加文件锁轮转为 `<name>.prev.log`，保留上一份完整历史，不再直接清空。
struct FileLog {
    let queue: DispatchQueue
    let url: URL
    let maxBytes: Int

    init(name: String, maxBytes: Int = 1 << 20) {
        self.init(
            url: FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Logs/\(name).log"),
            maxBytes: maxBytes,
            queueLabel: "aime.filelog.\(name)"
        )
    }

    init(url: URL, maxBytes: Int = 1 << 20, queueLabel: String? = nil) {
        self.queue = DispatchQueue(label: queueLabel ?? "aime.filelog.\(url.lastPathComponent)", qos: .utility)
        self.url = url
        self.maxBytes = maxBytes
    }

    private static func timestamp() -> String {
        var tv = timeval()
        gettimeofday(&tv, nil)
        var sec = tv.tv_sec
        var tmVal = tm()
        localtime_r(&sec, &tmVal)
        let ms = Int(tv.tv_usec / 1000)
        return String(
            format: "%02d-%02d %02d:%02d:%02d.%03d",
            tmVal.tm_mon + 1, tmVal.tm_mday,
            tmVal.tm_hour, tmVal.tm_min, tmVal.tm_sec, ms
        )
    }

    func log(_ message: String) {
        let line = "\(Self.timestamp()) [\(ProcessInfo.processInfo.processName)] \(message)\n"
        queue.async {
            self.writeLine(line)
        }
    }

    func flush() {
        queue.sync {}
    }

    private func writeLine(_ line: String) {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        if let size = (try? fm.attributesOfItem(atPath: url.path)[.size]) as? Int, size > maxBytes {
            rotateIfNeeded()
        }
        let fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        let bytes = Array(line.utf8)
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n <= 0 { break }
                written += n
            }
        }
    }

    private func rotateIfNeeded() {
        let lockURL = url.appendingPathExtension("lock")
        let lockFD = open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        guard lockFD >= 0 else { return }
        defer { close(lockFD) }
        guard flock(lockFD, LOCK_EX) == 0 else { return }
        defer { flock(lockFD, LOCK_UN) }
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int,
              size > maxBytes else { return }
        let prevURL = url.deletingPathExtension().appendingPathExtension("prev.log")
        _ = rename(url.path, prevURL.path)
    }
    private static let isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    /// 进程默认日志文件在 XCTest 下静默，避免单元测试预期报错污染用户 ~/Library/Logs/。
    static func processLog(name: String, _ message: String, using file: FileLog) {
        guard !isRunningTests else { return }
        file.log(message)
    }
}

/// 精修链路耗时日志：~/Library/Logs/aime-refine.log。
public enum RefineLog {
    private static let file = FileLog(name: "aime-refine")

    public static func log(_ message: String) { FileLog.processLog(name: "aime-refine", message, using: file) }
}

/// 拼音链路日志：~/Library/Logs/aime-pinyin.log。默认脱敏记录结构化指标，
/// 仅显式开启 `SharedConfig.debugLogContent` 时落明文。
public enum PinyinLog {
    private static let file = FileLog(name: "aime-pinyin")

    public static func log(_ message: String) { FileLog.processLog(name: "aime-pinyin", message, using: file) }
}

/// 跨进程关键错误日志：~/Library/Logs/aime-error.log（仅记录异常与失败）。
public enum ErrorLog {
    private static let file = FileLog(name: "aime-error")

    public static func log(_ message: String) { FileLog.processLog(name: "aime-error", message, using: file) }
}
