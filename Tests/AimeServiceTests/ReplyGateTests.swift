import XCTest
@testable import AimeXPC

final class ReplyGateTests: XCTestCase {
    func testCancellationBeforeContinuationInstallationReturnsImmediately() async {
        let gate = ReplyGate<String>(onCancel: {})
        gate.cancel()
        let value = await withCheckedContinuation { gate.install($0) }
        XCTAssertNil(value)
        gate.finish("late")
    }

    func testConcurrentReplyAndCancellationResumeExactlyOnce() async {
        for _ in 0..<100 {
            let gate = ReplyGate<String>(onCancel: {})
            let result: String? = await withCheckedContinuation { continuation in
                gate.install(continuation)
                DispatchQueue.global().async { gate.cancel() }
                DispatchQueue.global().async { gate.finish("reply") }
            }
            XCTAssertTrue(result == nil || result == "reply")
            XCTAssertFalse(gate.isPending)
        }
    }
}
