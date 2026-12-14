import AimePinyin
import AimeXPC
import AimeUI
import Cocoa
import NaturalLanguage

extension InputSession {
    // MARK: - 组合区渲染

    static let replacementRange = NSRange(location: NSNotFound, length: 0)

    /// 已确认段=粗下划线；拼音预览=实线（LLM 过验）/点线；录音流式段=点线；
    /// 翻译态=高亮译文整体实线（左右键切候选时跟随）
    func updateMarkedText() {
        guard !discardDetachedComposition(reason: "render") else { return }
        guard let client = client() else { return }
        // 宿主更新组合区后重新取 caret，涵盖换行、预览长度变化及组合串内移动。
        defer { if localJob == nil { showBar() } }
        if translationPhase == .shown {
            let index = page * Self.pageSize + highlighted
            let text = (index < candidates.count ? candidates[index].text : translationResult?.best)
                ?? translationSource
            hasPublishedPreedit = !text.isEmpty
            client.setMarkedText(
                NSAttributedString(string: text, attributes: [
                    .underlineStyle: NSUnderlineStyle.single.rawValue,
                    .markedClauseSegment: 0,
                ]),
                selectionRange: NSRange(location: text.utf16.count, length: 0),
                replacementRange: Self.replacementRange
            )
            return
        }
        let attributed = NSMutableAttributedString()
        if !confirmedText.isEmpty {
            attributed.append(NSAttributedString(string: confirmedText, attributes: [
                .underlineStyle: NSUnderlineStyle.thick.rawValue,
                .markedClauseSegment: 0,
            ]))
        }
        if !rawBuffer.isEmpty {
            let text: String
            let solid: Bool
            if editingRaw || localJob != nil {
                text = rawBuffer
                solid = false
            } else if preferences().compositionShowsPinyin {
                // 主流形态：行内显示分词拼音，转换结果在候选栏
                text = engineResult.map { PinyinSegmenter.displayString(of: $0.segments) } ?? rawBuffer
                solid = false
            } else {
                text = currentPreview
                solid = llmFresh && llmVerdict == .pass
            }
            attributed.append(NSAttributedString(string: text, attributes: [
                .underlineStyle: solid
                    ? NSUnderlineStyle.single.rawValue
                    : NSUnderlineStyle.patternDot.union(.single).rawValue,
                .markedClauseSegment: 1,
            ]))
        }
        if voice.isBusy {
            let live = voiceLiveText.isEmpty ? "🎤…" : voiceLiveText
            attributed.append(NSAttributedString(string: live, attributes: [
                .underlineStyle: NSUnderlineStyle.patternDot.union(.single).rawValue,
                .markedClauseSegment: 2,
            ]))
        }
        if !refinePendingText.isEmpty {
            // 精修等待中：原文以点线段展示并附轻量进行中提示，完成后被精修文本（粗下划线确认段）替换，
            // 避免用户盯着光标误以为已完成而顺手按键打断精修。
            attributed.append(NSAttributedString(string: refinePendingText + " ⋯", attributes: [
                .underlineStyle: NSUnderlineStyle.patternDot.union(.single).rawValue,
                .markedClauseSegment: 2,
            ]))
        }
        if translationPhase == .pending {
            attributed.append(NSAttributedString(string: " ⇢ ⋯", attributes: [
                .underlineStyle: NSUnderlineStyle.patternDot.union(.single).rawValue,
                .markedClauseSegment: 3,
            ]))
        }
        hasPublishedPreedit = attributed.length > 0
        client.setMarkedText(
            attributed,
            selectionRange: NSRange(location: editingRaw
                ? confirmedText.utf16.count + rawBuffer.prefix(rawCursor).utf16.count : attributed.length, length: 0),
            replacementRange: Self.replacementRange
        )
    }

}
