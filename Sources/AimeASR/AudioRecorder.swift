import AimeObjCSupport
import AVFoundation
import Accelerate
import CoreAudio
import os

/// 麦克风采集（会话侧握把）。回调运行在音频线程，调用方自行处理线程切换。
/// 实际管线由进程级 CaptureCore 持有，跨会话复用（见其注释）。
public final class AudioRecorder {
    public var onBuffer: ((AVAudioPCMBuffer) -> Void)?
    public var onLevel: ((Float) -> Void)?
    /// 采集真正就绪（本次会话首帧音频到达）时回调一次，参数为输入设备是否蓝牙。
    /// 「正在听」UI 与开始提示音都应以此为准，而不是 start() 返回——
    /// 蓝牙 HFP 建立约 1 秒，期间说的话会丢。
    public var onCaptureReady: ((Bool) -> Void)?
    /// 蓝牙耳机收音策略（默认快速释放），见 BluetoothMicStrategy。
    public var bluetoothMicStrategy: BluetoothMicStrategy = .quickRelease

    public init() {}

    public static func requestPermission() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .audio)
    }

    /// 系统默认输入是否为蓝牙耳机（设置页据此决定是否展示收音选项）
    public static var defaultInputIsBluetoothHeadset: Bool {
        CaptureCore.defaultInputIsBluetooth()
    }

    public func start() throws {
        try CaptureCore.shared.acquire(for: self)
    }

    public func stop() {
        CaptureCore.shared.release(for: self)
    }
}

/// 进程级采集核心：持有输入管线并跨会话复用。
///
/// 蓝牙耳机坑（默认输入是蓝牙耳机麦时）：
/// 1. 录音要把耳机从 A2DP 切到 HFP——有提示音、约 1 秒建立延迟（开头的话会丢）；
/// 2. HFP 切换触发 AVAudioEngineConfigurationChange，无条件重建引擎会二次触发提示音；
/// 3. AVAudioEngine 的 inputNode 一旦实例化无法可靠改设备（格式焊死），
///    指定内置麦克风须走 AVCaptureSession。
/// 对策按 BluetoothMicStrategy 二选一：耳机麦克风（录完短暂保温后归还）/ 改用内置麦。
/// 配置变化若已停机则立即原地恢复；仍在运行时观察 buffer，避免不必要的重启。
final class CaptureCore {
    static let shared = CaptureCore()

    private static let logger = Logger(subsystem: "com.zhanba.aime", category: "AudioRecorder")
    /// 保温时长：只覆盖"松开又马上按"的紧凑衔接，录完底噪立刻消失
    private static let bluetoothGraceSeconds: TimeInterval = 2

    /// unified logging 在部分机器查询不到，双写文件日志（~/Library/Logs/aime-audio.log）
    private static func dlog(_ message: String) {
        logger.log("\(message)")
        DiagLog.log(message)
    }

    /// 管线状态只在 queue 上访问；sink 由音频线程读、queue 写，用 sinkLock 保护。
    private let queue = DispatchQueue(label: "aime.capture-core")
    private let captureQueue = DispatchQueue(label: "aime.capture-core.buffers")

    private var engine: AVAudioEngine?
    /// 引擎创建时的系统默认输入设备（默认设备变了则热引擎作废）
    private var engineDeviceID: AudioDeviceID?
    private var captureSession: AVCaptureSession?
    private var captureDelegate: CaptureDelegate?
    private var observer: NSObjectProtocol?
    private var idleShutdown: DispatchWorkItem?
    private var aliveCheck: DispatchWorkItem?

    private let sinkLock = NSLock()
    private var bufferSink: ((AVAudioPCMBuffer) -> Void)?
    private var levelSink: ((Float) -> Void)?
    /// 一次性：首帧送达 owner 时触发后置 nil（热引擎复用时首帧几乎立即到达）
    private var readySink: ((Bool) -> Void)?
    private var activeInputIsBluetooth = false
    private weak var owner: AudioRecorder?
    /// 最近一次 acquire/warmUp 生效的策略，决定 release 后管线去留
    private var strategy: BluetoothMicStrategy = .quickRelease

