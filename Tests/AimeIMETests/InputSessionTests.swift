import AppKit
import SwiftUI
import XCTest
import AimePinyin
@testable import AimeIME

/// 与 IMK 一样把 marked text 放在文档内；可模拟宿主不支持读文和外部替换。
private final class MemoryClient: InputClient {
    var text = ""
    var selection = NSRange(location: 0, length: 0)
    var marked: NSRange?
    var canRead = true

    private func string(_ value: Any) -> String {
        (value as? NSAttributedString)?.string ?? (value as? String ?? "")
    }
    private func replace(_ range: NSRange, with value: String) {
        let buffer = NSMutableString(string: text)
        buffer.replaceCharacters(in: range, with: value)
        text = buffer as String
    }
    func insertText(_ value: Any, replacementRange: NSRange) {
        let value = string(value)
        let range = replacementRange.location == NSNotFound ? (marked ?? selection) : replacementRange
        replace(range, with: value)
        selection = NSRange(location: range.location + value.utf16.count, length: 0)
        marked = nil
    }
    func setMarkedText(_ value: Any, selectionRange: NSRange, replacementRange: NSRange) {
        let value = string(value)
        if value.isEmpty, marked == nil { return }
        let range = replacementRange.location == NSNotFound ? (marked ?? selection) : replacementRange
        replace(range, with: value)
        marked = value.isEmpty ? nil : NSRange(location: range.location, length: value.utf16.count)
        selection = NSRange(location: range.location + selectionRange.location, length: selectionRange.length)
    }
    func selectedRange() -> NSRange { selection }
    func attributedSubstring(from range: NSRange) -> NSAttributedString? {
        guard canRead, range.location != NSNotFound, NSMaxRange(range) <= text.utf16.count else { return nil }
        return NSAttributedString(string: (text as NSString).substring(with: range))
    }
    func bundleIdentifier() -> String? { "test.aime.memory" }
    func caretRect() -> NSRect { .zero }
}

@MainActor
final class InputSessionTests: XCTestCase {
    private var directory: URL!
    private var client: MemoryClient!
    private var dictionary: UserDictionary!
    private var session: InputSession!
    private var options = InputPreferences()

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("aime-ime-test-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = directory.appendingPathComponent("fixture.yaml")
        var rows = """
        ...
        你\tni\t80000
        好\thao\t60000
        你好\tni hao\t50000
        吗\tma\t30000
        世界\tshi jie\t50000
        反感\tfan gan\t9000
        方案\tfang an\t50000
        接口\tjie kou\t50000
        借口\tjie kou\t10000
        接\tjie\t30000
        口\tkou\t30000
        下午\txia wu\t50000
        点\tdian\t30000
        你会\tni hui\t90000
        怒\tnu\t30000
        哈\tha\t10000
        \n
        """
        for (index, char) in "是时事使式史诗市师屎石十视试室饰实食氏势湿士世始适示识施失狮尸驶誓拾蚀逝侍释矢仕嗜轼弑舐谥".enumerated() {
            rows += "\(char)\tshi\t\(90000 - index * 1000)\n"
        }
        try rows.write(to: source, atomically: true, encoding: .utf8)
        let lexicon = directory.appendingPathComponent("lexicon.bin")
        _ = try Lexicon.compile(rimeDicts: [source], to: lexicon)
        let engine = PinyinEngine(lexiconURL: lexicon, gramURL: directory.appendingPathComponent("no-gram"))
        client = MemoryClient()
        dictionary = UserDictionary(fileURL: directory.appendingPathComponent("userdict.json"))
        options = InputPreferences()
        options.pinyinAIEnabled = false
        options.fuzzyRuleIDs = []
        session = InputSession(client: { [unowned self] in self.client }, engine: engine, dictionary: dictionary,
                               preferences: { [unowned self] in self.options }, presentsUI: false,
                               automaticallyConverts: false, secureInputEnabled: { false }, log: { _ in })
    }

    override func tearDownWithError() throws {
        session = nil
        try FileManager.default.removeItem(at: directory)
    }

