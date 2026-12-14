import Foundation
import Darwin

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

    public static let shared = UserDictionary(loadImmediately: false)

    private let fileURL: URL
    private var entries: [String: Entry] = [:]
    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "aime.user-dictionary", qos: .utility)
    private var generation: UInt64 = 0
    private var loadedModDate: Date?
    private var persistenceError: String?
    public var lastPersistenceError: String? {
        lock.lock(); defer { lock.unlock() }; return persistenceError
    }

    public var revision: UInt64 {
        lock.lock(); defer { lock.unlock() }
        return generation
    }

    /// Copy-on-write tables: queries never wait for JSON I/O or index construction.
    public func snapshot() -> UserDictionary {
        lock.lock(); defer { lock.unlock() }
        let copy = UserDictionary(emptyAt: fileURL)
        copy.entries = entries
        copy.pinyinIndex = pinyinIndex
        copy.pinyinPrefixes = pinyinPrefixes
        copy.abbreviationIndex = abbreviationIndex
        copy.indexKeyCache = indexKeyCache
        copy.generation = generation
        return copy
    }

    private init(emptyAt url: URL) { fileURL = url }

    private func publish(_ copy: UserDictionary, modDate: Date? = nil) {
        lock.lock(); defer { lock.unlock() }
        entries = copy.entries
        pinyinIndex = copy.pinyinIndex
        pinyinPrefixes = copy.pinyinPrefixes
        abbreviationIndex = copy.abbreviationIndex
        indexKeyCache = copy.indexKeyCache
        generation &+= 1
        if let modDate { loadedModDate = modDate }
        persistenceError = nil
    }
    private var pinyinIndex: [String: [Lexicon.Entry]] = [:]
    private var pinyinPrefixes = Set<String>()
    private var abbreviationIndex: [String: [Lexicon.Entry]] = [:]
    private var indexKeyCache: [String: (pinyin: String?, keys: [String])] = [:]

    public init(fileURL: URL? = nil, loadImmediately: Bool = true) {
        self.fileURL = fileURL ?? FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("aime", isDirectory: true)
            .appendingPathComponent("userdict.json")
        if loadImmediately { load() } else { reloadInBackground() }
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
        indexKeyCache = indexKeyCache.filter { entries[$0.key] != nil }
        for entry in entries.values {
            let keys: [String]
            if let cached = indexKeyCache[entry.text], cached.pinyin == entry.pinyinKey { keys = cached.keys }
            else {
                keys = Self.indexKeys(for: entry)
                indexKeyCache[entry.text] = (entry.pinyinKey, keys)
            }
            for key in keys {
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

    /// A separate stable lock file survives atomic replacement of the JSON inode.
    /// Every mutation reloads under this cross-process lock before applying its delta.
    private func transact(_ change: (UserDictionary) -> Void) {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            let fd = open(fileURL.appendingPathExtension("lock").path, O_CREAT | O_RDWR, 0o600)
            guard fd >= 0 else { throw POSIXError(.EIO) }
            defer { close(fd) }
            guard flock(fd, LOCK_EX) == 0 else { throw POSIXError(.EIO) }
            defer { flock(fd, LOCK_UN) }
            let copy = try readSnapshot()
            change(copy)
            copy.rebuildIndex()
            let data = try JSONEncoder().encode(copy.entries.values.sorted { $0.text < $1.text })
            try data.write(to: fileURL, options: .atomic)
            let mod = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.modificationDate]) as? Date
            publish(copy, modDate: mod)
        } catch {
            lock.lock()
            persistenceError = error.localizedDescription
            lock.unlock()
            let message = "用户词库写入失败: \(error.localizedDescription)"
            NSLog("aime %@", message)
            ErrorLog.log(message)
        }
    }

    private func readSnapshot() throws -> UserDictionary {
        let copy = snapshot()
        copy.entries = [:]
        if FileManager.default.fileExists(atPath: fileURL.path) {
            let list = try JSONDecoder().decode([Entry].self, from: Data(contentsOf: fileURL))
            for entry in list { copy.entries[entry.text] = entry }
        }
        return copy
    }

    private func reloadOnQueue() {
        do {
            let mod = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.modificationDate]) as? Date
            let copy = try readSnapshot()
            copy.rebuildIndex()
            publish(copy, modDate: mod)
        } catch {
            // A damaged/in-flight external file must not erase the last valid snapshot.
            let message = "用户词库重载失败: \(error.localizedDescription)"
            NSLog("aime %@", message)
            ErrorLog.log(message)
        }
    }

    public func reload() { ioQueue.sync { reloadOnQueue() } }
    public func reloadInBackground() { ioQueue.async { self.reloadOnQueue() } }
    public func waitForPendingWrites() { ioQueue.sync {} }

    /// 轻量检查磁盘文件修改时间，仅变更时同步重载（daemon 推理前调用，无变化时仅一次 stat）。
    public func reloadIfChanged() {
        let mod = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.modificationDate]) as? Date
        lock.lock()
        let unchanged = (mod == loadedModDate)
        lock.unlock()
        guard !unchanged else { return }
        reload()
    }

    public struct Selection {
        public var text: String
        public var pinyinKey: String?
        public var weight: Int
        /// 单条来源可标记为明确选词（selected）或专名（term）。
        public var source: String?
        public init(_ text: String, pinyinKey: String? = nil, weight: Int = 1, source: String? = nil) {
            self.text = text
            self.pinyinKey = pinyinKey
            self.weight = weight
            self.source = source
        }
    }

    public func record(_ text: String, source: String, pinyinKey: String? = nil, weight: Int = 1) {
        record([Selection(text, pinyinKey: pinyinKey, weight: weight)], source: source)
    }

    public func record(_ selections: [Selection], source: String) {
        ioQueue.sync { transact { $0.apply(selections, source: source) } }
    }

    /// IME submits all samples from one commit as a single background transaction.
    public func recordInBackground(_ selections: [Selection], source: String) {
        ioQueue.async { self.transact { $0.apply(selections, source: source) } }
    }

    public func recordInBackground(_ prepare: @escaping () -> [Selection], source: String) {
        ioQueue.async {
            let selections = prepare()
            if !selections.isEmpty { self.transact { $0.apply(selections, source: source) } }
        }
    }

    private func apply(_ selections: [Selection], source: String) {
        for selection in selections {
            let trimmed = selection.text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            guard (1 ... 12).contains(trimmed.count),
                  trimmed.count > 1 || trimmed.first?.isChineseCharacter == true else { continue }
            let source = selection.source ?? source
            if var existing = entries[trimmed] {
                existing.count += max(1, selection.weight)
                existing.lastUsed = Date()
                if let key = selection.pinyinKey, existing.pinyinKey != key {
                    existing.pinyinKey = key
                }
                if source == "manual" || (source == "term" && existing.source != "manual")
                    || (source == "selected" && ["pinyin", "voice"].contains(existing.source)) {
                    existing.source = source
                }
                entries[trimmed] = existing
            } else {
                entries[trimmed] = Entry(
                    text: trimmed, count: max(1, selection.weight), lastUsed: Date(), source: source,
                    pinyinKey: selection.pinyinKey)
            }
        }
    }

    public func remove(_ text: String) {
        ioQueue.sync { transact { $0.entries.removeValue(forKey: text) } }
    }

    /// 撤销刚误选写入的非手动词条权重；计数归零即移除，防止误选脏词永久污染本地与 LLM 排序。
    public func unlearn(_ decrements: [(text: String, weight: Int)]) {
        guard !decrements.isEmpty else { return }
        ioQueue.sync { transact { $0.revert(decrements) } }
    }

    public func unlearnInBackground(_ decrements: [(text: String, weight: Int)]) {
        guard !decrements.isEmpty else { return }
        ioQueue.async { self.transact { $0.revert(decrements) } }
    }

    private func revert(_ decrements: [(text: String, weight: Int)]) {
        for item in decrements {
            let trimmed = item.text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            guard var existing = entries[trimmed], existing.source != "manual" else { continue }
            existing.count -= max(1, item.weight)
            if existing.count <= 0 {
                entries.removeValue(forKey: trimmed)
            } else {
                entries[trimmed] = existing
            }
        }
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

    /// 拼音转换的常用词（衰减评分排序）。
    public func topEntries(_ limit: Int = 24) -> [String] {
        Array(allEntries.prefix(limit).map(\.text))
    }

    /// 语音热词依次优先手工词、识别出的人名/机构名、专有写法，最后才是普通缩写。
    /// 使用频率只在同一类内排序。没有足够证据时可以返回空列表。
    public func hotwords(_ limit: Int = 16, lexicon: @autoclosure () -> Lexicon? = UserDictionary.baseLexicon()) -> [String] {
        guard limit > 0 else { return [] }
        lock.lock()
        let snapshot = entries
        let keys = indexKeyCache
        lock.unlock()
        let now = Date()
        let ranked = snapshot.values.compactMap { entry -> (entry: Entry, kind: HotwordKind, score: Double)? in
            guard let kind = HotwordKind(entry) else { return nil }
            return (entry, kind, Self.decayedScore(entry, now: now))
        }.sorted { lhs, rhs in
            if lhs.kind != rhs.kind { return lhs.kind.rawValue < rhs.kind.rawValue }
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.entry.text < rhs.entry.text
        }
        var result: [String] = []
        var seen = Set<String>()
        for (entry, kind, _) in ranked {
            if kind == .specialized, entry.text.allSatisfy(\.isChineseCharacter),
               !Self.isUnlistedChineseTerm(entry.text, keys: keys[entry.text]?.keys ?? [], lexicon: lexicon()) { continue }
            guard seen.insert(entry.text.lowercased()).inserted else { continue }
            result.append(entry.text)
            if result.count == limit { break }
        }
        return result
    }

    private enum HotwordKind: Int {
        case manual, namedEntity, specialized, abbreviation

        init?(_ entry: Entry) {
            let text = entry.text
            guard text.count >= 2 else { return nil }
            switch entry.source {
            case "manual": self = .manual
            case "term": self = .namedEntity
            default:
                if text.allSatisfy(\.isChineseCharacter) {
                    guard entry.count >= 3, !text.contains(where: TermExtractor.functionCharacters.contains) else { return nil }
                    self = .specialized
                } else {
                    guard text.first?.isLetter == true,
                          text.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_.+#".contains($0)) }),
                          TermExtractor.isLatinTerm(text, inCJKText: false) else { return nil }
                    self = text.allSatisfy(\.isUppercase) ? .abbreviation : .specialized
                }
            }
        }
    }

    private static func isUnlistedChineseTerm(_ text: String, keys: [String], lexicon: Lexicon?) -> Bool {
        guard let lexicon, !keys.isEmpty else { return false }
        let chars = Array(text)
        for key in keys.prefix(4) {
            let syllables = key.split(separator: " ")
            guard syllables.count == chars.count else { continue }
            func known(_ start: Int, _ end: Int) -> Bool {
                let word = String(chars[start ..< end])
                return lexicon.exactMatches(key: syllables[start ..< end].joined(separator: " "))
                    .contains { $0.word == word }
            }
            if known(0, chars.count) { return false }
            for start in 0 ..< chars.count {
                for end in stride(from: start + 2, through: chars.count, by: 1)
                where end - start < chars.count && known(start, end) {
                    return false
                }
            }
        }
        // 历史拼音键可能带错音，多音字也可能未列全。按字形复核最后剩下的少数候选。
        return TermExtractor.isSingleChineseWord(text) && !lexicon.containsWrittenWord(text)
    }

    private static let lexiconLock = NSLock()
    private static var cachedLexicon: Lexicon?
    /// 基础词库（mmap，毫秒级）：判断一个汉字词是否「常用」。缺失时汉字词不入选热词。
    public static func baseLexicon() -> Lexicon? {
        lexiconLock.lock()
        defer { lexiconLock.unlock() }
        if cachedLexicon == nil { cachedLexicon = Lexicon(url: Lexicon.defaultURL) }
        return cachedLexicon
    }

    /// 单词的衰减评分（未记录返回 0）。候选个性化加权用。
    public func score(of text: String) -> Double {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[text] else { return 0 }
        return Self.decayedScore(entry)
    }

    public func isManual(_ text: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return entries[text]?.source == "manual"
    }
}
