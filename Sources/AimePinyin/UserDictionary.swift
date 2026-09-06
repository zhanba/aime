import Foundation

/// 用户词库 v1：确认过的转换里挖出的高频词 + 专有名词，JSON 落盘。
/// app（词库管理/ASR 热词）与 IME 进程（prompt 注入）共读写。
public final class UserDictionary {
    public struct Entry: Codable, Identifiable, Sendable {
        public var id: String { text }
        public var text: String
        public var count: Int
        public var lastUsed: Date
        /// 来源："pinyin" / "voice" / "manual"
        public var source: String
        public var pinyinKey: String?
    }

    public static let shared = UserDictionary()

    private let fileURL: URL
    private var entries: [String: Entry] = [:]
    private let lock = NSLock()
    private var pinyinIndex: [String: [Lexicon.Entry]] = [:]
    private var pinyinPrefixes = Set<String>()
    private var abbreviationIndex: [String: [Lexicon.Entry]] = [:]

    public init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("aime", isDirectory: true)
            .appendingPathComponent("userdict.json")
        load()
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let list = try? JSONDecoder().decode([Entry].self, from: data)
        else { return }
        for entry in list {
            entries[entry.text] = entry
        }
        rebuildIndex()
    }

    private func rebuildIndex() {
        pinyinIndex = [:]
        pinyinPrefixes = []
        abbreviationIndex = [:]
        for entry in entries.values {
            for key in Self.indexKeys(for: entry) {
                let syllables = key.split(separator: " ")
                guard syllables.count == entry.text.count, syllables.allSatisfy({ PinyinTable.isValid(String($0)) }) else { continue }
                let lexical = Lexicon.Entry(key: key, word: entry.text, weight: 50000)
                pinyinIndex[key, default: []].append(lexical)
                for length in 1...syllables.count {
                    pinyinPrefixes.insert(syllables.prefix(length).joined(separator: " "))
                }
                if syllables.count > 1 {
                    let abbr = syllables.map { String($0.prefix(1)) }.joined()
                    abbreviationIndex[abbr, default: []].append(lexical)
                }
            }
        }
    }

    /// 自动注音保留已知多音读音；用户明确确认的按键只索引该读音。
    private static func indexKeys(for entry: Entry) -> [String] {
        guard !entry.text.isEmpty, entry.text.allSatisfy(\.isChineseCharacter) else { return [] }
        if let key = entry.pinyinKey { return [key] }
        guard let primary = derivedKey(for: entry.text) else { return [] }
        var paths = [""]
        for (char, base) in zip(entry.text, primary.split(separator: " ").map(String.init)) {
            let readings = [base] + PinyinVerifier.readings(of: char).dropFirst().filter { $0 != base }
            paths = Array(paths.flatMap { path in
                readings.map { path.isEmpty ? $0 : path + " " + $0 }
            }.prefix(64))
        }
        return paths
    }

    /// 去声调前先保留 ü→v；不能把 nv/lv 丢成 nu/lu。
    private static func derivedKey(for text: String) -> String? {
        guard !text.isEmpty, text.allSatisfy(\.isChineseCharacter) else { return nil }
        let value = NSMutableString(string: text)
        guard CFStringTransform(value, nil, kCFStringTransformMandarinLatin, false) else { return nil }
        for vowel in ["ü", "ǖ", "ǘ", "ǚ", "ǜ"] {
            value.replaceOccurrences(of: vowel, with: "v", range: NSRange(location: 0, length: value.length))
        }
        CFStringTransform(value, nil, kCFStringTransformStripDiacritics, false)
        let syllables = (value as String).lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard syllables.count == text.count, syllables.allSatisfy(PinyinTable.isValid) else { return nil }
        return syllables.joined(separator: " ")
    }

    public func hasPinyinPrefix(_ key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return pinyinPrefixes.contains(key)
    }

    public func pinyinMatches(_ key: String) -> [Lexicon.Entry] {
        lock.lock()
        defer { lock.unlock() }
        return (pinyinIndex[key] ?? []).sorted { $0.word < $1.word }
    }

    public func abbreviationMatches(_ key: String) -> [Lexicon.Entry] {
        lock.lock()
        defer { lock.unlock() }
        var seen = Set<String>()
        return (abbreviationIndex[key] ?? []).sorted { $0.word < $1.word }.filter { seen.insert($0.word).inserted }
    }

    private func persist() {
        let list = entries.values.sorted { $0.lastUsed > $1.lastUsed }
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        if let data = try? JSONEncoder().encode(list) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    /// 从磁盘重载（另一进程可能刚写过）。
    public func reload() {
        lock.lock()
        defer { lock.unlock() }
        entries = [:]
        pinyinIndex = [:]
        pinyinPrefixes = []
        abbreviationIndex = [:]
        load()
    }

    public struct Selection {
        public var text: String
        public var pinyinKey: String?
        public var weight: Int
        public init(_ text: String, pinyinKey: String? = nil, weight: Int = 1) {
            self.text = text
            self.pinyinKey = pinyinKey
            self.weight = weight
        }
    }

    public func record(_ text: String, source: String, pinyinKey: String? = nil, weight: Int = 1) {
        record([Selection(text, pinyinKey: pinyinKey, weight: weight)], source: source)
    }

    /// 同次上屏只落盘一次；重复选已有词仅更新频次，不重建拼音索引。
    public func record(_ selections: [Selection], source: String) {
        lock.lock()
        defer { lock.unlock() }
        var changed = false
        var indexChanged = false
        for selection in selections {
            let trimmed = selection.text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            guard (1 ... 12).contains(trimmed.count),
                  trimmed.count > 1 || trimmed.first?.isChineseCharacter == true else { continue }
            changed = true
            if var existing = entries[trimmed] {
                existing.count += max(1, selection.weight)
                existing.lastUsed = Date()
                if let key = selection.pinyinKey, existing.pinyinKey != key {
                    existing.pinyinKey = key
                    indexChanged = true
                }
                entries[trimmed] = existing
            } else {
                entries[trimmed] = Entry(
                    text: trimmed, count: max(1, selection.weight), lastUsed: Date(), source: source,
                    pinyinKey: selection.pinyinKey)
                indexChanged = true
            }
        }
        if indexChanged { rebuildIndex() }
        if changed { persist() }
    }

    public func remove(_ text: String) {
        lock.lock()
        defer { lock.unlock() }
        entries.removeValue(forKey: text)
        rebuildIndex()
        persist()
    }

    /// 衰减评分：score = count · exp(−天数/30)，旧习惯自然淡出（借鉴 RIME tick 衰减的简化版）
    static func decayedScore(_ entry: Entry, now: Date = Date()) -> Double {
        let days = max(0, now.timeIntervalSince(entry.lastUsed) / 86400)
        return Double(entry.count) * exp(-days / 30)
    }

    public var allEntries: [Entry] {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        return entries.values.sorted { Self.decayedScore($0, now: now) > Self.decayedScore($1, now: now) }
    }

    /// 注入 prompt / ASR 热词的 top-N（衰减评分排序）。
    public func topEntries(_ limit: Int = 24) -> [String] {
        Array(allEntries.prefix(limit).map(\.text))
    }

    /// 单词的衰减评分（未记录返回 0）。候选个性化加权用。
    public func score(of text: String) -> Double {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[text] else { return 0 }
        return Self.decayedScore(entry)
    }
}