    @discardableResult
    private func key(_ text: String = "", code: UInt16 = 0, flags: NSEvent.ModifierFlags = []) -> Bool {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                    windowNumber: 0, context: nil, characters: text,
                                    charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!
        let handled = session.handle(event, client: client)
        if !handled, !flags.contains(.command), !flags.contains(.control) {
            if code == 51, client.selection.location > 0 {
                client.insertText("", replacementRange: NSRange(location: client.selection.location - 1, length: 1))
            } else if !text.isEmpty {
                client.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
            }
        }
        return handled
    }
    private func type(_ text: String) { for char in text { key(String(char)) } }
    private func choose(_ text: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let index = try XCTUnwrap(session.candidates.firstIndex { $0.text == text }, file: file, line: line)
        while session.page != index / 6 { key(code: 125) }
        key(String(index % 6 + 1))
    }

    func testRareCharacterCanBePagedToAndCommitted() throws {
        type("shi")
        XCTAssertGreaterThan(session.candidates.count, 40)
        try choose("嗜")
        XCTAssertEqual(client.text, "嗜")
        XCTAssertGreaterThan(dictionary.score(of: "嗜"), 0)
    }

    func testMixedPartialConfirmationPreservesLiteralPrefixAndTail() throws {
        type("nihaoAPIjiekou")
        try choose("你好")
        XCTAssertEqual(session.rawBuffer, "APIjiekou")
        try choose("API接")
        XCTAssertEqual(session.rawBuffer, "kou")
        key(" ", code: 49)
        XCTAssertEqual(client.text, "你好API接口")
    }

    func testDeletingTailCannotResurrectOldCandidateWithPunctuation() throws {
        type("nihaoma")
        try choose("你好")
        key(code: 51)
        key(code: 51)
        XCTAssertEqual(session.rawBuffer, "")
        XCTAssertEqual(session.currentPreview, "")
        XCTAssertEqual(client.text, "你好")
        key(",")
        XCTAssertEqual(client.text, "你好，")
    }

    func testAbbreviationPunctuationCommitsVisibleChoice() {
        type("nh")
        XCTAssertEqual(session.candidates.first?.text, "你会")
        key(",")
        XCTAssertEqual(client.text, "你会，")
    }

    func testPunctuationHonorsHighlightedWordAndKeepsRemainder() throws {
        type("nihaoma")
        let index = try XCTUnwrap(session.candidates.firstIndex { $0.text == "你好" })
        for _ in 0..<index { key(code: 124) }
        key(",")
        XCTAssertEqual(client.text, "你好吗，")
        type("fangan")
        let target = try XCTUnwrap(session.candidates.firstIndex { $0.text == "反感" })
        for _ in 0..<target { key(code: 124) }
        key(".")
        XCTAssertEqual(client.text, "你好吗，反感。")
        XCTAssertGreaterThan(dictionary.score(of: "反感"), 0)
        XCTAssertEqual(dictionary.score(of: "反感。"), 0)
    }

