import AppKit

/// Shared by the app monitor and IME. Aggregate flags cannot distinguish the two sides.
public struct ModifierKeyTracker {
    public enum Key: UInt16 { case rightOption = 61, rightCommand = 54, fn = 63 }
    public enum Transition: Equatable { case pressed, released }
    public private(set) var isHeld = false
    public init() {}
    public mutating func reset() { isHeld = false }

    public mutating func update(_ event: NSEvent, key: Key) -> Transition? {
        guard event.type == .flagsChanged else { return nil }
        let aggregate: NSEvent.ModifierFlags
        let rightMask: UInt, familyMask: UInt
        switch key {
        // Device masks from IOKit/hidsystem/IOLLEvent.h (NX_DEVICE*KEYMASK).
        case .rightOption: aggregate = .option; rightMask = 0x40; familyMask = 0x60
        case .rightCommand: aggregate = .command; rightMask = 0x10; familyMask = 0x18
        case .fn: aggregate = .function; rightMask = 0; familyMask = 0
        }
        let flags = event.modifierFlags.rawValue
        let down: Bool
        if familyMask != 0, flags & familyMask != 0 {
            down = flags & rightMask != 0
        } else if !event.modifierFlags.contains(aggregate) {
            down = false
        } else if key == .fn {
            down = true
        } else {
            // Forwarded events may omit device bits or repeat a key-down. Trust
            // their aggregate state; neither delivery count nor a global key query
            // can safely reconstruct a missing side. With both sides held, wait
            // for aggregate release unless an event supplies physical side flags.
            guard event.keyCode == key.rawValue else { return nil }
            down = true
        }
        // Another key may repair a missed release, but must not initiate a gesture.
        guard down != isHeld, !down || event.keyCode == key.rawValue else { return nil }
        isHeld = down
        return down ? .pressed : .released
    }
}
