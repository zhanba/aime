import AppKit

/// IMK 的组合区索引与 AppKit 屏幕坐标；独立于窗口，便于回归测试。
public enum CandidateGeometry {
    public static func characterIndex(selection: NSRange, marked: NSRange) -> Int {
        guard marked.location != NSNotFound, marked.length > 0,
              selection.location != NSNotFound, selection.location >= marked.location else { return 0 }
        return min(selection.location - marked.location, marked.length)
    }

    public static func isValidCaret(_ rect: NSRect) -> Bool {
        rect.origin.x.isFinite && rect.origin.y.isFinite
            && rect.width.isFinite && rect.height.isFinite
            && rect.width >= 0 && rect.height > 0
    }

    static func screenIndex(for caret: NSRect, frames: [NSRect]) -> Int? {
        guard isValidCaret(caret) else { return nil }
        // caret 可以是零宽矩形，intersects 会将它误判为不在任何屏幕上。
        let point = NSPoint(x: caret.minX, y: caret.midY)
        return frames.firstIndex { $0.contains(point) }
            ?? frames.firstIndex { $0.intersects(caret) }
    }

    static func origin(near caret: NSRect, panelSize: NSSize, visibleFrame: NSRect) -> NSPoint {
        let safe = visibleFrame.insetBy(dx: 4, dy: 4)
        var point = isValidCaret(caret)
            ? NSPoint(x: caret.minX, y: caret.minY - panelSize.height - 6)
            : NSPoint(x: visibleFrame.minX + 40, y: visibleFrame.minY + 80)
        if isValidCaret(caret), point.y < safe.minY {
            point.y = caret.maxY + 6
        }
        point.x = max(safe.minX, min(point.x, safe.maxX - panelSize.width))
        point.y = max(safe.minY, min(point.y, safe.maxY - panelSize.height))
        return point
    }
}
