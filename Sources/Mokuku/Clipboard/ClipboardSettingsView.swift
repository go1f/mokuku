import PostureCore
import SwiftUI

struct ClipboardSettingsView: View {
    @MainActor
    private final class ViewState: ObservableObject {
        @Published var confirmClearAll = false
    }

    let ext: ClipboardExtension
    @ObservedObject private var settings: ClipboardSettings
    @ObservedObject private var monitor: ClipboardMonitor
    @StateObject private var ui = ViewState()

    init(ext: ClipboardExtension) {
        self.ext = ext
        self.settings = ext.settings
        self.monitor = ext.monitor
    }

    var body: some View {
        SettingsForm {
            Section {
                LabeledContent("呼出快捷键") {
                    HStack(spacing: 8) {
                        HotkeyRecorderView(
                            spec: $settings.hotkey,
                            placeholder: "未设置",
                            allowClear: true,
                            onConflictCheck: { ext.conflictDescription(for: $0) }
                        )
                        Button("恢复默认") {
                            settings.resetHotkey()
                        }
                        .font(.caption)
                    }
                }
                Toggle("选中后直接粘贴", isOn: $settings.autoPasteOnSelect)
                    .toggleStyle(.switch)
                Toggle("忽略密码管理器内容", isOn: $settings.skipConcealedEntries)
                    .toggleStyle(.switch)
            } header: {
                Text("呼出与粘贴")
            } footer: {
                Text("按 ⌥ ↵ 仅复制到剪贴板，不自动粘贴。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("保留与清理") {
                Picker("保留上限", selection: $settings.maxItems) {
                    Text("50 条").tag(50)
                    Text("100 条").tag(100)
                    Text("200 条").tag(200)
                    Text("500 条").tag(500)
                }
                LabeledContent("已存记录") {
                    Text("\(monitor.entries.count) 条 · \(ByteCountFormatter.string(fromByteCount: monitor.diskUsageBytes, countStyle: .file))")
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Button("清空未置顶") {
                        monitor.clear(keepPinned: true)
                    }
                    Button("清空全部", role: .destructive) {
                        ui.confirmClearAll = true
                    }
                }
                .confirmationDialog("确定要清空全部剪贴板历史（含置顶项）吗？", isPresented: $ui.confirmClearAll) {
                    Button("清空全部", role: .destructive) {
                        monitor.clear(keepPinned: false)
                    }
                    Button("取消", role: .cancel) {}
                }
            }
        }
    }
}
