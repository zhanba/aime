import Foundation
import XCTest
@testable import AimePinyin

final class ArchitectureTests: XCTestCase {
    private var directory: URL!
    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("aime-architecture-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }

    func testIndependentWritersMergeAndStaleWriterCannotResurrectDeletion() {
        let url = directory.appendingPathComponent("userdict.json")
        let app = UserDictionary(fileURL: url)
        let ime = UserDictionary(fileURL: url)
        ime.record("你好", source: "pinyin")
        app.record("架构", source: "manual")
        XCTAssertEqual(Set(UserDictionary(fileURL: url).allEntries.map(\.text)), ["你好", "架构"])
        app.remove("你好")
        ime.record("世界", source: "pinyin")
        XCTAssertEqual(Set(UserDictionary(fileURL: url).allEntries.map(\.text)), ["架构", "世界"])
    }

    func testConcurrentWritersPreserveEveryIncrement() {
        let url = directory.appendingPathComponent("userdict.json")
        let writers = (0..<6).map { _ in UserDictionary(fileURL: url) }
        DispatchQueue.concurrentPerform(iterations: 6) { i in
            for _ in 0..<12 { writers[i].record("你好", source: "pinyin") }
        }
        XCTAssertEqual(UserDictionary(fileURL: url).allEntries.first?.count, 72)
    }

    func testSnapshotIsStableAcrossBackgroundLearning() {
        let dictionary = UserDictionary(fileURL: directory.appendingPathComponent("userdict.json"))
        dictionary.record("你好", source: "pinyin")
        let snapshot = dictionary.snapshot()
        dictionary.recordInBackground([.init("世界")], source: "pinyin")
        dictionary.waitForPendingWrites()
        XCTAssertEqual(snapshot.allEntries.map(\.text), ["你好"])
        XCTAssertEqual(Set(dictionary.allEntries.map(\.text)), ["你好", "世界"])
        XCTAssertGreaterThan(dictionary.revision, snapshot.revision)
    }

    func testCorruptDictionaryIsNotOverwrittenByMutation() throws {
        let url = directory.appendingPathComponent("userdict.json")
        let bad = Data("broken".utf8)
        try bad.write(to: url)
        let dictionary = UserDictionary(fileURL: url)
        dictionary.record("你好", source: "pinyin")
        XCTAssertNotNil(dictionary.lastPersistenceError)
        XCTAssertEqual(try Data(contentsOf: url), bad)
    }

    private func binary(magic: String, offsets: [UInt32], bytes: [UInt8]) -> Data {
        var data = Data(magic.utf8)
        func append(_ n: UInt32) { var value = n.littleEndian; withUnsafeBytes(of: &value) { data.append(contentsOf: $0) } }
        append(UInt32(offsets.count - 1))
        for n in offsets { append(n) }
        data.append(contentsOf: bytes)
        return data
    }

    func testInvalidOffsetsAreRejectedBeforeQuery() throws {
        for magic in ["AIMELEX1", "AIMEGRM1"] {
            for offsets: [UInt32] in [[0, 0xfffffff0], [4, 8], [0, 6, 5], [0, 2]] {
                let data = binary(magic: magic, offsets: offsets, bytes: [UInt8](repeating: 65, count: 12))
                let url = directory.appendingPathComponent("invalid.bin")
                try data.write(to: url)
                if magic == "AIMELEX1" { XCTAssertNil(Lexicon(url: url)) }
                else { XCTAssertNil(GramModel(url: url)) }
            }
        }
    }

    func testInvalidInstallPreservesPreviousResourceAndEngine() throws {
        let lexURL = directory.appendingPathComponent("lexicon.bin")
        let source = directory.appendingPathComponent("dict.yaml")
        try "...\n你好\tni hao\t50000\n".write(to: source, atomically: true, encoding: .utf8)
        _ = try Lexicon.compile(rimeDicts: [source], to: lexURL)
        let good = try Data(contentsOf: lexURL)
        let engine = PinyinEngine(lexiconURL: lexURL, gramURL: directory.appendingPathComponent("no-gram"))
        let bad = binary(magic: "AIMELEX1", offsets: [0, 10000], bytes: [65])
        XCTAssertThrowsError(try BinaryResource.install(bad, to: lexURL) { Lexicon(url: $0) != nil })
        XCTAssertEqual(try Data(contentsOf: lexURL), good)
        try bad.write(to: lexURL, options: .atomic)
        engine.reloadIfChanged()
        XCTAssertEqual(engine.analyze("nihao", fuzzyRuleIDs: []).localSentence, "你好")
    }
}

extension ArchitectureTests {
    func testRestartCanRecoverFromValidatedPreviousResource() throws {
        let url = directory.appendingPathComponent("gram.bin")
        try GramModel.compile(entries: [(key: "你好", value: 10000)], to: url)
        let previous = try Data(contentsOf: url)
        try GramModel.compile(entries: [(key: "世界", value: 20000)], to: url)
        XCTAssertEqual(try Data(contentsOf: url.appendingPathExtension("previous")), previous)
        try Data("broken".utf8).write(to: url, options: .atomic)
        let engine = PinyinEngine(lexiconURL: directory.appendingPathComponent("missing"), gramURL: url)
        XCTAssertEqual(engine.gram?.entryCount, 1)
        XCTAssertNotNil(engine.gram)
    }
}

extension ArchitectureTests {
    private func makeLexicon() throws -> URL {
        let url = directory.appendingPathComponent("lexicon.bin")
        let source = directory.appendingPathComponent("dict.yaml")
        try "...\n你好\tni hao\t50000\n".write(to: source, atomically: true, encoding: .utf8)
        _ = try Lexicon.compile(rimeDicts: [source], to: url)
        return url
    }

