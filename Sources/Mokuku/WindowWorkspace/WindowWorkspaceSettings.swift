import AppKit
import Foundation
import PostureCore

struct AppToggleSlot: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var bundleID: String
    var displayName: String
    var hotkey: HotkeySpec?

    init(id: UUID = UUID(), bundleID: String, displayName: String, hotkey: HotkeySpec? = nil) {
        self.id = id
        self.bundleID = bundleID
        self.displayName = displayName
        self.hotkey = hotkey
    }
}

/// 插件 1「窗口与速切」配置存储（UserDefaults）。
/// 高频 App 一键 Toggle 默认全部不预绑快捷键（`hotkey = nil`），由用户按需自行录制。
@MainActor
final class WindowWorkspaceSettings: ObservableObject {
    private static let keyPrefix = "windowWorkspace."

    private let defaults: UserDefaults
    var onDidChange: (() -> Void)?

    @Published var leftCycleHotkey: HotkeySpec? { didSet { saveHotkey(leftCycleHotkey, key: "hotkey.leftCycle") } }
    @Published var rightCycleHotkey: HotkeySpec? { didSet { saveHotkey(rightCycleHotkey, key: "hotkey.rightCycle") } }
    @Published var maximizeHotkey: HotkeySpec? { didSet { saveHotkey(maximizeHotkey, key: "hotkey.maximize") } }
    @Published var reasonableSizeHotkey: HotkeySpec? { didSet { saveHotkey(reasonableSizeHotkey, key: "hotkey.reasonableSize") } }
    @Published var centerHotkey: HotkeySpec? { didSet { saveHotkey(centerHotkey, key: "hotkey.center") } }
    @Published var undoHotkey: HotkeySpec? { didSet { saveHotkey(undoHotkey, key: "hotkey.undo") } }
    @Published var nextDisplayHotkey: HotkeySpec? { didSet { saveHotkey(nextDisplayHotkey, key: "hotkey.nextDisplay") } }
    @Published var previousDisplayHotkey: HotkeySpec? { didSet { saveHotkey(previousDisplayHotkey, key: "hotkey.previousDisplay") } }

    @Published var switcherEnabled: Bool {
        didSet {
            guard oldValue != switcherEnabled else { return }
            defaults.set(switcherEnabled, forKey: Self.keyPrefix + "switcherEnabled")
            onDidChange?()
        }
    }

    @Published var triggerMode: SwitcherTriggerMode {
        didSet {
            guard oldValue != triggerMode else { return }
            defaults.set(triggerMode.rawValue, forKey: Self.keyPrefix + "switcherTriggerMode")
            onDidChange?()
        }
    }

    @Published var includeChromeTabs: Bool {
        didSet {
            guard oldValue != includeChromeTabs else { return }
            defaults.set(includeChromeTabs, forKey: Self.keyPrefix + "includeChromeTabs")
            onDidChange?()
        }
    }

    @Published var includeEdgeTabs: Bool {
        didSet {
            guard oldValue != includeEdgeTabs else { return }
            defaults.set(includeEdgeTabs, forKey: Self.keyPrefix + "includeEdgeTabs")
            onDidChange?()
        }
    }

    @Published var includeSafariTabs: Bool {
        didSet {
            guard oldValue != includeSafariTabs else { return }
            defaults.set(includeSafariTabs, forKey: Self.keyPrefix + "includeSafariTabs")
            onDidChange?()
        }
    }

    var enabledBrowsers: Set<SupportedBrowser> {
        var set: Set<SupportedBrowser> = []
        if includeChromeTabs { set.insert(.chrome) }
        if includeEdgeTabs { set.insert(.edge) }
        if includeSafariTabs { set.insert(.safari) }
        return set
    }

    func isBrowserEnabled(_ browser: SupportedBrowser) -> Bool {
        switch browser {
        case .chrome: return includeChromeTabs
        case .edge: return includeEdgeTabs
        case .safari: return includeSafariTabs
        }
    }