    /// 诊断计数（音频线程写、无锁；只用于日志，允许弱一致）
    private var diagFrames: UInt64 = 0
    private var diagMaxRMS: Float = 0
    private var diagWindowFrames: UInt64 = 0
    private var engineStartedAt: Date?
    private var captureRequestedAt: Date?
    /// 本次会话内的销毁重建次数（仅在 queue 上访问，防止反复配置变化导致无限重建）
    private var rebuildCount = 0

    func acquire(for recorder: AudioRecorder) throws {
        try queue.sync {
            idleShutdown?.cancel()
            idleShutdown = nil
            owner = recorder
            strategy = recorder.bluetoothMicStrategy

            let wantBuiltin = strategy == .builtinMic
                && Self.defaultInputIsBluetooth()
                && Self.builtInMicrophone() != nil

            sinkLock.lock()
            bufferSink = { [weak recorder] buffer in recorder?.onBuffer?(buffer) }
            levelSink = { [weak recorder] level in recorder?.onLevel?(level) }
            readySink = { [weak recorder] isBluetooth in recorder?.onCaptureReady?(isBluetooth) }
            activeInputIsBluetooth = !wantBuiltin && Self.defaultInputIsBluetooth()
            sinkLock.unlock()
            diagFrames = 0
            diagMaxRMS = 0
            diagWindowFrames = 0
            rebuildCount = 0
            engineStartedAt = Date()
            captureRequestedAt = engineStartedAt

            if !wantBuiltin, let engine, engine.isRunning,
               engineDeviceID == Self.defaultInputDeviceID() {
                Self.dlog("复用热引擎（跳过麦克风重新激活）")
                scheduleAliveCheck(after: 0.6, attempt: 0)
                return
            }
            teardown()
            if wantBuiltin, let builtIn = Self.builtInMicrophone() {
                try startCaptureSession(device: builtIn)
            } else {
                try startEngine()
            }
        }
    }

