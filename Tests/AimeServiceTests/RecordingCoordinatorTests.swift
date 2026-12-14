import Foundation
import XCTest
import AimeASR
import AimeXPC

actor Gate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async { if opened { return }; await withCheckedContinuation { waiters.append($0) } }
    func isOpen() -> Bool { opened }
    func open() { opened = true; let values = waiters; waiters = []; values.forEach { $0.resume() } }
}

final class FakeSession: ASRSession {
    var onUpdate: (@MainActor (String) -> Void)?
    var onLevel: (@MainActor (Float) -> Void)?
    var onCaptureReady: (@MainActor (Bool) -> Void)?
    let started = Gate()
    let allowStart = Gate()
    let finishing = Gate()
    let allowFinish = Gate()
    let cancelled = Gate()
    func start(config: ASRSessionConfig) async throws { await started.open(); await allowStart.wait() }
    func finish() async throws -> ASRResult {
        await finishing.open(); await allowFinish.wait()
        return ASRResult(text: "你好", segments: nil)
    }
    func cancel() async { await cancelled.open() }
}

final class RecordingCoordinatorTests: XCTestCase {
    let config = ASRSessionConfig(backend: .qwen3ASR, localeID: "zh_CN", qwen3ModelID: "fixture")

    func testExclusiveOwnershipIncludesStartupAndFinalization() async throws {
        let coordinator = RecordingCoordinator()
        let session = FakeSession()
        let start = Task { await coordinator.start(owner: "ime", id: "1", config: config) { session } }
        await session.started.wait()
        let busy = await coordinator.start(owner: "app", id: "2", config: config) { FakeSession() }
        XCTAssertNotNil(busy)
        await session.allowStart.open()
        let error = await start.value
        XCTAssertNil(error)
        let finish = Task { try await coordinator.finish(owner: "ime", id: "1") }
        await session.finishing.wait()
        let stillBusy = await coordinator.start(owner: "app", id: "2", config: config) { FakeSession() }
        XCTAssertNotNil(stillBusy)
        await session.allowFinish.open()
        let result = try await finish.value
        XCTAssertEqual(result.text, "你好")
        let next = FakeSession()
        await next.allowStart.open()
        let nextError = await coordinator.start(owner: "app", id: "2", config: config) { next }
        XCTAssertNil(nextError)
        await coordinator.cancel(owner: "app")
    }

    func testDisconnectDuringColdStartCleansBeforeNextOwner() async {
        let coordinator = RecordingCoordinator()
        let session = FakeSession()
        let start = Task { await coordinator.start(owner: "ime", id: "1", config: config) { session } }
        await session.started.wait()
        let cancel = Task { await coordinator.cancel(owner: "ime") }
        await Task.yield()
        await session.allowStart.open()
        await cancel.value
        _ = await start.value
        await session.cancelled.wait()
        let next = FakeSession()
        await next.allowStart.open()
        let nextError = await coordinator.start(owner: "app", id: "2", config: config) { next }
        XCTAssertNil(nextError)
        await coordinator.cancel(owner: "app")
    }

    func testOldCancellationDoesNotCancelNewLease() async {
        let coordinator = RecordingCoordinator()
        let session = FakeSession()
        await session.allowStart.open()
        _ = await coordinator.start(owner: "ime", id: "2", config: config) { session }
        await coordinator.cancel(owner: "ime", id: "1")
        let busy = await coordinator.start(owner: "app", id: "3", config: config) { FakeSession() }
        XCTAssertNotNil(busy)
        await coordinator.cancel(owner: "ime", id: "2")
    }

    func testRequestCancellationIsPerOwnerAndIncludesExecutingWork() {
        let scheduler = RequestScheduler()
        let first = scheduler.begin(owner: "ime", id: "1", deadline: nil)
        let other = scheduler.begin(owner: "app", id: "1", deadline: nil)
        let second = scheduler.begin(owner: "ime", id: "2", deadline: nil)
        XCTAssertTrue(first.isCancelled)
        XCTAssertFalse(other.isCancelled)
        scheduler.cancel(owner: "ime", id: "1")
        XCTAssertFalse(second.isCancelled)
        scheduler.cancel(owner: "ime", id: "2")
        XCTAssertTrue(second.isCancelled)
        XCTAssertFalse(other.isCancelled)
        let expired = scheduler.begin(owner: "ime", id: "3", deadline: Date().addingTimeInterval(-1))
        XCTAssertTrue(expired.isCancelled)
    }
}

extension RecordingCoordinatorTests {
    func testCancellationArrivingBeforeStartupPreventsMicrophoneAcquisition() async {
        let coordinator = RecordingCoordinator()
        await coordinator.cancel(owner: "ime", id: "1")
        let error = await coordinator.start(owner: "ime", id: "1", config: config) {
            XCTFail("cancelled request must not create a recorder")
            return FakeSession()
        }
        XCTAssertNotNil(error)
    }
}
