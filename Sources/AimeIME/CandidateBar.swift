import AppKit
import SwiftUI

/// 候选项（展示层）。
struct CandidateDisplayItem: Identifiable {
    var id: Int
    var text: String
    /// 角标："AI" LLM 首选 / "备" LLM 备选 / "句" 本地整句 / "" 词 / "原" 原始拼音
    var tag: String
}

/// 自绘横排候选条（替换 IMKCandidates）：数字标注、高亮可控、跟随 caret。
/// IMK 回调保证在主线程调用（IMKInputController 无 MainActor 标注，此处按约定不加隔离）。
final class CandidateBarController {
    private var panel: NSPanel?
    private let model = CandidateBarModel()
    var onSelect: ((Int) -> Void)? {
        didSet { model.onSelect = onSelect }
    }

    func show(items: [CandidateDisplayItem], highlighted: Int, pageInfo: String, near rect: NSRect) {
        let screens = NSScreen.screens
        let screen = CandidateGeometry.screenIndex(for: rect, frames: screens.map(\.frame))
            .map { screens[$0] } ?? NSScreen.main
        let availableWidth = max(240, (screen?.visibleFrame.width ?? 800) - 16)
        model.configure(items: items, highlighted: highlighted, pageInfo: pageInfo, availableWidth: availableWidth)
        if panel == nil {
            let panel = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 200, height: 44),
                styleMask: [.nonactivatingPanel, .borderless],
                backing: .buffered,
                defer: false
            )
            panel.level = .popUpMenu
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.hidesOnDeactivate = false
            panel.ignoresMouseEvents = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.contentView = NSHostingView(rootView: CandidateBarView(model: model))
            self.panel = panel
        }
        guard let panel else { return }
        // 按内容自适应宽度
        if let hosting = panel.contentView as? NSHostingView<CandidateBarView> {
            let size = hosting.fittingSize
            panel.setContentSize(NSSize(width: min(size.width, availableWidth), height: size.height))
        }
        let origin = CandidateGeometry.origin(
            near: rect, panelSize: panel.frame.size,
            visibleFrame: screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 800, height: 600))
        panel.setFrameOrigin(origin)
        panel.orderFrontRegardless()
    }

    func hide() {
        panel?.orderOut(nil)
    }
}

final class CandidateBarModel: ObservableObject {
    @Published var items: [CandidateDisplayItem] = []
    @Published var highlighted = 0
    @Published var pageInfo = ""
    @Published var maxItemWidth: CGFloat = 220
    var onSelect: ((Int) -> Void)?

    func configure(items: [CandidateDisplayItem], highlighted: Int, pageInfo: String, availableWidth: CGFloat) {
        self.items = items
        self.highlighted = highlighted
        self.pageInfo = pageInfo
        func width(_ text: String, size: CGFloat) -> CGFloat {
            (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: size)]).width
        }
        // 扣除编号、角标、内外边距和页码，剩余空间才是候选文本预算。
        let decorations = items.enumerated().reduce(CGFloat(12 + max(0, items.count - 1) * 2)) { total, pair in
            total + 14 + width(String(pair.offset + 1), size: 11) + 3
                + (pair.element.tag.isEmpty ? 0 : width(pair.element.tag, size: 9) + 9)
        } + (pageInfo.isEmpty ? 0 : min(140, width(pageInfo, size: 10)) + 10)
        // SwiftUI 按钮与字体像素取整需要少量余量，向下取整防止六项累计越界。
        maxItemWidth = floor(max(16, min(220, (availableWidth - decorations - 24) / CGFloat(max(1, items.count)))))
    }
}

struct CandidateBarView: View {
    @ObservedObject var model: CandidateBarModel

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(model.items.enumerated()), id: \.element.id) { index, item in
                Button { model.onSelect?(item.id) } label: {
                    HStack(spacing: 3) {
                        Text("\(index + 1)")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                        Text(item.text)
                            .font(.system(size: 15))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: model.maxItemWidth)
                        if !item.tag.isEmpty {
                            Text(item.tag)
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 3)
                                .padding(.vertical, 1)
                                .background(.quaternary, in: RoundedRectangle(cornerRadius: 3))
                        }
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 5)
                    .background(
                        index == model.highlighted ? AnyShapeStyle(Color.accentColor.opacity(0.22)) : AnyShapeStyle(.clear),
                        in: RoundedRectangle(cornerRadius: 6)
                    )
                }
                .buttonStyle(.plain)
                .focusable(false)
                .help(item.text)
            }
            if !model.pageInfo.isEmpty {
                Text(model.pageInfo)
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 4)
                    .lineLimit(1)
                    .frame(maxWidth: 148)
            }
        }
        .padding(6)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator.opacity(0.4)))
        .fixedSize()
    }
}