    func release(for recorder: AudioRecorder) {
        queue.sync {
            guard owner === recorder else { return }
            owner = nil
            sinkLock.lock()
            bufferSink = nil
            levelSink = nil
            readySink = nil
            sinkLock.unlock()
            Self.dlog("会话结束 总帧=\(self.diagFrames) 峰值RMS=\(self.diagMaxRMS)")

            // 蓝牙引擎短暂保温：覆盖"松开又马上按"的衔接，其余情况立即释放
            guard strategy == .quickRelease, engine != nil, Self.defaultInputIsBluetooth() else {
                teardown()
                return
            }
            Self.dlog("蓝牙麦克风保持就绪 \(Int(Self.bluetoothGraceSeconds)) 秒")
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.owner == nil else { return }
                Self.dlog("保温到期，释放麦克风")
                self.teardown()
            }
            idleShutdown = work
            queue.asyncAfter(deadline: .now() + Self.bluetoothGraceSeconds, execute: work)
        }
    }

    /// 音频线程回调：分发 buffer、更新电平与诊断计数。
    /// 计数在丢弃判断之前：保温期链路心跳也要被停滞检测看到。
    private func consume(_ buffer: AVAudioPCMBuffer, sampleRate: Double) {
        let wasFirstFrame = (diagFrames == 0)
        diagFrames += UInt64(buffer.frameLength)
        sinkLock.lock()
        let sink = bufferSink
        let level = levelSink
        let ready = readySink
        if ready != nil { readySink = nil }
        let isBluetooth = activeInputIsBluetooth
        sinkLock.unlock()
        guard let sink else { return } // 保温期：丢弃数据，只维持链路
        if wasFirstFrame, let startedAt = engineStartedAt {
            let now = Date()
            Self.dlog(String(format: "首个音频块到达，距引擎启动 %.0fms 距请求录音 %.0fms 块=%d帧",
                              now.timeIntervalSince(startedAt) * 1000,
                              now.timeIntervalSince(captureRequestedAt ?? startedAt) * 1000,
                              buffer.frameLength))
        }
        ready?(isBluetooth)
        sink(buffer)
        let rms = Self.rawRMS(of: buffer)
        level?(Self.normalizeLevel(rms))
        diagMaxRMS = max(diagMaxRMS, rms)
        diagWindowFrames += UInt64(buffer.frameLength)
        if Double(diagWindowFrames) >= sampleRate * 2 {
            diagWindowFrames = 0
            let db = diagMaxRMS > 0 ? 20 * log10(diagMaxRMS) : -120
            Self.dlog("采集中 总帧=\(self.diagFrames) 峰值RMS=\(self.diagMaxRMS)（\(Int(db))dB）")
        }
    }

    /// 仅在 queue 上调用。
    private func teardown() {
        idleShutdown?.cancel()
        idleShutdown = nil
        aliveCheck?.cancel()
        aliveCheck = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        if let engine {
            _ = try? Self.tryObjC {
                engine.inputNode.removeTap(onBus: 0)
                engine.stop()
            }
            self.engine = nil
        }
        engineDeviceID = nil
        captureSession?.stopRunning()
        captureSession = nil
        captureDelegate = nil
    }

    /// 把 AVAudioEngine 内部抛出的 ObjC NSException 转为普通 Swift Error，避免直接 SIGABRT。
    private static func tryObjC(_ body: () -> Void) throws {
        var objcError: NSError?
        guard AimeCatchObjCException(body, &objcError) else {
            throw objcError ?? AimeError.microphoneUnavailable
        }
    }

    // MARK: - 系统默认输入（AVAudioEngine）

    /// 仅在 queue 上调用。蓝牙麦克风激活瞬间格式可能短暂无效，带一轮短重试。
    /// 启动后自带看门狗：冷启动的引擎可能永远不出数据（在 HFP 切换前创建、
    /// 切换后渲染链失效且不自愈），必须主动探测并恢复。
    private func startEngine(attempt: Int = 0) throws {
        let engine = AVAudioEngine()
        var inputFormat: AVAudioFormat?
        var inputNode: AVAudioInputNode?
        do {
            try Self.tryObjC {
                let node = engine.inputNode
                inputNode = node
                inputFormat = node.outputFormat(forBus: 0)
            }
        } catch {
            Self.dlog("引擎初始化异常（第 \(attempt) 次）: \(error.localizedDescription)")
            if attempt < 3 {
                Thread.sleep(forTimeInterval: 0.15)
                return try startEngine(attempt: attempt + 1)
            }
            throw AimeError.microphoneUnavailable
        }
        guard let input = inputNode, let format = inputFormat,
              format.sampleRate > 0, format.channelCount > 0 else {
            if attempt < 3 {
                Thread.sleep(forTimeInterval: 0.15)
                return try startEngine(attempt: attempt + 1)
            }
            throw AimeError.microphoneUnavailable
        }
        do {
            try installTap(on: input, nominalSampleRate: format.sampleRate)
        } catch {
            Self.dlog("装 tap 异常（第 \(attempt) 次）: \(error.localizedDescription)")
            if attempt < 3 {
                Thread.sleep(forTimeInterval: 0.15)
                return try startEngine(attempt: attempt + 1)
            }
            throw AimeError.microphoneUnavailable
        }
        self.engine = engine
        engineDeviceID = Self.defaultInputDeviceID()
        // Subscribe before start: Bluetooth can change the format during activation.
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self, weak engine] _ in
            guard let engine else { return }
            self?.handleConfigurationChange(for: engine)
        }
        do {
            try Self.tryObjC { engine.prepare() }
            try engine.start()
        } catch {
            teardown()
            if attempt < 3 {
                Self.dlog("引擎启动失败（第 \(attempt) 次），重试: \(error.localizedDescription)")
                Thread.sleep(forTimeInterval: 0.15)
                return try startEngine(attempt: attempt + 1)
            }
            throw error
        }
        Self.dlog("引擎启动 设备=\(Self.defaultInputDeviceName()) 格式=\(format.sampleRate)Hz/\(format.channelCount)ch")
        engineStartedAt = Date()
        scheduleAliveCheck(after: 0.6, attempt: 0)
    }

    /// 仅在 queue 上调用。
    /// format 传 nil 让 AVAudioInputNode 自动对齐当前硬件输出格式，避免蓝牙采样率在
    /// outputFormat 与 installTap 之间切换导致 format mismatch 抛出 NSException。
    private func installTap(on input: AVAudioInputNode, nominalSampleRate: Double) throws {
        // At 16 kHz, 4096 frames batch 256 ms before the first callback. Request
        // the documented minimum of 100 ms; the actual size is chosen by Core Audio.
        let bufferSize = AVAudioFrameCount(max(512, ceil(nominalSampleRate * 0.1)))
        try Self.tryObjC {
            input.installTap(onBus: 0, bufferSize: bufferSize, format: nil) { [weak self] buffer, _ in
                let rate = buffer.format.sampleRate > 0 ? buffer.format.sampleRate : nominalSampleRate
                self?.consume(buffer, sampleRate: rate)
            }
        }
    }

    private func handleConfigurationChange(for changedEngine: AVAudioEngine) {
        // Never manipulate the engine on Apple's notification queue. Ignore a
        // delayed notification from an engine replaced by a newer recording.
        queue.async { [weak self, weak changedEngine] in
            guard let self, let changedEngine, self.engine === changedEngine else { return }
            let delay = changedEngine.isRunning ? 0.3 : 0
            Self.dlog(delay == 0 ? "音频设备配置变化，引擎已停止，立即恢复" : "音频设备配置变化，观察采集是否存活")
            self.scheduleAliveCheck(after: delay, attempt: 0)
        }
    }

    /// 仅在 queue 上调用。delay 秒后若无新 buffer 到达则分级恢复：
    /// 先原地恢复（同一引擎重装 tap + restart，不再次触发耳机激活音），
    /// 无效再销毁重建。同一时刻只保留一个检查（后来的覆盖先前的）。
    private func scheduleAliveCheck(after delay: TimeInterval, attempt: Int) {
        aliveCheck?.cancel()
        let reference = diagFrames
        let work = DispatchWorkItem { [weak self] in
            guard let self, let engine = self.engine else { return }
            // A final queued buffer can arrive after the engine stopped. It
            // must not make us treat a stopped engine as healthy.
            guard !engine.isRunning || self.diagFrames == reference else { return }
            guard self.owner != nil else {
                // 保温期没人用，链路死了就直接放掉，不为空转重建
                self.teardown()
                return
            }
            guard attempt < 4, self.rebuildCount < 4 else {
                Self.dlog("采集停滞且多次恢复无效，放弃")
                return
            }
            if attempt == 0 {
                Self.dlog("采集停滞，原地恢复（重装 tap + restart）")
                if self.recoverInPlace() {
                    self.scheduleAliveCheck(after: 0.6, attempt: attempt + 1)
                    return
                }
                Self.dlog("原地恢复失败，立即销毁重建")
            } else {
                Self.dlog("原地恢复无效，销毁重建（第 \(attempt) 次）")
            }
            self.rebuildCount += 1
            self.teardown()
            do {
                try self.startEngine()
                return // startEngine 已排了新的看门狗
            } catch {
                Self.dlog("引擎重建失败: \(error)")
            }
            self.scheduleAliveCheck(after: 0.6, attempt: attempt + 1)
        }
        aliveCheck = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// 仅在 queue 上调用。同一引擎上按当前设备格式重装 tap 并重启——
    /// Apple 对配置变化的建议处理方式，不销毁 AUHAL，避免二次 HFP 激活。
    /// 返回是否成功重启；失败时调用方应立即销毁重建，不必等待下一轮看门狗。
    private func recoverInPlace() -> Bool {
        guard let engine else { return false }
        do {
            var format: AVAudioFormat?
            var inputNode: AVAudioInputNode?
            try Self.tryObjC {
                let input = engine.inputNode
                inputNode = input
                input.removeTap(onBus: 0)
                engine.stop()
                engine.reset()
                format = input.outputFormat(forBus: 0)
            }
            guard let input = inputNode, let format,
                  format.sampleRate > 0, format.channelCount > 0 else {
                Self.dlog("原地恢复：格式无效 \(format?.sampleRate ?? 0)Hz，交给下一级重建")
                return false
            }
            try installTap(on: input, nominalSampleRate: format.sampleRate)
            try Self.tryObjC { engine.prepare() }
            try engine.start()
            Self.dlog("原地恢复完成 格式=\(format.sampleRate)Hz/\(format.channelCount)ch running=\(engine.isRunning)")
            return engine.isRunning
        } catch {
            Self.dlog("原地恢复异常，交给下一级重建: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - 内置麦克风（AVCaptureSession）

    /// 仅在 queue 上调用。
    private func startCaptureSession(device: AVCaptureDevice) throws {
        let session = AVCaptureSession()
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else { throw AimeError.microphoneUnavailable }
        session.addInput(input)
        let output = AVCaptureAudioDataOutput()
        let delegate = CaptureDelegate { [weak self] buffer in
            self?.consume(buffer, sampleRate: buffer.format.sampleRate)
        }
        output.setSampleBufferDelegate(delegate, queue: captureQueue)
        guard session.canAddOutput(output) else { throw AimeError.microphoneUnavailable }
        session.addOutput(output)
        session.startRunning()
        captureSession = session
        captureDelegate = delegate
        Self.dlog("采集启动（内置麦克风 \(device.localizedName)）")
    }

    /// CMSampleBuffer → AVAudioPCMBuffer，转发给 handler。
    private final class CaptureDelegate: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
        private let handler: (AVAudioPCMBuffer) -> Void

        init(handler: @escaping (AVAudioPCMBuffer) -> Void) {
            self.handler = handler
        }

        func captureOutput(
            _ output: AVCaptureOutput,
            didOutput sampleBuffer: CMSampleBuffer,
            from connection: AVCaptureConnection
        ) {
            guard let description = CMSampleBufferGetFormatDescription(sampleBuffer) else { return }
            let frames = CMSampleBufferGetNumSamples(sampleBuffer)
            guard frames > 0 else { return }
            let format = AVAudioFormat(cmAudioFormatDescription: description)
            guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else {
                return
            }
            pcm.frameLength = AVAudioFrameCount(frames)
            guard CMSampleBufferCopyPCMDataIntoAudioBufferList(
                sampleBuffer, at: 0, frameCount: Int32(frames), into: pcm.mutableAudioBufferList
            ) == noErr else { return }
            handler(pcm)
        }
    }

    // MARK: - 工具

    private static func rawRMS(of buffer: AVAudioPCMBuffer) -> Float {
        guard buffer.frameLength > 0 else { return 0 }
        if let data = buffer.floatChannelData?[0] {
            var rms: Float = 0
            vDSP_rmsqv(data, 1, &rms, vDSP_Length(buffer.frameLength))
            return rms
        }
        // 采集会话可能给出 Int16 PCM
        if let data = buffer.int16ChannelData?[0] {
            var sum: Float = 0
            for index in 0 ..< Int(buffer.frameLength) {
                let sample = Float(data[index]) / Float(Int16.max)
                sum += sample * sample
            }
            return sqrtf(sum / Float(buffer.frameLength))
        }
        return 0
    }

    /// 归一化到 0...1 的响度，供浮层电平动画使用。
    private static func normalizeLevel(_ rms: Float) -> Float {
        guard rms > 0 else { return 0 }
        // 转 dB 后映射 [-50, 0] → [0, 1]
        let db = 20 * log10(rms)
        return max(0, min(1, (db + 50) / 50))
    }

    private static func defaultInputDeviceID() -> AudioDeviceID? {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID
        ) == noErr, deviceID != 0 else { return nil }
        return deviceID
    }

    static func defaultInputIsBluetooth() -> Bool {
        guard let deviceID = defaultInputDeviceID() else { return false }
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transport) == noErr else {
            return false
        }
        return transport == kAudioDeviceTransportTypeBluetooth
            || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    private static func builtInMicrophone() -> AVCaptureDevice? {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone], mediaType: .audio, position: .unspecified
        )
        return discovery.devices.first { $0.transportType == Int32(bitPattern: kAudioDeviceTransportTypeBuiltIn) }
    }

    private static func defaultInputDeviceName() -> String {
        guard let deviceID = defaultInputDeviceID() else { return "未知" }
        var name = "" as CFString
        var nameSize = UInt32(MemoryLayout<CFString>.size)
        var nameAddress = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = withUnsafeMutablePointer(to: &name) {
            AudioObjectGetPropertyData(deviceID, &nameAddress, 0, nil, &nameSize, $0)
        }
        return status == noErr ? (name as String) : "未知"
    }
}
