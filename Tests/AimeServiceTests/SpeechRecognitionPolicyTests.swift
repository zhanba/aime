import XCTest
@testable import AimeASR

final class SpeechRecognitionPolicyTests: XCTestCase {
    func testSilenceNeverReachesTranscriber() async throws {
        let result = try await Qwen3ASRSession.recognizeSpeech(
            samples: [Float](repeating: 0, count: 16000), trim: { _ in nil },
            transcribe: { _ in XCTFail("silence must not reach ASR"); return "上一句话" })
        XCTAssertEqual(result.text, "")
        XCTAssertEqual(result.discardPreview, true)
    }

    func testShortGestureSkipsVADAndTranscription() async throws {
        let result = try await Qwen3ASRSession.recognizeSpeech(
            samples: [0], trim: { _ in XCTFail("too short"); return nil },
            transcribe: { _ in XCTFail("too short"); return "" })
        XCTAssertEqual(result.discardPreview, true)
    }

    func testOnlyTrimmedSpeechReachesRecognition() async throws {
        let speech = [Float](repeating: 0.1, count: 16000)
        let result = try await Qwen3ASRSession.recognizeSpeech(
            samples: [Float](repeating: 0, count: 32000), trim: { _ in speech },
            transcribe: { XCTAssertEqual($0, speech); return "你好" })
        XCTAssertEqual(result.text, "你好")
        XCTAssertEqual(result.discardPreview, false)
    }

    func testRejectedHallucinationCannotFallBackToPreview() async throws {
        let result = try await Qwen3ASRSession.recognizeSpeech(
            samples: [Float](repeating: 0.1, count: 16000), trim: { $0 },
            transcribe: { _ in String(repeating: "旧内容", count: 30) })
        XCTAssertEqual(result.text, "")
        XCTAssertEqual(result.discardPreview, true)
    }

    func testResultRejectionSurvivesXPCJSONRoundTrip() throws {
        let data = try JSONEncoder().encode(ASRResult(text: "", segments: nil, discardPreview: true))
        XCTAssertEqual(try JSONDecoder().decode(ASRResult.self, from: data).discardPreview, true)
        let legacy = Data(#"{"text":"","segments":null}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(ASRResult.self, from: legacy).discardPreview)
    }

    func testStreamingRepetitionLoopDetectorCatchesCyclesWithoutFalsePositives() {
        XCTAssertTrue(Qwen3StreamingTranscriber.hasTrailingRepetitionLoop([1, 2, 3, 5, 5, 5]))
        XCTAssertTrue(Qwen3StreamingTranscriber.hasTrailingRepetitionLoop([9, 10, 11, 10, 11, 10, 11]))
        XCTAssertTrue(Qwen3StreamingTranscriber.hasTrailingRepetitionLoop([7, 1, 2, 3, 1, 2, 3, 1, 2, 3]))
        XCTAssertFalse(Qwen3StreamingTranscriber.hasTrailingRepetitionLoop([1, 2, 3, 4, 5, 6]))
        XCTAssertFalse(Qwen3StreamingTranscriber.hasTrailingRepetitionLoop([10, 11, 10, 11]))
    }

    func testRejectedPreviewTriggersRollbackCallback() async throws {
        var rolledBack = false
        let result = try await Qwen3ASRSession.recognizeSpeech(
            samples: [Float](repeating: 0.1, count: 16000),
            trim: { $0 },
            transcribe: { _ in String(repeating: "复读词", count: 20) },
            onRejected: { rolledBack = true }
        )
        XCTAssertTrue(rolledBack)
        XCTAssertEqual(result.text, "")
        XCTAssertEqual(result.discardPreview, true)
    }

    func testRejectedFinalRetriesFreshWithoutPrefix() async throws {
        var retried = false
        let result = try await Qwen3ASRSession.recognizeSpeech(
            samples: [Float](repeating: 0.1, count: 16000),
            trim: { $0 },
            transcribe: { _ in String(repeating: "幻觉前缀", count: 20) },
            retryFresh: { _ in
                retried = true
                return "正常识别出来的句子"
            }
        )
        XCTAssertTrue(retried)
        XCTAssertEqual(result.text, "正常识别出来的句子")
        XCTAssertEqual(result.discardPreview, false)
    }
}
