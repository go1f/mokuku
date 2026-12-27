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
            Section("快捷呼出与粘贴") {
                LabeledContent("呼出剪贴板历史") {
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
                Toggle("回车自动粘贴到原应用", isOn: $settings.autoPasteOnSelect)
                    .toggleStyle(.switch)
                Toggle("自动跳过密码管理器隐藏条目（ConcealedType）", isOn: $settings.skipConcealedEntries)
                    .toggleStyle(.switch)
                Text("支持纯文本、图片与文件引用；按 ⌥↵ 可仅写入剪贴板而不自动触发粘贴。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("存储与清理") {
                Picker("历史条数上限", selection: $settings.maxItems) {
                    Text("50 条").tag(50)
                    Text("100 条").tag(100)
                    Text("200 条").tag(200)
                    Text("500 条").tag(500)
                }
                LabeledContent("当前记录") {
                    Text("\(monitor.entries.count) 条 · \(ByteCountFormatter.string(fromByteCount: monitor.diskUsageBytes, countStyle: .file))")
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Button("清空非置顶历史") {
                        monitor.clear(keepPinned: true)
                    }
                    Button("清空全部历史", role: .destructive) {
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
