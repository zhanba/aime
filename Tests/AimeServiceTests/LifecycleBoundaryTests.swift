import AimeObjCSupport
import XCTest
@testable import AimeASR

private final class StopDrivenSession: ASRSession {
    var onUpdate: (@MainActor (String) -> Void)?
    var onLevel: (@MainActor (Float) -> Void)?
    var onCaptureReady: (@MainActor (Bool) -> Void)?
    let finishing = Gate(), stopped = Gate(), allowCleanup = Gate()
    var waitForCleanup = false
    func start(config: ASRSessionConfig) async throws {}
    func finish() async throws -> ASRResult {
        await finishing.open()
        await stopped.wait() // OS operation requires explicit cancel, not Task.cancel.
        return .init(text: "late", segments: nil)
    }
    func cancel() async {
        await stopped.open()
        if waitForCleanup { await allowCleanup.wait() }
    }
}

final class LifecycleBoundaryTests: XCTestCase {
    let config = ASRSessionConfig(backend: .qwen3ASR, localeID: "zh_CN", qwen3ModelID: "fixture")

    func testDeadlineReturnsWithoutWaitingForUncooperativeWork() async {
        let gate = Gate()
        let returned = expectation(description: "deadline returned")
        let task = Task {
            do { try await withTimeout(seconds: 0.02) { await gate.wait() }; XCTFail("must time out") }
            catch { XCTAssertTrue(error is CancellationError) }
            returned.fulfill()
        }
        await fulfillment(of: [returned], timeout: 1)
        await gate.open() // release the intentionally uncooperative fake after the assertion
        await task.value
    }

    func testCancellationReturnsWithoutWaitingForWork() async {
        let entered = Gate(), release = Gate()
        let returned = expectation(description: "cancel returned")
        let task = Task {
            do {
                try await withTimeout(seconds: 10) { await entered.open(); await release.wait() }
                XCTFail("must cancel")
            } catch { XCTAssertTrue(error is CancellationError) }
            returned.fulfill()
        }
        await entered.wait()
        task.cancel()
        await fulfillment(of: [returned], timeout: 1)
        await release.open()
        await task.value
    }

    func testDeadlinePreservesSuccessAndError() async throws {
        let answer = try await withTimeout(seconds: 1) { 42 }
        XCTAssertEqual(answer, 42)
        enum Failure: Error { case expected }
        do { try await withTimeout(seconds: 1) { throw Failure.expected }; XCTFail() }
        catch { XCTAssertTrue(error is Failure) }
    }

    func testCancellationBeforeStartCannotAcquireCapture() throws {
        let lifetime = RecordingLifetime()
        lifetime.cancel {}
        XCTAssertThrowsError(try lifetime.withActive { XCTFail("must not start capture") })
    }

    func testCoordinatorCancelsBackendBeforeWaitingForFinishAndRetainsLeaseDuringCleanup() async {
        let coordinator = RecordingCoordinator()
        let session = StopDrivenSession()
        session.waitForCleanup = true
        _ = await coordinator.start(owner: "ime", id: "1", config: config) { session }
        let finish = Task { try? await coordinator.finish(owner: "ime", id: "1") }
        await session.finishing.wait()
        let stopped = expectation(description: "explicit stop reached")
        let observed = Task { await session.stopped.wait(); stopped.fulfill() }
        let cancel = Task { await coordinator.cancel(owner: "ime", id: "1") }
        await fulfillment(of: [stopped], timeout: 1)
        let busy = await coordinator.start(owner: "app", id: "2", config: config) { StopDrivenSession() }
        XCTAssertNotNil(busy)
        await session.stopped.open() // bounded cleanup even if a regression fails the expectation
        await session.allowCleanup.open()
        await cancel.value
        _ = await finish.value
        await observed.value
        let next = await coordinator.start(owner: "app", id: "2", config: config) { StopDrivenSession() }
        XCTAssertNil(next)
        await coordinator.cancel(owner: "app", id: "2")
    }

    @MainActor
    func testAppOperationCancelsBackendBeforeJoiningFinish() async {
        let session = StopDrivenSession()
        let operation = ASRSessionOperation()
        try? await operation.start(config: config) { session }.value
        let finishing = operation.finish()
        await session.finishing.wait()
        operation.cancel()
        let stopped = expectation(description: "app explicit stop reached")
        let observed = Task { await session.stopped.wait(); stopped.fulfill() }
        await fulfillment(of: [stopped], timeout: 1)
        await session.stopped.open()
        _ = await finishing.result
        await observed.value
    }

    func testObjCExceptionCatcherConvertsNSExceptionToError() {
        var caught: NSError?
        let ok = AimeCatchObjCException({
            NSException(name: .internalInconsistencyException, reason: "AVAudioNode format mismatch", userInfo: nil).raise()
        }, &caught)
        XCTAssertFalse(ok)
        XCTAssertNotNil(caught)
        XCTAssertTrue(caught?.localizedDescription.contains("AVAudioNode format mismatch") == true)

        var noError: NSError?
        let passed = AimeCatchObjCException({}, &noError)
        XCTAssertTrue(passed)
        XCTAssertNil(noError)
    }
}

final class OrderedInputBufferTests: XCTestCase {
    func testNewAudioCannotOvertakeStartupBuffers() async {
        let input = OrderedInputBuffer<Int>()
        let began = expectation(description: "old buffer is draining")
        let resume = DispatchSemaphore(value: 0)
        var sequence: [Int] = [] // only read after finish joins the serial queue
        input.append(1); input.append(2)
        input.activate { value in
            if value == 1 { began.fulfill(); _ = resume.wait(timeout: .now() + 2) }
            sequence.append(value)
        }
        await fulfillment(of: [began], timeout: 1)
        input.append(3)
        resume.signal()
        input.finish {}
        XCTAssertEqual(sequence, [1, 2, 3])
        input.append(4)
        input.activate { sequence.append($0) }
        input.finish { XCTFail("stream closes only once") }
        XCTAssertEqual(sequence, [1, 2, 3])
    }

    func testCancelledStartupNeverReplaysPendingAudio() {
        let input = OrderedInputBuffer<Int>()
        input.append(1)
        input.finish {}
        input.activate { _ in XCTFail("cancelled input must not be replayed") }
        input.append(2)
        input.finish {}
    }
}
