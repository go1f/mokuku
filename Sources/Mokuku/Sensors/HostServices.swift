import AppKit
import Foundation

/// 宿主统一服务容器：集中管理所有跨插件共享的传感、热键、共鸣与记忆总线，
/// 新插件只需通过 `ExtensionContext.services` 按需取用，不再耦合宿主实现细节。
@MainActor
final class HostServices {
    let presence: CompanionPresenceHub
    let lifecycle: SystemLifecycleService
    let vision: VisionSensorService
    let workspace: WorkspaceSensorService
    let clipboard: ClipboardSensorService
    let input: InputSensorService
    let hotkeys: GlobalHotkeyCenter
    let chronicleBus: ChronicleBus
    let usage: UsageTracker
    private var registry: [ObjectIdentifier: AnyObject] = [:]

    init(
        defaults: UserDefaults = .standard,
        observeSystem: Bool = true,
        presence: CompanionPresenceHub? = nil,
        lifecycle: SystemLifecycleService? = nil,
        vision: VisionSensorService? = nil,
        workspace: WorkspaceSensorService? = nil,
        clipboard: ClipboardSensorService? = nil,
        input: InputSensorService? = nil,
        hotkeys: GlobalHotkeyCenter? = nil,
        chronicleBus: ChronicleBus? = nil,
        usage: UsageTracker? = nil
    ) {
        self.presence = presence ?? CompanionPresenceHub(defaults: defaults)
        self.lifecycle = lifecycle ?? SystemLifecycleService(observeSystem: observeSystem)
        self.vision = vision ?? VisionSensorService()
        let workspaceService = workspace ?? WorkspaceSensorService()
        self.workspace = workspaceService
        self.clipboard = clipboard ?? ClipboardSensorService()
        self.input = input ?? InputSensorService(frontAppContextProvider: { [weak workspaceService] in
            guard let front = NSWorkspace.shared.frontmostApplication else { return nil }
            let bundle = front.bundleIdentifier ?? ""
            let name = front.localizedName ?? ""
            let obs = workspaceService?.lastObservation
            let title = (obs?.signal.pid == front.processIdentifier) ? (obs?.signal.windowTitle ?? "") : ""
            return (bundle, name, title)
        })
        self.hotkeys = hotkeys ?? GlobalHotkeyCenter.shared
        let bus = chronicleBus ?? ChronicleBus()
        self.chronicleBus = bus
        self.usage = usage ?? UsageTracker(chronicleBus: bus)
    }

    func registerService<T: AnyObject>(_ service: T) {
        registry[ObjectIdentifier(T.self)] = service
    }

    func resolveService<T: AnyObject>(_ type: T.Type) -> T? {
        registry[ObjectIdentifier(T.self)] as? T
    }

    func shutdown() {
        usage.shutdown()
        input.shutdown()
        clipboard.shutdown()
        workspace.shutdown()
        vision.shutdown()
        lifecycle.shutdown()
        chronicleBus.shutdown()
        registry.removeAll()
    }
}
