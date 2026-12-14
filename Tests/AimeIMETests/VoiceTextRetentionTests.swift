import AppKit
import XCTest
import AimePinyin
import AimeXPC
@testable import AimeIME

private final class RetentionTransport: VoiceTransport {
    var callbacks = VoiceCallbacks()
    var lastStartConfig: ASRSessionConfig?
    var lastUpdatedContext: ASRSessionContext?
    var began: (() -> Void)?
    var contextUpdated: (() -> Void)?
    var finishing: (() -> Void)?
    var reply: CheckedContinuation<Result<ASRResult, AimeError>, Never>?
    func startSession(configJSON: Data, sessionID: String, callbacks: VoiceCallbacks) async -> String? {
        lastStartConfig = try? JSONDecoder().decode(ASRSessionConfig.self, from: configJSON)
        self.callbacks = callbacks
        began?()
        return nil
    }
    func updateSessionContext(sessionID: String, contextJSON: Data) {
        lastUpdatedContext = try? JSONDecoder().decode(ASRSessionContext.self, from: contextJSON)
        contextUpdated?()
    }
    func finishSession(sessionID: String) async -> Result<ASRResult, AimeError> {
        await withCheckedContinuation { reply = $0; finishing?() }
    }
    func cancelSession(sessionID: String) {} // Remote completion may already be queued.
    func fail() { reply?.resume(returning: .failure(.daemonUnavailable("fixture failure"))); reply = nil }
    func complete(_ text: String, discardPreview: Bool? = nil) {
        reply?.resume(returning: .success(.init(text: text, segments: nil, discardPreview: discardPreview)))
        reply = nil
    }
}

@MainActor
private final class RefineFixture {
    struct Request {
        let context: String?
        let partial: @Sendable (String) -> Void
        let reply: CheckedContinuation<String, Never>
    }
    var requests: [Request] = []
    var started: (() -> Void)?
    func run(_ context: String?, partial: @escaping @Sendable (String) -> Void) async -> String {
        await withCheckedContinuation {
            requests.append(Request(context: context, partial: partial, reply: $0))
            started?()
        }
    }
}

@MainActor
final class VoiceTextRetentionTests: XCTestCase {
    private var directory: URL!
    private var client: BoundaryMemoryClient!
    private var transport: RetentionTransport!
    private var session: InputSession!
    private var previousAvailability = false

    override func setUp() {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("aime-voice-retention-" + UUID().uuidString)
        client = BoundaryMemoryClient()
        transport = RetentionTransport()
        var options = InputPreferences()
        options.pureLocalMode = true
        options.predictionEnabled = false
        let host = client!
        session = InputSession(client: { host }, engine: PinyinEngine(loadResources: false),
            dictionary: UserDictionary(fileURL: directory.appendingPathComponent("dict.json")), preferences: { options },
            presentsUI: false, automaticallyConverts: false, secureInputEnabled: { false }, voiceTransport: transport, log: { _ in })
        previousAvailability = InputSession.daemonAvailable
        InputSession.daemonAvailable = true
    }
    override func tearDown() {
        session.settleRefineNow()
        InputSession.dismissVoiceOverlay()
        session.voice.cancel()
        transport.complete("late")
        session.dictionary.waitForPendingWrites()
        InputSession.daemonAvailable = previousAvailability
        try? FileManager.default.removeItem(at: directory)
    }

