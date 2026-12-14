import XCTest
import AimeASR
@testable import AimeXPC

private final class FakeDaemon: NSObject, AimeDaemonXPC {
    private let lock = NSLock()
    private var log: [(String, String)] = []
    var events: [(String, String)] { lock.withLock { log } }
    private func record(_ action: String, _ id: String) { lock.withLock { log.append((action, id)) } }
    func ping(reply: @escaping (String) -> Void) { reply("aime-daemon protocol=\(aimeDaemonProtocolVersion) fixture") }
    func prepare(configJSON: Data, reply: @escaping (String?) -> Void) { reply(nil) }
    func startSession(configJSON: Data, sessionID: String, reply: @escaping (String?) -> Void) {
        record("start", sessionID); reply(nil)
    }
    func updateSessionContext(sessionID: String, contextJSON: Data) { record("context", sessionID) }
    func finishSession(sessionID: String, reply: @escaping (Data?, String?) -> Void) {
        record("finish", sessionID)
        reply(try! JSONEncoder().encode(ASRResult(text: "你好", segments: nil)), nil)
    }
    func cancelSession(sessionID: String) { record("cancel", sessionID) }
    func convertPinyin(requestJSON: Data, reply: @escaping (String?, String?) -> Void) { reply(nil, nil) }
    func convertPinyinTopK(requestJSON: Data, reply: @escaping (Data?, String?) -> Void) { reply(nil, nil) }
    func cancelPinyin(requestID: String) {}
}

final class DaemonClientSessionTests: XCTestCase {
    let config = ASRSessionConfig(backend: .qwen3ASR, localeID: "zh_CN", qwen3ModelID: "fixture")

    func testCancellingUnstartedProxyDoesNotCancelCurrentRecording() async throws {
        let daemon = FakeDaemon()
        let shared = DaemonClient(remote: daemon)
        let old = XPCProxySession(client: shared), current = XPCProxySession(client: shared)
        try await current.start(config: config)
        await old.cancel()
        _ = await shared.ping() // drain queued cancellation commands
        XCTAssertEqual(daemon.events.map { $0.0 }, ["start"])
        do { try await old.start(config: config); XCTFail("cancelled proxy must stay cancelled") }
        catch { XCTAssertTrue(error is CancellationError) }
        let result = try await current.finish()
        XCTAssertEqual(result.text, "你好")
    }

    func testOldProxyFinishAndCancelCannotTargetNewSession() async throws {
        let daemon = FakeDaemon()
        let client = DaemonClient(remote: daemon)
        let old = XPCProxySession(client: client), current = XPCProxySession(client: client)
        try await old.start(config: config)
        try await current.start(config: config)
        let ids = daemon.events.filter { $0.0 == "start" }.map { $0.1 }
        do { _ = try await old.finish(); XCTFail("old finish must fail") } catch { }
        await old.cancel()
        _ = await client.ping()
        XCTAssertFalse(daemon.events.contains { $0.0 == "cancel" && $0.1 == ids[1] })
        _ = try await current.finish()
        XCTAssertEqual(daemon.events.filter { $0.0 == "finish" }.map { $0.1 }, [ids[1]])
    }

    func testCallbackBundleIsBoundToIDAcrossConcurrentReplacement() async {
        let client = DaemonClient(remote: FakeDaemon())
        let lock = NSLock()
        var mismatches = 0
        let deliveries = DispatchGroup()
        for n in 0..<100 {
            let id = String(n)
            let callbacks = VoiceCallbacks(
                onUpdate: { text in if text != id { lock.withLock { mismatches += 1 } } },
                onLevel: { value in if value != Float(n) { lock.withLock { mismatches += 1 } } },
                onCaptureReady: { value in if value != n.isMultiple(of: 2) { lock.withLock { mismatches += 1 } } }
            )
            _ = await client.startSession(configJSON: Data(), sessionID: id, callbacks: callbacks)
            let oldID = String(n - 1)
            deliveries.enter()
            DispatchQueue.global().async {
                defer { deliveries.leave() }
                client.transcriptUpdate(oldID, sessionID: oldID)
                client.audioLevel(Float(n - 1), sessionID: oldID)
                client.captureReady((n - 1).isMultiple(of: 2), sessionID: oldID)
            }
            client.transcriptUpdate(id, sessionID: id)
            client.audioLevel(Float(n), sessionID: id)
            client.captureReady(n.isMultiple(of: 2), sessionID: id)
        }
        XCTAssertEqual(deliveries.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(lock.withLock { mismatches }, 0)
    }

    func testUpdateContextForwardsOnlyForActiveSession() async throws {
        let daemon = FakeDaemon()
        let client = DaemonClient(remote: daemon)
        let old = XPCProxySession(client: client), current = XPCProxySession(client: client)
        try await old.start(config: config)
        try await current.start(config: config)
        let ids = daemon.events.filter { $0.0 == "start" }.map { $0.1 }
        old.updateContext(contextHint: "stale", hotwords: ["old"])
        current.updateContext(contextHint: "fresh", hotwords: ["new"])
        _ = await client.ping()
        XCTAssertEqual(daemon.events.filter { $0.0 == "context" }.map { $0.1 }, [ids[1]])
        _ = try await current.finish()
    }

    func testExportedCallbacksDoNotRetainClient() {
        var client: DaemonClient? = DaemonClient(remote: FakeDaemon())
        final class WeakBox { weak var value: DaemonClient? }
        let box = WeakBox()
        box.value = client
        let exported = WeakDaemonCallbacks(client!)
        client = nil
        XCTAssertNil(box.value)
        exported.transcriptUpdate("late", sessionID: "old")
        exported.captureReady(false, sessionID: "old")
    }
}
