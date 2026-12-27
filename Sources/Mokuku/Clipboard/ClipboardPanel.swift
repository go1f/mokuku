import AppKit
import PostureCore
import SwiftUI

@MainActor
final class ClipboardPanelController: ObservableObject {
    @Published var query: String = "" {
        didSet {
            if oldValue != query { refreshFiltered(resetSelection: true) }
        }
    }
    @Published private(set) var filteredEntries: [ClipboardEntry] = []
    @Published var selectedIndex: Int = 0

    let monitor: ClipboardMonitor
    private let settings: ClipboardSettings
    private weak var usageTracker: UsageTracker?
    private var panel: FocusableFloatingPanel?
    private var keyMonitor: Any?
    private var previousApp: NSRunningApplication?
    private var isOpen = false

    init(monitor: ClipboardMonitor, settings: ClipboardSettings, usage: UsageTracker? = nil) {
        self.monitor = monitor
        self.settings = settings
        self.usageTracker = usage
    }

    func toggle() {
        if isOpen {
            hide()
        } else {
            show()
        }
    }

    func show() {
        let front = NSWorkspace.shared.frontmostApplication
        if let front, front.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousApp = front
        }

        query = ""
        refreshFiltered(resetSelection: true)
        isOpen = true

        if panel == nil {
            let p = FocusableFloatingPanel(size: NSSize(width: 680, height: 430))
            p.onResignKey = { [weak self] in
                Task { @MainActor in
                    self?.hide()
                }
            }
            p.contentView = NSHostingView(rootView: ClipboardPanelView(controller: self))
            panel = p
        }

        guard let panel else { return }
        let targetScreen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        if let targetScreen {
            panel.positionCentered(on: targetScreen)
        }
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        installLocalKeyMonitor()
    }

    func hide() {
        isOpen = false
        removeLocalKeyMonitor()
        panel?.orderOut(nil)
    }

    func refreshFiltered(resetSelection: Bool = false) {
        filteredEntries = monitor.filtered(query: query)
        if filteredEntries.isEmpty {
            selectedIndex = 0
        } else if resetSelection {
            selectedIndex = 0
        } else {
            selectedIndex = min(selectedIndex, filteredEntries.count - 1)
        }
    }

    func commitSelection(at index: Int? = nil, forceCopyOnly: Bool = false) {
        let targetIndex = index ?? selectedIndex
        guard targetIndex >= 0, targetIndex < filteredEntries.count else { return }
        let entry = filteredEntries[targetIndex]
        let targetApp = previousApp
        let autoPaste = forceCopyOnly ? false : settings.autoPasteOnSelect
        usageTracker?.track(autoPaste ? "clipboard.paste" : "clipboard.copy_only", surface: "clipboard_panel")
        hide()
        monitor.paste(entry: entry, targetApp: targetApp, autoPaste: autoPaste)
    }

    func togglePinSelected() {
        guard selectedIndex >= 0, selectedIndex < filteredEntries.count else { return }
        let targetID = filteredEntries[selectedIndex].id
        usageTracker?.track("clipboard.pin", surface: "clipboard_panel")
        monitor.togglePin(id: targetID)
        refreshFiltered(resetSelection: false)
        if let newIdx = filteredEntries.firstIndex(where: { $0.id == targetID }) {
            selectedIndex = newIdx
        }
    }

    func deleteSelected() {
        guard selectedIndex >= 0, selectedIndex < filteredEntries.count else { return }
        let targetID = filteredEntries[selectedIndex].id
        usageTracker?.track("clipboard.delete", surface: "clipboard_panel")
        monitor.delete(id: targetID)
        refreshFiltered(resetSelection: false)
    }

    private func installLocalKeyMonitor() {
        removeLocalKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isOpen else { return event }
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

            switch event.keyCode {
            case 53: // Esc
                self.hide()
                return nil
            case 36: // Return / Option+Return
                let copyOnly = mods.contains(.option)
                self.commitSelection(forceCopyOnly: copyOnly)
                return nil
            case 125: // Down
                if !self.filteredEntries.isEmpty {
                    self.selectedIndex = min(self.filteredEntries.count - 1, self.selectedIndex + 1)
                }
                return nil
            case 126: // Up
                if !self.filteredEntries.isEmpty {
                    self.selectedIndex = max(0, self.selectedIndex - 1)
                }
                return nil
            case 35 where mods.contains(.command): // Cmd+P 置顶
                self.togglePinSelected()
                return nil
            case 51 where mods.contains(.command): // Cmd+Delete 删除
                self.deleteSelected()
                return nil
            default:
                // Cmd+1..9 快速粘贴对应序号条目
                if mods == [.command], let digit = digitIndex(for: event.keyCode) {
                    if digit < self.filteredEntries.count {
                        self.commitSelection(at: digit)
                    }
                    return nil
                }
                return event
            }
        }
    }

    private func removeLocalKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    private func digitIndex(for keyCode: UInt16) -> Int? {
        switch keyCode {
        case 18: return 0
        case 19: return 1
        case 20: return 2
        case 21: return 3
        case 23: return 4
        case 22: return 5
        case 26: return 6
        case 28: return 7
        case 25: return 8
        default: return nil
        }
    }
}

