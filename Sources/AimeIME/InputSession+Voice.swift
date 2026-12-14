import AimePinyin
import AimeXPC
import AimeUI
import Cocoa
import NaturalLanguage

extension InputSession {
    // MARK: - 语音（P2/P3）


    func voiceDown() {
        guard !voiceRecording else { return }
        // 只在有文本客户端可组合时启用（IME 活动即有）
        guard Self.daemonAvailable else {
            voiceHandledLast = false
            return
        }
        let hostHasPreedit = synchronizeCompositionBeforeVoice()
        settleVoiceNow(reason: "next-recording")
        clearTranslation() // 翻译态中按下语音键：回到中文组合态再录音
        settleRefineNow() // 上一段还在精修：原文先入组合区再录新段
        // A completed voice-only phrase belongs to the preceding gesture. Preserve
        // it as committed text, instead of underlining it again with the next phrase.
        if hostHasPreedit, rawBuffer.isEmpty, !confirmedStack.isEmpty,
           confirmedStack.allSatisfy({ $0.source == .voice }) {
            commitVisible(predictAfter: false)
        }
        log("voice-start confirmedChars=\(confirmedText.count) rawChars=\(rawBuffer.count) hostHadPreedit=\(hostHasPreedit)")
        voiceHandledLast = true
        voiceLiveText = ""
        debounceTask?.cancel()

        Self.voiceOverlayModel.captureReady = false
        Self.voiceOverlayModel.liveTranscript = ""
        Self.voiceOverlayModel.audioLevel = 0
        showVoiceOverlay(.recording)

        let asrConfig = SharedConfig.loadASRConfig()
        // 先以轻量配置立刻拉起麦克风采集；读屏 IPC 与热词提取异步补送，不阻塞开麦。
        let config = ASRSessionConfig(
            backend: ASRBackendID(rawValue: asrConfig.backendRaw) ?? .speechAnalyzer,
            localeID: asrConfig.localeID,
            qwen3ModelID: asrConfig.qwen3ModelID,
            contextHint: nil,
            hotwords: nil,
            bluetoothMicStrategy: BluetoothMicStrategy(rawValue: asrConfig.bluetoothMicStrategyRaw)
        )
        voice.onReady = { inputIsBluetooth in
            Self.voiceOverlayModel.captureReady = true
            VoiceChime.playStart(inputIsBluetooth: inputIsBluetooth, always: asrConfig.startChimeAlways)
        }
        voice.onText = { [weak self] text in
            guard let self, !self.discardDetachedComposition(reason: "voice-preview") else { return }
            self.voiceLiveText = text
            Self.voiceOverlayModel.liveTranscript = text
            self.updateMarkedText()
        }
        voice.onLevel = { Self.voiceOverlayModel.audioLevel = $0 }
        voice.onFailure = { [weak self] error in
            guard let self, !self.discardDetachedComposition(reason: "voice-failure") else { return }
            let preview = self.voiceLiveText
            self.voiceLiveText = ""
            self.log("voice-result failure previewChars=\(preview.count)")
            if !preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                self.integrateVoiceResult(preview, allowRefinement: false)
                self.flashVoiceOverlay(.failed("转写失败，已保留识别文字：\(error)"))
            } else {
                self.updateMarkedText()
                self.flashVoiceOverlay(.failed("语音失败：\(error)"))
            }
        }
        voice.onResult = { [weak self] result in
            guard let self, !self.discardDetachedComposition(reason: "voice-result") else { return }
            let preview = self.voiceLiveText
            self.voiceLiveText = ""
            if result.discardPreview == true {
                self.updateMarkedText()
                self.flashVoiceOverlay(.noSpeech)
                return
            }
            let text = result.text
            let emptyFinal = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            self.log("voice-result finalChars=\(text.count) previewChars=\(preview.count) fallback=\(emptyFinal)")
            self.integrateVoiceResult(emptyFinal ? preview : text, allowRefinement: !emptyFinal)
        }
        let sessionID = voice.begin(config: config)
        updateMarkedText() // Show this gesture's preedit before the first ASR callback.
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, self.voice.phase.id == sessionID, self.voiceRecording else { return }
            var contextHint = self.typingContext()
            var hotwords: [String] = []
            if !self.clientBlocked {
                // 自动热词：前文里的术语/名字 + 用户词库里挑出的专有词（非高频常用词）
                hotwords = TermExtractor.merge(
                    [TermExtractor.terms(in: contextHint, limit: 8), self.dictionary.hotwords(16)], limit: 20)
                if !hotwords.isEmpty {
                    contextHint += "\n术语：" + hotwords.joined(separator: "、")
                }
            }
            let finalHint = contextHint.isEmpty ? nil : String(contextHint.suffix(300))
            let finalHotwords = hotwords.isEmpty ? nil : hotwords
            guard finalHint != nil || finalHotwords != nil else { return }
            self.voice.updateContext(sessionID: sessionID, contextHint: finalHint, hotwords: finalHotwords)
        }
    }

    /// Some hosts clear/commit their editor without an IMK lifecycle callback.
    /// An empty marked range can invalidate our internal copy regardless of its location; an
    /// unavailable query must not cause valid composition to be discarded.
    private func synchronizeCompositionBeforeVoice() -> Bool {
        guard let range = client()?.markedRange() else {
            log("voice-host markedRange=unavailable published=\(hasPublishedPreedit)")
            return false
        }
        log("voice-host markedRange=\(range.location),\(range.length) published=\(hasPublishedPreedit)")
        if range.length == 0 {
            discardDetachedComposition(reason: "voice-start")
            return false
        }
        return range.location != NSNotFound && range.length > 0 && range.length != NSNotFound
    }

    /// Check at every delayed write and settlement boundary, not just the next gesture.
    /// Unknown host ranges are deliberately left alone to avoid losing valid input.
    @discardableResult
    func discardDetachedComposition(reason: String) -> Bool {
        guard hasPublishedPreedit, let range = client()?.markedRange(), range.length == 0 else { return false }
        log("composition discard-detached reason=\(reason) confirmedChars=\(confirmedText.count) rawChars=\(rawBuffer.count) previewChars=\(voiceLiveText.count) refineChars=\(refinePendingText.count)")
        resetAll(clearMarkedText: false)
        lastCommit = nil
        clearRecentCommitted()
        return true
    }

    func voiceUp() {
        guard !discardDetachedComposition(reason: "voice-up") else { return }
        guard voiceRecording else { return }
        log("voice-state finishing previewChars=\(voiceLiveText.count)")
        showVoiceOverlay(.transcribing)
        voice.end()
        updateMarkedText() // Finalization still owns the visible preedit.
    }

    func cancelVoice() {
        voice.cancel()
        voiceLiveText = ""
        Self.dismissVoiceOverlay()
        updateMarkedText()
    }

    /// A host commit, focus change or edit must preserve text the user already saw.
    /// Stop the old reply before accepting edits, so it cannot later replace those edits.
    func settleVoiceNow(reason: String, includingRecording: Bool = false) {
        guard !discardDetachedComposition(reason: reason) else { return }
        guard voice.isBusy, includingRecording || !voiceRecording else { return }
        let preview = voiceLiveText.trimmingCharacters(in: .whitespacesAndNewlines)
        log("voice-settle reason=\(reason) previewChars=\(preview.count)")
        voice.cancel()
        voiceLiveText = ""
        if preview.isEmpty { updateMarkedText() }
        else { integrateVoiceResult(preview, allowRefinement: false) }
    }

    /// P3 消歧分流：ASR 文本与当前拼音音节匹配 → 是"把拼音说了一遍"，替换预览；
    /// 不匹配 → 是新内容，追加为语音段。
    func integrateVoiceResult(_ text: String, allowRefinement: Bool = true) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "。，！？"))
        guard !trimmed.isEmpty else {
            updateMarkedText()
            flashVoiceOverlay(.noSpeech)
            return
        }
        if !rawBuffer.isEmpty, let segments = engineResult?.segments {
            let verdict = PinyinVerifier.verify(candidate: trimmed, segments: segments)
            if verdict != .reject {
                // 消歧：语音结果占用转换槽（声调补全了无声调拼音的信息）
                llmConversion = PinyinConversion(best: trimmed, alternative: llmConversion?.best)
                convertedFor = rawBuffer
                llmVerdict = verdict
                llmTopDemoted = false
                llmIsLocal = false
                rebuildCandidates()
                updateMarkedText()
                // 成功反馈就是组合区文本本身，浮层安静收起；只有异常才停留提示
                Self.dismissVoiceOverlay()
                return
            }
        }
        // 追加：先冻结当前拼音预览，再入语音段
        if !rawBuffer.isEmpty {
            confirmedStack.append(ConfirmedSegment(text: currentPreview, keys: rawBuffer, source: .pinyin))
            clearActiveBuffer()
        }
        // 与 app 热键路径一致：配置了 AI 服务则按「输出风格」精修后再入组合区；
        // 超短文本跳过精修直接入组合区（省一次 LLM 往返）
        let mayRefine = allowRefinement && !preferences().pureLocalMode && !clientBlocked
        let config = SharedConfig.loadLLMConfig(includeAPIKey: mayRefine)
        let aiAvailable = mayRefine && !config.apiKey.isEmpty
        let skipShort = aiAvailable && VoiceRefiner.canSkipRefine(trimmed)
        if skipShort {
            RefineLog.log("精修跳过 超短文本 原文\(trimmed.count)字")
        }
        if aiAvailable, !skipShort {
            startVoiceRefine(trimmed, config: config)
        } else {
            appendVoiceSegment(trimmed)
            // 纯本地模式或超短跳过：结果已在组合区，安静收起浮层，不再弹黄色警示
            Self.dismissVoiceOverlay()
        }
    }

    /// 语音段入组合区（精修完成、失败回退或未配置时调用）
    func appendVoiceSegment(_ text: String) {
        confirmedStack.append(ConfirmedSegment(text: text, keys: nil, source: .voice))
        rebuildCandidates()
        updateMarkedText()
    }

    func startVoiceRefine(_ raw: String, config: PinyinLLMConfig) {
        refineTask?.cancel()
        let id = UUID()
        refineID = id
        let context = typingContext()
        refinePendingText = raw
        rebuildCandidates()
        updateMarkedText()
        Self.voiceOverlayModel.usedContext = !context.isEmpty
        // 原文留在组合区，输入法浮层在精修阶段只显示状态。
        Self.voiceOverlayModel.liveTranscript = raw
        showVoiceOverlay(.refining)
        let refine = refineProvider
        refineTask = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            var refined: String?
            var failureReason: String?
            do {
                refined = try await refine(
                    raw, context.isEmpty ? nil : String(context.suffix(200)), config,
                    { [weak self] partial in
                        DispatchQueue.main.async {
                            guard let self, self.refineID == id,
                                  !self.discardDetachedComposition(reason: "refine-preview") else { return }
                            Self.voiceOverlayModel.liveTranscript = partial
                        }
                    }
                )
            } catch {
                failureReason = VoiceRefiner.failureReason(for: error)
                if !(error is CancellationError) && (error as? URLError)?.code != .cancelled {
                    NSLog("aime-ime 语音精修失败: \(error)")
                }
            }
            guard let self, !Task.isCancelled, self.refineID == id,
                  !self.discardDetachedComposition(reason: "refine-result") else { return }
            self.refineID = nil
            self.refinePendingText = ""
            self.refineTask = nil
            let cleaned = (refined ?? raw)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "。，！？"))
            let final = cleaned.isEmpty ? raw : cleaned
            self.appendVoiceSegment(final)
            if refined == nil {
                self.flashVoiceOverlay(.done, refineSkipped: true, refineFailure: failureReason)
            } else {
                Self.dismissVoiceOverlay()
            }
        }
    }

    /// 精修等待中被打断（按键/再次录音/失活）：取消请求，原文立即入组合区
    func settleRefineNow() {
        guard !discardDetachedComposition(reason: "refine-settle") else { return }
        guard !refinePendingText.isEmpty else { return }
        refineTask?.cancel()
        refineTask = nil
        refineID = nil
        let raw = refinePendingText
        refinePendingText = ""
        Self.dismissVoiceOverlay()
        appendVoiceSegment(raw)
    }

}
