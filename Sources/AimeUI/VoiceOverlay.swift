import AppKit
import Combine
import SwiftUI

/// 语音会话的可视状态机。app 全局热键与 IME 语音段两条路径共用，
/// 保证「录音→转写→精修→完成/未精修」的反馈完全一致。
public enum VoicePhase: Equatable {
    case idle
    case preparingModel
    case recording
    case transcribing
    case refining
    case done
    /// 没有识别到语音：正常结束的一种，中性提示，不按错误样式渲染
    case noSpeech
    case failed(String)
}

/// 浮层数据源。调用方（app 的 AppState / IME 的输入控制器）直接写字段驱动 UI。
/// IMK 回调保证在主线程调用，按项目约定不加 actor 隔离。
public final class VoiceOverlayModel: ObservableObject {
    @Published public var phase: VoicePhase = .idle
    @Published public var audioLevel: Float = 0 {
        didSet {
            guard phase == .recording, captureReady, audioLevel < (isPaused ? 0.15 : 0.1) else {
                quietSince = nil
                isPaused = false
                return
            }
            let now = CACurrentMediaTime()
            if let quietSince { isPaused = now - quietSince >= 0.3 }
            else { quietSince = now }
        }
    }
    private var quietSince: TimeInterval?
    private(set) var isPaused = false
    /// 采集真正就绪（首帧音频到达）。录音态据此区分「启动麦克风」与「正在听」，
    /// 蓝牙 HFP 建立约 1 秒，期间开口会丢字——就绪前波形置灰提示别急着说。
    @Published public var captureReady = false {
        didSet {
            if !captureReady { quietSince = nil; isPaused = false }
        }
    }
    /// 过程文本：录音/转写期间是 ASR 流式转写，精修期间先是原文、
    /// 随后被流式精修结果逐步替换。输入法录音时同步显示在组合区与气泡。
    @Published public var liveTranscript = ""
    @Published public var usedContext = false
    @Published public var refineSkipped = false
    @Published public var refineFailure: String?

    /// Leave a failure reason visible long enough to read; normal skips stay brief.
    public var completionDisplaySeconds: TimeInterval { refineFailure == nil ? 1.8 : 3.5 }

    let showsRefinementPreview: Bool

    public init(showsRefinementPreview: Bool = true) {
        self.showsRefinementPreview = showsRefinementPreview
    }
}

/// 底部居中语音指示器（类似系统听写）：pill 卡片贴屏幕底部居中，
/// 靠近多数场景下输入框/光标所在的视线区域。
/// 各阶段复用同一面板，按键时直接显示录音状态。
public final class VoiceOverlayController {
    private var panel: NSPanel?
    private var fadingPanel: NSPanel?

    public init() {}

    public func show(model: VoiceOverlayModel) {
        guard model.phase != .idle else {
            hide()
            return
        }
        MainActor.assumeIsolated {
            guard panel == nil || model.phase == .recording,
                  let screen = NSScreen.main ?? NSScreen.screens.first else { return }
            fadingPanel?.orderOut(nil)
            fadingPanel = nil
            let panel = self.panel ?? makePanel()
            self.panel = panel
            // Each gesture gets fresh width/scroll state, including a new recording
            // started while the previous gesture's completion message is visible.
            let content = NSHostingView(rootView: VoicePill(state: model))
            content.sizingOptions = []
            panel.contentView = content
            let bounds = screen.visibleFrame
            let width = min(VoiceCaptionLayout.expanded, bounds.width)
            panel.setFrame(NSRect(x: bounds.midX - width / 2, y: bounds.minY + 24,
                                  width: width, height: VoiceCaptionLayout.height),
                           display: false)
            panel.orderFrontRegardless()
        }
    }

    public func hide() {
        MainActor.assumeIsolated {
            guard let panel else { return }
            self.panel = nil
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                panel.orderOut(nil)
                return
            }
            fadingPanel = panel
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.14
                panel.animator().alphaValue = 0
            } completionHandler: { [weak self] in
                panel.orderOut(nil)
                if self?.fadingPanel === panel { self?.fadingPanel = nil }
            }
        }
    }

    @MainActor
    private func makePanel() -> NSPanel {
        // 纯指示器：无边框、不抢焦点、不参与鼠标交互，全空间（含全屏应用）可见
        let panel = NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.animationBehavior = .none
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        return panel
    }
}

/// AppKit samples the desktop behind the transparent, nonactivating panel.
private struct VoiceGlass: NSViewRepresentable {
    func makeNSView(context: Context) -> NSGlassEffectView {
        let glass = NSGlassEffectView()
        glass.style = .regular
        glass.cornerRadius = VoiceCaptionLayout.height / 2
        return glass
    }

    func updateNSView(_ glass: NSGlassEffectView, context: Context) {}
}

/// The window stays still. The glass and caption viewport share the same
/// presentation width, so a new partial cannot restart expansion or scroll early.
struct VoicePill: View {
    @ObservedObject var state: VoiceOverlayModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var layout = VoiceCaptionLayout()

