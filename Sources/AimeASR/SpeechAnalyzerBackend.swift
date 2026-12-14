import AVFoundation
import Speech

/// 系统 SpeechAnalyzer 后端：零下载、全离线的基线引擎。
public final class SpeechAnalyzerBackend: ASRBackend {
    public let id: ASRBackendID = .speechAnalyzer
    public var onProgress: ((String?) -> Void)?

    public init() {}

    public func prepareModel(config: ASRSessionConfig) async throws {
        onProgress?("准备系统语音模型…")
        defer { onProgress?(nil) }
        try await SpeechAnalyzerSession.ensureModel(localeID: config.localeID)
    }

    public func makeSession() -> ASRSession {
        SpeechAnalyzerSession()
    }
}

/// 一次录音会话（SpeechAnalyzer 流式转写），自持麦克风采集。
///
/// 线程模型：音频回调在音频线程；缓冲在 analyzer 格式确定前先入队，
/// 确定后统一冲刷，因此录音先于 analyzer 就绪启动也不丢首音节。
public final class SpeechAnalyzerSession: ASRSession {
    private var analyzer: SpeechAnalyzer?
    private var transcriber: SpeechTranscriber?
    private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var resultsTask: Task<Void, Never>?
    private let recorder = AudioRecorder()

    private let stateLock = NSLock()
    private var converter: AVAudioConverter?
    private let input = OrderedInputBuffer<AVAudioPCMBuffer>()
    private let lifetime = RecordingLifetime()

    private var finalizedText = ""
    private var volatileText = ""

    public var onUpdate: (@MainActor (String) -> Void)?
    public var onLevel: (@MainActor (Float) -> Void)?
    public var onCaptureReady: (@MainActor (Bool) -> Void)?

    public init() {}

    /// NSLock 的同步作用域封装，可安全地从 async 上下文调用。
    private func withState<T>(_ body: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body()
    }

    /// 确保 locale 支持且模型资产已安装。首次调用会触发模型下载。
    public static func ensureModel(localeID: String) async throws {
        let locale = Locale(identifier: localeID)
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw AimeError.localeUnsupported(localeID)
        }
        let probe = SpeechTranscriber(
            locale: supported,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults],
            attributeOptions: []
        )
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [probe]) {
            try await request.downloadAndInstall()
        }
    }

    public func start(config: ASRSessionConfig) async throws {
        let locale = Locale(identifier: config.localeID)
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw AimeError.localeUnsupported(config.localeID)
        }
        try lifetime.check()
        let transcriber = SpeechTranscriber(
            locale: supported, transcriptionOptions: [], reportingOptions: [.volatileResults], attributeOptions: [])
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()

        do {
            try lifetime.withActive {
                withState {
                    self.transcriber = transcriber
                    self.analyzer = analyzer
                    self.inputContinuation = continuation
                    resultsTask = Task { [weak self] in
                        do {
                            for try await result in transcriber.results {
                                guard let self, !Task.isCancelled, !self.lifetime.isCancelled else { return }
                                let text = String(result.text.characters)
                                let combined = self.withState {
                                    if result.isFinal { self.finalizedText += text; self.volatileText = "" }
                                    else { self.volatileText = text }
                                    return self.finalizedText + self.volatileText
                                }
                                await MainActor.run { self.onUpdate?(combined) }
                            }
                        } catch { /* Finalization/cancellation owns error reporting. */ }
                    }
                }
                recorder.bluetoothMicStrategy = config.bluetoothMicStrategy ?? .quickRelease
                recorder.onBuffer = { [weak self] buffer in self?.feed(buffer) }
                recorder.onLevel = { [weak self] level in Task { @MainActor in self?.onLevel?(level) } }
                recorder.onCaptureReady = { [weak self] bluetooth in Task { @MainActor in self?.onCaptureReady?(bluetooth) } }
                try recorder.start()
            }
            if let hotwords = config.hotwords, !hotwords.isEmpty {
                // 热词偏置：专有名词/中英混说术语。设置失败不影响识别本身。
                let context = AnalysisContext()
                context.contextualStrings[.general] = hotwords
                try? await analyzer.setContext(context)
            }
            let format = try await withTimeout(seconds: 20) {
                try await analyzer.start(inputSequence: stream)
                return await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
            }
            try lifetime.check()
            guard let format else { throw AimeError.transcriberNotReady }
            input.activate { [weak self] buffer in
                self?.convertAndYield(buffer, format: format, continuation: continuation)
            }
        } catch {
            await cancel()
            throw error
        }
    }

    /// Own the callback's bytes before moving work off the audio thread.
    private func feed(_ buffer: AVAudioPCMBuffer) {
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else { return }
        copy.frameLength = buffer.frameLength
        let source = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        let destination = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for (from, to) in zip(source, destination) {
            if let sourceData = from.mData, let targetData = to.mData {
                memcpy(targetData, sourceData, Int(min(from.mDataByteSize, to.mDataByteSize)))
            }
        }
        input.append(copy)
    }

    public func updateContext(contextHint: String?, hotwords: [String]?) {
        guard let hotwords, !hotwords.isEmpty else { return }
        guard let analyzer = withState({ self.analyzer }) else { return }
        Task {
            guard !self.lifetime.isCancelled else { return }
            let context = AnalysisContext()
            context.contextualStrings[.general] = hotwords
            try? await analyzer.setContext(context)
        }
    }

    public func finish() async throws -> ASRResult {
        let began = Date()
        recorder.stop()
        let (analyzer, continuation, results) = withState { (self.analyzer, inputContinuation, resultsTask) }
        input.finish { continuation?.finish() }
        do {
            try await withTimeout(seconds: 10) {
                try await analyzer?.finalizeAndFinishThroughEndOfInput()
                await results?.value
            }
            try lifetime.check()
        } catch {
            await cancel()
            throw error
        }
        let text = withState { (finalizedText + volatileText).trimmingCharacters(in: .whitespacesAndNewlines) }
        DiagLog.log(String(format: "定稿：文本%d字 耗时%.0fms", text.count, Date().timeIntervalSince(began) * 1000))
        return ASRResult(text: text, segments: nil)
    }

    public func cancel() async {
        lifetime.cancel { recorder.stop() }
        let (analyzer, continuation, results) = withState { (self.analyzer, inputContinuation, resultsTask) }
        input.finish { continuation?.finish() }
        results?.cancel()
        // The microphone is already stopped. A stuck system teardown cannot hold the lease forever.
        try? await withTimeout(seconds: 2) { await analyzer?.cancelAndFinishNow() }
    }

    /// Only OrderedInputBuffer's serial queue touches converter or yields audio.
    private func convertAndYield(_ buffer: AVAudioPCMBuffer, format: AVAudioFormat,
                                 continuation: AsyncStream<AnalyzerInput>.Continuation) {
        if buffer.format == format {
            continuation.yield(AnalyzerInput(buffer: buffer))
            return
        }
        if converter == nil || converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: format)
            converter?.primeMethod = .none
        }
        guard let converter else { return }

        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 16
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
        var conversionError: NSError?
        var served = false
        converter.convert(to: output, error: &conversionError) { _, status in
            if served {
                status.pointee = .noDataNow
                return nil
            }
            served = true
            status.pointee = .haveData
            return buffer
        }
        guard conversionError == nil, output.frameLength > 0 else { return }
        continuation.yield(AnalyzerInput(buffer: output))
    }
}
