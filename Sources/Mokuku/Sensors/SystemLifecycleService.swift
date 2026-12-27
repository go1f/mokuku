import AppKit
import CoreGraphics
import Foundation

/// 宿主统一系统生命周期事件：消除多插件各自监听休眠/锁屏/空闲导致的时序冲突。
enum SystemLifecycleEvent: Equatable, Sendable {
    case systemWillSleep
    case systemDidWake
    case displayDidSleep
    case displayDidWake
    case sessionDidResignActive
    case sessionDidBecomeActive
    case screenLocked
    case screenUnlocked
}

@MainActor
final class SystemLifecycleService: ObservableObject {
    @Published private(set) var isScreenLocked: Bool = false
    @Published private(set) var isSleeping: Bool = false
    @Published private(set) var isDisplayAsleep: Bool = false
    @Published private(set) var isSessionInactive: Bool = false

    private var observers: [String: @MainActor (SystemLifecycleEvent) -> Void] = [:]
    private var workspaceObservers: [NSObjectProtocol] = []
    private var lockObserver: NSObjectProtocol?
    private var unlockObserver: NSObjectProtocol?
    private var installed = false

    init(observeSystem: Bool = true) {
        if observeSystem {
            installSystemObservers()
        }
    }

    func setObserver(id: String, handler: (@MainActor (SystemLifecycleEvent) -> Void)?) {
        if let handler {
            observers[id] = handler
        } else {
            observers.removeValue(forKey: id)
        }
    }

    func currentIdleSeconds() -> Double {
        let events: [CGEventType] = [
            .mouseMoved, .keyDown, .scrollWheel,
            .leftMouseDown, .leftMouseDragged, .rightMouseDown
        ]
        return events.map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min() ?? 0
    }

    func simulate(_ event: SystemLifecycleEvent) {
        dispatch(event)
    }

    private func installSystemObservers() {
        guard !installed else { return }
        installed = true
        let ws = NSWorkspace.shared.notificationCenter
        let pairs: [(Notification.Name, SystemLifecycleEvent)] = [
            (NSWorkspace.willSleepNotification, .systemWillSleep),
            (NSWorkspace.didWakeNotification, .systemDidWake),
            (NSWorkspace.screensDidSleepNotification, .displayDidSleep),
            (NSWorkspace.screensDidWakeNotification, .displayDidWake),
            (NSWorkspace.sessionDidResignActiveNotification, .sessionDidResignActive),
            (NSWorkspace.sessionDidBecomeActiveNotification, .sessionDidBecomeActive)
        ]
        for (name, event) in pairs {
            workspaceObservers.append(ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.dispatch(event)
                }
            })
        }
        lockObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.dispatch(.screenLocked)
            }
        }
        unlockObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.dispatch(.screenUnlocked)
            }
        }
    }

    private func dispatch(_ event: SystemLifecycleEvent) {
        switch event {
        case .systemWillSleep: isSleeping = true
        case .systemDidWake: isSleeping = false
        case .displayDidSleep: isDisplayAsleep = true
        case .displayDidWake: isDisplayAsleep = false
        case .sessionDidResignActive: isSessionInactive = true
        case .sessionDidBecomeActive: isSessionInactive = false
        case .screenLocked: isScreenLocked = true
        case .screenUnlocked: isScreenLocked = false
        }
        let keys = observers.keys.sorted()
        for key in keys {
            observers[key]?(event)
        }
    }

    func shutdown() {
        observers.removeAll()
        let ws = NSWorkspace.shared.notificationCenter
        workspaceObservers.forEach { ws.removeObserver($0) }
        workspaceObservers.removeAll()
        if let lockObserver {
            DistributedNotificationCenter.default().removeObserver(lockObserver)
            self.lockObserver = nil
        }
        if let unlockObserver {
            DistributedNotificationCenter.default().removeObserver(unlockObserver)
            self.unlockObserver = nil
        }
        installed = false
    }

    static func check() -> Bool {
        let service = SystemLifecycleService(observeSystem: false)
        var seen: [SystemLifecycleEvent] = []
        service.setObserver(id: "a") { seen.append($0) }
        service.simulate(.screenLocked)
        guard service.isScreenLocked else { return false }
        service.simulate(.systemWillSleep)
        guard service.isSleeping else { return false }
        service.simulate(.systemDidWake)
        guard !service.isSleeping, service.isScreenLocked else { return false }
        service.simulate(.screenUnlocked)
        guard !service.isScreenLocked, seen == [.screenLocked, .systemWillSleep, .systemDidWake, .screenUnlocked] else {
            return false
        }
        service.setObserver(id: "a", handler: nil)
        service.simulate(.displayDidSleep)
        guard seen.count == 4, service.isDisplayAsleep else { return false }
        service.shutdown()
        return true
    }
}
