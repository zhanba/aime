import Foundation

/// Validate all offsets before any query is allowed to dereference mapped records.
enum BinaryRecords {
    static func validate(_ data: Data, table: Int, count: Int, minimum: Int) -> Int? {
        guard count >= 0, table >= 0, table <= data.count,
              count + 1 <= (data.count - table) / 4 else { return nil }
        let base = table + (count + 1) * 4
        return data.withUnsafeBytes { raw in
            func offset(_ i: Int) -> Int {
                Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: table + i * 4, as: UInt32.self)))
            }
            guard offset(0) == 0 else { return nil }
            var previous = 0
            for i in 0..<count {
                let end = offset(i + 1)
                guard end >= previous + minimum, end <= data.count - base else { return nil }
                previous = end
            }
            return base + previous
        }
    }
}

/// Stage and validate before replacing the live file; keep one rollback copy.
public enum BinaryResource {
    public static func install(_ data: Data, to destination: URL, validate: (URL) -> Bool) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let staged = destination.deletingLastPathComponent().appendingPathComponent(".aime-resource-\(UUID())")
        defer { try? fm.removeItem(at: staged) }
        try data.write(to: staged)
        guard validate(staged) else { throw CocoaError(.fileReadCorruptFile) }
        if fm.fileExists(atPath: destination.path) {
            let old = try Data(contentsOf: destination)
            // Validate the exact backup bytes, not a path another writer can replace.
            try old.write(to: staged)
            if validate(staged) {
                try old.write(to: destination.appendingPathExtension("previous"), options: .atomic)
            }
        }
        // Atomic replacement keeps already mapped readers on the old inode.
        try data.write(to: destination, options: .atomic)
    }
}
