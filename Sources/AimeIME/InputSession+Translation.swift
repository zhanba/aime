import AimePinyin
import AimeXPC
import AimeUI
import Cocoa
import NaturalLanguage

extension InputSession {
    // MARK: - 翻译（v1，Tab 触发）

    /// 翻译态按键分发。返回 true=已处理；nil=交回正常路径
    /// （Space/方向/数字直接作用于译文候选，字母先退出翻译态再照常追加）。
    func handleTranslationKey(_ event: NSEvent) -> Bool? {
        switch event.keyCode {
        case 48, 53, 51: // Tab/Esc/Backspace：退回中文组合态，不丢任何东西
            exitTranslation()
            return true
        case 36: // Enter：shown 提交高亮译文；pending 取消翻译并按原语义提交
            if translationPhase == .shown, !candidates.isEmpty {
                selectCandidate(at: page * Self.pageSize + highlighted)
            } else {
                clearTranslation()
                commitFinal(confirmedText + rawBuffer)
            }
            return true
        case 49, 123, 124, 125, 126: // Space/方向/翻页：作用于当前候选（pending 时先取消翻译）
            if translationPhase == .pending {
                clearTranslation()
                updateMarkedText() // 清掉组合区尾部的 "⇢ ⋯"
            }
            return nil
        default:
            break
        }
        let characters = event.characters ?? ""
        if translationPhase == .shown, characters.count == 1, let char = characters.first {
            if let digit = char.wholeNumberValue, (1 ... 9).contains(digit) {
                return nil // 数字选译文候选，正常路径处理
            }
            if let mapped = Self.punctuationMap[characters] {
                // 标点 = 提交高亮候选 + 标点；提交英文时用 ASCII 标点，提交[原]中文时用全角
                let index = page * Self.pageSize + highlighted
                let candidate = index < candidates.count ? candidates[index] : nil
                if candidate?.kind == .translationSource {
                    commitFinal((candidate?.text ?? translationSource) + mapped)
                } else {
                    let text = candidate?.text ?? translationResult?.best ?? ""
                    commitFinal(text + characters, recordLearning: false)
                }
                return true
            }
        }
        // Restore candidate ownership even for cursor/delete keys that do not refresh.
        exitTranslation()
        return nil
    }

    func startTranslation() {
        guard translationPhase == .none, !voiceRecording else { return }
        let source = confirmedText + currentPreview
        guard !source.isEmpty else { return }
        // 翻译必须走 LLM，隐私门控与整句转换一致
        if preferences().pureLocalMode {
            showHint("翻译不可用：纯本地模式")
            return
        }
        if clientBlocked {
            showHint("翻译不可用：该应用已屏蔽 LLM")
            return
        }
        let config = SharedConfig.loadLLMConfig()
        guard !config.apiKey.isEmpty else {
            showHint("翻译需配置 LLM API（设置 → 精修）")
            return
        }
        let context = contextBeforeCursor()
        translation.start(source: source, context: context, config: config) { [weak self] succeeded in
            guard let self else { return }
            self.barHint = succeeded ? "" : "翻译失败，Tab 重试"
            self.rebuildCandidates()
            self.updateMarkedText()
        }
        barHint = "翻译中…"
        showBar()
        updateMarkedText()
    }

    func clearTranslation() {
        translation.cancel()
        barHint = ""
    }

    func exitTranslation() {
        clearTranslation()
        rebuildCandidates()
        updateMarkedText()
    }

    func showHint(_ text: String) {
        barHint = text
        showBar()
    }

}