    func testRecallChecksActualTextAndDoesNotDeleteReplacement() {
        type("nihao")
        key(" ", code: 49)
        client.insertText("AB", replacementRange: NSRange(location: 0, length: 2))
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .shift, timestamp: 0,
                                    windowNumber: 0, context: nil, characters: " ", charactersIgnoringModifiers: " ",
                                    isARepeat: false, keyCode: 49)!
        XCTAssertFalse(session.handle(event, client: client))
        XCTAssertEqual(client.text, "AB")
    }

    func testRecallRefusesUnreadableHostButWorksWhenTextMatches() {
        type("nihao")
        key(" ", code: 49)
        key(" ", code: 49, flags: .shift)
        XCTAssertEqual(session.rawBuffer, "nihao")
        key(" ", code: 49)
        client.canRead = false
        XCTAssertFalse(key("", code: 49, flags: .shift))
        XCTAssertEqual(client.text, "你好")
    }

    func testRecallInvalidatedByInterveningKeysEvenWhenCursorReturns() {
        type("nihao")
        key(" ", code: 49)
        key(code: 51)
        key(code: 51)
        type("AB")
        XCTAssertFalse(key("", code: 49, flags: .shift))
        XCTAssertEqual(client.text, "AB")
    }

    func testHiddenAndMissingCandidateDigitsAreNotSwallowed() {
        type("shi")
        key("7")
        XCTAssertEqual(session.rawBuffer, "shi7")
        key(code: 53)
        type("nihao")
        while session.page < (session.candidates.count - 1) / 6 { key(code: 125) }
        key("6")
        XCTAssertEqual(session.rawBuffer, "nihao6")
    }

    func testOptionDigitsAllowActualKeyboardMixedInput() {
        type("xiawu")
        key("3", flags: .option)
        type("dian")
        XCTAssertEqual(session.rawBuffer, "xiawu3dian")
        key(" ", code: 49)
        XCTAssertEqual(client.text, "下午3点")
    }

    func testExplicitWordChoiceInLongSentenceIsLearned() throws {
        type("nihaoshijienihaoshijienihao")
        try choose("你好")
        key(" ", code: 49)
        XCTAssertEqual(client.text, "你好世界你好世界你好")
        XCTAssertGreaterThan(dictionary.score(of: "你好"), 0)
        XCTAssertEqual(dictionary.allEntries.map(\.text), ["你好"])
    }

    func testDefaultCommitsDoNotAccumulateOrdinaryWords() {
        for word in ["的", "是", "用", "生成", "一", "可以", "来", "个", "麦克风。", "高亮", "容器", "可以用这个来生成一个词。"] {
            session.commitFinal(word)
        }
        XCTAssertTrue(dictionary.allEntries.isEmpty)
    }

    func testVoiceLearnsNamesOnlyAfterCommit() {
        session.appendVoiceSegment("我和张一鸣聊了 SwiftUI")
        key(code: 53)
        XCTAssertTrue(dictionary.allEntries.isEmpty)
        session.appendVoiceSegment("我和张一鸣聊了 SwiftUI")
        key(" ", code: 49)
        XCTAssertEqual(Set(dictionary.allEntries.map(\.text)), ["张一鸣", "SwiftUI"])
        XCTAssertTrue(dictionary.allEntries.allSatisfy { $0.source == "term" })
    }

    func testConfirmedPinyinNameKeepsItsReadingAndBecomesAVoiceHotword() throws {
        session.confirmedStack = [.init(text: "张一鸣", keys: "zhangyiming", source: .pinyin, explicitlySelected: true)]
        session.commitFinal("我和张一鸣聊了 SwiftUI")
        let name = try XCTUnwrap(dictionary.allEntries.first { $0.text == "张一鸣" })
        XCTAssertEqual(name.source, "term")
        XCTAssertEqual(name.count, 2)
        XCTAssertEqual(name.pinyinKey, "zhang yi ming")
        XCTAssertEqual(dictionary.hotwords(1, lexicon: nil), ["张一鸣"])
    }

    func testQuotesShortcutsAndDeactivationCommitChinese() {
        type("nihao")
        key("\"")
        XCTAssertEqual(client.text, "你好\"")
        type("nihao")
        XCTAssertFalse(key("c", flags: .command))
        XCTAssertEqual(client.text, "你好\"你好")
        type("nihao")
        session.deactivateServer(nil)
        XCTAssertEqual(client.text, "你好\"你好你好")
    }

    func testEnterStillCommitsRawText() {
        type("nihao")
        key("\r", code: 36)
        XCTAssertEqual(client.text, "nihao")
        XCTAssertTrue(dictionary.allEntries.isEmpty)
    }

    func testEditingInsideCompositionPreservesSuffixAndCursor() {
        type("nihxao")
        key(code: 123, flags: .option)
        key(code: 123, flags: .option)
        key(code: 51)
        XCTAssertEqual(session.rawBuffer, "nihao")
        XCTAssertEqual(session.rawCursor, 3)
        XCTAssertEqual(client.selection.location, 3)
        key(" ", code: 49)
        XCTAssertEqual(client.text, "你好")
        type("xnihao")
        key(code: 115)
        key(code: 117)
        XCTAssertEqual(session.rawBuffer, "nihao")
        XCTAssertEqual(session.rawCursor, 0)
        key(code: 119)
        XCTAssertEqual(session.rawCursor, 5)
    }

    func testStaleSameRawConversionCannotWriteIntoNewComposition() async {
        options.pinyinAIEnabled = true
        var reply: CheckedContinuation<PinyinConversion?, Never>?
        let started = expectation(description: "conversion started")
        session.conversionProvider = { _, _ in
            await withCheckedContinuation { continuation in
                reply = continuation
                started.fulfill()
            }
        }
        type("nihao")
        let old = session.revision
        let task = Task { await session.convertNow("nihao", revision: old) }
        await fulfillment(of: [started], timeout: 1)
        key(code: 53)
        type("nihao")
        reply?.resume(returning: PinyinConversion(best: "旧结果"))
        await task.value
        XCTAssertFalse(session.candidates.contains { $0.text == "旧结果" })
        key(",")
        XCTAssertEqual(client.text, "你好，")
    }

    func testAsyncResultsKeepVisibleCandidateNumbersAndPunctuationStable() async {
        options.pinyinAIEnabled = true
        session.conversionProvider = { _, _ in PinyinConversion(best: "AI结果") }
        type("shi")
        key(code: 125)
        key(code: 124)
        let visible = Array(session.candidates.prefix(12).map(\.text))
        let preview = session.currentPreview
        await session.convertNow("shi", revision: session.revision)
        XCTAssertEqual(Array(session.candidates.prefix(12).map(\.text)), visible)
        XCTAssertEqual(session.currentPreview, preview)
        XCTAssertTrue(session.candidates.contains { $0.text == "AI结果" })
        key(",")
        XCTAssertEqual(client.text, preview + "，")
    }

    func testCancelledConversionDoesNotPublishEvenWhenRawIsUnchanged() async {
        options.pinyinAIEnabled = true
        var reply: CheckedContinuation<PinyinConversion?, Never>?
        let started = expectation(description: "conversion started")
        session.conversionProvider = { _, _ in
            await withCheckedContinuation { continuation in reply = continuation; started.fulfill() }
        }
        type("shi")
        let revision = session.revision
        let task = Task { await session.convertNow("shi", revision: revision) }
        await fulfillment(of: [started], timeout: 1)
        task.cancel()
        reply?.resume(returning: PinyinConversion(best: "取消结果"))
        await task.value
        XCTAssertFalse(session.candidates.contains { $0.text == "取消结果" })
    }

    func testAICompletionEntersFirstPageBeforeExplicitNavigation() async {
        options.pinyinAIEnabled = true
        // 1. 短输入无上下文被仲裁降级（.demote）时，不抢第 1 位，但留在第 1 页可见而非埋到第 2 页
        session.conversionProvider = { _, _ in PinyinConversion(best: "新候选") }
        type("shi")
        let localTop = session.candidates.first?.text
        await session.convertNow("shi", revision: session.revision)
        XCTAssertEqual(session.candidates.first?.text, localTop)
        let aiIndex = session.candidates.firstIndex { $0.text == "新候选" }
        XCTAssertNotNil(aiIndex)
        XCTAssertLessThan(aiIndex ?? 99, 6)
        key(" ", code: 49)
        XCTAssertEqual(client.text, localTop)

        // 2. 长句（4 音节，不受短词置顶仲裁降级）未翻页/未显式选词时，AI 首选直接置顶第 1 位
        session.conversionProvider = { _, _ in PinyinConversion(best: "你好世界") }
        type("nihaoshijie")
        await session.convertNow("nihaoshijie", revision: session.revision)
        XCTAssertEqual(session.candidates.first?.text, "你好世界")
        XCTAssertEqual(session.candidates.first?.kind, .llmBest)
        key(" ", code: 49)
        XCTAssertEqual(client.text, (localTop ?? "") + "你好世界")
    }

    func testCustomVoiceHotkeyFollowsPreferences() {
        var custom = options
        custom.voiceHotkey = .rightCommand
        let host = client!
        let localSession = InputSession(
            client: { host }, engine: session.engine, dictionary: dictionary,
            preferences: { custom }, presentsUI: false, automaticallyConverts: false,
            secureInputEnabled: { false }, log: { _ in }
        )
        let wasAvailable = InputSession.daemonAvailable
        InputSession.daemonAvailable = true
        defer { InputSession.daemonAvailable = wasAvailable; localSession.voice.cancel() }

        // 右 Option 不应触发
        let rightOpt = NSEvent.keyEvent(
            with: .flagsChanged, location: .zero,
            modifierFlags: .init(rawValue: NSEvent.ModifierFlags.option.rawValue | 0x40),
            timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: 61
        )!
        _ = localSession.handle(rightOpt, client: host)
        XCTAssertFalse(localSession.voiceRecording)

        // 右 Command 应触发并结束
        let rightCmdDown = NSEvent.keyEvent(
            with: .flagsChanged, location: .zero,
            modifierFlags: .init(rawValue: NSEvent.ModifierFlags.command.rawValue | 0x10),
            timestamp: 1, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: 54
        )!
        XCTAssertTrue(localSession.handle(rightCmdDown, client: host))
        XCTAssertTrue(localSession.voiceRecording)

        let rightCmdUp = NSEvent.keyEvent(
            with: .flagsChanged, location: .zero, modifierFlags: [],
            timestamp: 2, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: 54
        )!
        _ = localSession.handle(rightCmdUp, client: host)
        XCTAssertFalse(localSession.voiceRecording)
    }

    func testDefaultPinyinLogRedactsUserContentAndSkipsIdleFocusNoise() async {
        var logs: [String] = []
        var prefs = options
        prefs.pinyinAIEnabled = true
        prefs.debugLogContent = false
        let host = client!
        let localSession = InputSession(
            client: { host }, engine: session.engine, dictionary: dictionary,
            preferences: { prefs }, presentsUI: false, automaticallyConverts: false,
            secureInputEnabled: { false }, log: { logs.append($0) }
        )
        localSession.conversionProvider = { _, _ in PinyinConversion(best: "你好世界") }

        // 空态焦点切换不应产生日志噪声
        localSession.activateServer(nil)
        localSession.deactivateServer(nil)
        XCTAssertTrue(logs.isEmpty)

        // 解码与上屏日志不得包含明文拼音或明文汉字
        for ch in "nihaoshijie" {
            let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                     windowNumber: 0, context: nil, characters: String(ch),
                                     charactersIgnoringModifiers: String(ch), isARepeat: false, keyCode: 0)!
            _ = localSession.handle(e, client: host)
        }
        await localSession.convertNow("nihaoshijie", revision: localSession.revision)
        let space = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                     windowNumber: 0, context: nil, characters: " ",
                                     charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49)!
        _ = localSession.handle(space, client: host)
        XCTAssertFalse(logs.isEmpty)
        XCTAssertFalse(logs.contains { $0.contains("nihaoshijie") || $0.contains("你好世界") })
        XCTAssertTrue(logs.contains { $0.contains("rawLen=11") })
    }

    func testStructuredPinyinLogIncludesDiagnosticsAndBacktrackRetry() async {
        var logs: [String] = []
        var prefs = options
        prefs.pinyinAIEnabled = true
        // 默认开启内容级诊断日志（InputPreferences.debugLogContent 默认 true）
        XCTAssertTrue(InputPreferences().debugLogContent)
        prefs.debugLogContent = true
        let host = client!
        let localSession = InputSession(
            client: { host }, engine: session.engine, dictionary: dictionary,
            preferences: { prefs }, presentsUI: false, automaticallyConverts: false,
            secureInputEnabled: { false }, log: { logs.append($0) }
        )
        localSession.conversionProvider = { _, _ in PinyinConversion(best: "方案", alternative: "反感") }

        func sendChars(_ text: String) {
            for ch in text {
                let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                         windowNumber: 0, context: nil, characters: String(ch),
                                         charactersIgnoringModifiers: String(ch), isARepeat: false, keyCode: 0)!
                _ = localSession.handle(e, client: host)
            }
        }
        func sendKey(_ chars: String = "", code: UInt16, modifiers: NSEvent.ModifierFlags = []) {
            let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                     windowNumber: 0, context: nil, characters: chars,
                                     charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!
            _ = localSession.handle(e, client: host)
        }

        // 1. 首次输入并上屏：应输出单行结构化「解码」与「上屏」日志
        sendChars("fangan")
        await localSession.convertNow("fangan", revision: localSession.revision)
        sendKey(" ", code: 49)

        let decodeLine = logs.first { $0.hasPrefix("解码 ") }
        XCTAssertNotNil(decodeLine)
        XCTAssertTrue(decodeLine?.contains("raw=fangan") == true)
        XCTAssertTrue(decodeLine?.contains("out=方案|反感") == true)
        XCTAssertTrue(decodeLine?.contains("src=local") == true)
        XCTAssertTrue(decodeLine?.contains("ctxSrc=") == true)

        let firstCommitLine = logs.first { $0.hasPrefix("上屏 ") }
        XCTAssertNotNil(firstCommitLine)
        XCTAssertTrue(firstCommitLine?.contains("raw=fangan") == true)
        XCTAssertTrue(firstCommitLine?.contains("chosen=方案") == true)
        XCTAssertTrue(firstCommitLine?.contains("localTop=") == true)
        XCTAssertTrue(firstCommitLine?.contains("aiTop=方案|反感") == true)
        XCTAssertTrue(firstCommitLine?.contains("aiStatus=ready") == true)
        XCTAssertTrue(firstCommitLine?.contains("host=") == true)

        // 2. Shift+Space 回改应记录「回改」日志
        sendKey(" ", code: 49, modifiers: .shift)
        XCTAssertTrue(logs.contains { $0.hasPrefix("回改 prev=方案 raw=fangan") })
        // 重新上屏「方案」
        sendKey(" ", code: 49)

        // 3. 退格删掉刚上屏的词再重打同拼音选第 2 候选：应标注 retry=backtrack(prev=方案)
        sendKey("", code: 51)
        sendKey("", code: 51)
        sendChars("fangan")
        await localSession.convertNow("fangan", revision: localSession.revision)
        sendKey("2", code: 19)

        let retryLine = logs.last { $0.hasPrefix("上屏 ") }
        XCTAssertTrue(retryLine?.contains("retry=backtrack(prev=方案)") == true)

        // 4. 解码返回空结果时应记录「解码未命中」
        localSession.conversionProvider = { _, _ in nil }
        sendChars("ceshi")
        await localSession.convertNow("ceshi", revision: localSession.revision)
        XCTAssertTrue(logs.contains { $0.hasPrefix("解码未命中 raw=ceshi") && $0.contains("status=empty") })
    }

    func testManualUserDictionaryWordStaysTopCandidateAboveAI() async {
        options.pinyinAIEnabled = true
        dictionary.record("反感", source: "manual", pinyinKey: "fan gan")
        session.conversionProvider = { _, _ in PinyinConversion(best: "方案") }
        type("fangan")
        await session.convertNow("fangan", revision: session.revision)
        XCTAssertEqual(session.candidates.first?.text, "反感")
        XCTAssertTrue(session.candidates.contains { $0.text == "方案" && $0.kind == .llmBest })
        key(" ", code: 49)
        XCTAssertEqual(client.text, "反感")
    }

    func testCancelledPartialCompositionDoesNotLearnUncommittedWords() throws {
        type("nihaoshijie")
        try choose("你好")
        key(code: 53)
        XCTAssertTrue(dictionary.allEntries.isEmpty)
        XCTAssertEqual(client.text, "")
    }

    func testOnlyExplicitChoiceIsLearned() throws {
        type("fangan")
        key(" ", code: 49)
        type("fangan")
        try choose("反感")
        XCTAssertEqual(dictionary.allEntries.map(\.text), ["反感"])
        XCTAssertEqual(dictionary.allEntries.first?.source, "selected")
        XCTAssertEqual(dictionary.allEntries.first { $0.text == "反感" }?.count, 2)
    }

    func testLongCandidateViewFitsScreenBudget() {
        _ = NSApplication.shared
        for availableWidth: CGFloat in [600, 1200] {
            let model = CandidateBarModel()
            let items = (0..<6).map { CandidateDisplayItem(id: $0, text: String(repeating: "长句候选", count: 20), tag: "AI") }
            model.configure(items: items, highlighted: 0, pageInfo: "100/100", availableWidth: availableWidth)
            let hosting = NSHostingView(rootView: CandidateBarView(model: model))
            XCTAssertLessThanOrEqual(hosting.fittingSize.width, availableWidth)
            XCTAssertGreaterThan(hosting.fittingSize.height, 20)
        }
    }
}

