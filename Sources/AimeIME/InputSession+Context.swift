import AimePinyin
import AimeXPC
import AimeUI
import Cocoa

extension InputSession {
    // MARK: - 上下文与词库

    var clientBlocked: Bool {
        SharedConfig.isBlocked(bundleID: client()?.bundleIdentifier())
    }

    /// 若宿主可报告光标位置且发现位置已跳动（如鼠标点击到句中编辑）或存在选区，
    /// 清空 recentCommitted，避免旧缓冲与当前光标脱节。
    func invalidateRecentCommittedIfCursorMoved(cursorLocation: Int, selectionLength: Int) {
        guard !recentCommitted.isEmpty else {
            recentCommittedCursor = nil
            return
        }
        if selectionLength > 0 {
            clearRecentCommitted()
            return
        }
        if let expected = recentCommittedCursor, cursorLocation != NSNotFound, cursorLocation != expected {
            clearRecentCommitted()
        }
    }

    /// 非组合态放行给应用的按键会改动光标前文，最近上屏缓冲跟着同步：
    /// 可见字符追加、退格删末字、移动光标的键清空（此后缓冲与光标前文脱节）。
    func syncRecentCommittedForPassthrough(_ event: NSEvent) {
        // 刚提交 8 秒内按退格：标记为「删掉重打」纠错信号（供重打时短期抑制该候选与日志标注 retry=backtrack），
        // 同时撤销刚才显式选词写入用户词库的权重，避免误选脏词永久污染排序。
        if event.keyCode == 51, let prev = lastCommit,
           now().timeIntervalSince(prev.date) <= 8.0 {
            if !prev.rawBuffer.isEmpty {
                lastDeletedCommit = (raw: prev.rawBuffer, text: prev.text, date: now())
            }
            if !prev.learned.isEmpty {
                unlearnLearned(prev.learned)
            }
        }
        lastCommit = nil
        // 放行给应用前，先核对光标是否已通过鼠标等不可见方式跳走或选中了一段文本
        let selection = client()?.selectedRange()
        if let selection {
            invalidateRecentCommittedIfCursorMoved(
                cursorLocation: selection.location, selectionLength: selection.length)
        }
        switch event.keyCode {
        case 51: // Backspace
            if !recentCommitted.isEmpty {
                let removed = recentCommitted.removeLast()
                if let loc = selection?.location, loc != NSNotFound, loc > 0 {
                    recentCommittedCursor = max(0, loc - removed.utf16.count)
                } else {
                    recentCommittedCursor = nil
                }
            } else {
                recentCommittedCursor = nil
            }
        case 117: // Forward Delete：光标前文不变
            break
        case 36, 76: // Enter：换行/发送后前文语义仍连续（聊天场景上一条就是上下文），但光标位置可能归零或 +1
            recentCommittedCursor = nil
        case 115, 116, 119, 121, 123, 124, 125, 126: // Home/PgUp/End/PgDn/方向键
            clearRecentCommitted()
        default:
            if let chars = event.characters, !chars.isEmpty,
               chars.unicodeScalars.allSatisfy({ $0.value >= 0x20 }) {
                appendRecentCommitted(chars)
                if let loc = selection?.location, loc != NSNotFound, selection?.length == 0 {
                    recentCommittedCursor = loc + chars.utf16.count
                } else {
                    recentCommittedCursor = nil
                }
            }
        }
    }

    /// 语音路径的光标前文：读屏优先，读不到（应用不支持或被屏蔽）用最近上屏缓冲兜底，
    /// 再接当前组合的已确认段。屏蔽应用内读屏与缓冲都不用（缓冲可能含该应用内的敏感输入），
    /// 只保留已确认段。拼音转换路径不要用这个——组合中途现读屏会读回自己的
    /// marked text，改用 localEngineContext 的组合开始缓存。
    func typingContext() -> String {
        guard !clientBlocked else { return confirmedText }
        return resolvedCursorPrefix() + confirmedText
    }

