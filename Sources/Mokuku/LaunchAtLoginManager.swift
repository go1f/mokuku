import AppKit
import Foundation
import ServiceManagement

/// 开机自动启动管理器（基于 macOS 13+ `SMAppService.mainApp`）：
/// - 正式安装于 `/Applications/` 且首次运行未配置过时默认开启；
/// - 用户手动关闭后永久尊重用户偏好，绝不擅自重新开启；
/// - 开发包/测试模式不触碰系统登录项注册表。
@MainActor
final class LaunchAtLoginManager: ObservableObject {
    nonisolated(unsafe) static var disableSystemHooksForTesting = false

    private static let configuredKey = "app.launchAtLogin.configured"
    private static let preferredKey = "app.launchAtLogin.preferred"

    @Published private(set) var isEnabled: Bool = false
    @Published private(set) var requiresApproval: Bool = false
    @Published private(set) var statusMessage: String = ""

    private let defaults: UserDefaults
    private let allowSystemInteraction: Bool

    init(defaults: UserDefaults = .standard, allowSystemInteraction: Bool = true) {
        self.defaults = defaults
        self.allowSystemInteraction = allowSystemInteraction

        let canUseSystem = allowSystemInteraction
            && !Self.disableSystemHooksForTesting
            && Bundle.main.bundleURL.path.hasPrefix("/Applications/")

        if canUseSystem {
            if !defaults.bool(forKey: Self.configuredKey) {
                defaults.set(true, forKey: Self.configuredKey)
                defaults.set(true, forKey: Self.preferredKey)
                setEnabled(true)
            } else {
                refresh()
            }
        } else {
            if !defaults.bool(forKey: Self.configuredKey) {
                defaults.set(true, forKey: Self.configuredKey)
                defaults.set(true, forKey: Self.preferredKey)
            }
            isEnabled = defaults.bool(forKey: Self.preferredKey)
            requiresApproval = false
            statusMessage = ""
        }
    }

    func refresh() {
        guard allowSystemInteraction && !Self.disableSystemHooksForTesting else {
            isEnabled = defaults.bool(forKey: Self.preferredKey)
            requiresApproval = false
            return
        }
        switch SMAppService.mainApp.status {
        case .enabled:
            isEnabled = true
            requiresApproval = false
            statusMessage = ""
        case .requiresApproval:
            isEnabled = true
            requiresApproval = true
            statusMessage = "请在「系统设置 → 通用 → 登录项」中允许 Mokuku。"
        case .notRegistered, .notFound:
            isEnabled = false
            requiresApproval = false
            statusMessage = ""
        @unknown default:
            isEnabled = false
            requiresApproval = false
        }
    }

    func setEnabled(_ enabled: Bool) {
        defaults.set(true, forKey: Self.configuredKey)
        defaults.set(enabled, forKey: Self.preferredKey)

        guard allowSystemInteraction && !Self.disableSystemHooksForTesting else {
            isEnabled = enabled
            requiresApproval = false
            statusMessage = ""
            return
        }

        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            refresh()
        } catch {
            refresh()
            if statusMessage.isEmpty {
                statusMessage = enabled
                    ? "未能自动加入登录项，可在系统设置中手动开启。"
                    : "未能移除登录项：\(error.localizedDescription)"
            }
        }
    }

    static func openLoginItemsSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    static func check() -> Bool {
        let prev = disableSystemHooksForTesting
        disableSystemHooksForTesting = true
        defer { disableSystemHooksForTesting = prev }

        let suite = "mokuku.launchAtLogin.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { return false }
        defer { defaults.removePersistentDomain(forName: suite) }

        // 1. 首次启动默认偏好为开启
        let first = LaunchAtLoginManager(defaults: defaults, allowSystemInteraction: false)
        guard first.isEnabled, defaults.bool(forKey: configuredKey), defaults.bool(forKey: preferredKey) else {
            return false
        }

        // 2. 用户手动关闭后重启不得再擅自开启
        first.setEnabled(false)
        guard !first.isEnabled, !defaults.bool(forKey: preferredKey) else {
            return false
        }
        let second = LaunchAtLoginManager(defaults: defaults, allowSystemInteraction: false)
        guard !second.isEnabled else {
            return false
        }

        // 3. 重新开启并持久化
        second.setEnabled(true)
        let third = LaunchAtLoginManager(defaults: defaults, allowSystemInteraction: false)
        return third.isEnabled
    }
}
