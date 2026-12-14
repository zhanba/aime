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

/// M4 组合逻辑：拼音 + 语音双模态共享一个 composition。
/// - 语音（按住右 Option）经 daemon XPC 流式进入组合区；
/// - 消歧自动分流：ASR 结果与当前拼音音节匹配 → 替换预览；不匹配 → 追加语音段；
/// - Shift+Space 回改：刚上屏的内容重回 composition；
/// - 退格到语音段：纯中文反推拼音重解释（跨模态纠错 v1）；
/// - Tab 翻译（v1）：整个组合内容中→英，译文进候选栏，可逆（Tab/Esc 退回中文态）。
@MainActor
public final class InputSession {
    let clientProvider: () -> InputClient?
    var engine: PinyinEngine
    let dictionary: UserDictionary
    let preferences: () -> InputPreferences
    let presentsUI: Bool
    let automaticallyConverts: Bool
    let asynchronousAnalysis: Bool
    lazy var analysis = LocalAnalysisCoordinator(engine: engine)
    var localJob: LocalAnalysisCoordinator.Job?
    let secureInputEnabled: () -> Bool
    let log: (String) -> Void
    /// 可注入延迟结果，覆盖真实异步写回路径而不启动模型或网络。
    var conversionProvider: ((String, String) async -> PinyinConversion?)?
    var revision: UInt64 = 0
    var highestPresentedPage = 0
    var selectionWasExplicit = false

    public init(
        client: @escaping () -> InputClient?, engine: PinyinEngine? = nil,
        dictionary: UserDictionary = .shared,
        preferences: @escaping () -> InputPreferences = InputPreferences.current,
        presentsUI: Bool = true, automaticallyConverts: Bool = true, asynchronousAnalysis: Bool? = nil,
        secureInputEnabled: @escaping () -> Bool = { IsSecureEventInputEnabled() },
        voiceTransport: VoiceTransport = DaemonClient(),
        log: @escaping (String) -> Void = PinyinLog.log
    ) {
        self.voice = VoiceSessionController(transport: voiceTransport)
        self.clientProvider = client
        self.engine = engine ?? PinyinEngine(loadResources: false)
        self.dictionary = dictionary
        self.preferences = preferences
        self.presentsUI = presentsUI
        self.automaticallyConverts = automaticallyConverts
        self.asynchronousAnalysis = asynchronousAnalysis ?? presentsUI
        self.secureInputEnabled = secureInputEnabled
        self.log = log
        self.engine.userDictionary = dictionary
    }

    func client() -> InputClient? { clientProvider() }
    var screenContextCache: String?
    /// We only reconcile host ownership after actually publishing a preedit.
    var hasPublishedPreedit = false
    var composition = CompositionState()
    var confirmedStack: [ConfirmedSegment] {
        get { composition.confirmed }
        set { composition.confirmed = newValue }
    }
    var rawBuffer: String {
        get { composition.raw }
        set { composition.raw = newValue }
    }
    var rawCursor: Int {
        get { composition.cursor }
        set { composition.cursor = min(composition.raw.count, max(0, newValue)) }
    }
    var editingRaw: Bool {
        get { composition.editing }
        set { composition.editing = newValue }
    }

    var engineResult: PinyinEngine.Result?
    var llmConversion: PinyinConversion?
    var llmVerdict: PinyinVerifier.Verdict = .pass
    /// 本地 LLM 仲裁降级：决定 AI 新候选排序，提交始终以可见选择为准。
    var llmTopDemoted = false
    /// 当前 llmConversion 来自本地约束解码（而非云端/语音）。本地候选逐字来自拼音
    /// 格子，句级备选与首选一样免回验；云端是自由生成，备选仍必须过 PinyinVerifier。
    var llmIsLocal = false
    var convertedFor = ""
    /// 诊断字段：用于定位第一候选不准（AI 置信度分差、到达距上屏耗时、当前 AI 状态、上下文来源、退格返工检测）。
    var llmMargin: Double?
    var llmArrivalTime: Date?
    var llmStatus = "none"
    var lastContextSource = "none"
    var lastDeletedCommit: (raw: String, text: String, date: Date)?
    var preAISnapshot: (candidates: [Candidate], changedAt: Date, raw: String)?
    /// 异步 AI 到达重排首屏后，数字键选词的视觉反应保护窗（防 2/3 键点中刚被挤移位的旧候选）
    var aiReorderGraceSeconds: TimeInterval = 0.35
    var now: () -> Date = Date.init
    var debounceTask: Task<Void, Never>?

