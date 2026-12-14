import AppKit
import SwiftUI

struct VoiceCaption: Equatable {
    enum Mode { case status, listening, speaking, holding }

    let text: String
    var label = ""
    var mode: Mode = .status
    var isTranscript: Bool { mode == .speaking || mode == .holding }
}

struct VoiceCaptionLayout {
    static let compact: CGFloat = 94
    static let expanded: CGFloat = 224
    static let height: CGFloat = 32
    static let inset: CGFloat = 10
    static let iconWidth: CGFloat = 16
    static let gap: CGFloat = 6
    static let font = NSFont.systemFont(ofSize: 13, weight: .medium)
    static let labelFont = NSFont.systemFont(ofSize: 12)

    private struct Motion {
        var from: CGFloat
        var to: CGFloat
        var start: TimeInterval = 0
        var duration: TimeInterval = 0
        var curve = UnitCurve.easeOut

        var end: TimeInterval { duration == 0 ? 0 : start + duration }

        func value(at time: TimeInterval) -> CGFloat {
            guard duration > 0, time < end else { return to }
            guard time > start else { return from }
            return from + (to - from) * curve.value(at: (time - start) / duration)
        }
    }

    private var shell = Motion(from: compact, to: compact)
    private var scroll = Motion(from: 0, to: 0)
    private(set) var caption = VoiceCaption(text: "")
    private var measuredText: CGFloat = 0
    private var chrome = 2 * inset + iconWidth + gap
    private var limit = expanded

    var animationEnd: TimeInterval { max(shell.end, scroll.end) }

    mutating func finishAnimation() {
        shell = Motion(from: shell.to, to: shell.to)
        scroll = Motion(from: scroll.to, to: scroll.to)
    }

    func geometry(at time: TimeInterval) -> (width: CGFloat, textWidth: CGFloat, offset: CGFloat) {
        let width = shell.value(at: time)
        return (width, max(0, width - chrome), width >= limit ? scroll.value(at: time) : 0)
    }

    mutating func update(_ input: VoiceCaption, available: CGFloat, at time: TimeInterval, reduceMotion: Bool) {
        var next = input
        if input.text.contains(where: { $0.isNewline || $0 == "\t" }) {
            next = VoiceCaption(text: input.text.split(whereSeparator: { $0.isNewline || $0 == "\t" }).joined(separator: " "),
                                label: input.label, mode: input.mode)
        }
        if next.text != caption.text { measuredText = Self.measure(next.text) }
        chrome = 2 * Self.inset + Self.iconWidth + Self.gap
        if !next.label.isEmpty { chrome += ceil(Self.measure(next.label, font: Self.labelFont)) + Self.gap }
        let needed = ceil(measuredText + chrome)
        let previousLimit = limit
        let old = geometry(at: time)
        limit = min(Self.expanded, max(0, available))
        let compact = min(Self.compact, limit)
        let held = caption.isTranscript ? min(shell.to, limit) : compact
        let target: CGFloat
        switch next.mode {
        case .status:    target = min(needed, limit)
        case .listening: target = compact
        case .speaking:  target = needed > held ? limit : held
        case .holding:
            let retained = caption.mode == .speaking ? old.width : (caption.isTranscript ? held : compact)
            target = min(limit, max(compact, needed, retained))
        }

        let immediate = reduceMotion || previousLimit != limit || caption.text.isEmpty
        if immediate || target != shell.to {
            let opening = next.mode == .speaking && target > old.width
            shell = Motion(from: old.width, to: target, start: time,
                           duration: immediate || old.width == target ? 0 : (opening ? 1.4 : 0.2),
                           curve: opening ? .bezier(startControlPoint: .init(x: 0.34, y: 0),
                                                    endControlPoint: .init(x: 0.26, y: 1)) : .easeOut)
        }

        let offset = next.isTranscript && target == limit ? max(0, measuredText - max(0, limit - chrome)) : 0
        if immediate || offset != scroll.to || (scroll.duration > 0 && shell.end > scroll.start) {
            // A partial can overflow before the glass finishes opening. Queue only
            // the latest tail position and let the same width motion finish.
            let animate = !immediate && next.isTranscript && (caption.isTranscript || shell.end > time)
                && offset > old.offset
            scroll = Motion(from: old.offset, to: offset, start: max(time, shell.end),
                            duration: animate ? 0.18 : 0)
        }
        caption = next
    }

    static func measure(_ text: String, font: NSFont = font) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: font]).width
    }
}
