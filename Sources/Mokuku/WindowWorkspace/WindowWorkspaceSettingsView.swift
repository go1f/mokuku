import AppKit
import PostureCore
import SwiftUI
import UniformTypeIdentifiers

struct WindowWorkspaceSettingsView: View {
    @MainActor
    private final class ViewState: ObservableObject {
        @Published var isTrusted = WindowAXController.isAccessibilityTrusted
        @Published var showingAppPicker = false
    }

    let ext: WindowWorkspaceExtension
    @ObservedObject private var settings: WindowWorkspaceSettings
    @ObservedObject private var switcher: WorkspaceSwitcherController
    @StateObject private var ui = ViewState()

    init(ext: WindowWorkspaceExtension) {
        self.ext = ext
        self.settings = ext.settings
        self.switcher = ext.switcher
    }

    var body: some View {
        SettingsForm {
            switcherSection
            permissionSection
            tilingSection
            appToggleSection
        }
        .onAppear {
            ui.isTrusted = WindowAXController.isAccessibilityTrusted
        }
        .sheet(isPresented: $ui.showingAppPicker) {
            AppPickerSheet { bundleID, name in
                settings.addSlot(bundleID: bundleID, displayName: name)
            }
        }
    }

    private var switcherSection: some View {
        Section {
            Toggle("启用窗口速切", isOn: $settings.switcherEnabled)
                .toggleStyle(.switch)

            Picker("触发键", selection: $settings.triggerMode) {
                ForEach(SwitcherTriggerMode.allCases, id: \.self) { mode in
                    Text(mode.displayTitle).tag(mode)
                }
            }
            .disabled(!settings.switcherEnabled)

            Toggle("融合 Chrome 标签页", isOn: $settings.includeChromeTabs)
                .toggleStyle(.switch)
                .disabled(!settings.switcherEnabled)
            Toggle("融合 Edge 标签页", isOn: $settings.includeEdgeTabs)
                .toggleStyle(.switch)
                .disabled(!settings.switcherEnabled)
            Toggle("融合 Safari 标签页", isOn: $settings.includeSafariTabs)
                .toggleStyle(.switch)
                .disabled(!settings.switcherEnabled)
        } header: {
            Text("切窗")
        } footer: {
            Text("轻按立即切回上一个窗口；按住或连按展开列表，直接打字搜索。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var permissionSection: some View {
        Section("权限") {
            LabeledContent("辅助功能") {
                HStack(spacing: 8) {
                    statusBadge(ok: ui.isTrusted, text: ui.isTrusted ? "已就绪" : "未授权")
                    if !ui.isTrusted {
                        Button("去授权") {
                            WindowAXController.requestAccessibilityPrompt()
                            WindowAXController.openAccessibilitySettings()
                        }
                    }
                    Button("刷新") {
                        ui.isTrusted = WindowAXController.isAccessibilityTrusted
                        if ui.isTrusted { ext.switcher.syncEventTapState() }
                    }
                }
            }

            ForEach(SupportedBrowser.allCases, id: \.self) { browser in
                let status = switcher.browserStatuses[browser] ?? (BrowserTabBridge.isInstalled(browser) ? .idle : .notInstalled)
                LabeledContent(browser.displayName) {
                    HStack(spacing: 8) {
                        statusBadge(ok: status == .authorized, text: status.shortLabel)
                        if status != .notInstalled {
                            Button(status == .authorized ? "刷新" : "去授权") {
                                ext.switcher.authorizeBrowser(browser)
                            }
                        }
                    }
                }
            }
        }
    }

    private var tilingSection: some View {
        Section {
            hotkeyRow("左半屏", id: "tile.leftCycle", binding: $settings.leftCycleHotkey)
            hotkeyRow("右半屏", id: "tile.rightCycle", binding: $settings.rightCycleHotkey)
            hotkeyRow("最大化", id: "tile.maximize", binding: $settings.maximizeHotkey)
            hotkeyRow("适中大小", id: "tile.reasonableSize", binding: $settings.reasonableSizeHotkey)
            hotkeyRow("居中", id: "tile.center", binding: $settings.centerHotkey)
            hotkeyRow("撤销布局", id: "tile.undo", binding: $settings.undoHotkey)
            hotkeyRow("移至下一屏", id: "tile.nextDisplay", binding: $settings.nextDisplayHotkey)
            hotkeyRow("移至上一屏", id: "tile.previousDisplay", binding: $settings.previousDisplayHotkey)
        } header: {
            HStack {
                Text("分屏快捷键")
                Spacer()
                Button("恢复默认") {
                    settings.resetTilingHotkeys()
                }
                .font(.caption)
            }
        }
    }

    private var appToggleSection: some View {
        Section {
            if settings.appToggles.isEmpty {
                Text("还没有常用应用，点击下方添加。")
                    .foregroundStyle(.secondary)
            }
            ForEach(settings.appToggles) { slot in
                let slotID = slot.id
                let conflictID = "toggle.\(slotID.uuidString)"
                HStack(spacing: 10) {
                    appIcon(bundleID: slot.bundleID)
                        .resizable()
                        .frame(width: 20, height: 20)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(slot.displayName)
                        Text(slot.bundleID)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    HotkeyRecorderView(
                        spec: Binding(
                            get: { settings.appToggles.first(where: { $0.id == slotID })?.hotkey },
                            set: { settings.updateHotkey(id: slotID, spec: $0) }
                        ),
                        placeholder: "点击录制",
                        allowClear: true,
                        onConflictCheck: { ext.conflictDescription(for: $0, excludingID: conflictID) }
                    )
                    Button {
                        settings.removeSlot(id: slotID)
                    } label: {
                        Image(systemName: "trash")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("移除")
                }
            }
            Button("添加应用…") {
                ui.showingAppPicker = true
            }
        } header: {
            Text("应用直达")
        } footer: {
            Text("点击录制快捷键，按一次切到应用，再按隐藏。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func hotkeyRow(_ title: String, id: String, binding: Binding<HotkeySpec?>) -> some View {
        LabeledContent(title) {
            HotkeyRecorderView(
                spec: binding,
                placeholder: "未设置",
                allowClear: true,
                onConflictCheck: { ext.conflictDescription(for: $0, excludingID: id) }
            )
        }
    }

    private func statusBadge(ok: Bool, text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(ok ? Color.green : Color.secondary)
            .lineLimit(1)
    }

    private func appIcon(bundleID: String) -> Image {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
        }
        return Image(systemName: "app")
    }
}

private struct AppPickerSheet: View {
    @MainActor
    private final class PickerState: ObservableObject {
        @Published var query = ""
        @Published var installedApps: [(bundleID: String, name: String, path: String)] = []
    }

    let onSelect: (String, String) -> Void
    @Environment(\.dismiss) private var dismiss
    @StateObject private var ui = PickerState()

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text("添加常用应用")
                    .font(.headline)
                Spacer()
                Button("浏览文件…") {
                    browseForApp()
                }
            }
            TextField("搜索本机应用…", text: $ui.query)
                .textFieldStyle(.roundedBorder)

            List(filteredApps, id: \.bundleID) { app in
                Button {
                    onSelect(app.bundleID, app.name)
                    dismiss()
                } label: {
                    HStack(spacing: 10) {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: app.path))
                            .resizable()
                            .frame(width: 22, height: 22)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(app.name).foregroundStyle(.primary)
                            Text(app.bundleID).font(.caption2).foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .frame(minHeight: 280)

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(width: 440, height: 420)
        .onAppear {
            ui.installedApps = scanInstalledApps()
        }
    }

    private var filteredApps: [(bundleID: String, name: String, path: String)] {
        let q = ui.query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return ui.installedApps }
        return ui.installedApps.filter {
            $0.name.lowercased().contains(q) || $0.bundleID.lowercased().contains(q)
        }
    }

    private func browseForApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        guard panel.runModal() == .OK, let url = panel.url,
              let bundle = Bundle(url: url),
              let bundleID = bundle.bundleIdentifier else { return }
        let name = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        onSelect(bundleID, name)
        dismiss()
    }

    private func scanInstalledApps() -> [(bundleID: String, name: String, path: String)] {
        let fm = FileManager.default
        let roots = [
            "/Applications",
            "/System/Applications",
            "/System/Applications/Utilities",
            NSHomeDirectory() + "/Applications",
        ]
        var seen = Set<String>()
        var result: [(bundleID: String, name: String, path: String)] = []
        for root in roots {
            guard let items = try? fm.contentsOfDirectory(atPath: root) else { continue }
            for item in items where item.hasSuffix(".app") {
                let path = (root as NSString).appendingPathComponent(item)
                guard let bundle = Bundle(path: path),
                      let bundleID = bundle.bundleIdentifier,
                      seen.insert(bundleID).inserted else { continue }
                let name = fm.displayName(atPath: path).replacingOccurrences(of: ".app", with: "")
                result.append((bundleID: bundleID, name: name, path: path))
            }
        }
        return result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
