import AppKit
import SwiftUI
import XCTest
@testable import AimeUI

final class VoiceOverlayLayoutTests: XCTestCase {
    @MainActor
    func testRenderedGlassAndCaptionsStayCenteredAcrossPhases() async throws {
        _ = NSApplication.shared
        let model = VoiceOverlayModel()
        var lines: [CGRect] = []
        let pill = VoicePill(state: model)
            .overlayPreferenceValue(Text.LayoutKey.self) { layouts in
                GeometryReader { geometry in
                    lines = layouts.flatMap { text in
                        let origin = geometry[text.origin]
                        return text.layout.map { $0.typographicBounds.rect.offsetBy(dx: origin.x, dy: origin.y) }
                    }
                    return Color.clear
                }
            }
        let host = NSHostingView(rootView: pill)
        host.sizingOptions = []
        let bounds = NSRect(x: 0, y: 0, width: 224, height: 32)
        let window = NSPanel(contentRect: bounds, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.contentView = host
        window.ignoresMouseEvents = true
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        let longText = String(repeating: "把会议时间发给大家。", count: 25)
        let states: [(VoicePhase, Bool, String, CGFloat)] = [
            (.recording, false, "", 94), (.recording, true, "", 94),
            (.recording, true, "明天下午", 94), (.recording, true, longText, 224),
            (.recording, true, "修正", 224), (.transcribing, true, "修正", 224),
            (.refining, true, longText, 224),
            (.done, false, "", 42 + ceil(VoiceCaptionLayout.measure("已用识别原文"))),
            (.noSpeech, false, "", 42 + ceil(VoiceCaptionLayout.measure("未听到语音"))),
            (.failed("麦克风不可用"), false, "", 42 + ceil(VoiceCaptionLayout.measure("麦克风不可用"))),
        ]
        for (phase, ready, text, width) in states {
            model.phase = phase
            model.captureReady = ready
            model.liveTranscript = text
            host.layoutSubtreeIfNeeded()
            let material = try XCTUnwrap(findMaterial(in: host))
            let deadline = CACurrentMediaTime() + 2.5
            while CACurrentMediaTime() < deadline {
                let glass = host.convert(material.bounds, from: material)
                let tailVisible = text.isEmpty || (lines.last?.maxX ?? .infinity) <= glass.maxX - 9
                if abs(glass.width - width) < 0.01 && tailVisible { break }
                try await Task.sleep(for: .milliseconds(20))
                host.layoutSubtreeIfNeeded()
            }
            host.layoutSubtreeIfNeeded()
            let rect = host.convert(material.bounds, from: material)
            XCTAssertEqual(rect, NSRect(x: (224 - width) / 2, y: 0, width: width, height: 32), "phase: \(phase)")
            XCTAssertFalse(lines.isEmpty)
            for line in lines {
                XCTAssertEqual(line.midY, bounds.midY, accuracy: 1, "phase: \(phase)")
            }
            if !text.isEmpty && phase != .refining {
                let end = try XCTUnwrap(lines.last).maxX
                XCTAssertLessThanOrEqual(end, rect.maxX - 9, "Latest words must be visible")
                XCTAssertGreaterThan(end, rect.minX + 31, "Latest words must be inside the caption")
            }
        }
    }

    func testPartialsShareAnOpeningCurveAndOnlyScrollAfterItFinishes() {
        var layout = VoiceCaptionLayout()
        layout.update(.init(text: "正在听", mode: .listening), available: 224, at: 0, reduceMotion: false)
        layout.update(.init(text: "明天下午", mode: .speaking), available: 224, at: 1, reduceMotion: false)
        XCTAssertEqual(layout.geometry(at: 1).width, 94)
        layout.update(.init(text: "明天下午三点", mode: .speaking), available: 224, at: 2, reduceMotion: false)
        let initialMotion = layout
        let text = "明天下午三点，我们一起过一下设计稿"
        layout.update(.init(text: text, mode: .speaking), available: 224, at: 2.4, reduceMotion: false)
        for time in stride(from: 2.4, to: 3.4, by: 1.0 / 60) {
            let frame = layout.geometry(at: time)
            XCTAssertEqual(frame.width, initialMotion.geometry(at: time).width)
            XCTAssertGreaterThan(frame.width, 94)
            XCTAssertEqual(frame.offset, 0)
        }
        XCTAssertEqual(layout.geometry(at: 3.4).width, 224)
        XCTAssertEqual(layout.geometry(at: 3.4).offset, 0)
        let scrolling = layout.geometry(at: 3.49), settled = layout.geometry(at: 3.59)
        XCTAssertGreaterThan(scrolling.offset, 0)
        XCTAssertLessThan(scrolling.offset, settled.offset)
        XCTAssertEqual(VoiceCaptionLayout.measure(text) - settled.offset, settled.textWidth, accuracy: 0.01)
    }

    func testPauseDuringOpeningThenResumeAndRelease() {
        var layout = VoiceCaptionLayout()
        layout.update(.init(text: "正在听", mode: .listening), available: 224, at: 0, reduceMotion: false)
        let words = "明天下午三点"
        layout.update(.init(text: words, mode: .speaking), available: 224, at: 1, reduceMotion: false)
        layout.update(.init(text: words, mode: .holding), available: 224, at: 1.2, reduceMotion: false)
        let paused = layout.geometry(at: 3)
        XCTAssertEqual(paused.width, ceil(VoiceCaptionLayout.measure(words)) + 42)
        XCTAssertEqual(paused.offset, 0)
        layout.update(.init(text: words, mode: .speaking), available: 224, at: 3, reduceMotion: false)
        XCTAssertEqual(layout.geometry(at: 5).width, paused.width)
        let more = words + "我们一起看"
        layout.update(.init(text: more, mode: .speaking), available: 224, at: 5, reduceMotion: false)
        layout.update(.init(text: more, mode: .holding), available: 224, at: 5.1, reduceMotion: false)
        XCTAssertEqual(layout.geometry(at: 7).width, ceil(VoiceCaptionLayout.measure(more)) + 42)
    }

    func testMinuteOfRollingTextReducedMotionAndAShorterRevision() {
        var layout = VoiceCaptionLayout()
        var text = ""
        for char in String(repeating: "我们一起看一下设计稿，再确认上线时间。", count: 16) {
            text.append(char)
            layout.update(.init(text: text, mode: .speaking), available: 178, at: 0, reduceMotion: true)
            let frame = layout.geometry(at: 0)
            XCTAssertEqual(layout.caption.text, text)
            XCTAssertEqual(frame.offset, max(0, VoiceCaptionLayout.measure(text) - frame.textWidth))
        }
        XCTAssertEqual(layout.geometry(at: 0).width, 178)
        layout.update(.init(text: "修正\n后的文字", mode: .speaking), available: 178, at: 1, reduceMotion: false)
        XCTAssertEqual(layout.geometry(at: 1).offset, 0)
        XCTAssertEqual(layout.caption.text, "修正 后的文字")
        layout.update(.init(text: "未听到语音"), available: 178, at: 2, reduceMotion: false)
        XCTAssertEqual(layout.geometry(at: 3).width, ceil(VoiceCaptionLayout.measure("未听到语音")) + 42)
    }

    @MainActor
    private func findMaterial(in view: NSView) -> NSGlassEffectView? {
        if let material = view as? NSGlassEffectView { return material }
        return view.subviews.compactMap { findMaterial(in: $0) }.first
    }
}