    var candidates: [Candidate] = []
    var highlighted = 0
    var page = 0
    static let pageSize = 6

    // 语音状态
    let voice: VoiceSessionController
    var voiceRecording: Bool { voice.isRecording }
    var voiceLiveText = ""
    var voiceHandledLast = false
    var voiceKeyState = ModifierKeyTracker()
    static let daemonClient = DaemonClient()
    static var daemonAvailable = false
    var lifecycleID = UUID()
    var availabilityTask: Task<Void, Never>?

    // 语音精修（与 app 全局热键路径行为一致：松开后先精修再入组合区）
    // pending 期间原文以点线段显示；任何按键立即取消精修、用原文继续，不阻塞输入
    var refinePendingText = ""
    var refineTask: Task<Void, Never>?
    var refineID: UUID?
    var refineProvider: (String, String?, PinyinLLMConfig, @escaping @Sendable (String) -> Void) async throws -> String = {
        raw, context, config, onPartial in
        let appName = await MainActor.run { NSWorkspace.shared.frontmostApplication?.localizedName }
        return try await VoiceRefiner().refine(transcript: raw, appName: appName, textBeforeCursor: context,
            style: SharedConfig.refineStyle, config: config, onPartial: onPartial)
    }

    // 语音浮层：与 app 全局热键路径共用同一套 overlay UI（录音电平/转写/精修/完成反馈）
    static let voiceOverlayModel = VoiceOverlayModel(showsRefinementPreview: false)
    static let voiceOverlay = VoiceOverlayController()
    /// 递增作废挂起的自动收起任务（新状态出现时旧 flash 不得再收起浮层）
    static var overlayFlashID = 0

    func showVoiceOverlay(_ phase: VoicePhase) {
        Self.overlayFlashID += 1
        if phase == .recording || phase == .refining { Self.voiceOverlayModel.refineFailure = nil }
        Self.voiceOverlayModel.phase = phase
        if presentsUI {
            Self.voiceOverlay.show(model: Self.voiceOverlayModel)
        }
    }