extension InputSessionTests {
    private func useBackgroundAnalysis() {
        let engine = session.engine
        session = InputSession(client: { [unowned self] in self.client }, engine: engine, dictionary: dictionary,
                               preferences: { [unowned self] in self.options }, presentsUI: false,
                               automaticallyConverts: false, asynchronousAnalysis: true,
                               secureInputEnabled: { false }, log: { _ in })
    }

    func testImmediateSpaceWaitsForLatestBackgroundAnalysis() {
        useBackgroundAnalysis()
        type("nihao")
        key(" ", code: 49)
        XCTAssertEqual(client.text, "你好")
        dictionary.waitForPendingWrites()
        XCTAssertTrue(dictionary.allEntries.isEmpty)
    }

    func testCancelledBackgroundAnalysisCannotRestoreComposition() async throws {
        useBackgroundAnalysis()
        type("nihaoshijie")
        key(code: 53)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(client.text, "")
        XCTAssertTrue(session.candidates.isEmpty)
        XCTAssertNil(session.localJob)
    }

    func testBackgroundAnalysisPreservesRapidEditsAndPartialSelection() {
        useBackgroundAnalysis()
        type("nihaox")
        key(code: 51)
        type("shijie")
        session.resolveLocalAnalysis()
        XCTAssertEqual(session.rawBuffer, "nihaoshijie")
        let index = session.candidates.firstIndex { $0.text == "你好" }
        XCTAssertNotNil(index)
        if let index {
            session.selectCandidate(at: index)
            key(" ", code: 49)
            XCTAssertEqual(client.text, "你好世界")
        }
        dictionary.waitForPendingWrites()
    }

