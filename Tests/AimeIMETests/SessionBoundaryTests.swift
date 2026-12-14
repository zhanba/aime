import AppKit
import XCTest
import AimePinyin
import AimeXPC
import AimeUI
@testable import AimeIME
final class BoundaryMemoryClient: InputClient {
    var text = ""
    var selection = NSRange(location: 0, length: 0)
    var marked: NSRange?
    var canRead = true
    var reportsMarkedRange = true
    var markedRangeUnavailable = false
    var emptyMarkedRangeAtCursor = false
    var onChange: ((String) -> Void)?
    var onInsert: (() -> Void)?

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
        onInsert?()
        onChange?(text)
    }
    func setMarkedText(_ value: Any, selectionRange: NSRange, replacementRange: NSRange) {
        let value = string(value)
        if value.isEmpty, marked == nil { return }
        let range = replacementRange.location == NSNotFound ? (marked ?? selection) : replacementRange
        replace(range, with: value)
        marked = value.isEmpty ? nil : NSRange(location: range.location, length: value.utf16.count)
        selection = NSRange(location: range.location + selectionRange.location, length: selectionRange.length)
        onChange?(text)
    }
    func markedRange() -> NSRange? {
        if markedRangeUnavailable { return NSRange(location: NSNotFound, length: NSNotFound) }
        if reportsMarkedRange, emptyMarkedRangeAtCursor, marked == nil {
            return NSRange(location: selection.location, length: 0)
        }
        return reportsMarkedRange ? (marked ?? NSRange(location: NSNotFound, length: 0)) : nil
    }
    func selectedRange() -> NSRange { selection }
    func attributedSubstring(from range: NSRange) -> NSAttributedString? {
        guard canRead, range.location != NSNotFound, NSMaxRange(range) <= text.utf16.count else { return nil }
        return NSAttributedString(string: (text as NSString).substring(with: range))
    }
    func bundleIdentifier() -> String? { "test.aime.memory" }
    func caretRect() -> NSRect { .zero }
}


private final class BoundaryVoice: VoiceTransport {
    func startSession(configJSON: Data, sessionID: String, callbacks: VoiceCallbacks) async -> String? { nil }
    func finishSession(sessionID: String) async -> Result<ASRResult, AimeError> { .success(.init(text: "", segments: nil)) }
    func cancelSession(sessionID: String) {}
}
@MainActor
final class SessionBoundaryTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aime-boundary-" + UUID().uuidString)
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }
    private func make(_ client: BoundaryMemoryClient) -> InputSession {
        InputSession(client: { client }, engine: PinyinEngine(loadResources: false),
                     dictionary: UserDictionary(fileURL: directory.appendingPathComponent("userdict.json")),
                     presentsUI: false, automaticallyConverts: false, secureInputEnabled: { false },
                     voiceTransport: BoundaryVoice(), log: { _ in })
    }
    let config = ASRSessionConfig(backend: .qwen3ASR, localeID: "zh_CN", qwen3ModelID: "fixture")
    func testRepeatedForwardedOptionDoesNotFinishVoiceBeforeKeyUp() {
        let client = BoundaryMemoryClient()
        let session = make(client)
        func flags(_ value: NSEvent.ModifierFlags) -> NSEvent {
            NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: value,
                timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                isARepeat: false, keyCode: 61)!
        }
        let wasAvailable = InputSession.daemonAvailable
        InputSession.daemonAvailable = true
        defer { InputSession.daemonAvailable = wasAvailable }
        XCTAssertTrue(session.handle(flags(.option), client: client))
        XCTAssertTrue(session.voiceRecording, "Host's aggregate-only press must start voice without a global query")
        for _ in 0..<4 {
            _ = session.handle(flags(.option), client: client)
            XCTAssertTrue(session.voiceRecording, "Forwarded key-down must not finalize an empty recording")
        }
        _ = session.handle(flags([]), client: client)
        XCTAssertFalse(session.voiceRecording)
        session.voice.cancel()
    }

    func testReleaseRightOptionWhileLeftIsHeldMustEndRecording() {
        let client = BoundaryMemoryClient(), session: InputSession
        session = make(client)
        let rightDown = NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: .init(rawValue: NSEvent.ModifierFlags.option.rawValue | 0x40),
            timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: 61)!
        _ = session.voiceKeyState.update(rightDown, key: .rightOption)
        session.voice.begin(config: config)
        let rightUp = NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: .init(rawValue: NSEvent.ModifierFlags.option.rawValue | 0x20),
            timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: 61)!
        _ = session.handle(rightUp, client: client)
        XCTAssertFalse(session.voiceRecording, "Right Option release must end the gesture immediately")
        let leftUp = NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: [],
            timestamp: 1, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: 58)!
        _ = session.handle(leftUp, client: client)
        XCTAssertFalse(session.voiceRecording, "Both Option keys are now released")
        session.voice.cancel()
    }

}

