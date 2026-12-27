import AppKit
import PostureCore
import SwiftUI

/// 可复用的快捷键录制按钮：支持录制组合键、Esc 取消、Delete 清除、自动暂停全局热键与冲突提示。
/// 注意：使用 `@StateObject` + `@Published` 替代 `@State`，兼容无 `SwiftUIMacros` 插件的 Command Line Tools 构建。
struct HotkeyRecorderView: View {
    @MainActor
    private final class RecorderState: ObservableObject {
        @Published var isRecording = false
        @Published var errorMessage: String?
        var monitor: Any?
        var isSuspendedHeld = false
    }

    @Binding var spec: HotkeySpec?
    let placeholder: String
    let allowClear: Bool
    var onConflictCheck: ((HotkeySpec) -> String?)? = nil

    @StateObject private var state = RecorderState()

    init(
        spec: Binding<HotkeySpec?>,
        placeholder: String = "未设置",
        allowClear: Bool = true,
        onConflictCheck: ((HotkeySpec) -> String?)? = nil
    ) {
        self._spec = spec
        self.placeholder = placeholder
        self.allowClear = allowClear
        self.onConflictCheck = onConflictCheck
    }

    var body: some View {
        HStack(spacing: 6) {
            Button {
                if state.isRecording {
                    stopRecording()
                } else {
                    startRecording()
                }
            } label: {
                Group {
                    if state.isRecording {
                        Text("按下快捷键…")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                    } else if let spec {
                        HStack(spacing: 4) {
                            ForEach(Array(spec.displayTokens.enumerated()), id: \.offset) { _, token in
                                Text(token)
                                    .font(.system(size: 11.5, weight: .medium, design: .rounded))
                                    .foregroundStyle(.primary)
                                    .frame(minWidth: token.count > 1 ? 28 : 20, minHeight: 20)
                                    .padding(.horizontal, token.count > 1 ? 5 : 3)
                                    .background(
                                        RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                                            .fill(Color.primary.opacity(0.07))
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                                            .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.6)
                                    )
                            }
                        }
                    } else {
                        Text(placeholder)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(minWidth: 108)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(state.isRecording ? Color.accentColor.opacity(0.12) : Color(nsColor: .controlBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(state.isRecording ? Color.accentColor : Color.primary.opacity(0.14), lineWidth: state.isRecording ? 1.25 : 0.75)
                )
            }
            .buttonStyle(.plain)
            .help(state.isRecording ? "按下组合键完成录制；Esc 取消" : "点击录制快捷键")

            if allowClear, spec != nil, !state.isRecording {
                Button {
                    spec = nil
                    state.errorMessage = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("清除快捷键")
            }

            if let errorMessage = state.errorMessage {
                Text(errorMessage)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .lineLimit(1)
            }
        }
        .onDisappear {
            stopRecording()
        }
    }

    private var labelText: String {
        if state.isRecording { return "按下快捷键…" }
        return spec?.displayString ?? placeholder
    }

    private func startRecording() {
        stopRecording()
        state.errorMessage = nil
        state.isRecording = true
        if !state.isSuspendedHeld {
            GlobalHotkeyCenter.shared.pushSuspension()
            state.isSuspendedHeld = true
        }
        state.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            handleKeyEvent(event)
        }
    }

    private func stopRecording() {
        if let monitor = state.monitor {
            NSEvent.removeMonitor(monitor)
            state.monitor = nil
        }
        if state.isSuspendedHeld {
            GlobalHotkeyCenter.shared.popSuspension()
            state.isSuspendedHeld = false
        }
        state.isRecording = false
    }

    private func handleKeyEvent(_ event: NSEvent) -> NSEvent? {
        let keyCode = UInt32(event.keyCode)
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        if keyCode == 53 && flags.isEmpty {
            stopRecording()
            return nil
        }

        if (keyCode == 51 || keyCode == 117) && flags.isEmpty {
            if allowClear {
                spec = nil
                state.errorMessage = nil
            }
            stopRecording()
            return nil
        }

        var mods = HotkeyModifiers()
        if flags.contains(.command) { mods.insert(.command) }
        if flags.contains(.control) { mods.insert(.control) }
        if flags.contains(.option)  { mods.insert(.option) }
        if flags.contains(.shift)   { mods.insert(.shift) }

        guard !mods.isEmpty else {
            state.errorMessage = "需包含修饰键"
            return nil
        }

        let candidate = HotkeySpec(keyCode: keyCode, modifiers: mods)
        guard candidate.isValid else {
            state.errorMessage = "不支持此按键"
            return nil
        }

        if let conflict = onConflictCheck?(candidate) {
            state.errorMessage = conflict
            return nil
        }

        spec = candidate
        state.errorMessage = nil
        stopRecording()
        return nil
    }
}