    func testMouseJumpAndMidSentenceBackspaceDoesNotPoisonContext() {
        session.commitFinal("rea有针对特定类型的视频吗", recordLearning: false, predictAfter: false)
        XCTAssertEqual(client.text, "rea有针对特定类型的视频吗")
        XCTAssertEqual(session.recentCommitted, "rea有针对特定类型的视频吗")

        // 模拟鼠标点到「针对」后（location=6）并按两次退格删掉「针对」
        client.selection = NSRange(location: 6, length: 0)
        key(code: 51)
        client.text = "rea有针特定类型的视频吗"
        client.selection = NSRange(location: 5, length: 0)
        key(code: 51)
        client.text = "rea有特定类型的视频吗"
        client.selection = NSRange(location: 4, length: 0)

        XCTAssertEqual(session.recentCommitted, "")
        XCTAssertEqual(session.resolvedCursorPrefix(), "rea有")
        XCTAssertEqual(session.lastContextSource, "weak_screen")
    }

    func testMouseJumpToEarlierMultiCJKPositionDoesNotTriggerBufferOverride() {
        session.commitFinal("rea有针对特定类型的视频吗", recordLearning: false, predictAfter: false)
        client.selection = NSRange(location: 6, length: 0)

        XCTAssertEqual(session.resolvedCursorPrefix(), "rea有针对")
        XCTAssertEqual(session.lastContextSource, "screen")
        XCTAssertEqual(session.recentCommitted, "")
    }

