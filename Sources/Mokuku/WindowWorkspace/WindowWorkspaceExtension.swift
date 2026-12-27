import AppKit
import PostureCore
import SwiftUI

/// 插件 1「窗口与速切」入口：四向比例循环缩放、跨屏投递、高频 App 一键 Toggle、⌥Tab 窗口/Chrome 标签页 MRU 速切。
@MainActor
final class WindowWorkspaceExtension: NSObject {
    static let id = "window-workspace"
    static let title = "切窗不迷路！"
    nonisolated(unsafe) static var disableSystemHooksForTesting = false

    let settings: WindowWorkspaceSettings
    let axController: WindowAXController
    let switcher: WorkspaceSwitcherController
    private let openSettingsAction: () -> Void
    private var menu = NSMenu(title: title)

    static var registration: ExtensionRegistration {
        ExtensionRegistration(
            id: id,
            title: title,
            detail: "四向比例循环缩放、跨屏投递、高频应用一键切换与 ⌘/⌥Tab 窗口/Chrome/Edge/Safari 标签页秒切。",
            symbol: "macwindow.on.rectangle",
            builtIn: true
        ) { context in
            let ext = WindowWorkspaceExtension(
                defaults: context.defaults,
                hotkeys: context.hotkeys,
                chronicleBus: context.chronicleBus,
                openSettings: context.openSettings
            )
            ext.start()
            return ActiveExtension(
                configuration: { AnyView(WindowWorkspaceSettingsView(ext: ext)) },
                makeMenu: { ext.rebuildMenu() },
                stop: { ext.stop() }
            )
        }
    }

    private let hotkeys: GlobalHotkeyCenter
    private weak var chronicleBus: ChronicleBus?

    init(
        defaults: UserDefaults = .standard,
        hotkeys: GlobalHotkeyCenter? = nil,
        chronicleBus: ChronicleBus? = nil,
        openSettings: @escaping () -> Void
    ) {
        self.settings = WindowWorkspaceSettings(defaults: defaults)
        self.hotkeys = hotkeys ?? GlobalHotkeyCenter.shared
        self.chronicleBus = chronicleBus
        self.axController = WindowAXController()
        self.switcher = WorkspaceSwitcherController(
            settings: settings,
            axController: axController,
            chronicleBus: chronicleBus
        )
        self.openSettingsAction = openSettings
        super.init()
        settings.onDidChange = { [weak self] in
            self?.registerAllHotkeys()
            self?.switcher.syncEventTapState()
        }
    }

    func start() {
        registerAllHotkeys()
        switcher.start()
    }

    func stop() {
        hotkeys.unregisterAll(owner: Self.id)
        switcher.stop()
    }

    func registerAllHotkeys() {
        hotkeys.unregisterAll(owner: Self.id)
        guard !Self.disableSystemHooksForTesting else { return }

        let tilingSpecs: [(id: String, label: String, action: WindowTileAction)] = [
            ("tile.leftCycle", "左半屏循环", .leftCycle),
            ("tile.rightCycle", "右半屏循环", .rightCycle),
            ("tile.maximize", "最大化", .maximize),
            ("tile.reasonableSize", "合理大小", .reasonableSize),
            ("tile.center", "居中", .center),
            ("tile.undo", "撤销布局", .undo),
            ("tile.nextDisplay", "移至下一屏", .nextDisplay),
            ("tile.previousDisplay", "移至上一屏", .previousDisplay),
        ]

        for entry in tilingSpecs {
            guard let spec = settings.hotkey(for: entry.action) else { continue }
            hotkeys.register(owner: Self.id, id: entry.id, label: entry.label, spec: spec) { [weak self] in
                guard let self else { return }
                self.axController.perform(entry.action)
                self.chronicleBus?.emit(ChronicleIncomingEvent(
                    domain: "attention",
                    kind: "window_tiling",
                    appBundle: "com.kojyufu.mokuku",
                    appName: "窗口与速切",
                    title: entry.label
                ))
            }
        }

        for slot in settings.appToggles {
            guard let spec = slot.hotkey else { continue }
            let bundleID = slot.bundleID
            let name = slot.displayName
            hotkeys.register(owner: Self.id, id: "toggle.\(slot.id.uuidString)", label: "切换 \(name)", spec: spec) { [weak self] in
                self?.axController.toggleApp(bundleID: bundleID, displayName: name)
            }
        }
    }

    func conflictDescription(for spec: HotkeySpec, excludingID: String) -> String? {
        if let local = settings.internalConflict(for: spec, excludingID: excludingID) {
            return local
        }
        return hotkeys.conflictDescription(for: spec, excludingOwner: Self.id, excludingID: excludingID)
    }

    func rebuildMenu() -> NSMenu {
        menu.removeAllItems()
        let openItem = menu.addItem(withTitle: "打开窗口与标签速切", action: #selector(openSwitcher), keyEquivalent: "")
        openItem.target = self
        menu.addItem(.separator())

        let centerItem = menu.addItem(withTitle: "居中当前窗口", action: #selector(centerCurrentWindow), keyEquivalent: "")
        centerItem.target = self

        let moveItem = menu.addItem(withTitle: "移至另一块屏幕", action: #selector(moveToNextDisplay), keyEquivalent: "")
        moveItem.target = self

        let undoItem = menu.addItem(withTitle: "撤销上次布局", action: #selector(undoLastLayout), keyEquivalent: "")
        undoItem.target = self

        menu.addItem(.separator())
        let settingsItem = menu.addItem(withTitle: "切窗不迷路设置…", action: #selector(openSettings), keyEquivalent: "")
        settingsItem.target = self
        return menu
    }

    @objc private func openSwitcher() {
        switcher.openInteractive()
    }

    @objc private func centerCurrentWindow() {
        axController.perform(.center)
    }

    @objc private func moveToNextDisplay() {
        axController.perform(.nextDisplay)
    }

    @objc private func undoLastLayout() {
        axController.perform(.undo)
    }

    @objc private func openSettings() {
        openSettingsAction()
    }
}

@objc(MokukuWindowWorkspacePluginModule)
@MainActor
final class WindowWorkspacePluginModule: MokukuPluginModule {
    override class var sortOrder: Int { 30 }
    override class func makeRegistration() -> ExtensionRegistration {
        WindowWorkspaceExtension.registration
    }
}
