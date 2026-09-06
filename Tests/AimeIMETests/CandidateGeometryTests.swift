import AppKit
import XCTest
@testable import AimeIME

final class CandidateGeometryTests: XCTestCase {
    func testCaretIndexIsRelativeToCompositionAfterExistingText() {
        XCTAssertEqual(CandidateGeometry.characterIndex(
            selection: NSRange(location: 125, length: 0),
            marked: NSRange(location: 120, length: 5)), 5)
        XCTAssertEqual(CandidateGeometry.characterIndex(
            selection: NSRange(location: 122, length: 0),
            marked: NSRange(location: 120, length: 5)), 2)
    }

    func testMissingCompositionOrSelectionUsesCurrentSelection() {
        XCTAssertEqual(CandidateGeometry.characterIndex(
            selection: NSRange(location: 125, length: 0),
            marked: NSRange(location: NSNotFound, length: 0)), 0)
        XCTAssertEqual(CandidateGeometry.characterIndex(
            selection: NSRange(location: NSNotFound, length: 0),
            marked: NSRange(location: 120, length: 5)), 0)
    }

    func testZeroWidthCaretChoosesExternalDisplay() {
        let frames = [NSRect(x: 0, y: 0, width: 1440, height: 900),
                      NSRect(x: -1920, y: -200, width: 1920, height: 1080)]
        let caret = NSRect(x: -800, y: 300, width: 0, height: 20)
        XCTAssertEqual(CandidateGeometry.screenIndex(for: caret, frames: frames), 1)
        XCTAssertEqual(CandidateGeometry.origin(near: caret,
            panelSize: NSSize(width: 400, height: 40), visibleFrame: frames[1]),
            NSPoint(x: -800, y: 254))
    }

    func testPanelFlipsAboveCaretNearBottomAndStaysInsideRightEdge() {
        XCTAssertEqual(CandidateGeometry.origin(
            near: NSRect(x: 980, y: 45, width: 1, height: 20),
            panelSize: NSSize(width: 400, height: 40),
            visibleFrame: NSRect(x: 0, y: 0, width: 1000, height: 800)),
            NSPoint(x: 596, y: 71))
    }

    func testInvalidCaretUsesFiniteFallback() {
        for caret in [NSRect.zero, NSRect(x: CGFloat.nan, y: 20, width: 1, height: 20)] {
            XCTAssertFalse(CandidateGeometry.isValidCaret(caret))
            XCTAssertEqual(CandidateGeometry.origin(near: caret,
                panelSize: NSSize(width: 400, height: 40),
                visibleFrame: NSRect(x: 0, y: 0, width: 1000, height: 800)),
                NSPoint(x: 40, y: 80))
        }
    }
}