    func testWeakScreenCJKMismatchDoesNotFallbackToStaleBuffer() {
        client.text = "rea有特定类型的视频吗"
        client.selection = NSRange(location: 4, length: 0)
        session.recentCommitted = "rea有针对特定类型的视"
        session.recentCommittedCursor = nil

        XCTAssertEqual(session.resolvedCursorPrefix(), "rea有")
        XCTAssertEqual(session.lastContextSource, "weak_screen")
    }

    func testPureASCIIScreenStillFallsBackToRecentCommitted() {
        client.text = "> "
        client.selection = NSRange(location: 2, length: 0)
        session.recentCommitted = "帮我把这个"
        session.recentCommittedCursor = nil

        XCTAssertEqual(session.resolvedCursorPrefix(), "帮我把这个")
        XCTAssertEqual(session.lastContextSource, "buffer_fallback")
    }

    func testShortInputLowMarginDemotionAndCandidateSecondSlotOrdering() async {
        options.pinyinAIEnabled = true
        type("shi")
        let localTop = session.candidates.first?.text ?? ""
        XCTAssertFalse(localTop.isEmpty)

        // 有上下文时，低置信度（margin < 0.8 或不在 top2 且 margin < 1.5）应降级，高置信度放行
        XCTAssertTrue(session.shouldDemoteLocalTop("陌生词", context: "今天天气不错", margin: 1.2))
        XCTAssertFalse(session.shouldDemoteLocalTop("陌生词", context: "今天天气不错", margin: 2.5))
        XCTAssertTrue(session.shouldDemoteLocalTop("备选词", context: "今天天气不错", margin: 0.4))
        XCTAssertFalse(session.shouldDemoteLocalTop(localTop, context: "今天天气不错", margin: 0.1))

        // 无上下文降级时，AI 首选紧跟在 localTop 之后占第 2 位
        session.conversionProvider = { _, _ in PinyinConversion(best: "AI首选", alternative: "AI备选") }
        await session.convertNow("shi", revision: session.revision)
        XCTAssertEqual(session.candidates.prefix(2).map(\.text), [localTop, "AI首选"])

        // 结束当前组合、带上下文重新起打：放行且与 localTop 分歧时，localTop 占第 2 位、AI 备选排第 3 位
        key(code: 53) // Esc
        client.text = "今天天气不错"
        client.selection = NSRange(location: 6, length: 0)
        type("shi")
        await session.convertNow("shi", revision: session.revision)
        XCTAssertEqual(session.candidates.prefix(3).map(\.text), ["AI首选", localTop, "AI备选"])
    }