    /// done/failed 短暂停留后自动收起
    func flashVoiceOverlay(_ phase: VoicePhase, refineSkipped: Bool = false, refineFailure: String? = nil) {
        Self.voiceOverlayModel.refineSkipped = refineSkipped
        Self.voiceOverlayModel.refineFailure = refineFailure
        showVoiceOverlay(phase)
        let id = Self.overlayFlashID
        let duration = Self.voiceOverlayModel.completionDisplaySeconds
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            guard Self.overlayFlashID == id else { return }
            Self.dismissVoiceOverlay()
        }
    }

    static func dismissVoiceOverlay() {
        overlayFlashID += 1
        voiceOverlayModel.phase = .idle
        voiceOverlayModel.audioLevel = 0
        voiceOverlayModel.usedContext = false
        voiceOverlayModel.captureReady = false
        voiceOverlayModel.liveTranscript = ""
        voiceOverlayModel.refineFailure = nil
        voiceOverlay.hide()
    }

    // 翻译态（Tab）：翻译是组合区的一次可逆预览变换，源中文始终保留
    enum TranslationPhase { case none, pending, shown }
    let translation = TranslationController()
    var translationPhase: TranslationPhase {
        switch translation.state { case .idle: return .none; case .pending: return .pending; case .shown: return .shown }
    }
    var translationSource: String { translation.source }
    var translationResult: TranslationResult? { translation.result }
    /// 候选条角落的临时提示（翻译中/失败/不可用），下一次输入清除
    var barHint = ""

    // 回改（Shift+Space）
    struct CommitRecord {
        var text: String
        var date: Date
        var cursorAfter: Int
        var stack: [ConfirmedSegment]
        var rawBuffer: String
        var learned: [(text: String, weight: Int)] = []
    }

    var lastCommit: CommitRecord?

    // 最近上屏缓冲：部分应用（Electron 系编辑器等）不实现 selectedRange/attributedSubstring，
    // contextBeforeCursor() 读不到光标前文，LLM 只能裸解（句首偏置出「事后/夜不准」类错）。
    // 输入法自己提交过的文本不依赖宿主配合，作为读不到时的兜底上下文。
    // 同步规则见 syncRecentCommittedForPassthrough；鼠标点击对输入法不可见，失真面靠
    // 焦点切换清空 + 长度上限兜底（上下文只影响解码先验，输出仍受拼音格子约束）。
    var recentCommitted = ""
    /// 上次更新 recentCommitted 时宿主报告的光标位置（UTF-16 偏移）；用于检测鼠标点击
    /// 等不可见的光标跳动，避免句中退格/补打把旧缓冲删歪或当成当前光标前文。
    var recentCommittedCursor: Int?
    static let recentCommittedCap = 48

    func appendRecentCommitted(_ text: String) {
        recentCommitted = String((recentCommitted + text).suffix(Self.recentCommittedCap))
    }

    func clearRecentCommitted() {
        recentCommitted = ""
        recentCommittedCursor = nil
    }

    func recordRecentCommittedCursor(afterInserting text: String) {
        guard let selection = client()?.selectedRange(),
              selection.location != NSNotFound,
              selection.length == 0,
              text.isEmpty || selection.location > 0 else {
            recentCommittedCursor = nil
            return
        }
        recentCommittedCursor = selection.location
    }

    // 联想态：上屏后候选栏显示后继词预测（组合区为空）。
    // 数字/空格选中追加上屏并连续联想；打字/Esc/翻页外的其他键退出。
    var predicting = false
    var predictionContext = ""

    var confirmedText: String {
        confirmedStack.map(\.text).joined()
    }

    static let punctuationMap: [String: String] = [
        ",": "，", ".": "。", "?": "？", "!": "！", ":": "：", ";": "；",
        "\\": "、", "(": "（", ")": "）",
        "[": "【", "]": "】", "<": "《", ">": "》", "\"": "\"", "-": "-",
    ]

    // MARK: - IMK 生命周期

    private var handlingHostCommit = false
    private var committingText = false

    public func activateServer(_ sender: Any!) {
        if voice.isBusy || isComposing {
            log("composition activate host=\(client()?.bundleIdentifier() ?? "unknown") voiceBusy=\(voice.isBusy)")
        }
        voiceKeyState.reset()
        lifecycleID = UUID()
        availabilityTask?.cancel()
        lastCommit = nil
        if asynchronousAnalysis {
            dictionary.reloadInBackground()
        } else {
            engine.reloadIfChanged()
            dictionary.reload()
        }
        engine.userDictionary = dictionary
        clearRecentCommitted()  // 焦点已切换，旧缓冲与新光标前文无关
        resetAll()
        guard presentsUI else { return }
        let id = lifecycleID
        availabilityTask = Task { @MainActor [weak self] in
            let available = await Self.daemonClient.ping() != nil
            guard let self, !Task.isCancelled, self.lifecycleID == id else { return }
            Self.daemonAvailable = available
        }
    }

    public func deactivateServer(_ sender: Any!) {
        discardDetachedComposition(reason: "deactivate")
        voiceKeyState.reset()
        lifecycleID = UUID()
        availabilityTask?.cancel()
        if voice.isBusy || isComposing || !voiceLiveText.isEmpty || !refinePendingText.isEmpty {
            log("composition deactivate voiceBusy=\(voice.isBusy) previewChars=\(voiceLiveText.count)")
        }
        resolveLocalAnalysis()
        settleVoiceNow(reason: "deactivate")
        voice.cancel()
        voiceLiveText = ""
        Self.dismissVoiceOverlay()
        settleRefineNow()
        exitPrediction()
        if !confirmedText.isEmpty || !rawBuffer.isEmpty {
            commitVisible(predictAfter: false)
        } else {
            resetAll() // Voice-only preedit must also be removed from the old host.
        }
        lastCommit = nil
        bar.hide()
    }

    /// IMK asks this when the host ends its inline composition, even without a keyDown.
    public func commitComposition(_ sender: Any!) {
        guard !handlingHostCommit, !committingText else { return }
        handlingHostCommit = true
        defer { handlingHostCommit = false }
        guard !discardDetachedComposition(reason: "host-commit") else { return }
        // 微信/Qt 等宿主会在按住语音键录音中途（如显示「🎤…」后）主动回调 commitComposition。
        // 此时用户仍按住热键、焦点并未切走，不能掐断正在进行的录音：先清除占位 preedit 避免
        // 「🎤…」被宿主固化成正文，保留录音继续等待后续流式预览或松键定稿。
        if voiceRecording {
            log("composition host-commit preserved-recording previewChars=\(voiceLiveText.count)")
            resolveLocalAnalysis()
            if isComposing {
                let text = confirmedText + currentPreview
                if !text.isEmpty, let client = client() {
                    committingText = true
                    defer { committingText = false }
                    client.insertText(text, replacementRange: Self.replacementRange)
                    appendRecentCommitted(text)
                    learn(text)
                }
                confirmedStack = []
                screenContextCache = nil
                clearActiveBuffer()
                clearTranslation()
                candidates = []
                bar.hide()
            }
            hasPublishedPreedit = false
            client()?.setMarkedText(
                "", selectionRange: NSRange(location: 0, length: 0), replacementRange: Self.replacementRange
            )
            return
        }
        if voice.isBusy || isComposing || !voiceLiveText.isEmpty || !refinePendingText.isEmpty {
            log("composition host-commit voiceBusy=\(voice.isBusy) previewChars=\(voiceLiveText.count)")
        }
        resolveLocalAnalysis()
        settleVoiceNow(reason: "host-commit")
        settleRefineNow()
        if isComposing { commitVisible(predictAfter: false) }
        else { resetAll() }
    }

    public func recognizedEvents(_ sender: Any!) -> Int {
        Int(NSEvent.EventTypeMask.keyDown.union(.flagsChanged).rawValue)
    }

    let bar = CandidateBarController()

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
            if voice.isBusy { cancelVoice() }
            if isComposing || predicting || translationPhase != .none { resetAll() }
            return false
        }
        if event.type == .keyDown { discardDetachedComposition(reason: "key") }

        // Candidate-consuming boundaries must observe all preceding keystrokes.
        // Typing/deletion remain nonblocking; only an explicit selection/shortcut may join the latest job.
        if localJob != nil {
            let text = event.characters ?? ""
            let edits = event.type == .keyDown && !event.modifierFlags.contains(.command)
                && !event.modifierFlags.contains(.control)
                && ([UInt16(51), 117, 53, 36].contains(event.keyCode)
                    || (text.count == 1 && (text.first!.isLowercaseLatin || text.first!.isUppercaseLatin || text == "'")))
            if !edits { resolveLocalAnalysis() }
        }

        // 语音热键：跟随主应用设置（默认右 Option / keyCode 61）
        if event.type == .flagsChanged {
            let hotkey = preferences().voiceHotkey
            let transition = voiceKeyState.update(event, key: hotkey)
            if event.keyCode == hotkey.rawValue || transition != nil {
                log("voice-key ime host=\(client()?.bundleIdentifier() ?? "unknown") code=\(event.keyCode) flags=0x\(String(event.modifierFlags.rawValue, radix: 16)) transition=\(String(describing: transition)) daemon=\(Self.daemonAvailable)")
            }
            switch transition {
            case .pressed: voiceDown()
            case .released: voiceUp()
            case nil: break
            }
            return event.keyCode == hotkey.rawValue && (voiceRecording || voiceHandledLast)
        }
        guard event.type == .keyDown else { return false }

        // 录音中：只响应 Esc（取消语音段），其余吞掉避免破坏状态
        if voiceRecording {
            if event.keyCode == 53 {
                cancelVoice()
            }
            return true
        }

        if voice.isBusy {
            if event.keyCode == 53 { cancelVoice() } // Esc explicitly discards the voice segment.
            else { settleVoiceNow(reason: "key-\(event.keyCode)") }
        }

        // 精修等待中：任何按键立即用原文继续，随后照常处理该键
        settleRefineNow()

        if event.modifierFlags.contains(.command) || event.modifierFlags.contains(.control) {
            if isComposing { commitVisible(predictAfter: false) }
            lastCommit = nil
            clearRecentCommitted()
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
                recordRecentCommittedCursor(afterInserting: mapped)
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
            if let digit = char.wholeNumberValue {
                // 异步 AI 刚重排首屏不久（视觉反应窗内）按数字键：按用户按下前看到的编号结算，避免选偏。
                if page == 0, !selectionWasExplicit,
                   let snap = preAISnapshot, snap.raw == rawBuffer,
                   now().timeIntervalSince(snap.changedAt) < aiReorderGraceSeconds {
                    let snapIndex = digit - 1
                    if (1...Self.pageSize).contains(digit), snap.candidates.indices.contains(snapIndex) {
                        candidates = snap.candidates
                        preAISnapshot = nil
                        selectCandidate(at: snapIndex)
                        return true
                    }
                }
                if let index = visibleCandidateIndex(for: digit) {
                    selectCandidate(at: index)
                    return true
                }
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
                    let tag = currentPreview == llmConversion?.best ? "AI" : "句"
                    logCommit(chosen: currentPreview, tag: tag, position: nil, viaPunctuation: true)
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

    func handleBackspace() {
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

    func insertRaw(_ text: String) {
        let cursor = rawCursor
        rawBuffer.insert(contentsOf: text, at: rawBuffer.index(rawBuffer.startIndex, offsetBy: cursor))
        rawCursor = cursor + text.count
    }

    // MARK: - 状态

    var isComposing: Bool {
        !rawBuffer.isEmpty || !confirmedStack.isEmpty || !refinePendingText.isEmpty
    }

    var llmFresh: Bool {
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

    func commitVisible(suffix: String = "", predictAfter: Bool = true) {
        let index = page * Self.pageSize + highlighted
        if translationPhase == .shown, candidates.indices.contains(index) {
            let candidate = candidates[index]
            commitFinal(candidate.text + suffix, recordLearning: candidate.kind != .translation,
                        predictAfter: predictAfter)
            return
        }
        commitFinal(confirmedText + currentPreview + suffix, predictAfter: predictAfter)
    }

    func visibleCandidateIndex(for digit: Int) -> Int? {
        guard (1...Self.pageSize).contains(digit) else { return nil }
        let index = page * Self.pageSize + digit - 1
        return candidates.indices.contains(index) ? index : nil
    }

    func clearActiveBuffer() {
        revision &+= 1
        localJob?.token.cancel()
        localJob = nil
        rawBuffer = ""
        editingRaw = false
        engineResult = nil
        llmConversion = nil
        convertedFor = ""
        llmTopDemoted = false
        llmIsLocal = false
        llmMargin = nil
        llmArrivalTime = nil
        llmStatus = "none"
        preAISnapshot = nil
        debounceTask?.cancel()
    }

    func resetAll(clearMarkedText: Bool = true) {
        hasPublishedPreedit = false
        confirmedStack = []
        screenContextCache = nil
        lastContextSource = "none"
        clearActiveBuffer()
        clearTranslation()
        predicting = false
        predictionContext = ""
        candidates = []
        highlighted = 0
        page = 0
        highestPresentedPage = 0
        selectionWasExplicit = false
        voice.cancel()
        voiceLiveText = ""
        refineTask?.cancel()
        refineTask = nil
        refineID = nil
        refinePendingText = ""
        Self.dismissVoiceOverlay()
        bar.hide()
        if clearMarkedText {
            client()?.setMarkedText(
                "", selectionRange: NSRange(location: 0, length: 0), replacementRange: Self.replacementRange
            )
        }
    }

    /// recordLearning=false 用于提交译文：整句英文抽词会污染用户词库（满是 the/have 类常用词）
    /// predictAfter=false 用于失焦提交（deactivateServer）：切走时不能弹联想栏
    func commitFinal(_ text: String, recordLearning: Bool = true, predictAfter: Bool = true) {
        guard !committingText else { return }
        committingText = true
        defer { committingText = false }
        if !text.isEmpty, let client = client() {
            let stackSnapshot = confirmedStack
            let bufferSnapshot = rawBuffer
            client.insertText(text, replacementRange: Self.replacementRange)
            appendRecentCommitted(text)
            recordRecentCommittedCursor(afterInserting: text)
            let cursor = client.selectedRange().location
            let learned = recordLearning ? learn(text) : []
            lastCommit = CommitRecord(
                text: text, date: now(), cursorAfter: cursor,
                stack: stackSnapshot, rawBuffer: bufferSnapshot,
                learned: learned
            )
        }
        resetAll()
        if predictAfter, recordLearning, !text.isEmpty {
            enterPrediction(context: text)
        }
    }

    // MARK: - 联想（上屏后预测下一词）

    func enterPrediction(context: String) {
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

    func commitPrediction(_ text: String) {
        lastCommit = nil
        client()?.insertText(text, replacementRange: Self.replacementRange)
        appendRecentCommitted(text)
        recordRecentCommittedCursor(afterInserting: text)
        let context = predictionContext + text
        exitPrediction()
        enterPrediction(context: context)  // 连续联想
    }

    func exitPrediction() {
        guard predicting else { return }
        predicting = false
        predictionContext = ""
        candidates = []
        highlighted = 0
        page = 0
        bar.hide()
    }

    // MARK: - 回改（P4）

    func recallLastCommit() -> Bool {
        guard let record = lastCommit, let client = client() else { return false }
        lastCommit = nil
        // 守卫：10 秒内 && 光标未移动
        guard now().timeIntervalSince(record.date) < 10 else { return false }
        let selection = client.selectedRange()
        let cursor = selection.location
        guard selection.length == 0, cursor != NSNotFound, cursor == record.cursorAfter else { return false }
        let length = record.text.utf16.count
        guard cursor >= length else { return false }
        let range = NSRange(location: cursor - length, length: length)
        guard client.attributedSubstring(from: range)?.string == record.text else { return false }
        // 删掉刚上屏的文本，恢复组合态，并撤销误选学习（回改不设 lastDeletedCommit，允许直接空格重提或调整）
        if !record.learned.isEmpty { unlearnLearned(record.learned) }
        client.insertText("", replacementRange: NSRange(location: cursor - length, length: length))
        if recentCommitted.hasSuffix(record.text) {
            recentCommitted.removeLast(record.text.count)
            recordRecentCommittedCursor(afterInserting: "")
        } else {
            clearRecentCommitted()
        }
        confirmedStack = record.stack
        rawBuffer = record.rawBuffer
        if preferences().debugLogContent {
            log("回改 prev=\(Self.sanitizeLog(record.text)) raw=\(Self.sanitizeLog(record.rawBuffer))")
        } else {
            log("回改 prevLen=\(record.text.count) rawLen=\(record.rawBuffer.count)")
        }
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

}
