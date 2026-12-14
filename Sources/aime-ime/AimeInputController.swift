import AimeIME
import Cocoa
import InputMethodKit

/// IMK 仅负责宿主适配；可测试的输入状态机位于 AimeIME。
@objc(AimeInputController)
class AimeInputController: IMKInputController {
    @MainActor private lazy var session = InputSession(client: { [weak self] in
        guard let input = self?.client() else { return nil }
        return IMKClientAdapter(input)
    })

    /// IMK's Objective-C callbacks have no actor annotation. Marshal at the boundary.
    private func onMain<T>(_ body: @MainActor () -> T) -> T {
        if Thread.isMainThread { return MainActor.assumeIsolated { body() } }
        return DispatchQueue.main.sync { MainActor.assumeIsolated { body() } }
    }

    override func activateServer(_ sender: Any!) { onMain { session.activateServer(sender) } }
    override func deactivateServer(_ sender: Any!) { onMain { session.deactivateServer(sender) } }
    override func commitComposition(_ sender: Any!) { onMain { session.commitComposition(sender) } }
    override func recognizedEvents(_ sender: Any!) -> Int { onMain { session.recognizedEvents(sender) } }
    override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
        onMain { session.handle(event, client: sender) }
    }
}

private final class IMKClientAdapter: InputClient {
    let input: IMKTextInput
    init(_ input: IMKTextInput) { self.input = input }
    func insertText(_ text: Any, replacementRange: NSRange) {
        input.insertText(text, replacementRange: replacementRange)
    }
    func setMarkedText(_ text: Any, selectionRange: NSRange, replacementRange: NSRange) {
        input.setMarkedText(text, selectionRange: selectionRange, replacementRange: replacementRange)
    }
    func markedRange() -> NSRange? {
        let range = input.markedRange()
        // IMK uses {NSNotFound, NSNotFound} when document access is unsupported.
        guard range.length != NSNotFound else { return nil }
        return range
    }
    func selectedRange() -> NSRange { input.selectedRange() }
    func attributedSubstring(from range: NSRange) -> NSAttributedString? { input.attributedSubstring(from: range) }
    func bundleIdentifier() -> String? { input.bundleIdentifier() }
    func caretRect() -> NSRect {
        var rect = NSRect.zero
        // IMK 的索引相对于组合区，而 selectedRange 是文档绝对位置。
        let index = CandidateGeometry.characterIndex(
            selection: input.selectedRange(), marked: input.markedRange())
        _ = input.attributes(forCharacterIndex: index, lineHeightRectangle: &rect)
        if !CandidateGeometry.isValidCaret(rect), index != 0 {
            _ = input.attributes(forCharacterIndex: 0, lineHeightRectangle: &rect)
        }
        return rect
    }
}