@MainActor
extension SessionBoundaryTests {
    private func key(_ code: UInt16, text: String = "") -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!
    }
    func testTranslationExitMatrix() async {
        for (name, code): (String, UInt16) in [("Tab",48),("Escape",53),("Backspace",51),("Home",115),("End",119),("Delete",117)] {
            let client = BoundaryMemoryClient()
            let session = make(client)
            session.confirmedStack = [.init(text: "你好", keys: nil, source: .voice)]
            session.translation.convert = { _, _, _ in .init(best: "Hello") }
            let done = expectation(description: name)
            session.translation.start(source: "你好", context: nil,
                config: .init(apiBaseURL: "https://invalid.test", apiModel: "fixture", apiKey: "", enabledFuzzyRuleIDs: [])) { _ in
                    session.rebuildCandidates(); session.updateMarkedText(); done.fulfill()
                }
            await fulfillment(of: [done], timeout: 1)
            _ = session.handle(key(code), client: client)
            _ = session.handle(key(49, text: " "), client: client)
            XCTAssertEqual(client.text, "你好", name)
        }
    }
    func testVoiceFocusMatrix() {
        for ending in [false, true] {
            for prefix in ["", "你好", "nihao"] {
                let client = BoundaryMemoryClient(), session: InputSession
                session = make(client)
                if prefix == "你好" { session.confirmedStack = [.init(text: prefix, keys: nil, source: .voice)] }
                if prefix == "nihao" { session.rawBuffer = prefix }
                session.voice.begin(config: config)
                session.voiceLiveText = "临时语音"
                session.updateMarkedText()
                if ending { session.voice.end() }
                session.deactivateServer(nil)
                XCTAssertNil(client.marked, "ending=\(ending), prefix=\(prefix)")
                XCTAssertEqual(client.text, prefix + (ending ? "临时语音" : ""))
                session.resetAll()
            }
        }
    }
    func testPinyinCommitMatrix() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aime-boundary-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let yaml = root.appendingPathComponent("fixture.yaml"), lex = root.appendingPathComponent("lex.bin")
        try "...\n你好\tni hao\t50000\n世界\tshi jie\t50000\n接口\tjie kou\t50000\n".write(to: yaml, atomically: true, encoding: .utf8)
        _ = try Lexicon.compile(rimeDicts: [yaml], to: lex)
        for asyncAnalysis in [false, true] {
            for (raw, chinese) in [("nihao","你好"),("shijie","世界"),("jiekou","接口")] {
                for (boundary, code): (String, UInt16) in [("Space",49),("Enter",36),("Escape",53),("Deactivate",0)] {
                    let client = BoundaryMemoryClient()
                    let dictionary = UserDictionary(fileURL: root.appendingPathComponent("dict.json"))
                    var options = InputPreferences(); options.pinyinAIEnabled = false; options.fuzzyRuleIDs = []
                    let session = InputSession(client: { client }, engine: PinyinEngine(lexiconURL: lex, gramURL: root.appendingPathComponent("none")),
                        dictionary: dictionary, preferences: { options }, presentsUI: false, automaticallyConverts: false,
                        asynchronousAnalysis: asyncAnalysis, secureInputEnabled: { false }, voiceTransport: BoundaryVoice(), log: { _ in })
                    for char in raw { _ = session.handle(key(0, text: String(char)), client: client) }
                    if boundary == "Deactivate" { session.deactivateServer(nil) }
                    else { _ = session.handle(key(code, text: boundary == "Space" ? " " : ""), client: client) }
                    let expected = boundary == "Escape" ? "" : boundary == "Enter" ? raw : chinese
                    XCTAssertEqual(client.text, expected)
                    XCTAssertNil(client.marked)
                    dictionary.waitForPendingWrites()
                }
            }
        }
    }
}
