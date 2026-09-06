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
        XCTAssertGreaterThan(dictionary.score(of: "世界"), 0)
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

    func testAICompletionKeepsDefaultFirstPageStable() async {
        options.pinyinAIEnabled = true
        session.conversionProvider = { _, _ in PinyinConversion(best: "新候选") }
        type("shi")
        let firstPage = Array(session.candidates.prefix(6).map(\.text))
        await session.convertNow("shi", revision: session.revision)
        XCTAssertEqual(Array(session.candidates.prefix(6).map(\.text)), firstPage)
        XCTAssertEqual(session.candidates[6].text, "新候选")
        key(" ", code: 49)
        XCTAssertEqual(client.text, firstPage[0])
    }

    func testCancelledPartialCompositionDoesNotLearnUncommittedWords() throws {
        type("nihaoshijie")
        try choose("你好")
        key(code: 53)
        XCTAssertTrue(dictionary.allEntries.isEmpty)
        XCTAssertEqual(client.text, "")
    }

    func testExplicitChoiceHasMoreLearningWeightThanDefaultAcceptance() throws {
        type("fangan")
        key(" ", code: 49)
        type("fangan")
        try choose("反感")
        XCTAssertEqual(dictionary.allEntries.first { $0.text == "方案" }?.count, 1)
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
