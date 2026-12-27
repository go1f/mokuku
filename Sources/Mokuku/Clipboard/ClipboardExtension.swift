import AppKit
import PostureCore
import SwiftUI

/// 插件 2「剪贴板」入口：极简本地剪贴板历史，支持纯文本、图片与文件快速搜索与一键粘贴。
@MainActor
final class ClipboardExtension: NSObject {
    static let id = "clipboard-history"
    static let title = "刚才复制了啥？"
    static var testStorageDirectory: URL?
    nonisolated(unsafe) static var disableSystemHooksForTesting = false

    let settings: ClipboardSettings
    let monitor: ClipboardMonitor
    let panelController: ClipboardPanelController
    private let openSettingsAction: () -> Void
    private var menu = NSMenu(title: title)

    static var defaultStorageDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base
            .appendingPathComponent("Mokuku", isDirectory: true)
            .appendingPathComponent("clipboard", isDirectory: true)
    }

    static var registration: ExtensionRegistration {
        ExtensionRegistration(
            id: id,
            title: title,
            detail: "本机剪贴板历史，文本、图片和文件随时找回。",
            symbol: "doc.on.clipboard",
            builtIn: true
        ) { context in
            let dir = ClipboardExtension.testStorageDirectory ?? ClipboardExtension.defaultStorageDirectory
            let ext = ClipboardExtension(
                defaults: context.defaults,
                storageDirectory: dir,
                clipboardService: context.clipboard,
                hotkeys: context.hotkeys,
                chronicleBus: context.chronicleBus,
                usage: context.usage,
                openSettings: context.openSettings
            )
            ext.start()
            return ActiveExtension(
                configuration: { AnyView(ClipboardSettingsView(ext: ext)) },
                makeMenu: { ext.rebuildMenu() },
                stop: { ext.stop() }
            )
        }
    }

    private let hotkeys: GlobalHotkeyCenter
    private weak var usageTracker: UsageTracker?

    init(
        defaults: UserDefaults = .standard,
        storageDirectory: URL,
        clipboardService: ClipboardSensorService? = nil,
        hotkeys: GlobalHotkeyCenter? = nil,
        chronicleBus: ChronicleBus? = nil,
        usage: UsageTracker? = nil,
        openSettings: @escaping () -> Void
    ) {
        self.settings = ClipboardSettings(defaults: defaults)
        self.hotkeys = hotkeys ?? GlobalHotkeyCenter.shared
        self.usageTracker = usage
        self.monitor = ClipboardMonitor(
            settings: settings,
            storageDirectory: storageDirectory,
            clipboardService: clipboardService ?? ClipboardSensorService(),
            chronicleBus: chronicleBus
        )
        self.panelController = ClipboardPanelController(monitor: monitor, settings: settings, usage: usage)
        self.openSettingsAction = openSettings
        super.init()
        settings.onDidChange = { [weak self] in
            self?.registerHotkey()
            self?.monitor.applySettings()
        }
    }

    func start() {
        registerHotkey()
        monitor.start()
    }

    func stop() {
        hotkeys.unregisterAll(owner: Self.id)
        monitor.stop()
        panelController.hide()
    }

    func registerHotkey() {
        hotkeys.unregisterAll(owner: Self.id)
        guard !Self.disableSystemHooksForTesting, let spec = settings.hotkey else { return }
        hotkeys.register(owner: Self.id, id: "clipboard.open", label: "打开剪贴板历史", spec: spec) { [weak self] in
            self?.usageTracker?.track("clipboard.hotkey_toggle", surface: "hotkey")
            self?.panelController.toggle()
        }
    }

    func conflictDescription(for spec: HotkeySpec) -> String? {
        hotkeys.conflictDescription(for: spec, excludingOwner: Self.id, excludingID: "clipboard.open")
    }

    func rebuildMenu() -> NSMenu {
        menu.removeAllItems()
        let openItem = menu.addItem(withTitle: "打开剪贴板历史", action: #selector(openHistory), keyEquivalent: "")
        openItem.target = self
        menu.addItem(.separator())

        let clearItem = menu.addItem(withTitle: "清空非置顶历史", action: #selector(clearUnpinned), keyEquivalent: "")
        clearItem.target = self

        menu.addItem(.separator())
        let settingsItem = menu.addItem(withTitle: "刚才复制了啥设置…", action: #selector(openSettings), keyEquivalent: "")
        settingsItem.target = self
        return menu
    }

    @objc private func openHistory() {
        usageTracker?.track("clipboard.menu_open", surface: "menu")
        panelController.show()
    }

    @objc private func clearUnpinned() {
        monitor.clear(keepPinned: true)
    }

    @objc private func openSettings() {
        openSettingsAction()
    }
}

@objc(MokukuClipboardPluginModule)
@MainActor
final class ClipboardPluginModule: MokukuPluginModule {
    override class var sortOrder: Int { 40 }
    override class func makeRegistration() -> ExtensionRegistration {
        ClipboardExtension.registration
    }
}