    private func pendingFinalization() async {
        let started = expectation(description: "voice started")
        transport.began = { started.fulfill() }
        session.voiceDown()
        await fulfillment(of: [started], timeout: 1)
        // The production onText closure receives the already accepted streaming text.
        session.voice.onText?("已经看到的文字")
        XCTAssertEqual(client.text, "已经看到的文字")
        XCTAssertEqual(InputSession.voiceOverlayModel.liveTranscript, client.text)
        let finishing = expectation(description: "finalization entered")
        transport.finishing = { finishing.fulfill() }
        session.voiceUp()
        await fulfillment(of: [finishing], timeout: 1)
    }
    private func key(_ code: UInt16, _ text: String = "") -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!
    }

    func testInvalidRefinementKeyPreservesTranscriptAndExplainsFallback() async {
        session.refineProvider = { _, _, _, _ in throw PinyinError.httpError(401) }
        let config = PinyinLLMConfig(apiBaseURL: "https://invalid.test", apiModel: "fixture",
                                    apiKey: "fixture", enabledFuzzyRuleIDs: [])
        session.startVoiceRefine("保留这句识别原文", config: config)
        await session.refineTask?.value
        XCTAssertEqual(client.text, "保留这句识别原文")
        XCTAssertEqual(session.confirmedText, "保留这句识别原文")
        XCTAssertEqual(InputSession.voiceOverlayModel.phase, .done)
        XCTAssertTrue(InputSession.voiceOverlayModel.refineSkipped)
        XCTAssertEqual(InputSession.voiceOverlayModel.refineFailure, "API Key 无效，润色未生效")

        // The next gesture must not inherit the previous authentication warning.
        session.voiceDown()
        XCTAssertNil(InputSession.voiceOverlayModel.refineFailure)
        XCTAssertFalse(InputSession.voiceOverlayModel.captureReady)
    }

    func testLateAuthenticationFailureCannotReplaceNewRefinement() async {
        let started = expectation(description: "old refinement started")
        var reply: CheckedContinuation<String, Error>?
        session.refineProvider = { _, _, _, _ in
            try await withCheckedThrowingContinuation { reply = $0; started.fulfill() }
        }
        let config = PinyinLLMConfig(apiBaseURL: "https://invalid.test", apiModel: "fixture",
                                    apiKey: "fixture", enabledFuzzyRuleIDs: [])
        session.startVoiceRefine("同一句原文", config: config)
        let oldTask = session.refineTask
        await fulfillment(of: [started], timeout: 1)
        session.refineProvider = { _, _, _, _ in "本轮正确结果" }
        session.startVoiceRefine("同一句原文", config: config)
        await session.refineTask?.value
        reply?.resume(throwing: PinyinError.httpError(401))
        await oldTask?.value
        XCTAssertEqual(client.text, "本轮正确结果")
        XCTAssertNil(InputSession.voiceOverlayModel.refineFailure)
        XCTAssertEqual(InputSession.voiceOverlayModel.phase, .idle)
    }

    func testRenderingDuringFinalizationRetainsVisibleTranscript() async {
        await pendingFinalization()
        session.updateMarkedText()
        XCTAssertEqual(client.text, "已经看到的文字")
    }

    func testSpaceDuringFinalizationCommitsVisibleTranscriptAndRejectsLateReplacement() async {
        await pendingFinalization()
        _ = session.handle(key(49, " "), client: client)
        XCTAssertEqual(client.text, "已经看到的文字")
        XCTAssertNil(client.marked)
        transport.complete("不应覆盖已提交文字的迟到结果")
        await Task.yield()
        XCTAssertEqual(client.text, "已经看到的文字")
    }

    func testFocusLossAfterReleaseCommitsVisibleTranscript() async {
        await pendingFinalization()
        session.deactivateServer(nil)
        XCTAssertEqual(client.text, "已经看到的文字")
        XCTAssertNil(client.marked)
    }

    func testEscapeStillExplicitlyDiscardsPendingVoice() async {
        await pendingFinalization()
        _ = session.handle(key(53), client: client)
        XCTAssertEqual(client.text, "")
        XCTAssertNil(client.marked)
    }
    func testHostCommitDuringFinalizationInsertsPreviewExactlyOnce() async {
        await pendingFinalization()
        session.commitComposition(nil)
        session.commitComposition(nil)
        XCTAssertEqual(client.text, "已经看到的文字")
        XCTAssertNil(client.marked)
        transport.complete("迟到的最终结果")
        await Task.yield()
        XCTAssertEqual(client.text, "已经看到的文字")
    }

    func testFinalResultReplacesPreviewAndHostCommitPreservesIt() async {
        await pendingFinalization()
        let shown = expectation(description: "final text shown")
        client.onChange = { [weak self] text in
            if text == "最终识别结果" { self?.client.onChange = nil; shown.fulfill() }
        }
        transport.complete("最终识别结果")
        await fulfillment(of: [shown], timeout: 1)
        XCTAssertEqual(client.text, "最终识别结果")
        session.commitComposition(nil)
        XCTAssertEqual(client.text, "最终识别结果")
        XCTAssertNil(client.marked)
    }

    func testEmptyFinalKeepsPreviouslyRecognizedText() async {
        await pendingFinalization()
        let shown = expectation(description: "fallback text shown")
        client.onChange = { [weak self] text in
            if text == "已经看到的文字" { self?.client.onChange = nil; shown.fulfill() }
        }
        transport.complete("")
        await fulfillment(of: [shown], timeout: 1)
        XCTAssertEqual(client.text, "已经看到的文字")
        XCTAssertEqual(session.confirmedText, "已经看到的文字")
    }

    func testFailedFinalKeepsPreviouslyRecognizedText() async {
        await pendingFinalization()
        let shown = expectation(description: "failure fallback shown")
        client.onChange = { [weak self] text in
            if text == "已经看到的文字" { self?.client.onChange = nil; shown.fulfill() }
        }
        transport.fail()
        await fulfillment(of: [shown], timeout: 1)
        XCTAssertEqual(client.text, "已经看到的文字")
        XCTAssertEqual(session.confirmedText, "已经看到的文字")
    }

    func testHostCommitReenteringInsertCannotDuplicateText() async {
        await pendingFinalization()
        var insertions = 0
        client.onInsert = { [weak self] in
            insertions += 1
            self?.session.commitComposition(nil)
        }
        _ = session.handle(key(49, " "), client: client)
        XCTAssertEqual(insertions, 1)
        XCTAssertEqual(client.text, "已经看到的文字")
    }

    func testTypingDuringFinalizationKeepsVoicePrefix() async {
        await pendingFinalization()
        _ = session.handle(key(0, "a"), client: client)
        XCTAssertEqual(client.text, "已经看到的文字a")
        transport.complete("过期结果")
        await Task.yield()
        XCTAssertEqual(client.text, "已经看到的文字a")
    }

    private func hostClearsComposition() {
        client.text = ""
        client.marked = nil
        client.selection = NSRange(location: 0, length: 0)
    }

    private var markedText: String {
        guard let range = client.marked else { return "" }
        return (client.text as NSString).substring(with: range)
    }

    func testNewRecordingDoesNotResurrectHostClearedPreviousVoice() {
        session.appendVoiceSegment("上一句话")
        hostClearsComposition() // A host can clear a sent message without an IMK callback.
        session.voiceDown()
        XCTAssertFalse(client.text.contains("上一句话"))
        session.voice.onText?("新话")
        XCTAssertEqual(client.text, "新话")
        XCTAssertEqual(session.confirmedText, "")
    }

    func testEmptyMarkedRangeAtCursorDoesNotResurrectPreviousVoice() {
        session.appendVoiceSegment("上一句话")
        hostClearsComposition()
        client.emptyMarkedRangeAtCursor = true
        session.voiceDown()
        XCTAssertEqual(client.text, "🎤…")
        XCTAssertEqual(session.confirmedText, "")
        session.voice.onText?("新话")
        XCTAssertEqual(client.text, "新话")
    }

    func testEmptyMarkedRangeAfterHostCommitDoesNotDuplicatePreviousVoice() {
        session.appendVoiceSegment("上一句话")
        client.marked = nil
        client.emptyMarkedRangeAtCursor = true
        session.voiceDown()
        XCTAssertEqual(client.text, "上一句话🎤…")
        session.voice.onText?("新话")
        XCTAssertEqual(client.text, "上一句话新话")
        XCTAssertEqual(markedText, "新话")
    }

    func testRecordingImmediatelyShowsFreshPreedit() {
        session.voiceDown()
        XCTAssertEqual(markedText, "🎤…")
    }

    func testHostCommittedPreviousVoiceIsNotDuplicatedOrRemarked() {
        session.appendVoiceSegment("上一句话")
        client.marked = nil // Host committed/unmarked it itself; keep the document text.
        session.voiceDown()
        session.voice.onText?("新话")
        XCTAssertEqual(client.text, "上一句话新话")
        XCTAssertEqual(markedText, "新话")
    }

    func testStillMarkedPreviousVoiceCommitsBeforeFreshRecording() {
        session.appendVoiceSegment("上一句话")
        session.voiceDown()
        XCTAssertEqual(client.text, "上一句话🎤…")
        XCTAssertEqual(markedText, "🎤…")
        session.voice.onText?("新话")
        XCTAssertEqual(client.text, "上一句话新话")
        XCTAssertEqual(markedText, "新话")
    }

    func testNewVoicePreservesActivePinyinComposition() {
        session.rawBuffer = "nihao"
        session.updateMarkedText()
        session.voiceDown()
        session.voice.onText?("新话")
        XCTAssertEqual(session.rawBuffer, "nihao")
        XCTAssertEqual(markedText, "nihao新话")
    }

    func testNewVoiceDropsExternallyClearedPendingRefinement() {
        session.refinePendingText = "旧精修原文"
        session.updateMarkedText()
        hostClearsComposition()
        session.voiceDown()
        XCTAssertFalse(client.text.contains("旧精修原文"))
        session.voice.onText?("新话")
        XCTAssertEqual(client.text, "新话")
    }

    func testUnknownMarkedRangeDoesNotDiscardActiveComposition() {
        session.rawBuffer = "nihao"
        session.updateMarkedText()
        client.reportsMarkedRange = false
        session.voiceDown()
        session.voice.onText?("新话")
        XCTAssertEqual(markedText, "nihao新话")
    }

    func testNewRecordingDropsHostClearedPendingFinalizationAndItsLateReply() async {
        await pendingFinalization()
        transport.began = nil
        hostClearsComposition()
        session.voiceDown()
        session.voice.onText?("新话")
        XCTAssertEqual(client.text, "新话")
        transport.complete("上一段迟到结果")
        await Task.yield()
        XCTAssertEqual(client.text, "新话")
    }

    func testUnavailableIMKRangeIsNotTreatedAsHostClearingText() {
        session.rawBuffer = "nihao"
        session.updateMarkedText()
        client.markedRangeUnavailable = true
        session.voiceDown()
        session.voice.onText?("新话")
        XCTAssertEqual(markedText, "nihao新话")
        XCTAssertEqual(session.rawBuffer, "nihao")
    }

    func testReviewHostClearDuringRecordingRejectsNextPreview() {
        session.voiceDown()
        session.voice.onText?("旧预览")
        hostClearsComposition()
        session.voice.onText?("迟到的旧预览")
        XCTAssertEqual(client.text, "")
        XCTAssertFalse(session.voice.isBusy)
    }

    func testReviewHostClearDuringFinalizationRejectsFinal() async {
        await pendingFinalization()
        hostClearsComposition()
        let delivered = expectation(description: "final callback delivered")
        let handler = session.voice.onResult
        session.voice.onResult = { result in handler?(result); delivered.fulfill() }
        transport.complete("迟到的最终结果")
        await fulfillment(of: [delivered], timeout: 1)
        XCTAssertEqual(client.text, "")
        XCTAssertEqual(session.confirmedText, "")
    }

    func testReviewHostCommitAfterExternalCommitDoesNotDuplicate() {
        session.appendVoiceSegment("已经发送的文字")
        client.marked = nil
        session.commitComposition(nil)
        XCTAssertEqual(client.text, "已经发送的文字")
    }

    func testReviewFocusLossAfterHostClearDoesNotResurrectVoice() {
        session.appendVoiceSegment("已经发送的文字")
        hostClearsComposition()
        session.deactivateServer(nil)
        XCTAssertEqual(client.text, "")
    }

    func testReviewTypingAfterHostClearDoesNotResurrectVoice() {
        session.appendVoiceSegment("已经发送的文字")
        hostClearsComposition()
        _ = session.handle(key(0, "a"), client: client)
        XCTAssertEqual(client.text, "a")
    }

    func testReviewVoiceContextExcludesCurrentPreedit() {
        client.text = "真正的前文"
        client.selection = NSRange(location: client.text.utf16.count, length: 0)
        session.appendVoiceSegment("确认段")
        session.refinePendingText = "本次识别原文"
        session.updateMarkedText()
        XCTAssertEqual(session.typingContext(), "真正的前文确认段")
    }

    func testReviewEmptyEditorDoesNotUsePreviousMessageAsVoiceContext() {
        session.recentCommitted = "上一条已经发送的消息"
        XCTAssertEqual(session.typingContext(), "")
    }

    func testExplicitlyRejectedSpeechDoesNotKeepHallucinatedPreview() async {
        await pendingFinalization()
        let delivered = expectation(description: "rejection delivered")
        let handler = session.voice.onResult
        session.voice.onResult = { result in handler?(result); delivered.fulfill() }
        transport.complete("", discardPreview: true)
        await fulfillment(of: [delivered], timeout: 1)
        XCTAssertEqual(client.text, "")
        XCTAssertEqual(session.confirmedText, "")
    }

    func testRejectedVoicePreservesExistingPinyin() async {
        session.rawBuffer = "nihao"
        session.updateMarkedText()
        let started = expectation(description: "started")
        transport.began = { started.fulfill() }
        session.voiceDown()
        await fulfillment(of: [started], timeout: 1)
        session.voice.onText?("幻觉文字")
        let finishing = expectation(description: "finishing")
        transport.finishing = { finishing.fulfill() }
        session.voiceUp()
        await fulfillment(of: [finishing], timeout: 1)
        let handler = session.voice.onResult
        let delivered = expectation(description: "delivered")
        session.voice.onResult = { handler?($0); delivered.fulfill() }
        transport.complete("", discardPreview: true)
        await fulfillment(of: [delivered], timeout: 1)
        XCTAssertEqual(client.text, "nihao")
    }

    private var refineConfig: PinyinLLMConfig {
        .init(apiBaseURL: "https://invalid.test", apiModel: "fixture", apiKey: "", enabledFuzzyRuleIDs: [])
    }

    func testRefinementCannotWriteAfterHostClearsEditor() async {
        let fixture = RefineFixture()
        session.refineProvider = { _, context, _, partial in await fixture.run(context, partial: partial) }
        let started = expectation(description: "refinement started")
        fixture.started = { started.fulfill() }
        session.startVoiceRefine("本次识别原文", config: refineConfig)
        let task = session.refineTask
        await fulfillment(of: [started], timeout: 1)
        XCTAssertNil(fixture.requests[0].context)
        hostClearsComposition()
        fixture.requests[0].reply.resume(returning: "不应重新出现的精修结果")
        await task?.value
        XCTAssertEqual(client.text, "")
        XCTAssertNil(session.refineID)
    }

    func testSameTextRefinementRejectsPreviousRequestsPartial() async {
        let fixture = RefineFixture()
        session.refineProvider = { _, context, _, partial in await fixture.run(context, partial: partial) }
        let firstStarted = expectation(description: "first refinement")
        fixture.started = { firstStarted.fulfill() }
        session.startVoiceRefine("同一句话", config: refineConfig)
        let first = session.refineTask
        await fulfillment(of: [firstStarted], timeout: 1)
        session.resetAll()
        let secondStarted = expectation(description: "second refinement")
        fixture.started = { secondStarted.fulfill() }
        session.startVoiceRefine("同一句话", config: refineConfig)
        let second = session.refineTask
        await fulfillment(of: [secondStarted], timeout: 1)
        fixture.requests[0].partial("上一轮迟到预览")
        let drained = expectation(description: "queued partial processed")
        DispatchQueue.main.async { drained.fulfill() }
        await fulfillment(of: [drained], timeout: 1)
        XCTAssertEqual(InputSession.voiceOverlayModel.liveTranscript, "同一句话")
        fixture.requests[0].reply.resume(returning: "上一轮最终结果")
        await first?.value
        XCTAssertEqual(session.refinePendingText, "同一句话")
        fixture.requests[1].reply.resume(returning: "新一轮结果")
        await second?.value
        XCTAssertEqual(client.text, "新一轮结果")
    }

    func testUnknownRangeStillAcceptsFinalResult() async {
        await pendingFinalization()
        client.reportsMarkedRange = false
        let delivered = expectation(description: "final delivered")
        let handler = session.voice.onResult
        session.voice.onResult = { handler?($0); delivered.fulfill() }
        transport.complete("有效的最终结果")
        await fulfillment(of: [delivered], timeout: 1)
        XCTAssertEqual(client.text, "有效的最终结果")
    }

    func testUnreadableContextStillFallsBackToRecentCommit() {
        client.selection = NSRange(location: NSNotFound, length: 0)
        session.recentCommitted = "有效前文"
        XCTAssertEqual(session.typingContext(), "有效前文")
    }

    func testLatePinyinConversionCannotRepaintClearedVoicePrefix() async {
        session.appendVoiceSegment("旧语音前缀")
        session.rawBuffer = "nihao"
        session.updateMarkedText()
        let started = expectation(description: "conversion started")
        var reply: CheckedContinuation<PinyinConversion?, Never>?
        session.conversionProvider = { _, _ in
            await withCheckedContinuation { reply = $0; started.fulfill() }
        }
        let task = Task { await session.convertNow("nihao", revision: session.revision) }
        await fulfillment(of: [started], timeout: 1)
        hostClearsComposition()
        reply?.resume(returning: .init(best: "你好"))
        await task.value
        XCTAssertEqual(client.text, "")
        XCTAssertEqual(session.confirmedText, "")
    }

    func testHostCommitDuringActiveRecordingPreservesSessionAndDeliversResult() async {
        let started = expectation(description: "voice started")
        transport.began = { started.fulfill() }
        session.voiceDown()
        await fulfillment(of: [started], timeout: 1)
        XCTAssertEqual(client.text, "🎤…")

        // 模拟微信在按住说话 400ms 时主动回调 commitComposition
        session.commitComposition(nil)
        XCTAssertTrue(session.voiceRecording, "Host commitComposition while key is held must not cancel recording")
        XCTAssertEqual(client.text, "", "Placeholder icon must not be committed as document text")

        // 录音继续：后续流式预览与松键定稿都能正常写入
        session.voice.onText?("微信说话测试")
        XCTAssertEqual(client.text, "微信说话测试")

        let finishing = expectation(description: "finalization entered")
        transport.finishing = { finishing.fulfill() }
        session.voiceUp()
        await fulfillment(of: [finishing], timeout: 1)

        let delivered = expectation(description: "final text delivered")
        client.onChange = { [weak self] text in
            if text == "微信说话最终结果" { self?.client.onChange = nil; delivered.fulfill() }
        }
        transport.complete("微信说话最终结果")
        await fulfillment(of: [delivered], timeout: 1)
        XCTAssertEqual(client.text, "微信说话最终结果")
        XCTAssertEqual(session.confirmedText, "微信说话最终结果")
    }

    func testVoiceStartDefersContextCaptureToAsyncUpdate() async {
        client.insertText("正在调试 DeepSeek 接口", replacementRange: NSRange(location: NSNotFound, length: 0))
        let started = expectation(description: "voice started")
        let updated = expectation(description: "context updated")
        transport.began = { started.fulfill() }
        transport.contextUpdated = { updated.fulfill() }

        session.voiceDown()
        await fulfillment(of: [started, updated], timeout: 1)

        XCTAssertNil(transport.lastStartConfig?.contextHint, "startSession must not block on screen context capture")
        XCTAssertNil(transport.lastStartConfig?.hotwords)
        XCTAssertTrue(transport.lastUpdatedContext?.contextHint?.contains("正在调试 DeepSeek 接口") == true)
        XCTAssertTrue(transport.lastUpdatedContext?.hotwords?.contains("DeepSeek") == true)
    }

}
