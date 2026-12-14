import XCTest
import AimeASR

private final class PreparingBackend: ASRBackend {
    let id = ASRBackendID.qwen3ASR
    var onProgress: ((String?) -> Void)?
    let entered = Gate(), release = Gate()
    var fails = false
    func prepareModel(config: ASRSessionConfig) async throws {
        await entered.open(); await release.wait()
        if fails { throw AimeError.transcriberNotReady }
    }
    func makeSession() -> ASRSession { FakeSession() }
}

@MainActor
final class ModelPreparationTests: XCTestCase {
    let config = ASRSessionConfig(backend: .qwen3ASR, localeID: "zh_CN", qwen3ModelID: "fixture")

    func testOldPreparationAndProgressCannotOverwriteLatestModel() async {
        let controller = ModelPreparationController()
        let first = PreparingBackend(), second = PreparingBackend()
        first.fails = true
        let old = controller.begin(config: config) { first }
        await first.entered.wait()
        let oldProgress = first.onProgress
        let current = controller.begin(config: config) { second }
        await second.entered.wait()
        var progress: [String] = []
        controller.onProgress = { if let value = $0 { progress.append(value) } }
        oldProgress?("obsolete")
        await first.release.open()
        await old.value
        XCTAssertEqual(controller.state, .preparing)
        await second.release.open()
        await current.value
        XCTAssertEqual(controller.state, .ready)
        XCTAssertTrue(progress.isEmpty)
    }

    func testPreparationWhileRecordingDoesNotOwnTheGesture() async throws {
        let preparation = ModelPreparationController()
        let backend = PreparingBackend(), recorder = FakeSession()
        let lookup = Gate(), resolve = Gate()
        let task = preparation.begin(config: config) { await lookup.open(); await resolve.wait(); return backend }
        await lookup.wait()
        let recording = ASRSessionOperation()
        let startup = recording.start(config: config) { recorder }
        await recorder.started.wait()
        await recorder.allowStart.open()
        try await startup.value
        await resolve.open()
        await backend.entered.wait()
        XCTAssertTrue(recording.isRecording)
        let finished = recording.finish()
        await recorder.finishing.wait()
        await recorder.allowFinish.open()
        let result = try await finished.value
        XCTAssertNotNil(result)
        await backend.release.open()
        await task.value
        XCTAssertEqual(preparation.state, .ready)
    }
}
