import Darwin
import Foundation

/// 音频链路诊断日志。unified logging 在部分环境查询不到（log show 无记录），
/// 因此直接落文件：~/Library/Logs/aime-audio.log，超 1MB 时轮转保留 aime-audio.prev.log。
/// 使用线程安全时间戳与 O_APPEND 原子追加。
enum DiagLog {
    private static let queue = DispatchQueue(label: "aime.diaglog", qos: .utility)
    private static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/aime-audio.log")
    private static let maxBytes = 1 << 20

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

    private static let isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    static func log(_ message: String) {
        guard !isRunningTests else { return }
        let line = "\(timestamp()) [\(ProcessInfo.processInfo.processName)] \(message)\n"
        queue.async {
            writeLine(line)
        }
    }

    private static func writeLine(_ line: String) {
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

    private static func rotateIfNeeded() {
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
}