    var body: some View {
        GeometryReader { geometry in
            TimelineView(.animation(paused: layout.animationEnd == 0)) { _ in
                let frame = layout.geometry(at: CACurrentMediaTime())
                HStack(spacing: VoiceCaptionLayout.gap) {
                    icon.frame(width: VoiceCaptionLayout.iconWidth, height: 18)
                    if !layout.caption.label.isEmpty {
                        Text(verbatim: layout.caption.label)
                            .font(Font(VoiceCaptionLayout.labelFont))
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                    Text(verbatim: layout.caption.text)
                        .font(Font(VoiceCaptionLayout.font))
                        .lineLimit(1)
                        .fixedSize(horizontal: layout.caption.isTranscript, vertical: true)
                        .offset(x: -frame.offset)
                        .frame(width: frame.textWidth, alignment: .leading)
                        .clipped()
                        .mask {
                            HStack(spacing: 0) {
                                if frame.offset > 0 {
                                    LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
                                        .frame(width: min(8, frame.textWidth))
                                }
                                Color.black
                            }
                        }
                }
                .padding(.horizontal, VoiceCaptionLayout.inset)
                .frame(width: frame.width, height: VoiceCaptionLayout.height, alignment: .leading)
                .clipped()
                .background(VoiceGlass())
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel([layout.caption.label, layout.caption.text].filter { !$0.isEmpty }.joined(separator: "，"))
            .onChange(of: caption, initial: true) { _, _ in updateLayout(geometry.size.width) }
            .onChange(of: geometry.size.width) { _, width in updateLayout(width) }
            .onChange(of: reduceMotion) { _, _ in updateLayout(geometry.size.width) }
            .task(id: layout.animationEnd) {
                let end = layout.animationEnd
                guard end > 0 else { return }
                let remaining = end - CACurrentMediaTime()
                if remaining > 0 { try? await Task.sleep(for: .seconds(remaining)) }
                guard !Task.isCancelled, layout.animationEnd == end else { return }
                layout.finishAnimation()
            }
        }
    }

    private func updateLayout(_ available: CGFloat) {
        if let caption, available > 0 {
            layout.update(caption, available: available, at: CACurrentMediaTime(), reduceMotion: reduceMotion)
        }
    }

    @ViewBuilder
    private var icon: some View {
        switch state.phase {
        case .idle:
            EmptyView()
        case .recording:
            Waveform(level: state.audioLevel, active: state.captureReady)
        case .refining:
            Image(systemName: "sparkles").foregroundStyle(.secondary)
        case .preparingModel, .transcribing:
            Image(systemName: "ellipsis")
                .foregroundStyle(.secondary)
        case .done:
            if state.refineFailure != nil {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(.yellow)
            } else {
                Image(systemName: "checkmark.circle")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
            }
        case .noSpeech:
            Image(systemName: "mic.slash.fill")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 14))
                .foregroundStyle(.yellow)
        }
    }

    private var caption: VoiceCaption? {
        let text = state.liveTranscript
        switch state.phase {
        case .idle: return nil
        case .preparingModel: return VoiceCaption(text: "正在准备语音模型")
        case .recording:
            if text.isEmpty { return VoiceCaption(text: state.captureReady ? "正在听" : "启动中", mode: .listening) }
            return VoiceCaption(text: text, mode: state.isPaused ? .holding : .speaking)
        case .transcribing:
            return text.isEmpty ? VoiceCaption(text: "转写中") : VoiceCaption(text: text, mode: .holding)
        case .refining:
            let label = state.usedContext ? "润色·已参考前文" : "润色中"
            if state.showsRefinementPreview && !text.isEmpty {
                return VoiceCaption(text: text, label: label, mode: .holding)
            }
            return VoiceCaption(text: label)
        case .done:
            guard let reason = state.refineFailure else { return VoiceCaption(text: "已用识别原文") }
            return VoiceCaption(text: "已保留原文 · " + reason.replacingOccurrences(of: "，润色未生效", with: ""))
        case .noSpeech: return VoiceCaption(text: "未听到语音")
        case .failed(let message):
            if message.hasPrefix("转写失败，已保留识别文字") { return VoiceCaption(text: "转写中断 · 已保留部分文字") }
            if message.contains("麦克风权限") { return VoiceCaption(text: "请在系统设置允许麦克风") }
            return VoiceCaption(text: message)
        }
    }
}

/// 波形：5 根圆条跟随电平。用 .primary 跟随系统深浅色。
/// active=false（采集未就绪）时置灰并压平——亮起即「可以开口」的视觉信号。
struct Waveform: View {
    var level: Float
    var active: Bool = true
    private let barCount = 5

    var body: some View {
        HStack(spacing: 1.5) {
            ForEach(0 ..< barCount, id: \.self) { index in
                Capsule()
                    .fill(.primary.opacity(active ? 0.9 : 0.3))
                    .frame(width: 2, height: active ? barHeight(index) : 4)
            }
        }
        .animation(.linear(duration: 0.08), value: level)
        .animation(.easeOut(duration: 0.2), value: active)
    }

    private func barHeight(_ index: Int) -> CGFloat {
        let center = CGFloat(barCount - 1) / 2
        let envelope = 1 - abs(CGFloat(index) - center) / (center + 1)
        let height = 4 + CGFloat(pow(Double(level), 0.7)) * 14 * (0.35 + 0.65 * envelope)
        return min(18, max(4, height))
    }
}

/// 开始提示音：采集真正就绪（首帧音频到达）时播放，「叮」一声即可开口，
/// 眼睛不必离开输入区。蓝牙输入默认静默——多数耳机切 HFP 自带提示音，
/// 叠播比不播更烦；耳机静默的用户用「始终播放」设置兜底（软件听不到
/// 耳机固件本地播的音，只能交给用户判断）。
public enum VoiceChime {
    public static func playStart(inputIsBluetooth: Bool, always: Bool) {
        guard !inputIsBluetooth || always else { return }
        guard let sound = NSSound(named: "Ping") else { return }
        sound.volume = 0.9
        sound.play()
    }
}
