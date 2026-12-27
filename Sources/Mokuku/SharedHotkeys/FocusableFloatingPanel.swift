import AppKit
import SwiftUI

/// 可获取键盘焦点、但不抢占应用主窗口语义的轻量化悬浮面板（用于剪贴板与速切搜索）。
final class FocusableFloatingPanel: NSPanel {
    var onResignKey: (() -> Void)?

    init(size: NSSize) {
        super.init(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        isMovableByWindowBackground = false
        hidesOnDeactivate = false
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func resignKey() {
        super.resignKey()
        onResignKey?()
    }

    func positionCentered(on screen: NSScreen) {
        let vf = screen.visibleFrame
        let origin = NSPoint(
            x: (vf.midX - frame.width * 0.5).rounded(),
            y: (vf.midY - frame.height * 0.5 + vf.height * 0.06).rounded()
        )
        setFrameOrigin(origin)
    }
}

/// 顶部毛玻璃短提示胶囊：纯鼠标穿透、不抢焦点、自动淡出。
@MainActor
final class QuickToastHUDController {
    static let shared = QuickToastHUDController()

    private var panel: NSPanel?
    private var dismissWork: DispatchWorkItem?
    private let model = ToastModel()

    private init() {}

    func show(text: String, symbol: String? = nil, duration: TimeInterval = 0.85, on screen: NSScreen? = nil) {
        guard !WindowWorkspaceExtension.disableSystemHooksForTesting,
              !ClipboardExtension.disableSystemHooksForTesting else { return }
        let targetScreen = screen ?? NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main ?? NSScreen.screens.first
        guard let targetScreen else { return }

        model.text = text
        model.symbol = symbol

        if panel == nil {
            let p = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 240, height: 36),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.level = .statusBar
            p.ignoresMouseEvents = true
            p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
            p.contentView = NSHostingView(rootView: QuickToastView(model: model))
            panel = p
        }

        guard let panel, let hosting = panel.contentView as? NSHostingView<QuickToastView> else { return }
        hosting.rootView = QuickToastView(model: model)
        let fitting = hosting.fittingSize
        let size = NSSize(width: max(120, ceil(fitting.width) + 4), height: 36)
        panel.setContentSize(size)
        let vf = targetScreen.visibleFrame
        panel.setFrameOrigin(NSPoint(
            x: (vf.midX - size.width * 0.5).rounded(),
            y: (vf.maxY - size.height - 18).rounded()
        ))
        panel.alphaValue = 1.0
        panel.orderFrontRegardless()

        dismissWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let p = self.panel else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.22
                p.animator().alphaValue = 0.0
            }, completionHandler: {
                Task { @MainActor in
                    if p.alphaValue <= 0.01 { p.orderOut(nil) }
                }
            })
        }
        dismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    @MainActor
    private final class ToastModel: ObservableObject {
        @Published var text: String = ""
        @Published var symbol: String?
    }

    private struct QuickToastView: View {
        @ObservedObject var model: ToastModel

        var body: some View {
            HStack(spacing: 7) {
                if let symbol = model.symbol, !symbol.isEmpty {
                    Image(systemName: symbol)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                }
                Text(model.text)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 14)
            .frame(height: 34)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(
                Capsule().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.75)
            )
        }
    }
}
