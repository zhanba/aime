import XCTest
import AimeASR

@MainActor
final class ASRSessionOperationTests: XCTestCase {
    let config = ASRSessionConfig(backend: .qwen3ASR, localeID: "zh_CN", qwen3ModelID: "fixture")

    func testKeyUpWhileResolvingBackendNeverStartsMicrophone() async throws {
        let entered = Gate(), resolve = Gate()
        let recorder = FakeSession()
        let operation = ASRSessionOperation()
        let start = operation.start(config: config) {
            await entered.open()
            await resolve.wait()
            return recorder
        }
        await entered.wait()
        let finish = operation.finish() // same synchronous key-up path as AppState
        await resolve.open()
        _ = await start.result
        let result = try await finish.value
        XCTAssertNil(result)
        let started = await recorder.started.isOpen()
        let cancelled = await recorder.cancelled.isOpen()
        XCTAssertFalse(started)
        XCTAssertFalse(cancelled, "An unstarted proxy must not cancel a different gesture")
    }

    func testKeyUpDuringAcquiredSessionStartupWaitsForStart() async throws {
        let recorder = FakeSession()
        let operation = ASRSessionOperation()
        operation.start(config: config) { recorder }
        await recorder.started.wait()
        let finish = operation.finish()
        let prematurelyFinishing = await recorder.finishing.isOpen()
        XCTAssertFalse(prematurelyFinishing)
        await recorder.allowStart.open()
        await recorder.finishing.wait()
        await recorder.allowFinish.open()
        let result = try await finish.value
        XCTAssertEqual(result?.text, "你好")
    }

    func testCancelDuringFinishRejectsResultAndLateCallbacks() async {
        let recorder = FakeSession()
        let operation = ASRSessionOperation()
        var updates: [String] = []
        operation.onUpdate = { updates.append($0) }
        operation.start(config: config) { recorder }
        await recorder.started.wait()
        await recorder.allowStart.open()
        let finish = operation.finish()
        await recorder.finishing.wait()
        operation.cancel()
        recorder.onUpdate?("旧结果")
        await recorder.allowFinish.open()
        do { _ = try await finish.value; XCTFail("cancelled result must not be delivered") }
        catch { XCTAssertTrue(error is CancellationError) }
        await recorder.cancelled.wait()
        XCTAssertTrue(updates.isEmpty)
    }

    func testCancelledResolutionCannotAffectNextGesture() async throws {
        let entered = Gate(), resolve = Gate()
        let first = ASRSessionOperation(), second = ASRSessionOperation()
        let old = FakeSession(), current = FakeSession()
        let oldStart = first.start(config: config) {
            await entered.open(); await resolve.wait(); return old
        }
        await entered.wait()
        first.cancel()
        let newStart = second.start(config: config) { current }
        await current.started.wait()
        await current.allowStart.open()
        try await newStart.value
        await resolve.open()
        _ = await oldStart.result
        let currentCancelled = await current.cancelled.isOpen()
        let oldStarted = await old.started.isOpen()
        XCTAssertFalse(currentCancelled)
        XCTAssertFalse(oldStarted)
        second.cancel()
        await current.cancelled.wait()
    }
}