    func testCorruptOptionalGramDoesNotDisableLexiconOnColdStart() throws {
        let lex = try makeLexicon()
        let gram = directory.appendingPathComponent("gram.bin")
        try Data("broken".utf8).write(to: gram)
        let engine = PinyinEngine(lexiconURL: lex, gramURL: gram)
        XCTAssertNil(engine.gram)
        XCTAssertEqual(engine.analyze("nihao", fuzzyRuleIDs: []).localSentence, "你好")
        XCTAssertFalse(engine.analyze("nihao", fuzzyRuleIDs: []).wordCandidates.isEmpty)
    }

    func testLexiconCanArriveWhileOptionalGramRemainsCorrupt() throws {
        let gram = directory.appendingPathComponent("gram.bin")
        try Data("broken".utf8).write(to: gram)
        let engine = PinyinEngine(lexiconURL: directory.appendingPathComponent("lexicon.bin"), gramURL: gram)
        _ = try makeLexicon()
        engine.reloadIfChanged()
        XCTAssertEqual(engine.analyze("nihao", fuzzyRuleIDs: []).localSentence, "你好")
    }

    func testExplicitDeletionDoesNotReviveResourceBackup() throws {
        let lex = try makeLexicon()
        _ = try makeLexicon() // create backup
        let gram = directory.appendingPathComponent("gram.bin")
        try GramModel.compile(entries: [(key: "你好", value: 10000)], to: gram)
        try GramModel.compile(entries: [(key: "世界", value: 20000)], to: gram)
        let engine = PinyinEngine(lexiconURL: lex, gramURL: gram)
        try FileManager.default.removeItem(at: gram)
        engine.reloadIfChanged()
        XCTAssertNil(engine.gram)
        XCTAssertEqual(engine.analyze("nihao", fuzzyRuleIDs: []).localSentence, "你好")
        try FileManager.default.removeItem(at: lex)
        engine.reloadIfChanged()
        XCTAssertNil(engine.lexicon)
        XCTAssertNil(engine.analyze("nihao", fuzzyRuleIDs: []).localSentence)
    }

    func testRepairPreservesValidatedBackupAndCanRecoverAgain() throws {
        let url = directory.appendingPathComponent("gram.bin")
        try GramModel.compile(entries: [(key: "你好", value: 10000)], to: url)
        let good = try Data(contentsOf: url)
        try GramModel.compile(entries: [(key: "世界", value: 20000)], to: url)
        try Data("broken".utf8).write(to: url, options: .atomic)
        try GramModel.compile(entries: [(key: "修复", value: 30000)], to: url)
        XCTAssertNotNil(GramModel(url: url))
        XCTAssertEqual(try Data(contentsOf: url.appendingPathExtension("previous")), good)
        try Data("broken again".utf8).write(to: url, options: .atomic)
        let engine = PinyinEngine(lexiconURL: directory.appendingPathComponent("missing"), gramURL: url)
        XCTAssertNotNil(engine.gram)
    }

    func testFileLogConcurrentWritesAndRotationPreservePreviousLog() throws {
        let logURL = directory.appendingPathComponent("concurrent.log")
        let prevURL = directory.appendingPathComponent("concurrent.prev.log")
        let writers = (0..<4).map { i in FileLog(url: logURL, maxBytes: 1024, queueLabel: "test.log.\(i)") }
        DispatchQueue.concurrentPerform(iterations: 4) { worker in
            for idx in 0..<40 {
                writers[worker].log("worker=\(worker) seq=\(idx) payload=0123456789abcdef")
            }
        }
        for w in writers { w.flush() }

        XCTAssertTrue(FileManager.default.fileExists(atPath: logURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: prevURL.path), "Rotation must keep .prev.log")

        let currentText = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
        let prevText = (try? String(contentsOf: prevURL, encoding: .utf8)) ?? ""
        let allLines = (prevText + currentText).split(separator: "\n")
        XCTAssertFalse(allLines.isEmpty)
        let regex = try NSRegularExpression(
            pattern: #"^\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3} \[[^\]]+\] worker=\d+ seq=\d+ payload=0123456789abcdef$"#
        )
        for line in allLines {
            let text = String(line)
            let range = NSRange(location: 0, length: text.utf16.count)
            XCTAssertNotNil(regex.firstMatch(in: text, range: range), "Interleaved/corrupted log line: \(text)")
        }
    }
}