    /// 读屏优先，读不到**或读到的前文凑不出两个连续汉字**时退回最近上屏缓冲。
    /// 后半条是 2026-07-26 的修复：终端类宿主（Claude Code TUI 所在的终端）会返回
    /// 提示符/组合区拼音这类纯 ASCII 串——对本地解码是零信息（encodeContext 只收
    /// CJK 词元，其余字符跳过），却"非空"，于是既顶掉了真正带汉字的上屏缓冲，又骗过
    /// 下游一切「上下文为空」的判断。实测 shandiao 在该路径下裸解成「单调」（正解
    /// 「删掉」跌出前 6），补上前文后首选即「删掉」。
    /// 门槛从"≥1 汉字"提到"≥2 连续汉字"是 2026-07-30 的修复：URL/代码为主的前文
    /// 常只剩散落的单个汉字（Lark 文档「自slack等），…」→ 自/等），这种残片喂给
    /// 解码器的先验比无上下文更毒（baokuo→「保扩」压过 beam 正解「包括」），
    /// 又因"非空"骗过置顶仲裁的无上下文门。散字视同读不到，退回缓冲。
    func resolvedCursorPrefix() -> String {
        let observed: String?
        if let client = client(), !clientBlocked {
            let selection = client.selectedRange()
            if selection.location != NSNotFound {
                var end = selection.location
                if let marked = client.markedRange(), marked.location != NSNotFound,
                   marked.length > 0, marked.length != NSNotFound {
                    end = min(end, marked.location)
                }
                invalidateRecentCommittedIfCursorMoved(cursorLocation: end, selectionLength: selection.length)
                if end > 0 {
                    let start = max(0, end - 120)
                    let range = NSRange(location: start, length: end - start)
                    observed = client.attributedSubstring(from: range)?.string
                } else {
                    observed = ""
                }
            } else {
                observed = nil
            }
        } else {
            observed = nil
        }
        // A readable empty prefix is evidence that the previous message is gone.
        if observed == "" {
            lastContextSource = "empty_screen"
            return ""
        }
        let screen = observed ?? ""
        if Self.hasQualityContext(screen) {
            let screenCJK = Self.decodableChars(screen)
            let bufferCJK = Self.decodableChars(recentCommitted)
            if !bufferCJK.isEmpty, !screenCJK.hasSuffix(bufferCJK), !bufferCJK.hasSuffix(screenCJK) {
                if preferences().debugLogContent {
                    log("读屏与缓冲不一致，改用缓冲 读屏「\(Self.sanitizeLog(String(screen.suffix(16))))」缓冲「\(Self.sanitizeLog(String(recentCommitted.suffix(16))))」")
                } else {
                    log("读屏与缓冲不一致，改用缓冲 screenLen=\(screen.count) bufLen=\(recentCommitted.count)")
                }
                lastContextSource = "buffer_override"
                return recentCommitted
            }
            lastContextSource = "screen"
            return screen
        }
        if Self.hasDecodableContext(recentCommitted) {
            // 读屏成功且含汉字但凑不出两连字（例如句中编辑时前文为「rea有」）：
            // 若读屏里的汉字与缓冲末尾对不上，说明光标已不在缓冲对应的位置，
            // 不能拿错位的旧缓冲顶替（否则会把句尾残片喂给 LLM 造成错解）。
            if let observed, Self.hasDecodableContext(observed) {
                let screenCJK = Self.decodableChars(observed)
                let bufferCJK = Self.decodableChars(recentCommitted)
                if !bufferCJK.hasSuffix(screenCJK), !screenCJK.hasSuffix(bufferCJK) {
                    lastContextSource = "weak_screen"
                    return screen
                }
            }
            lastContextSource = observed == nil ? "buffer_unreadable" : "buffer_fallback"
            return recentCommitted
        }
        lastContextSource = screen.isEmpty ? "none" : "weak_screen"
        return screen.isEmpty ? recentCommitted : screen
    }

    /// 本地约束解码真正吃得到的上下文＝至少有一个汉字（见 encodeContext）。
    static func hasDecodableContext(_ text: String) -> Bool {
        text.contains(where: \.isChineseCharacter)
    }

    /// 上下文可信门槛＝至少两个**连续**汉字。孤立单字多半是 URL/代码缝隙里的
    /// 残片，连一个 bigram 都凑不出，作先验只有毒性（见 resolvedCursorPrefix）。
    static func hasQualityContext(_ text: String) -> Bool {
        var run = 0
        for char in text {
            if char.isChineseCharacter {
                run += 1
                if run >= 2 { return true }
            } else {
                run = 0
            }
        }
        return false
    }

    /// 交叉验证用口径：只留汉字（与 encodeContext 实际编码的内容对齐）。
    static func decodableChars(_ text: String) -> String {
        String(text.filter(\.isChineseCharacter))
    }

    /// 拼音路径（本地引擎 + 本地/云端 LLM 转换）共用的光标前文：与 typingContext
    /// 同源，但每次组合只在开始时读一次屏并缓存——一是读屏 IPC 不能进逐键路径
    /// （refresh 每键都跑），二是组合中途输入框里躺着我们自己的 marked text，现读
    /// 会把正在打的拼音错乱地读回来（「，oukoabd」）。首键 refresh 先于
    /// updateMarkedText 填缓存，拿到的是干净的组合前前文；组合期间光标不动，
    /// 缓存不会失真。组合结束（resetAll）失效。屏蔽应用同样只留已确认段——
    /// gram 查询纯本地，但缓存可能含该应用内的敏感前文，各路径同一口径最省心。