    func setBrowserEnabled(_ enabled: Bool, for browser: SupportedBrowser) {
        switch browser {
        case .chrome: includeChromeTabs = enabled
        case .edge: includeEdgeTabs = enabled
        case .safari: includeSafariTabs = enabled
        }
    }

    @Published var appToggles: [AppToggleSlot] {
        didSet {
            guard oldValue != appToggles else { return }
            saveAppToggles()
            onDidChange?()
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        leftCycleHotkey = Self.loadHotkey(from: defaults, key: "hotkey.leftCycle", fallback: .cmdCtrlLeft)
        rightCycleHotkey = Self.loadHotkey(from: defaults, key: "hotkey.rightCycle", fallback: .cmdCtrlRight)
        maximizeHotkey = Self.loadHotkey(from: defaults, key: "hotkey.maximize", fallback: .cmdCtrlUp)
        reasonableSizeHotkey = Self.loadHotkey(from: defaults, key: "hotkey.reasonableSize", fallback: .cmdCtrlDown)
        centerHotkey = Self.loadHotkey(from: defaults, key: "hotkey.center", fallback: .cmdCtrlC)
        undoHotkey = Self.loadHotkey(from: defaults, key: "hotkey.undo", fallback: .cmdCtrlZ)
        nextDisplayHotkey = Self.loadHotkey(from: defaults, key: "hotkey.nextDisplay", fallback: .cmdCtrlOptRight)
        previousDisplayHotkey = Self.loadHotkey(from: defaults, key: "hotkey.previousDisplay", fallback: .cmdCtrlOptLeft)

        if defaults.object(forKey: Self.keyPrefix + "switcherEnabled") != nil {
            switcherEnabled = defaults.bool(forKey: Self.keyPrefix + "switcherEnabled")
        } else {
            switcherEnabled = true
        }
        if let rawTrigger = defaults.string(forKey: Self.keyPrefix + "switcherTriggerMode"),
           let parsedTrigger = SwitcherTriggerMode(rawValue: rawTrigger) {
            triggerMode = parsedTrigger
        } else {
            triggerMode = .commandTab
        }
        if defaults.object(forKey: Self.keyPrefix + "includeChromeTabs") != nil {
            includeChromeTabs = defaults.bool(forKey: Self.keyPrefix + "includeChromeTabs")
        } else {
            includeChromeTabs = true
        }
        if defaults.object(forKey: Self.keyPrefix + "includeEdgeTabs") != nil {
            includeEdgeTabs = defaults.bool(forKey: Self.keyPrefix + "includeEdgeTabs")
        } else {
            includeEdgeTabs = true
        }
        if defaults.object(forKey: Self.keyPrefix + "includeSafariTabs") != nil {
            includeSafariTabs = defaults.bool(forKey: Self.keyPrefix + "includeSafariTabs")
        } else {
            includeSafariTabs = true
        }

        if let data = defaults.data(forKey: Self.keyPrefix + "appToggles"),
           let decoded = try? JSONDecoder().decode([AppToggleSlot].self, from: data) {
            appToggles = decoded
        } else {
            appToggles = Self.defaultInstalledAppSlots()
        }
    }

    func hotkey(for action: WindowTileAction) -> HotkeySpec? {
        switch action {
        case .leftCycle: return leftCycleHotkey
        case .rightCycle: return rightCycleHotkey
        case .maximize: return maximizeHotkey
        case .reasonableSize: return reasonableSizeHotkey
        case .center: return centerHotkey
        case .undo: return undoHotkey
        case .nextDisplay: return nextDisplayHotkey
        case .previousDisplay: return previousDisplayHotkey
        }
    }

    func resetTilingHotkeys() {
        leftCycleHotkey = .cmdCtrlLeft
        rightCycleHotkey = .cmdCtrlRight
        maximizeHotkey = .cmdCtrlUp
        reasonableSizeHotkey = .cmdCtrlDown
        centerHotkey = .cmdCtrlC
        undoHotkey = .cmdCtrlZ
        nextDisplayHotkey = .cmdCtrlOptRight
        previousDisplayHotkey = .cmdCtrlOptLeft
    }

    func addSlot(bundleID: String, displayName: String) {
        guard !bundleID.isEmpty, !appToggles.contains(where: { $0.bundleID == bundleID }) else { return }
        appToggles.append(AppToggleSlot(bundleID: bundleID, displayName: displayName, hotkey: nil))
    }

    func removeSlot(id: UUID) {
        appToggles.removeAll { $0.id == id }
    }

    func updateHotkey(id: UUID, spec: HotkeySpec?) {
        guard let idx = appToggles.firstIndex(where: { $0.id == id }) else { return }
        appToggles[idx].hotkey = spec
    }

    func internalConflict(for spec: HotkeySpec, excludingID: String) -> String? {
        let tiling: [(String, String, HotkeySpec?)] = [
            ("tile.leftCycle", "左半屏循环", leftCycleHotkey),
            ("tile.rightCycle", "右半屏循环", rightCycleHotkey),
            ("tile.maximize", "最大化", maximizeHotkey),
            ("tile.reasonableSize", "合理大小", reasonableSizeHotkey),
            ("tile.center", "居中", centerHotkey),
            ("tile.undo", "撤销布局", undoHotkey),
            ("tile.nextDisplay", "移至下一屏", nextDisplayHotkey),
            ("tile.previousDisplay", "移至上一屏", previousDisplayHotkey),
        ]
        for (id, label, existing) in tiling where id != excludingID {
            if existing == spec { return "与「\(label)」冲突" }
        }
        for slot in appToggles {
            let id = "toggle.\(slot.id.uuidString)"
            if id != excludingID, slot.hotkey == spec {
                return "与「切换 \(slot.displayName)」冲突"
            }
        }
        return nil
    }

    private func saveHotkey(_ spec: HotkeySpec?, key: String) {
        let fullKey = Self.keyPrefix + key
        if let spec, let data = try? JSONEncoder().encode(spec) {
            defaults.set(data, forKey: fullKey)
        } else {
            // 存入空 Data 区分「用户显式清空」与「从未设置过」。
            defaults.set(Data(), forKey: fullKey)
        }
        onDidChange?()
    }

    private static func loadHotkey(from defaults: UserDefaults, key: String, fallback: HotkeySpec?) -> HotkeySpec? {
        let fullKey = keyPrefix + key
        guard let raw = defaults.data(forKey: fullKey) else { return fallback }
        if raw.isEmpty { return nil }
        return try? JSONDecoder().decode(HotkeySpec.self, from: raw)
    }

    private func saveAppToggles() {
        if let data = try? JSONEncoder().encode(appToggles) {
            defaults.set(data, forKey: Self.keyPrefix + "appToggles")
        }
    }

    /// 扫描本机已安装的常见高频应用，填入待录制槽位（**默认全部不绑定快捷键**）。
    static func defaultInstalledAppSlots() -> [AppToggleSlot] {
        let candidates: [(bundleID: String, fallbackName: String)] = [
            ("com.google.antigravity", "Antigravity"),
            ("com.google.Chrome", "Google Chrome"),
            ("com.tencent.xinWeChat", "微信"),
            ("com.electron.lark", "飞书"),
            ("com.bytedance.feishu", "飞书"),
            ("com.apple.Terminal", "终端"),
        ]
        var seenNames = Set<String>()
        var slots: [AppToggleSlot] = []
        for candidate in candidates {
            guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: candidate.bundleID) else { continue }
            let name = FileManager.default.displayName(atPath: appURL.path)
                .replacingOccurrences(of: ".app", with: "")
            let finalName = name.isEmpty ? candidate.fallbackName : name
            // 避免国际版/国内版飞书重复出现两个同名槽位
            if seenNames.contains(finalName) { continue }
            seenNames.insert(finalName)
            slots.append(AppToggleSlot(bundleID: candidate.bundleID, displayName: finalName, hotkey: nil))
        }
        if slots.isEmpty {
            slots = [
                AppToggleSlot(bundleID: "com.google.Chrome", displayName: "Google Chrome", hotkey: nil),
                AppToggleSlot(bundleID: "com.apple.Terminal", displayName: "终端", hotkey: nil),
            ]
        }
        return slots
    }
}
