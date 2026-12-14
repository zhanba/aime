import Foundation
import XCTest
import AimePinyin
import AimeXPC
@testable import AimeIME

private actor ResultGate<T> {
    private var value: T?
    private var continuation: CheckedContinuation<T, Never>?
    func wait() async -> T {
        if let value { return value }
        return await withCheckedContinuation { continuation = $0 }
    }
    func release(_ result: T) {
        value = result
        continuation?.resume(returning: result)
        continuation = nil
    }
}

private final class DelayedVoice: VoiceTransport {
    var callbacks = VoiceCallbacks()
    var onStart: (() -> Void)?
    let start = ResultGate<Bool>()
    let finish = ResultGate<String>()
    let finishEntered = ResultGate<Bool>()
    func startSession(configJSON: Data, sessionID: String, callbacks: VoiceCallbacks) async -> String? {
        self.callbacks = callbacks
        onStart?()
        _ = await start.wait()
        return nil
    }
    func finishSession(sessionID: String) async -> Result<ASRResult, AimeError> {
        await finishEntered.release(true)
        return .success(ASRResult(text: await finish.wait(), segments: nil))
    }
    // Deliberately ignores cancellation, like an already queued remote reply.
    func cancelSession(sessionID: String) {}
}

@MainActor
final class AsyncSessionTests: XCTestCase {
    let config = ASRSessionConfig(backend: .qwen3ASR, localeID: "zh_CN", qwen3ModelID: "fixture")

    func testReleaseDuringStartupWaitsBeforeFinish() async {
        let transport = DelayedVoice()
        let controller = VoiceSessionController(transport: transport)
        let delivered = expectation(description: "voice result")
        controller.onResult = { XCTAssertEqual($0.text, "你好"); delivered.fulfill() }
        controller.begin(config: config)
        controller.end()
        if case .finishing = controller.phase {} else { XCTFail("must be finishing") }
        await transport.start.release(true)
        _ = await transport.finishEntered.wait()
        await transport.finish.release("你好")
        await fulfillment(of: [delivered], timeout: 1)
        XCTAssertEqual(controller.phase, .idle)
    }

    func testCancelAfterReleaseRejectsLateTranscription() async {
        let transport = DelayedVoice()
        let controller = VoiceSessionController(transport: transport)
        var outputs: [String] = []
        controller.onResult = { outputs.append($0.text) }
        controller.begin(config: config)
        controller.end()
        await transport.start.release(true)
        _ = await transport.finishEntered.wait()
        controller.cancel() // deactivation/edit uses this same path
        await transport.finish.release("旧结果")
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertTrue(outputs.isEmpty)
        XCTAssertEqual(controller.phase, .idle)
    }

    func testPreviousStreamingCallbackCannotEnterNextRecording() async {
        let transport = DelayedVoice()
        let controller = VoiceSessionController(transport: transport)
        var outputs: [String] = []
        controller.onText = { outputs.append($0) }
        let firstStarted = expectation(description: "first startup")
        transport.onStart = { firstStarted.fulfill() }
        controller.begin(config: config)
        await fulfillment(of: [firstStarted], timeout: 1)
        let oldCallback = transport.callbacks.onUpdate
        await transport.start.release(true)
        controller.cancel()
        let secondStarted = expectation(description: "second startup")
        transport.onStart = { secondStarted.fulfill() }
        controller.begin(config: config)
        await fulfillment(of: [secondStarted], timeout: 1)
        oldCallback?("旧流式文本")
        transport.callbacks.onUpdate?("新文本")
        await transport.start.release(true)
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(outputs, ["新文本"])
        controller.cancel()
    }

    func testCancelledTranslationOfSameSourceCannotReplaceNewRequest() async {
        let controller = TranslationController()
        let first = ResultGate<TranslationResult>()
        let second = ResultGate<TranslationResult>()
        let started = expectation(description: "first started")
        controller.convert = { _, _, _ in started.fulfill(); return await first.wait() }
        var changes = 0
        let config = PinyinLLMConfig(apiBaseURL: "https://invalid.test", apiModel: "fixture", apiKey: "", enabledFuzzyRuleIDs: [])
        controller.start(source: "你好", context: nil, config: config) { _ in changes += 1 }
        await fulfillment(of: [started], timeout: 1)
        controller.cancel()
        controller.convert = { _, _, _ in await second.wait() }
        controller.start(source: "你好", context: nil, config: config) { _ in changes += 1 }
        await first.release(.init(best: "old"))
        await second.release(.init(best: "new"))
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(controller.result?.best, "new")
        XCTAssertEqual(changes, 1)
    }
}