    func testDigitSelectionWithinGracePeriodUsesPreAISnapshot() async {
        options.pinyinAIEnabled = true
        var clock = Date(timeIntervalSince1970: 1_000)
        session.now = { clock }
        client.text = "今天天气不错"
        client.selection = NSRange(location: 6, length: 0)

        type("shi")
        XCTAssertGreaterThanOrEqual(session.candidates.count, 2)
        let preSecond = session.candidates[1].text

        session.conversionProvider = { _, _ in PinyinConversion(best: "AI插队", alternative: "AI备选") }
        await session.convertNow("shi", revision: session.revision)
        XCTAssertEqual(session.candidates.first?.text, "AI插队")

        // 200ms (< 350ms 保护窗) 内按 2：命中 AI 重排前看到的第 2 候选，而非被顶下来的旧第 1 候选
        clock = clock.addingTimeInterval(0.20)
        key("2", code: 19)
        XCTAssertEqual(client.text, "今天天气不错" + preSecond)
    }

    func testBacktrackUnlearnsMisselectionAndDemotesRejectedCandidate() async {
        options.pinyinAIEnabled = true
        var clock = Date(timeIntervalSince1970: 2_000)
        session.now = { clock }
        client.text = "其他的"
        client.selection = NSRange(location: 3, length: 0)

        type("shi")
        session.conversionProvider = { _, _ in PinyinConversion(best: "错词", alternative: "备选") }
        await session.convertNow("shi", revision: session.revision)
        XCTAssertEqual(session.candidates.first?.text, "错词")

        // 超过保护窗后显式按 1 误选「错词」→ 写入用户词库
        clock = clock.addingTimeInterval(0.50)
        key("1", code: 18)
        XCTAssertEqual(client.text, "其他的错词")
        XCTAssertGreaterThan(dictionary.score(of: "错词"), 0)

        // 1 秒后退格删掉 → 撤销用户词库写入
        clock = clock.addingTimeInterval(1.0)
        key(code: 51) // Backspace (passthrough)
        XCTAssertEqual(dictionary.score(of: "错词"), 0)

        // 立即重打相同拼音：即便 AI 仍返回「错词」，也不得再放回第 1 位
        client.text = "其他的"
        client.selection = NSRange(location: 3, length: 0)
        type("shi")
        await session.convertNow("shi", revision: session.revision)
        XCTAssertNotEqual(session.candidates.first?.text, "错词")
    }
}