    func localEngineContext() -> String {
        guard !clientBlocked else {
            lastContextSource = "blocked"
            return confirmedText
        }
        if screenContextCache == nil {
            screenContextCache = resolvedCursorPrefix()
        }
        return (screenContextCache ?? "") + confirmedText
    }

    func contextBeforeCursor() -> String? {
        guard !clientBlocked, let client = client() else { return nil }
        let selection = client.selectedRange()
        guard selection.location != NSNotFound else { return nil }
        var end = selection.location
        // selectedRange is normally at the end of our marked text. Do not feed
        // that text back as preceding context (or append confirmedText twice).
        if let marked = client.markedRange(), marked.location != NSNotFound,
           marked.length > 0, marked.length != NSNotFound {
            end = min(end, marked.location)
        }
        guard end > 0 else { return "" }
        let start = max(0, end - 120)
        let range = NSRange(location: start, length: end - start)
        return client.attributedSubstring(from: range)?.string
    }

    func unlearnLearned(_ items: [(text: String, weight: Int)]) {
        guard !items.isEmpty else { return }
        if asynchronousAnalysis { dictionary.unlearnInBackground(items) }
        else { dictionary.unlearn(items) }
    }

    @discardableResult
    func learn(_ text: String) -> [(text: String, weight: Int)] {
        guard text != rawBuffer else { return [] }
        var explicit: [(word: String, keys: String)] = confirmedStack.compactMap { segment in
            guard segment.explicitlySelected, let keys = segment.keys else { return nil }
            return (segment.text, keys)
        }
        let index = page * Self.pageSize + highlighted
        if selectionWasExplicit, !rawBuffer.isEmpty, candidates.indices.contains(index) {
            let candidate = candidates[index]
            if candidate.kind == .word || candidate.kind == .localSentence || candidate.kind == .llmBest
                || candidate.kind == .llmAlternative {
                let length = candidate.typedLength.map { PinyinEngine.consumedKeyLength(raw: rawBuffer, typedLength: $0) }
                    ?? rawBuffer.count
                explicit.append((candidate.text, String(rawBuffer.prefix(length))))
            }
        }
        var seenRecorded = Set<String>()
        let recordedExplicit: [(text: String, weight: Int)] = explicit.compactMap { word, _ in
            guard (1 ... 12).contains(word.count), text.contains(word),
                  word.allSatisfy({ $0.isLetter || $0.isNumber }),
                  seenRecorded.insert(word).inserted else { return nil }
            return (text: word, weight: 2)
        }
        let selections = explicit
        let prepare: () -> [UserDictionary.Selection] = {
            var learned = Set<String>()
            var samples: [UserDictionary.Selection] = []
            let names = TermExtractor.learnableNames(in: text)
            for (word, keys) in selections where (1 ... 12).contains(word.count) {
                guard text.contains(word), word.allSatisfy({ $0.isLetter || $0.isNumber }),
                      learned.insert(word).inserted else { continue }
                let syllables = PinyinSegmenter.segment(keys, enabledFuzzyRuleIDs: []).flatMap { segment -> [Syllable] in
                    if case .pinyin(let values) = segment.kind { return values }
                    return []
                }
                let readingsMatch = zip(word, syllables).allSatisfy { char, syllable in
                    PinyinVerifier.readings(of: char).contains {
                        $0.replacingOccurrences(of: "v", with: "u") == syllable.text.replacingOccurrences(of: "v", with: "u")
                    }
                }
                let exactKey = readingsMatch && syllables.count == word.count && syllables.allSatisfy { $0.source == .exact }
                    ? syllables.map(\.text).joined(separator: " ") : nil
                samples.append(.init(word, pinyinKey: exactKey, weight: 2,
                                     source: names.contains(word) ? "term" : "selected"))
            }
            // 用户明确选过的专名已保留选词权重和读音，仅补充其余专名。
            for name in names where learned.insert(name).inserted {
                samples.append(.init(name, source: "term"))
            }
            return samples
        }
        if asynchronousAnalysis { dictionary.recordInBackground(prepare, source: "pinyin") }
        else { dictionary.record(prepare(), source: "pinyin") }
        return recordedExplicit
    }
}

extension Character {
    var isLowercaseLatin: Bool { isASCII && isLowercase && isLetter }
    var isUppercaseLatin: Bool { isASCII && isUppercase && isLetter }
}
