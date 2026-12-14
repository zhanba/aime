import AppKit
import XCTest
import AimeUI

final class ModifierKeyTrackerTests: XCTestCase {
    private func event(_ code: UInt16, _ flags: UInt) -> NSEvent {
        NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: .init(rawValue: flags), timestamp: 0,
            windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!
    }
    func testSingleAndBothSideReleaseWithNativeAndAggregateFlags() {
        for (key, left, flag, leftMask, rightMask): (ModifierKeyTracker.Key, UInt16, UInt, UInt, UInt) in [
            (.rightOption, 58, NSEvent.ModifierFlags.option.rawValue, 0x20, 0x40),
            (.rightCommand, 55, NSEvent.ModifierFlags.command.rawValue, 0x08, 0x10)
        ] {
            for native in [false, true] {
                for both in [false, true] {
                    var state = ModifierKeyTracker()
                    let right = native ? rightMask : 0, other = native ? leftMask : 0
                    XCTAssertEqual(state.update(event(key.rawValue, flag | right), key: key), .pressed)
                    if both { XCTAssertNil(state.update(event(left, flag | right | other), key: key)) }
                    let waitsForBoth = both && !native
                    XCTAssertEqual(state.update(event(key.rawValue, both ? flag | other : 0), key: key), waitsForBoth ? nil : .released)
                    if both { XCTAssertEqual(state.update(event(left, 0), key: key), waitsForBoth ? .released : nil) }
                    XCTAssertFalse(state.isHeld)
                }
            }
        }
    }
    func testOppositeSideCannotStartGestureAndFnUsesItsOwnFlag() {
        var state = ModifierKeyTracker()
        XCTAssertNil(state.update(event(58, NSEvent.ModifierFlags.option.rawValue | 0x20), key: .rightOption))
        XCTAssertEqual(state.update(event(63, NSEvent.ModifierFlags.function.rawValue), key: .fn), .pressed)
        XCTAssertNil(state.update(event(56, NSEvent.ModifierFlags.function.rawValue | NSEvent.ModifierFlags.shift.rawValue), key: .fn))
        XCTAssertEqual(state.update(event(63, 0), key: .fn), .released)
    }
    func testRepeatedForwardedPressDoesNotReleaseWhilePhysicalKeyIsHeld() {
        for (key, flag, mask): (ModifierKeyTracker.Key, UInt, UInt) in [
            (.rightOption, NSEvent.ModifierFlags.option.rawValue, 0x40),
            (.rightCommand, NSEvent.ModifierFlags.command.rawValue, 0x10)
        ] {
            for initialMask in [UInt(0), mask] {
                var state = ModifierKeyTracker()
                XCTAssertEqual(state.update(event(key.rawValue, flag | initialMask), key: key), .pressed)
                for _ in 0..<4 {
                    XCTAssertNil(state.update(event(key.rawValue, flag), key: key))
                    XCTAssertTrue(state.isHeld)
                }
                XCTAssertEqual(state.update(event(key.rawValue, 0), key: key), .released)
                XCTAssertNil(state.update(event(key.rawValue, 0), key: key))
            }
        }
    }

    func testAmbiguousReleaseWaitsForAggregateClearInsteadOfGuessing() {
        for (key, left, flag): (ModifierKeyTracker.Key, UInt16, UInt) in [
            (.rightOption, 58, NSEvent.ModifierFlags.option.rawValue),
            (.rightCommand, 55, NSEvent.ModifierFlags.command.rawValue)
        ] {
            var state = ModifierKeyTracker()
            XCTAssertEqual(state.update(event(key.rawValue, flag), key: key), .pressed)
            XCTAssertNil(state.update(event(left, flag), key: key))
            for _ in 0..<3 { XCTAssertNil(state.update(event(key.rawValue, flag), key: key)) }
            XCTAssertTrue(state.isHeld)
            XCTAssertEqual(state.update(event(left, 0), key: key), .released)
            XCTAssertNil(state.update(event(left, 0), key: key))
            XCTAssertFalse(state.isHeld)
        }
    }

    func testAggregateOnlyPressStartsWithNoPhysicalStateProvider() {
        var state = ModifierKeyTracker()
        XCTAssertEqual(state.update(event(61, NSEvent.ModifierFlags.option.rawValue), key: .rightOption), .pressed)
        XCTAssertEqual(state.update(event(61, 0), key: .rightOption), .released)
    }

    func testNativeFlagsReleaseRightWhileLeftRemainsHeld() {
        var state = ModifierKeyTracker()
        let flag = NSEvent.ModifierFlags.option.rawValue
        XCTAssertEqual(state.update(event(61, flag | 0x40), key: .rightOption), .pressed)
        XCTAssertNil(state.update(event(61, flag | 0x40), key: .rightOption))
        XCTAssertEqual(state.update(event(61, flag | 0x20), key: .rightOption), .released)
    }

}
