import AimePinyin
import AimeUI
import AimeXPC
import Carbon.HIToolbox
import Cocoa
import NaturalLanguage

/// 候选（逻辑层）。
struct Candidate {
    enum Kind {
        case llmBest, llmAlternative, localSentence, word, raw
        case emoji, prediction
        case translation, translationSource
    }

    var text: String
    var kind: Kind
    var typedLength: Int?

    var tag: String {
        switch kind {
        case .llmBest: return "AI"
        case .llmAlternative: return "备"
        case .localSentence: return "句"
        case .raw: return "原"
        case .translation: return "译"
        case .translationSource: return "原"
        case .word, .emoji, .prediction: return ""
        }
    }
}

/// 确认栈条目：拼音段带原始按键（可回退），语音段无按键（退格转拼音重解释或删除）。
private struct ConfirmedSegment {
    enum Source { case pinyin, voice }

    var text: String
    var keys: String?
    var source: Source
    var learningWeight = 1
}

/// M4 组合逻辑：拼音 + 语音双模态共享一个 composition。
/// - 语音（按住右 Option）经 daemon XPC 流式进入组合区；
/// - 消歧自动分流：ASR 结果与当前拼音音节匹配 → 替换预览；不匹配 → 追加语音段；
/// - Shift+Space 回改：刚上屏的内容重回 composition；
/// - 退格到语音段：纯中文反推拼音重解释（跨模态纠错 v1）；
/// - Tab 翻译（v1）：整个组合内容中→英，译文进候选栏，可逆（Tab/Esc 退回中文态）。
public final class InputSession {
    private let clientProvider: () -> InputClient?
    private let engine: PinyinEngine
    private let dictionary: UserDictionary
    private let preferences: () -> InputPreferences
    private let presentsUI: Bool
    private let automaticallyConverts: Bool
    private let secureInputEnabled: () -> Bool
    private let log: (String) -> Void
    /// 可注入延迟结果，覆盖真实异步写回路径而不启动模型或网络。
    var conversionProvider: ((String, String) async -> PinyinConversion?)?
    private(set) var revision: UInt64 = 0
    private var highestPresentedPage = 0
    private var selectionWasExplicit = false

    public init(
        client: @escaping () -> InputClient?, engine: PinyinEngine = .shared,
        dictionary: UserDictionary = .shared,
        preferences: @escaping () -> InputPreferences = InputPreferences.current,
        presentsUI: Bool = true, automaticallyConverts: Bool = true,
        secureInputEnabled: @escaping () -> Bool = { IsSecureEventInputEnabled() },
        log: @escaping (String) -> Void = PinyinLog.log
    ) {
        self.clientProvider = client
        self.engine = engine
        self.dictionary = dictionary
        self.preferences = preferences
        self.presentsUI = presentsUI
        self.automaticallyConverts = automaticallyConverts
        self.secureInputEnabled = secureInputEnabled
        self.log = log
        engine.userDictionary = dictionary
    }

    private func client() -> InputClient? { clientProvider() }
    private var confirmedStack: [ConfirmedSegment] = []
    private(set) var rawBuffer = "" {
        didSet { rawCursor = rawBuffer.count }
    }
    private(set) var rawCursor = 0
    private var editingRaw = false

    private var engineResult: PinyinEngine.Result?
    private var llmConversion: PinyinConversion?
    private var llmVerdict: PinyinVerifier.Verdict = .pass
    /// 本地 LLM 仲裁降级：决定 AI 新候选排序，提交始终以可见选择为准。
    private var llmTopDemoted = false
    /// 当前 llmConversion 来自本地约束解码（而非云端/语音）。本地候选逐字来自拼音
    /// 格子，句级备选与首选一样免回验；云端是自由生成，备选仍必须过 PinyinVerifier。
    private var llmIsLocal = false
    private var convertedFor = ""
    private var debounceTask: Task<Void, Never>?

    private(set) var candidates: [Candidate] = []
    private(set) var highlighted = 0
    private(set) var page = 0
    private static let pageSize = 6

    // 语音状态
    private var voiceRecording = false
    private var voiceLiveText = ""
    private static let daemonClient = DaemonClient()
    private static var daemonAvailable = false

    // 语音精修（与 app 全局热键路径行为一致：松开后先精修再入组合区）
    // pending 期间原文以点线段显示；任何按键立即取消精修、用原文继续，不阻塞输入
    private var refinePendingText = ""
    private var refineTask: Task<Void, Never>?

    // 语音浮层：与 app 全局热键路径共用同一套 overlay UI（录音电平/转写/精修/完成反馈）
    private static let voiceOverlayModel = VoiceOverlayModel()
    private static let voiceOverlay = VoiceOverlayController()
    /// 递增作废挂起的自动收起任务（新状态出现时旧 flash 不得再收起浮层）
    private static var overlayFlashID = 0

    private func showVoiceOverlay(_ phase: VoicePhase) {
        Self.overlayFlashID += 1
        Self.voiceOverlayModel.phase = phase
        Self.voiceOverlay.show(model: Self.voiceOverlayModel)
    }

