import AppKit
import PostureCore
import SwiftUI

@MainActor
final class WorkspaceSwitcherPanelController {
    private weak var controller: WorkspaceSwitcherController?
    private var panel: FocusableFloatingPanel?
    private var keyMonitor: Any?

    init(controller: WorkspaceSwitcherController) {
        self.controller = controller
    }

    func show(activateForTyping: Bool) {
        guard let controller else { return }
        if panel == nil {
            let p = FocusableFloatingPanel(size: NSSize(width: 660, height: 484))
            p.onResignKey = { [weak controller] in
                Task { @MainActor in
                    guard let controller, controller.isSearchActive else { return }
                    controller.close()
                }
            }
            let view = WorkspaceSwitcherView(controller: controller)
            p.contentView = NSHostingView(rootView: view)
            panel = p
        }

        guard let panel else { return }
        let targetScreen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let desiredHeight = computeHeight(for: controller.filteredItems.count)
        panel.setContentSize(NSSize(width: 660, height: desiredHeight))
        if let targetScreen {
            panel.positionCentered(on: targetScreen)
        }

        if activateForTyping {
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
            installLocalKeyMonitor()
        } else {
            panel.orderFrontRegardless()
        }
    }

    func focusSearchField() {
        guard let panel else { return }
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        installLocalKeyMonitor()
    }

    func hide() {
        removeLocalKeyMonitor()
        panel?.orderOut(nil)
    }

    private func computeHeight(for itemCount: Int) -> CGFloat {
        let clamped = max(2, min(7, itemCount))
        return CGFloat(48 + clamped * 58 + 30)
    }

    private func installLocalKeyMonitor() {
        removeLocalKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let controller = self.controller else { return event }
            switch event.keyCode {
            case 53: // Esc
                controller.close()
                return nil
            case 36: // Return
                controller.commitSelection()
                return nil
            case 125: // Down
                controller.stepSelection(delta: 1)
                return nil
            case 126: // Up
                controller.stepSelection(delta: -1)
                return nil
            case 48: // Tab
                let reverse = event.modifierFlags.contains(.shift)
                controller.stepSelection(delta: reverse ? -1 : 1)
                return nil
            default:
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
}

private struct WorkspaceSwitcherView: View {
    @ObservedObject var controller: WorkspaceSwitcherController
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.45)
            listContent
            Divider().opacity(0.35)
            footer
        }
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.8)
        )
        .onChange(of: controller.isSearchActive) { _, active in
            if active {
                DispatchQueue.main.async { searchFocused = true }
            }
        }
        .onAppear {
            if controller.isSearchActive {
                DispatchQueue.main.async { searchFocused = true }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: controller.isSearchActive ? "magnifyingglass" : "rectangle.stack")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.secondary)
            if controller.isSearchActive {
                TextField("输入窗口标题、应用名或网页域名…", text: $controller.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .focused($searchFocused)
            } else {
                Text("切窗不迷路")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.primary)
                Spacer()
                Text("直接打字搜索")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if controller.isSearchActive && !controller.query.isEmpty {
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

    private var listContent: some View {
        Group {
            if controller.filteredItems.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "macwindow")
                        .font(.system(size: 22))
                        .foregroundStyle(.secondary)
                    Text(controller.query.isEmpty ? "没有可切换的窗口" : "未找到匹配项")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 3) {
                            ForEach(Array(controller.filteredItems.enumerated()), id: \.element.id) { index, item in
                                SwitcherRow(item: item, selected: index == controller.selectedIndex)
                                    .id(item.id)
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        controller.commitSelection(at: index)
                                    }
                                    .onHover { hovering in
                                        controller.handleRowHover(index: index, hovering: hovering)
                                    }
                            }
                        }
                        .padding(8)
                    }
                    .onChange(of: controller.keyboardScrollToken) { _, _ in
                        let idx = controller.selectedIndex
                        guard idx >= 0, idx < controller.filteredItems.count else { return }
                        proxy.scrollTo(controller.filteredItems[idx].id)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            keyHint("\(controller.triggerBadge) Tab", label: "切换")
            Text("轻按秒切")
                .font(.caption2)
                .foregroundStyle(.secondary)
            keyHint("⇧ Tab", label: "反向")
            keyHint("↵", label: "跳转")
            keyHint("Esc", label: "取消")
            Spacer()
            Text("\(controller.filteredItems.count) 项")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .frame(height: 28)
    }

    private func keyHint(_ key: String, label: String) -> some View {
        HStack(spacing: 4) {
            Text(key)
                .font(.system(size: 10, weight: .medium, design: .rounded))
                .foregroundStyle(.primary.opacity(0.85))
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(
                    RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                        .fill(Color.primary.opacity(0.08))
                )
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }
}

@MainActor
private enum SwitcherIconCache {
    private static let maxEntries = 128
    private static var cache: [String: NSImage] = [:]

    static func icon(for bundleID: String) -> NSImage? {
        guard !bundleID.isEmpty else { return nil }
        if let cached = cache[bundleID] { return cached }
        var resolved: NSImage?
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first,
           let icon = running.icon {
            resolved = icon
        } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            resolved = NSWorkspace.shared.icon(forFile: url.path)
        }
        guard let resolved else { return nil }
        if cache.count >= maxEntries {
            cache.removeAll(keepingCapacity: true)
        }
        cache[bundleID] = resolved
        return resolved
    }
}

private struct SwitcherRow: View {
    let item: SwitcherItem
    let selected: Bool

    var body: some View {
        HStack(spacing: 14) {
            appIcon
                .resizable()
                .interpolation(.high)
                .frame(width: 40, height: 40)
                .shadow(color: .black.opacity(0.14), radius: 2, y: 1)

            VStack(alignment: .leading, spacing: 2.5) {
                Text(item.title)
                    .font(.system(size: 14.5, weight: selected ? .semibold : .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(item.subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            HStack(spacing: 5) {
                if item.isChromeTab {
                    Text("Tab")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(selected ? Color.accentColor : .secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            Capsule().fill(selected ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.08))
                        )
                }
                if !item.displayName.isEmpty {
                    Text(item.displayName)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.primary.opacity(0.07)))
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(selected ? Color.accentColor.opacity(0.22) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(selected ? Color.accentColor.opacity(0.45) : Color.clear, lineWidth: 0.75)
        )
    }

    private var appIcon: Image {
        if let nsImage = SwitcherIconCache.icon(for: item.bundleID) {
            return Image(nsImage: nsImage)
        }
        return Image(systemName: item.isChromeTab ? "globe" : "macwindow")
    }
}