private struct ClipboardPanelView: View {
    @ObservedObject var controller: ClipboardPanelController
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            searchBar
            Divider().opacity(0.45)
            HStack(spacing: 0) {
                listPane
                    .frame(width: 288)
                Divider().opacity(0.4)
                previewPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider().opacity(0.35)
            footer
        }
        .frame(width: 680, height: 430)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.8)
        )
        .onAppear {
            DispatchQueue.main.async { searchFocused = true }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.secondary)
            TextField("搜索剪贴板历史（文本 / 文件名 / 来源应用）…", text: $controller.query)
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .focused($searchFocused)
            if !controller.query.isEmpty {
                Button {
                    controller.query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 46)
    }

    private var listPane: some View {
        Group {
            if controller.filteredEntries.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "doc.on.clipboard")
                        .font(.system(size: 22))
                        .foregroundStyle(.secondary)
                    Text(controller.query.isEmpty ? "剪贴板历史为空" : "没有匹配记录")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(Array(controller.filteredEntries.enumerated()), id: \.element.id) { index, entry in
                                ClipboardListRow(
                                    entry: entry,
                                    index: index,
                                    selected: index == controller.selectedIndex,
                                    thumbnail: entry.kind == .image ? controller.monitor.loadImage(for: entry) : nil
                                )
                                .id(entry.id)
                                .contentShape(Rectangle())
                                .onTapGesture(count: 2) {
                                    controller.commitSelection(at: index)
                                }
                                .onTapGesture(count: 1) {
                                    controller.selectedIndex = index
                                }
                            }
                        }
                        .padding(6)
                    }
                    .onChange(of: controller.selectedIndex) { _, idx in
                        guard idx >= 0, idx < controller.filteredEntries.count else { return }
                        proxy.scrollTo(controller.filteredEntries[idx].id)
                    }
                }
            }
        }
    }

    private var previewPane: some View {
        Group {
            if controller.selectedIndex >= 0, controller.selectedIndex < controller.filteredEntries.count {
                let entry = controller.filteredEntries[controller.selectedIndex]
                VStack(alignment: .leading, spacing: 0) {
                    previewBody(for: entry)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    Divider().opacity(0.35)
                    previewMeta(for: entry)
                }
            } else {
                Text("选择左侧条目查看预览")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    @ViewBuilder
    private func previewBody(for entry: ClipboardEntry) -> some View {
        switch entry.kind {
        case .text:
            ScrollView {
                Text(entry.text ?? "")
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            }
        case .image:
            if let img = controller.monitor.loadImage(for: entry) {
                VStack {
                    Image(nsImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .cornerRadius(8)
                        .padding(14)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Text("图片文件不可用")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        case .files:
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    let paths = entry.filePaths ?? []
                    ForEach(paths, id: \.self) { path in
                        let exists = FileManager.default.fileExists(atPath: path)
                        HStack(spacing: 10) {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: path))
                                .resizable()
                                .frame(width: 28, height: 28)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(URL(fileURLWithPath: path).lastPathComponent)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(exists ? .primary : .secondary)
                                Text(path)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                if !exists {
                                    Text("原文件已移动或删除")
                                        .font(.caption2)
                                        .foregroundStyle(.orange)
                                }
                            }
                            Spacer()
                        }
                    }
                    if paths.count == 1, let single = paths.first,
                       ["png", "jpg", "jpeg", "webp", "heic", "gif", "tiff"].contains(URL(fileURLWithPath: single).pathExtension.lowercased()),
                       let preview = NSImage(contentsOfFile: single) {
                        Divider().padding(.vertical, 4)
                        Image(nsImage: preview)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(maxHeight: 210)
                            .cornerRadius(8)
                    }
                }
                .padding(14)
            }
        }
    }

    private func previewMeta(for entry: ClipboardEntry) -> some View {
        HStack(spacing: 12) {
            if let source = entry.sourceAppName, !source.isEmpty {
                Label(source, systemImage: "app")
                    .lineLimit(1)
            }
            switch entry.kind {
            case .text:
                let text = entry.text ?? ""
                let lines = max(1, text.split(separator: "\n", omittingEmptySubsequences: false).count)
                Text("\(text.count) 字符 · \(lines) 行")
            case .image:
                if let w = entry.imageWidth, let h = entry.imageHeight {
                    Text("\(w)×\(h) · \(ByteCountFormatter.string(fromByteCount: Int64(entry.byteSize), countStyle: .file))")
                }
            case .files:
                Text("\(entry.filePaths?.count ?? 0) 个文件")
            }
            Spacer()
            Text(RelativeDateTimeFormatter().localizedString(for: entry.lastUsedAt, relativeTo: Date()))
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .frame(height: 28)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Text("↵ 粘贴")
            Text("⌥ ↵ 仅复制")
            Text("⌘ 1–9 快贴")
            Text("⌘ P 置顶")
            Text("⌘ ⌫ 删除")
            Spacer()
            Text("\(controller.filteredEntries.count) 条")
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .frame(height: 26)
    }
}

private struct ClipboardListRow: View {
    let entry: ClipboardEntry
    let index: Int
    let selected: Bool
    let thumbnail: NSImage?

    var body: some View {
        HStack(spacing: 8) {
            rowIcon
                .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    if entry.pinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(Color.accentColor)
                    }
                    Text(entry.summaryTitle)
                        .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                HStack(spacing: 4) {
                    if let source = entry.sourceAppName, !source.isEmpty {
                        Text(source)
                    } else {
                        Text(kindLabel)
                    }
                }
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Spacer(minLength: 4)
            if index < 9 {
                Text("⌘ \(index + 1)")
                    .font(.system(size: 10, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(Color.primary.opacity(0.06))
                    )
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(selected ? Color.accentColor.opacity(0.22) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(selected ? Color.accentColor.opacity(0.45) : Color.clear, lineWidth: 0.75)
        )
    }

    @ViewBuilder
    private var rowIcon: some View {
        switch entry.kind {
        case .text:
            Image(systemName: "text.alignleft")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
        case .image:
            if let thumbnail {
                Image(nsImage: thumbnail)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 24, height: 24)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            } else {
                Image(systemName: "photo")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
        case .files:
            Image(systemName: "doc")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
        }
    }

    private var kindLabel: String {
        switch entry.kind {
        case .text: return "文本"
        case .image: return "图片"
        case .files: return "文件"
        }
    }
}