    /// done/failed 短暂停留后自动收起
    private func flashVoiceOverlay(_ phase: VoicePhase, refineSkipped: Bool = false) {
        Self.voiceOverlayModel.refineSkipped = refineSkipped
        showVoiceOverlay(phase)
        let id = Self.overlayFlashID
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            guard Self.overlayFlashID == id else { return }
            Self.dismissVoiceOverlay()
        }
    }

    private static func dismissVoiceOverlay() {
        overlayFlashID += 1
        voiceOverlayModel.phase = .idle
        voiceOverlayModel.audioLevel = 0
        voiceOverlayModel.usedContext = false
        voiceOverlayModel.captureReady = false
        voiceOverlayModel.liveTranscript = ""
        voiceOverlay.hide()
    }

    // 翻译态（Tab）：翻译是组合区的一次可逆预览变换，源中文始终保留
    private enum TranslationPhase { case none, pending, shown }
    private var translationPhase: TranslationPhase = .none
    private var translationSource = ""
    private var translationResult: TranslationResult?
    private var translationTask: Task<Void, Never>?
    /// 候选条角落的临时提示（翻译中/失败/不可用），下一次输入清除
    private var barHint = ""

    // 回改（Shift+Space）
    private struct CommitRecord {
        var text: String
        var date: Date
        var cursorAfter: Int
        var stack: [ConfirmedSegment]
        var rawBuffer: String
    }

    private var lastCommit: CommitRecord?

    // 最近上屏缓冲：部分应用（Electron 系编辑器等）不实现 selectedRange/attributedSubstring，
    // contextBeforeCursor() 读不到光标前文，LLM 只能裸解（句首偏置出「事后/夜不准」类错）。
    // 输入法自己提交过的文本不依赖宿主配合，作为读不到时的兜底上下文。
    // 同步规则见 syncRecentCommittedForPassthrough；鼠标点击对输入法不可见，失真面靠
    // 焦点切换清空 + 长度上限兜底（上下文只影响解码先验，输出仍受拼音格子约束）。
    private var recentCommitted = ""
    private static let recentCommittedCap = 48

    private func appendRecentCommitted(_ text: String) {
        recentCommitted = String((recentCommitted + text).suffix(Self.recentCommittedCap))
    }

    // 联想态：上屏后候选栏显示后继词预测（组合区为空）。
    // 数字/空格选中追加上屏并连续联想；打字/Esc/翻页外的其他键退出。
    private var predicting = false
    private var predictionContext = ""

    private var confirmedText: String {
        confirmedStack.map(\.text).joined()
    }

    private static let punctuationMap: [String: String] = [
        ",": "，", ".": "。", "?": "？", "!": "！", ":": "：", ";": "；",
        "\\": "、", "(": "（", ")": "）",
        "[": "【", "]": "】", "<": "《", ">": "》", "\"": "\"", "-": "-",
    ]

    // MARK: - IMK 生命周期

    public func activateServer(_ sender: Any!) {
        lastCommit = nil
        engine.reloadIfChanged()
        engine.userDictionary = dictionary
        dictionary.reload()
        recentCommitted = ""  // 焦点已切换，旧缓冲与新光标前文无关
        resetAll()
        guard presentsUI else { return }
        Task { @MainActor in
            Self.daemonAvailable = await Self.daemonClient.ping() != nil
        }
    }

    public func deactivateServer(_ sender: Any!) {
        if voiceRecording {
            Self.daemonClient.cancelSession()
            voiceRecording = false
            Self.dismissVoiceOverlay()
        }
        settleRefineNow()
        exitPrediction()
        if !confirmedText.isEmpty || !rawBuffer.isEmpty {
            commitVisible(predictAfter: false)
        }
        lastCommit = nil
        bar.hide()
    }

    public func recognizedEvents(_ sender: Any!) -> Int {
        Int(NSEvent.EventTypeMask.keyDown.union(.flagsChanged).rawValue)
    }

    private let bar = CandidateBarController()

    // MARK: - 按键处理

    public func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
        guard let event else { return false }

        // 安全输入模式（密码框：Keychain 弹窗/浏览器密码域/sudo GUI）：系统置起
        // SecureEventInput，输入法必须整体让位——组句会把密码字符收进 rawBuffer/
        // recentCommitted/日志，标点映射会把 "." 改写成 "。" 毁掉密码，候选栏还会
        // 在系统对话框旁凭错位的光标矩形画出来（2026-07-27 Keychain 截图错例）。
        // 残留组合静默清掉（不上屏：残句进密码框等于泄露），语音热键同样不响应，
        // 此后所有按键原样放行，也不进上屏缓冲。
        if secureInputEnabled() {
            if voiceRecording { cancelVoice() }
            if isComposing || predicting || translationPhase != .none { resetAll() }
            return false
        }

        // 语音热键：右 Option（keyCode 61）按住/松开
        if event.type == .flagsChanged {
            if event.keyCode == 61 {
                if event.modifierFlags.contains(.option) {
                    voiceDown()
                } else {
                    voiceUp()
                }
                return voiceRecording || voiceHandledLast
            }
            return false
        }
        guard event.type == .keyDown else { return false }

        // 录音中：只响应 Esc（取消语音段），其余吞掉避免破坏状态
        if voiceRecording {
            if event.keyCode == 53 {
                cancelVoice()
            }
            return true
        }

        // 精修等待中：任何按键立即用原文继续，随后照常处理该键
        settleRefineNow()

        if event.modifierFlags.contains(.command) || event.modifierFlags.contains(.control) {
            if isComposing { commitVisible(predictAfter: false) }
            lastCommit = nil
            recentCommitted = ""
            return false
        }

        let characters = event.characters ?? ""

        // Option+数字明确表示字面数字（macOS 的 characters 可能已变成特殊符号）。
        if isComposing, event.modifierFlags.contains(.option),
           let digit = event.charactersIgnoringModifiers, digit.count == 1,
           digit.first?.isASCII == true, digit.first?.isNumber == true {
            insertRaw(digit)
            refresh()
            return true
        }

        if !isComposing {
            // 回改：Shift+Space 在非组合态把刚上屏的内容拉回 composition
            if event.keyCode == 49, event.modifierFlags.contains(.shift) {
                exitPrediction()
                return recallLastCommit()
            }
            // 联想态：数字选词；Esc 收起；其余按键先退出联想再照常处理
            if predicting {
                if characters.count == 1, let digit = characters.first?.wholeNumberValue,
                   let index = visibleCandidateIndex(for: digit) {
                    selectCandidate(at: index)
                    return true
                }
                if event.keyCode == 53 {
                    exitPrediction()
                    return true
                }
                exitPrediction()
            }
            if characters.count == 1, characters.first!.isLowercaseLatin {
                lastCommit = nil
                rawBuffer = characters
                refresh()
                return true
            }
            if let mapped = Self.punctuationMap[characters], preferences().chinesePunctuation {
                lastCommit = nil
                client()?.insertText(mapped, replacementRange: Self.replacementRange)
                appendRecentCommitted(mapped)
                return true
            }
            syncRecentCommittedForPassthrough(event)
            return false
        }

        // 翻译态优先分发（Tab/Esc/Enter/标点在翻译态语义不同；nil = 交回正常处理）
        if translationPhase != .none, let handled = handleTranslationKey(event) {
            return handled
        }

        // 保留左右选候选的习惯；Option+左右在组合串内部编辑，Home/End 到首尾。
        if event.modifierFlags.contains(.option), event.keyCode == 123 || event.keyCode == 124 {
            editingRaw = true
            rawCursor = min(rawBuffer.count, max(0, rawCursor + (event.keyCode == 123 ? -1 : 1)))
            updateMarkedText()
            return true
        }

        switch event.keyCode {
        case 53: // Esc：整体取消
            resetAll()
            return true
        case 51: // Backspace
            handleBackspace()
            return true
        case 117: // Forward Delete：只删除插入点之后的一个键
            guard rawCursor < rawBuffer.count else { return true }
            let cursor = rawCursor
            rawBuffer.remove(at: rawBuffer.index(rawBuffer.startIndex, offsetBy: cursor))
            rawCursor = cursor
            refresh()
            return true
        case 115, 119: // Home / End
            editingRaw = true
            rawCursor = event.keyCode == 115 ? 0 : rawBuffer.count
            updateMarkedText()
            return true
        case 36: // Enter：已确认 + 原始拼音
            commitFinal(confirmedText + rawBuffer, recordLearning: false)
            return true
        case 49: // Space：提交高亮候选；无候选（纯确认段）则提交确认文本
            if candidates.isEmpty {
                commitFinal(confirmedText)
            } else {
                selectCandidate(at: page * Self.pageSize + highlighted, explicit: selectionWasExplicit)
            }
            return true
        case 48: // Tab：翻译整个组合内容为英文
            startTranslation()
            return true
        case 123:
            moveHighlight(-1)
            return true
        case 124:
            moveHighlight(1)
            return true
        case 125:
            turnPage(1)
            return true
        case 126:
            turnPage(-1)
            return true
        default:
            break
        }

        if characters.count == 1, let char = characters.first {
            if let digit = char.wholeNumberValue, let index = visibleCandidateIndex(for: digit) {
                selectCandidate(at: index)
                return true
            }
            if char.isLowercaseLatin || char.isUppercaseLatin || char == "'" || char.isNumber {
                insertRaw(String(char))
                refresh()
                return true
            }
            if Self.punctuationMap[characters] != nil {
                // 全字面串（code/url/邮箱，无任何拼音音节）：标点续入 buffer 保持可编辑
                let allLiteral = engineResult?.segments.allSatisfy {
                    if case .literal = $0.kind { return true }
                    return false
                } ?? false
                if allLiteral, !rawBuffer.isEmpty {
                    insertRaw(String(char))
                    refresh()
                    return true
                }
                // 标点上屏=默默接受了当前预览，是最常见的整句正例信号，同样进埋点
                if !rawBuffer.isEmpty {
                    log(
                        "上屏 \(rawBuffer) → \(currentPreview) 预览随标点[\(currentPreview == llmConversion?.best ? "AI" : "句")]"
                            + " 上下文「\(localEngineContext().suffix(16))」")
                }
                if preferences().chinesePunctuation {
                    commitVisible(suffix: Self.punctuationMap[characters]!)
                } else {
                    commitVisible(suffix: characters)
                }
                return true
            }
        }
        commitVisible(predictAfter: false)
        lastCommit = nil
        return false
    }

    private func handleBackspace() {
        if !rawBuffer.isEmpty {
            guard rawCursor > 0 else { return }
            let cursor = rawCursor - 1
            rawBuffer.remove(at: rawBuffer.index(rawBuffer.startIndex, offsetBy: cursor))
            rawCursor = cursor
            if rawBuffer.isEmpty, confirmedStack.isEmpty {
                resetAll()
            } else {
                refresh()
            }
            return
        }
        guard let last = confirmedStack.popLast() else { return }
        if let keys = last.keys {
            // 拼音段：恢复按键
            rawBuffer = keys
        } else if let pinyin = PinyinVerifier.derivePinyin(from: last.text) {
            // 语音段 + 纯中文：反推拼音重解释（跨模态纠错 v1）——
            // 整套拼音机器（词候选/逐段确认/LLM）对语音文本直接可用
            rawBuffer = pinyin
        }
        // 语音段含英文/无法反推：直接删除该段
        refresh()
    }

    private func insertRaw(_ text: String) {
        let cursor = rawCursor
        rawBuffer.insert(contentsOf: text, at: rawBuffer.index(rawBuffer.startIndex, offsetBy: cursor))
        rawCursor = cursor + text.count
    }

    // MARK: - 语音（P2/P3）

    private var voiceHandledLast = false

    private func voiceDown() {
        guard !voiceRecording else { return }
        // 只在有文本客户端可组合时启用（IME 活动即有）
        guard Self.daemonAvailable else {
            voiceHandledLast = false
            return
        }
        clearTranslation() // 翻译态中按下语音键：回到中文组合态再录音
        settleRefineNow() // 上一段还在精修：原文先入组合区再录新段
        voiceRecording = true
        voiceHandledLast = true
        voiceLiveText = ""
        debounceTask?.cancel()

        let asrConfig = SharedConfig.loadASRConfig()
        var contextHint = typingContext()
        if !clientBlocked {
            let hotwords = dictionary.topEntries(12).joined(separator: "、")
            if !hotwords.isEmpty {
                contextHint += "\n常用词：" + hotwords
            }
        }
        let config = ASRSessionConfig(
            backend: ASRBackendID(rawValue: asrConfig.backendRaw) ?? .qwen3ASR,
            localeID: asrConfig.localeID,
            qwen3ModelID: asrConfig.qwen3ModelID,
            contextHint: contextHint.isEmpty ? nil : String(contextHint.suffix(300)),
            bluetoothMicStrategy: BluetoothMicStrategy(rawValue: asrConfig.bluetoothMicStrategyRaw)
        )
        Self.voiceOverlayModel.captureReady = false
        // IME 路径流式文本显示在组合区，浮层过程文本仅精修阶段用，清掉上一段残留
        Self.voiceOverlayModel.liveTranscript = ""
        showVoiceOverlay(.recording)
        Self.daemonClient.onCaptureReady = { [weak self] inputIsBluetooth in
            DispatchQueue.main.async {
                guard let self, self.voiceRecording else { return }
                Self.voiceOverlayModel.captureReady = true
                VoiceChime.playStart(inputIsBluetooth: inputIsBluetooth, always: asrConfig.startChimeAlways)
            }
        }
        Self.daemonClient.onUpdate = { [weak self] text in
            DispatchQueue.main.async {
                guard let self, self.voiceRecording else { return }
                self.voiceLiveText = text
                self.updateMarkedText()
            }
        }
        Self.daemonClient.onLevel = { level in
            DispatchQueue.main.async {
                Self.voiceOverlayModel.audioLevel = level
            }
        }
        Task { @MainActor in
            let json = (try? JSONEncoder().encode(config)) ?? Data()
            if let error = await Self.daemonClient.startSession(configJSON: json) {
                NSLog("aime-ime 语音启动失败: \(error)")
                self.voiceRecording = false
                self.flashVoiceOverlay(.failed("语音启动失败：\(error)"))
            }
            self.updateMarkedText()
        }
    }

    private func voiceUp() {
        guard voiceRecording else { return }
        voiceRecording = false
        showVoiceOverlay(.transcribing)
        Task { @MainActor in
            let result = await Self.daemonClient.finishSession()
            self.voiceLiveText = ""
            switch result {
            case .success(let asr):
                self.integrateVoiceResult(asr.text)
            case .failure(let error):
                self.updateMarkedText()
                self.flashVoiceOverlay(.failed("转写失败：\(error.localizedDescription)"))
            }
        }
    }

    private func cancelVoice() {
        voiceRecording = false
        voiceLiveText = ""
        Self.daemonClient.cancelSession()
        Self.dismissVoiceOverlay()
        updateMarkedText()
    }

    /// P3 消歧分流：ASR 文本与当前拼音音节匹配 → 是"把拼音说了一遍"，替换预览；
    /// 不匹配 → 是新内容，追加为语音段。
    private func integrateVoiceResult(_ text: String) {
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
        let config = SharedConfig.loadLLMConfig()
        let aiAvailable = !config.apiKey.isEmpty && !preferences().pureLocalMode && !clientBlocked
        let skipShort = aiAvailable && VoiceRefiner.canSkipRefine(trimmed)
        if skipShort {
            RefineLog.log("精修跳过 超短文本 原文\(trimmed.count)字")
        }
        if aiAvailable, !skipShort {
            startVoiceRefine(trimmed, config: config)
        } else {
            appendVoiceSegment(trimmed)
            flashVoiceOverlay(.done, refineSkipped: true)
        }
    }

    /// 语音段入组合区（精修完成、失败回退或未配置时调用）
    private func appendVoiceSegment(_ text: String) {
        confirmedStack.append(ConfirmedSegment(text: text, keys: nil, source: .voice))
        learnVoice(text)
        rebuildCandidates()
        updateMarkedText()
    }

    private func startVoiceRefine(_ raw: String, config: PinyinLLMConfig) {
        refinePendingText = raw
        rebuildCandidates()
        updateMarkedText()
        let context = typingContext()
        Self.voiceOverlayModel.usedContext = !context.isEmpty
        // 与 app 热键路径一致：精修期间浮层先展示原文，流式结果到达后逐步替换
        Self.voiceOverlayModel.liveTranscript = raw
        showVoiceOverlay(.refining)
        refineTask = Task { @MainActor [weak self] in
            var refined: String?
            do {
                refined = try await VoiceRefiner().refine(
                    transcript: raw,
                    appName: nil,
                    textBeforeCursor: context.isEmpty ? nil : String(context.suffix(200)),
                    style: SharedConfig.refineStyle,
                    config: config,
                    onPartial: { [weak self] partial in
                        DispatchQueue.main.async {
                            guard let self, self.refinePendingText == raw else { return }
                            Self.voiceOverlayModel.liveTranscript = partial
                        }
                    }
                )
            } catch {
                if !(error is CancellationError) { NSLog("aime-ime 语音精修失败: \(error)") }
            }
            guard let self, !Task.isCancelled, self.refinePendingText == raw else { return }
            self.refinePendingText = ""
            self.refineTask = nil
            let cleaned = (refined ?? raw)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "。，！？"))
            let final = cleaned.isEmpty ? raw : cleaned
            self.appendVoiceSegment(final)
            if refined == nil {
                self.flashVoiceOverlay(.done, refineSkipped: true)
            } else {
                Self.dismissVoiceOverlay()
            }
        }
    }

    /// 精修等待中被打断（按键/再次录音/失活）：取消请求，原文立即入组合区
    private func settleRefineNow() {
        guard !refinePendingText.isEmpty else { return }
        refineTask?.cancel()
        refineTask = nil
        let raw = refinePendingText
        refinePendingText = ""
        Self.dismissVoiceOverlay()
        appendVoiceSegment(raw)
    }

    // MARK: - 翻译（v1，Tab 触发）

    /// 翻译态按键分发。返回 true=已处理；nil=交回正常路径
    /// （Space/方向/数字直接作用于译文候选，字母先退出翻译态再照常追加）。
    private func handleTranslationKey(_ event: NSEvent) -> Bool? {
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
        // 其余按键（字母等）：退出翻译态，交回正常处理（字母会照常进 rawBuffer）
        clearTranslation()
        return nil
    }

    private func startTranslation() {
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
        translationPhase = .pending
        translationSource = source
        barHint = "翻译中…"
        showBar()
        updateMarkedText()
        let context = contextBeforeCursor()
        translationTask = Task { @MainActor [weak self] in
            do {
                let result = try await Translator().translate(source, context: context, config: config)
                guard let self, self.translationPhase == .pending, self.translationSource == source else { return }
                self.translationResult = result
                self.translationPhase = .shown
                self.barHint = ""
                self.rebuildCandidates()
                self.updateMarkedText()
            } catch {
                guard let self, !Task.isCancelled,
                      self.translationPhase == .pending, self.translationSource == source else { return }
                self.clearTranslation()
                self.barHint = "翻译失败，Tab 重试"
                self.rebuildCandidates()
                self.updateMarkedText()
            }
        }
    }

    /// 清除翻译状态（不刷新 UI，调用方决定后续渲染）。
    private func clearTranslation() {
        translationTask?.cancel()
        translationTask = nil
        translationPhase = .none
        translationSource = ""
        translationResult = nil
        barHint = ""
    }

    /// 退出翻译态并恢复中文组合的候选与组合区。
    private func exitTranslation() {
        clearTranslation()
        rebuildCandidates()
        updateMarkedText()
    }

    private func showHint(_ text: String) {
        barHint = text
        showBar()
    }

    // MARK: - 状态

    var isComposing: Bool {
        !rawBuffer.isEmpty || !confirmedStack.isEmpty || !refinePendingText.isEmpty
    }

    private var llmFresh: Bool {
        preferences().pinyinAIEnabled && llmConversion != nil && convertedFor == rawBuffer
    }

    var currentPreview: String {
        guard !rawBuffer.isEmpty else { return "" }
        let index = page * Self.pageSize + highlighted
        guard candidates.indices.contains(index) else { return rawBuffer }
        let candidate = candidates[index]
        guard let typedLength = candidate.typedLength else { return candidate.text }
        let consumed = PinyinEngine.consumedKeyLength(raw: rawBuffer, typedLength: typedLength)
        let tail = String(rawBuffer.dropFirst(consumed))
        guard !tail.isEmpty else { return candidate.text }
        let result = engine.analyze(tail, fuzzyRuleIDs: preferences().fuzzyRuleIDs,
                                    context: localEngineContext() + candidate.text)
        let remainder = result.wordCandidates.first.flatMap { $0.isAbbreviation ? $0.word : nil }
            ?? result.localSentence ?? tail
        return candidate.text + remainder
    }

    private func commitVisible(suffix: String = "", predictAfter: Bool = true) {
        let index = page * Self.pageSize + highlighted
        if translationPhase == .shown, candidates.indices.contains(index) {
            let candidate = candidates[index]
            commitFinal(candidate.text + suffix, recordLearning: candidate.kind != .translation,
                        predictAfter: predictAfter)
            return
        }
        commitFinal(confirmedText + currentPreview + suffix, predictAfter: predictAfter)
    }

    private func visibleCandidateIndex(for digit: Int) -> Int? {
        guard (1...Self.pageSize).contains(digit) else { return nil }
        let index = page * Self.pageSize + digit - 1
        return candidates.indices.contains(index) ? index : nil
    }

    private func clearActiveBuffer() {
        revision &+= 1
        rawBuffer = ""
        editingRaw = false
        engineResult = nil
        llmConversion = nil
        convertedFor = ""
        llmTopDemoted = false
        llmIsLocal = false
        debounceTask?.cancel()
    }

    private func resetAll() {
        confirmedStack = []
        screenContextCache = nil
        clearActiveBuffer()
        clearTranslation()
        predicting = false
        predictionContext = ""
        candidates = []
        highlighted = 0
        page = 0
        highestPresentedPage = 0
        selectionWasExplicit = false
        voiceRecording = false
        voiceLiveText = ""
        refineTask?.cancel()
        refineTask = nil
        refinePendingText = ""
        Self.dismissVoiceOverlay()
        bar.hide()
        client()?.setMarkedText(
            "", selectionRange: NSRange(location: 0, length: 0), replacementRange: Self.replacementRange
        )
    }

    /// recordLearning=false 用于提交译文：整句英文抽词会污染用户词库（满是 the/have 类常用词）
    /// predictAfter=false 用于失焦提交（deactivateServer）：切走时不能弹联想栏
    private func commitFinal(_ text: String, recordLearning: Bool = true, predictAfter: Bool = true) {
        if !text.isEmpty, let client = client() {
            let stackSnapshot = confirmedStack
            let bufferSnapshot = rawBuffer
            client.insertText(text, replacementRange: Self.replacementRange)
            appendRecentCommitted(text)
            let cursor = client.selectedRange().location
            lastCommit = CommitRecord(
                text: text, date: Date(), cursorAfter: cursor,
                stack: stackSnapshot, rawBuffer: bufferSnapshot
            )
            if recordLearning { learn(text) }
        }
        resetAll()
        if predictAfter, recordLearning, !text.isEmpty {
            enterPrediction(context: text)
        }
    }

    // MARK: - 联想（上屏后预测下一词）

    private func enterPrediction(context: String) {
        guard preferences().predictionEnabled else { return }
        guard let last = context.unicodeScalars.last, last.properties.isIdeographic else { return }
        let words = engine.predictions(context: context)
        guard !words.isEmpty else { return }
        predicting = true
        predictionContext = context
        candidates = words.map { Candidate(text: $0, kind: .prediction, typedLength: nil) }
        highlighted = 0
        page = 0
        showBar()
    }

    private func commitPrediction(_ text: String) {
        lastCommit = nil
        client()?.insertText(text, replacementRange: Self.replacementRange)
        appendRecentCommitted(text)
        let context = predictionContext + text
        exitPrediction()
        enterPrediction(context: context)  // 连续联想
    }

    private func exitPrediction() {
        guard predicting else { return }
        predicting = false
        predictionContext = ""
        candidates = []
        highlighted = 0
        page = 0
        bar.hide()
    }

    // MARK: - 回改（P4）

    private func recallLastCommit() -> Bool {
        guard let record = lastCommit, let client = client() else { return false }
        lastCommit = nil
        // 守卫：10 秒内 && 光标未移动
        guard Date().timeIntervalSince(record.date) < 10 else { return false }
        let selection = client.selectedRange()
        let cursor = selection.location
        guard selection.length == 0, cursor != NSNotFound, cursor == record.cursorAfter else { return false }
        let length = record.text.utf16.count
        guard cursor >= length else { return false }
        let range = NSRange(location: cursor - length, length: length)
        guard client.attributedSubstring(from: range)?.string == record.text else { return false }
        // 删掉刚上屏的文本，恢复组合态
        client.insertText("", replacementRange: NSRange(location: cursor - length, length: length))
        if recentCommitted.hasSuffix(record.text) {
            recentCommitted.removeLast(record.text.count)
        } else {
            recentCommitted = ""
        }
        confirmedStack = record.stack
        rawBuffer = record.rawBuffer
        if !rawBuffer.isEmpty {
            refresh()
        } else if let last = confirmedStack.last, last.keys == nil {
            // 纯语音提交的回改：直接进入"退格转拼音"路径可再修
            rebuildCandidates()
            updateMarkedText()
        } else {
            rebuildCandidates()
            updateMarkedText()
        }
        return true
    }

    // MARK: - 刷新与候选

    func refresh() {
        revision &+= 1
        debounceTask?.cancel()
        highestPresentedPage = 0
        selectionWasExplicit = false
        clearTranslation()
        guard !rawBuffer.isEmpty else {
            clearActiveBuffer()
            updateMarkedText()
            rebuildCandidates()
            return
        }
        engineResult = engine.analyze(
            rawBuffer, fuzzyRuleIDs: preferences().fuzzyRuleIDs, context: localEngineContext())
        if convertedFor != rawBuffer {
            llmConversion = nil
        }
        rebuildCandidates()
        updateMarkedText()
        scheduleConversion()
    }

    private func rebuildCandidates(preservingVisible: Bool = false) {
        // 翻译态：候选 = 首选译文 + 备选译法 + [原]中文（选原文 = 反悔通道）
        if translationPhase == .shown, let result = translationResult {
            var list = [Candidate(text: result.best, kind: .translation, typedLength: nil)]
            if let alternative = result.alternative, alternative != result.best {
                list.append(Candidate(text: alternative, kind: .translation, typedLength: nil))
            }
            list.append(Candidate(text: translationSource, kind: .translationSource, typedLength: nil))
            candidates = list
            highlighted = 0
            page = 0
            showBar()
            return
        }
        var list: [Candidate] = []
        if !rawBuffer.isEmpty {
            // 简拼领先时（纯声母串，解析靠纠错硬修）AI/整句都基于垃圾切分（nh→"路"），
            // 让位给简拼词：AI 后置到词候选之后，整句不展示
            let abbrLeads = engineResult?.wordCandidates.first?.isAbbreviation == true
            if !abbrLeads, llmFresh, let conversion = llmConversion {
                switch llmVerdict {
                case .pass:
                    list.append(Candidate(text: conversion.best, kind: .llmBest, typedLength: nil))
                    if let alternative = conversion.alternative,
                       llmIsLocal || PinyinVerifier.verify(
                           candidate: alternative, segments: engineResult?.segments ?? []) == .pass {
                        list.append(Candidate(text: alternative, kind: .llmAlternative, typedLength: nil))
                    }
                case .demote, .reject:
                    break
                }
            }
            if !abbrLeads, let local = engineResult?.localSentence,
               !list.contains(where: { $0.text == local }) {
                list.append(Candidate(text: local, kind: .localSentence, typedLength: nil))
            }
            // 短输入为精确整词保留首屏位置，避免三条近似整句挤走可直接确认的词。
            let exactWords = engineResult?.wordCandidates.filter { word in
                !word.usedFuzzy && !word.isAbbreviation && word.syllableCount <= 3
                    && PinyinEngine.consumedKeyLength(raw: rawBuffer,
                        typedLength: word.typedLength + word.literalPrefix.count) == rawBuffer.count
            } ?? []
            if !abbrLeads {
                for word in exactWords.prefix(2) {
                    let text = word.literalPrefix + word.word
                    if !list.contains(where: { $0.text == text }) {
                        list.append(Candidate(text: text, kind: .word,
                                              typedLength: word.typedLength + word.literalPrefix.count))
                    }
                }
            }
            // 句级备选：beam 次优路径（首选整句不对时按 2/3 换句，不必退到逐词）
            if !abbrLeads {
                for alternative in engineResult?.localAlternatives ?? []
                where !list.contains(where: { $0.text == alternative }) {
                    list.append(Candidate(text: alternative, kind: .localSentence, typedLength: nil))
                }
            }
            // 仲裁后置的 AI 候选：排句候选之后、词候选之前。原先排在最多 16 条词
            // 候选之后＝必然掉出第 1 页，"后置"实际成了"隐藏"（chuang：AI 解对的
            // 「床」直接不可见）。后置的本意只是不置顶，不是不展示。
            if !abbrLeads, llmFresh, llmVerdict == .demote, let best = llmConversion?.best,
               !list.contains(where: { $0.text == best }) {
                list.append(Candidate(text: best, kind: .llmBest, typedLength: nil))
            }
            var emojiBudget = 2
            var seenWords = Set(list.map(\.text))
            for word in engineResult?.wordCandidates ?? [] {
                // 词本身可能与 AI/整句候选重复而不再展示，但 emoji 仍要出
                // （weixiao 的"微笑"通常正是 AI 首选——emoji 挂在词条目上会被去重连坐）
                let text = word.literalPrefix + word.word
                let consumed = word.literalPrefix.count + word.typedLength
                if seenWords.insert(text).inserted {
                    list.append(Candidate(text: text, kind: .word, typedLength: consumed))
                }
                if emojiBudget > 0 {
                    for emoji in EmojiTable.emojis(for: word.word).prefix(emojiBudget)
                    where seenWords.insert(word.literalPrefix + emoji).inserted {
                        list.append(Candidate(text: word.literalPrefix + emoji, kind: .emoji, typedLength: consumed))
                        emojiBudget -= 1
                    }
                }
            }
            // 简拼领先时后置的 AI 候选（过验才展示；仲裁后置的也走这里，双重后置取更后）
            if abbrLeads, llmFresh, llmVerdict != .reject, let best = llmConversion?.best,
               !list.contains(where: { $0.text == best }) {
                list.append(Candidate(text: best, kind: .llmBest, typedLength: nil))
            }
            list.append(Candidate(text: rawBuffer, kind: .raw, typedLength: nil))
        }
        if preservingVisible {
            let existing = Set(candidates.map(\.text))
            let additions = list.filter { !existing.contains($0.text) }
            let insertion = min(candidates.count, (highestPresentedPage + 1) * Self.pageSize)
            candidates.insert(contentsOf: additions, at: insertion)
        } else {
            candidates = list
            highlighted = 0
            page = 0
        }
        showBar()
    }

    private func showBar() {
        highestPresentedPage = max(highestPresentedPage, page)
        guard presentsUI else { return }
        guard isComposing || predicting, !candidates.isEmpty || !barHint.isEmpty else {
            bar.hide()
            return
        }
        let start = page * Self.pageSize
        let slice = Array(candidates[start ..< min(start + Self.pageSize, candidates.count)])
        let items = slice.enumerated().map { index, candidate in
            CandidateDisplayItem(id: start + index, text: candidate.text, tag: candidate.tag)
        }
        let pageCount = (candidates.count + Self.pageSize - 1) / Self.pageSize
        bar.show(
            items: items,
            highlighted: highlighted,
            pageInfo: barHint.isEmpty ? (pageCount > 1 ? "\(page + 1)/\(pageCount)" : "") : barHint,
            near: caretRect()
        )
        bar.onSelect = { [weak self] index in self?.selectCandidate(at: index) }
    }

    private func caretRect() -> NSRect {
        client()?.caretRect() ?? .zero
    }

    private func moveHighlight(_ delta: Int) {
        let start = page * Self.pageSize
        let pageItemCount = min(Self.pageSize, candidates.count - start)
        guard pageItemCount > 0 else { return }
        selectionWasExplicit = true
        highlighted = (highlighted + delta + pageItemCount) % pageItemCount
        showBar()
        updateMarkedText()
    }

    private func turnPage(_ delta: Int) {
        let pageCount = (candidates.count + Self.pageSize - 1) / Self.pageSize
        guard pageCount > 1 else { return }
        selectionWasExplicit = true
        page = (page + delta + pageCount) % pageCount
        highlighted = 0
        showBar()
        updateMarkedText()
    }

    func selectCandidate(at index: Int, explicit: Bool = true) {
        guard index >= 0, index < candidates.count else { return }
        selectionWasExplicit = explicit
        page = index / Self.pageSize
        highlighted = index % Self.pageSize
        let candidate = candidates[index]
        logSelection(candidate, index: index)
        switch candidate.kind {
        case .llmBest, .llmAlternative, .localSentence, .raw:
            commitFinal(confirmedText + candidate.text)
        case .translation:
            // 译文覆盖整个组合内容（含 confirmedText），单独提交
            commitFinal(candidate.text, recordLearning: false)
        case .translationSource:
            commitFinal(candidate.text)
        case .word, .emoji:
            partialConfirm(candidate)
        case .prediction:
            commitPrediction(candidate.text)
        }
    }

    /// 上屏埋点：与「解码」行成对（同一 rawBuffer 可关联），记录用户实际选择——
    /// 真实分布评测集的标注来源。评测闭环此前只照得到七套人造集，而线上 43% 的
    /// 带上下文解码含英文混排、评测集为 0，bug 反复出现的根因就是这个分布偏移。
    /// 只记拼音组合态的选择；联想/翻译/emoji 与整句评测无关不记。
    private func logSelection(_ candidate: Candidate, index: Int) {
        guard !rawBuffer.isEmpty else { return }
        switch candidate.kind {
        case .llmBest, .llmAlternative, .localSentence, .word, .raw:
            let tag = candidate.tag.isEmpty ? "词" : candidate.tag
            log(
                "上屏 \(rawBuffer) → \(candidate.text) 第\(index + 1)条[\(tag)]"
                    + " 上下文「\(localEngineContext().suffix(16))」")
        case .emoji, .prediction, .translation, .translationSource:
            break
        }
    }

    private func partialConfirm(_ candidate: Candidate) {
        guard let typedLength = candidate.typedLength else { return }
        let keyLength = PinyinEngine.consumedKeyLength(raw: rawBuffer, typedLength: typedLength)
        guard keyLength > 0 else { return }
        let consumedKeys = String(rawBuffer.prefix(keyLength))
        confirmedStack.append(ConfirmedSegment(text: candidate.text, keys: consumedKeys, source: .pinyin,
                                                learningWeight: selectionWasExplicit ? 2 : 1))
        let remaining = String(rawBuffer.dropFirst(keyLength))
        clearActiveBuffer()
        rawBuffer = remaining
        if rawBuffer.isEmpty {
            commitFinal(confirmedText)
        } else {
            refresh()
        }
    }

    // MARK: - 组合区渲染

    private static let replacementRange = NSRange(location: NSNotFound, length: 0)

    /// 已确认段=粗下划线；拼音预览=实线（LLM 过验）/点线；录音流式段=点线；
    /// 翻译态=高亮译文整体实线（左右键切候选时跟随）
    private func updateMarkedText() {
        guard let client = client() else { return }
        // 宿主更新组合区后重新取 caret，涵盖换行、预览长度变化及组合串内移动。
        defer { showBar() }
        if translationPhase == .shown {
            let index = page * Self.pageSize + highlighted
            let text = (index < candidates.count ? candidates[index].text : translationResult?.best)
                ?? translationSource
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
            if editingRaw {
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
        if voiceRecording {
            let live = voiceLiveText.isEmpty ? "🎤…" : voiceLiveText
            attributed.append(NSAttributedString(string: live, attributes: [
                .underlineStyle: NSUnderlineStyle.patternDot.union(.single).rawValue,
                .markedClauseSegment: 2,
            ]))
        }
        if !refinePendingText.isEmpty {
            // 精修等待中：原文以点线段展示，完成后被精修文本（粗下划线确认段）替换
            attributed.append(NSAttributedString(string: refinePendingText, attributes: [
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
        client.setMarkedText(
            attributed,
            selectionRange: NSRange(location: editingRaw
                ? confirmedText.utf16.count + rawBuffer.prefix(rawCursor).utf16.count : attributed.length, length: 0),
            replacementRange: Self.replacementRange
        )
    }

    // MARK: - LLM（180ms 防抖 + 回验）

    private func scheduleConversion() {
        guard automaticallyConverts, preferences().pinyinAIEnabled else {
            debounceTask?.cancel()
            return
        }
        let snapshot = rawBuffer
        let revision = self.revision
        debounceTask?.cancel()
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled else { return }
            await self?.convertNow(snapshot, revision: revision)
        }
    }

    /// 本地 LLM 置顶仲裁（评测 2026-07-22）：无上下文的短输入（≤3 音节）缺消歧
    /// 信息，裸 LM 概率偏向高频字组合（dingbu→丁不 压过 顶部），结果不在句引擎
    /// beam 前 2 名就后置——短词集零错杀且救回全部人名拆分错例。长句或有上下文
    /// 不设门禁：LLM 整句收益大量来自 beam 之外（全集门禁 84.1%→63.6%，不可行）。
    /// 门禁条件按"解码器实际吃到的上下文"判，不是字符串非空：纯 ASCII 前文对解码
    /// 等同于无上下文，若按非空放行就会把裸解结果直接顶上去（shandiao→「单调」置顶）。
    /// 调用方已把残片上下文（无两个连续汉字）折算成空串传入，与真正喂给解码器的
    /// 内容一致（见 convertNow 的 decodeContext）。
    private func shouldDemoteLocalTop(_ sentence: String, context: String) -> Bool {
        guard !Self.hasDecodableContext(context), let engineResult else { return false }
        let syllableCount = engineResult.segments.reduce(0) { sum, segment in
            if case .pinyin(let syllables) = segment.kind { return sum + syllables.count }
            return sum
        }
        guard (1 ... 3).contains(syllableCount) else { return false }
        let top2 = engineResult.localNBest.prefix(2)
        return !top2.isEmpty && !top2.contains(sentence)
    }

    @MainActor
    func convertNow(_ snapshot: String, revision: UInt64) async {
        guard preferences().pinyinAIEnabled,
              revision == self.revision, !Task.isCancelled,
              snapshot == rawBuffer, !snapshot.isEmpty, !voiceRecording else { return }
        // 本地拼音 LLM（daemon 常驻，约束解码）：纯本地推理，不受 pureLocalMode/
        // 屏蔽应用限制；成功即替代云端，失败静默降级到下面的云端路径
        if conversionProvider != nil || (preferences().localLLMEnabled && Self.daemonAvailable) {
            let fuzzyIDs = Array(preferences().fuzzyRuleIDs)
            // 上下文条件解码：推理纯本地，但读屏/缓冲尊重按应用屏蔽；已确认段始终可用。
            // 必须用组合开始时的读屏缓存（与本地引擎同源）：转换发生在组合中途，此刻
            // 宿主输入框里躺着我们自己的 marked text，现读屏会把正在打的拼音错乱地
            // 读回来（「，oukoabd」= baokuo 的自回声），白占 24 字符上下文窗口。
            let localContext = localEngineContext()
            // 残片上下文（凑不出两个连续汉字）按裸解处理：不喂解码器，
            // 同时让下面的短输入置顶仲裁生效（脏上下文比无上下文更毒）。
            let decodeContext = Self.hasQualityContext(localContext) ? localContext : nil
            // 取 2 条：评测（2026-07-25，三套整句集）显示正确答案落在第 2 条能再拿
            // +2.0~4.5pp（调参 84.1→88.6、开发 68.1→72.3、盲测 66.0→68.0），第 3 条
            // 起边际趋零（+0~0.8pp），不值候选栏一格。两条同出一次 beam，无额外延迟。
            let sentences: [String]
            if let conversionProvider {
                // 只替换传输层，回验、代次检查与 UI 发布仍走生产路径。
                let result = await conversionProvider(snapshot, decodeContext ?? "")
                sentences = result.map { [$0.best] + ($0.alternative.map { [$0] } ?? []) } ?? []
            } else {
                sentences = await Self.daemonClient.convertPinyinTopK(
                    raw: snapshot, fuzzyRuleIDs: fuzzyIDs, context: decodeContext, limit: 2)
            }
            if let sentence = sentences.first, !sentence.isEmpty {
                guard revision == self.revision, !Task.isCancelled, preferences().pinyinAIEnabled,
                      snapshot == rawBuffer, !voiceRecording else { return }
                let alternative = sentences.dropFirst().first.flatMap {
                    $0.isEmpty || $0 == sentence ? nil : $0
                }
                llmConversion = PinyinConversion(best: sentence, alternative: alternative)
                llmIsLocal = true
                convertedFor = snapshot
                // 约束解码逐字来自拼音格子，读音免回验；但短输入无上下文时置顶要过仲裁
                llmTopDemoted = shouldDemoteLocalTop(sentence, context: decodeContext ?? "")
                llmVerdict = llmTopDemoted ? .demote : .pass
                log(
                    "解码 \(snapshot) → \(sentence)\(alternative.map { "｜" + $0 } ?? "")"
                        + " 上下文「\(localContext.suffix(16))」"
                        + (decodeContext == nil ? "(无可信汉字=裸解)" : "")
                        + (llmTopDemoted ? " 置顶后置" : ""))
                guard translationPhase == .none else { return }
                rebuildCandidates(preservingVisible: true)
                updateMarkedText()
                return
            }
            guard revision == self.revision, !Task.isCancelled,
                  preferences().pinyinAIEnabled, snapshot == rawBuffer else { return }
        }
        guard conversionProvider == nil else { return }
        // 隐私：纯本地模式 / 屏蔽应用内不发 LLM，本地整句照常工作
        guard !preferences().pureLocalMode, !clientBlocked else { return }
        let config = SharedConfig.loadLLMConfig()
        guard !config.apiKey.isEmpty else { return }
        // 与本地路径同理：组合中途现读屏会读回自己的 marked text，用组合开始的缓存
        let context = localEngineContext()
        do {
            let result = try await PinyinConverter().convert(
                raw: snapshot,
                segments: engineResult?.segments ?? PinyinSegmenter.segment(snapshot),
                context: context.isEmpty ? nil : context,
                userDictEntries: dictionary.topEntries(),
                config: config,
                boundaryAlternatives: engineResult?.boundaryAlternatives ?? []
            )
            guard revision == self.revision, !Task.isCancelled, preferences().pinyinAIEnabled,
                  snapshot == rawBuffer, !voiceRecording else { return }
            llmConversion = result
            convertedFor = snapshot
            llmVerdict = PinyinVerifier.verify(
                candidate: result.best, segments: engineResult?.segments ?? []
            )
            llmTopDemoted = false
            llmIsLocal = false
            // 翻译态中只存结果不动 UI（避免打断译文候选浏览），退出翻译态时自然生效
            guard translationPhase == .none else { return }
            // 已展示过的页面保持编号稳定；AI 只补充到尚未浏览的位置。
            rebuildCandidates(preservingVisible: true)
            updateMarkedText()
        } catch {
            // LLM 失败：本地预览继续工作
        }
    }

    // MARK: - 上下文与词库

    private var clientBlocked: Bool {
        SharedConfig.isBlocked(bundleID: client()?.bundleIdentifier())
    }

    /// 非组合态放行给应用的按键会改动光标前文，最近上屏缓冲跟着同步：
    /// 可见字符追加、退格删末字、移动光标的键清空（此后缓冲与光标前文脱节）。
    private func syncRecentCommittedForPassthrough(_ event: NSEvent) {
        lastCommit = nil
        switch event.keyCode {
        case 51: // Backspace
            if !recentCommitted.isEmpty { recentCommitted.removeLast() }
        case 117: // Forward Delete：光标前文不变
            break
        case 36, 76: // Enter：换行/发送后前文语义仍连续（聊天场景上一条就是上下文）
            break
        case 115, 116, 119, 121, 123, 124, 125, 126: // Home/PgUp/End/PgDn/方向键
            recentCommitted = ""
        default:
            if let chars = event.characters, !chars.isEmpty,
               chars.unicodeScalars.allSatisfy({ $0.value >= 0x20 }) {
                appendRecentCommitted(chars)
            }
        }
    }

    /// 语音路径的光标前文：读屏优先，读不到（应用不支持或被屏蔽）用最近上屏缓冲兜底，
    /// 再接当前组合的已确认段。屏蔽应用内读屏与缓冲都不用（缓冲可能含该应用内的敏感输入），
    /// 只保留已确认段。拼音转换路径不要用这个——组合中途现读屏会读回自己的
    /// marked text，改用 localEngineContext 的组合开始缓存。
    private func typingContext() -> String {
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
    private func resolvedCursorPrefix() -> String {
        let screen = contextBeforeCursor() ?? ""
        if Self.hasQualityContext(screen) {
            // 读屏×缓冲交叉验证（2026-07-27 qishi→期是）：Electron 类宿主的
            // attributedSubstring 不止会返回空/纯 ASCII，还会返回头尾拼接的非连续
            // 脏文本（「为啥codex总是认为本机…登录失效？」读成「为啥codex总是认
            // 失效？」）——含汉字，骗过上面的判断，顶掉内容正确的缓冲；残句还让
            // 「失效期是」成为模型眼里的自然续写，脏上下文比无上下文更毒。
            // 缓冲是 IME 亲手上屏的 ground truth：诚实的读屏与缓冲必有一方是另一方
            // 的后缀（按解码器真正吃到的 CJK 序列比——ASCII/标点两边口径不一致，
            // 且 encodeContext 本就丢弃）。互不为后缀＝读屏损坏，信缓冲；一致仍用
            // 读屏——它通常更长（含缓冲清空/封顶前的更早前文）。
            let screenCJK = Self.decodableChars(screen)
            let bufferCJK = Self.decodableChars(recentCommitted)
            if !bufferCJK.isEmpty, !screenCJK.hasSuffix(bufferCJK), !bufferCJK.hasSuffix(screenCJK) {
                log("读屏与缓冲不一致，改用缓冲 读屏「\(screen.suffix(16))」缓冲「\(recentCommitted.suffix(16))」")
                return recentCommitted
            }
            return screen
        }
        if Self.hasDecodableContext(recentCommitted) { return recentCommitted }
        return screen.isEmpty ? recentCommitted : screen
    }

    /// 本地约束解码真正吃得到的上下文＝至少有一个汉字（见 encodeContext）。
    private static func hasDecodableContext(_ text: String) -> Bool {
        text.contains(where: \.isChineseCharacter)
    }

    /// 上下文可信门槛＝至少两个**连续**汉字。孤立单字多半是 URL/代码缝隙里的
    /// 残片，连一个 bigram 都凑不出，作先验只有毒性（见 resolvedCursorPrefix）。
    private static func hasQualityContext(_ text: String) -> Bool {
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
    private static func decodableChars(_ text: String) -> String {
        String(text.filter(\.isChineseCharacter))
    }

    /// 拼音路径（本地引擎 + 本地/云端 LLM 转换）共用的光标前文：与 typingContext
    /// 同源，但每次组合只在开始时读一次屏并缓存——一是读屏 IPC 不能进逐键路径
    /// （refresh 每键都跑），二是组合中途输入框里躺着我们自己的 marked text，现读
    /// 会把正在打的拼音错乱地读回来（「，oukoabd」）。首键 refresh 先于
    /// updateMarkedText 填缓存，拿到的是干净的组合前前文；组合期间光标不动，
    /// 缓存不会失真。组合结束（resetAll）失效。屏蔽应用同样只留已确认段——
    /// gram 查询纯本地，但缓存可能含该应用内的敏感前文，各路径同一口径最省心。
    private var screenContextCache: String?

    private func localEngineContext() -> String {
        guard !clientBlocked else { return confirmedText }
        if screenContextCache == nil {
            screenContextCache = resolvedCursorPrefix()
        }
        return (screenContextCache ?? "") + confirmedText
    }

    private func contextBeforeCursor() -> String? {
        guard !clientBlocked, let client = client() else { return nil }
        let selection = client.selectedRange()
        guard selection.location != NSNotFound, selection.location > 0 else { return nil }
        let start = max(0, selection.location - 120)
        let range = NSRange(location: start, length: selection.location - start)
        return client.attributedSubstring(from: range)?.string
    }

    private func learn(_ text: String) {
        guard text != rawBuffer else { return }
        var explicit: [(String, String?, Int)] = confirmedStack.compactMap { segment in
            segment.keys.map { (segment.text, Optional($0), segment.learningWeight) }
        }
        let index = page * Self.pageSize + highlighted
        if !rawBuffer.isEmpty, candidates.indices.contains(index) {
            let candidate = candidates[index]
            if candidate.kind == .word || candidate.kind == .localSentence || candidate.kind == .llmBest
                || candidate.kind == .llmAlternative {
                let length = candidate.typedLength.map { PinyinEngine.consumedKeyLength(raw: rawBuffer, typedLength: $0) }
                    ?? rawBuffer.count
                explicit.append((candidate.text, String(rawBuffer.prefix(length)), selectionWasExplicit ? 2 : 1))
            }
        }
        var learned = Set<String>()
        var samples: [UserDictionary.Selection] = []
        for (word, keys, weight) in explicit where word.allSatisfy(\.isChineseCharacter) && word.count <= 12 {
            guard learned.insert(word).inserted else { continue }
            let syllables = keys.map { PinyinSegmenter.segment($0, enabledFuzzyRuleIDs: []).flatMap { segment -> [Syllable] in
                if case .pinyin(let values) = segment.kind { return values }
                return []
            } } ?? []
            let readingsMatch = zip(word, syllables).allSatisfy { char, syllable in
                PinyinVerifier.readings(of: char).contains {
                    $0.replacingOccurrences(of: "v", with: "u") == syllable.text.replacingOccurrences(of: "v", with: "u")
                }
            }
            let exactKey = readingsMatch && syllables.count == word.count && syllables.allSatisfy { $0.source == .exact }
                ? syllables.map(\.text).joined(separator: " ") : nil
            samples.append(.init(word, pinyinKey: exactKey, weight: weight))
        }
        // 分词学习：单字、长句中的词、英文术语都可学习，标点不进入字典 key。
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let word = String(text[range])
            if learned.insert(word).inserted {
                samples.append(.init(word))
            }
            return true
        }
        dictionary.record(samples, source: "pinyin")
    }

    private func learnVoice(_ text: String) {
        if (2 ... 8).contains(text.count) {
            dictionary.record(text, source: "voice")
        }
    }
}

extension Character {
    var isLowercaseLatin: Bool { isASCII && isLowercase && isLetter }
    var isUppercaseLatin: Bool { isASCII && isUppercase && isLetter }
}
