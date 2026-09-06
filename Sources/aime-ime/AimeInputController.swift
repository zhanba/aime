import AimeIME
import Cocoa
import InputMethodKit

/// IMK 仅负责宿主适配；可测试的输入状态机位于 AimeIME。
@objc(AimeInputController)
class AimeInputController: IMKInputController {
    private lazy var session = InputSession(client: { [weak self] in
        guard let input = self?.client() else { return nil }
        return IMKClientAdapter(input)
    })

    override func activateServer(_ sender: Any!) { session.activateServer(sender) }
    override func deactivateServer(_ sender: Any!) { session.deactivateServer(sender) }
    override func recognizedEvents(_ sender: Any!) -> Int { session.recognizedEvents(sender) }
    override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
        session.handle(event, client: sender)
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
