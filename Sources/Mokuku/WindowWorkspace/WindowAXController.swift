import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import PostureCore

/// 动态解析 `_AXUIElementGetWindow`，安全获取 AX 窗口对应的 CGWindowID，无私有符号硬链接依赖。
private typealias AXGetWindowFunc = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

private let resolvedAXGetWindow: AXGetWindowFunc? = {
    guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow") else { return nil }
    return unsafeBitCast(sym, to: AXGetWindowFunc.self)
}()

func axWindowNumber(for element: AXUIElement) -> UInt32? {
    guard let fn = resolvedAXGetWindow else { return nil }
    var winID: CGWindowID = 0
    return fn(element, &winID) == .success && winID != 0 ? winID : nil
}

/// 窗口 AX 操作、高频 App 一键 Toggle 与跨屏几何枚举控制器。
@MainActor
final class WindowAXController {
    nonisolated static let axFocusQueue = DispatchQueue(label: "com.kojyufu.mokuku.window-focus", qos: .userInteractive)
    private nonisolated static let activationTokenLock = NSLock()
    private nonisolated(unsafe) static var _activationToken: UInt64 = 0
    private var undoHistory = WindowUndoHistory(maxDepth: 10)

    nonisolated static func bumpActivationToken() -> UInt64 {
        activationTokenLock.lock()
        defer { activationTokenLock.unlock() }
        _activationToken &+= 1
        return _activationToken
    }

    nonisolated static func isActivationTokenCurrent(_ token: UInt64) -> Bool {
        activationTokenLock.lock()
        defer { activationTokenLock.unlock() }
        return _activationToken == token
    }

    static var isAccessibilityTrusted: Bool {
        AXIsProcessTrusted()
    }

    static func requestAccessibilityPrompt() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    static func currentDisplays() -> [DisplayGeometry] {
        let screens = NSScreen.screens
        guard let primaryHeight = screens.first?.frame.height else { return [] }
        return screens.enumerated().map { index, screen in
            let idNum = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? UInt32(index)
            let frame = ScreenRect.appKitToAX(
                x: screen.frame.minX,
                y: screen.frame.minY,
                width: screen.frame.width,
                height: screen.frame.height,
                primaryHeight: primaryHeight
            )
            let visible = ScreenRect.appKitToAX(
                x: screen.visibleFrame.minX,
                y: screen.visibleFrame.minY,
                width: screen.visibleFrame.width,
                height: screen.visibleFrame.height,
                primaryHeight: primaryHeight
            )
            let name = shortDisplayName(screen)
            return DisplayGeometry(id: String(idNum), name: name, frame: frame, visibleFrame: visible)
        }
    }

    static func shortDisplayName(_ screen: NSScreen) -> String {
        let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
        if CGDisplayIsBuiltin(id) != 0 {
            return "内建屏"
        }
        let raw = screen.localizedName.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty { return "外接屏" }
        return raw.count > 12 ? String(raw.prefix(12)) : raw
    }

    // MARK: - 窗口缩放 / 跨屏 / 撤销

    func perform(_ action: WindowTileAction) {
        guard Self.isAccessibilityTrusted else {
            Self.requestAccessibilityPrompt()
            QuickToastHUDController.shared.show(text: "需要辅助功能权限以调节窗口", symbol: "hand.raised")
            return
        }
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return
        }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, 0.25)

        guard let window = focusedWindow(of: appElement) else {
            QuickToastHUDController.shared.show(text: "当前应用没有可调节的窗口", symbol: "macwindow")
            return
        }
        guard let currentFrame = axFrame(of: window) else {
            QuickToastHUDController.shared.show(text: "无法读取窗口尺寸", symbol: "exclamationmark.triangle")
            return
        }

        let displays = Self.currentDisplays()
        let windowKey = stableWindowKey(pid: app.processIdentifier, element: window, fallbackTitle: axTitle(of: window) ?? "")

        let targetFrame: ScreenRect
        let toastLabel: String

        if action == .undo {
            guard let previous = undoHistory.pop(windowKey: windowKey) else {
                QuickToastHUDController.shared.show(text: "没有可撤销的窗口布局", symbol: "arrow.uturn.backward")
                return
            }
            targetFrame = previous
            toastLabel = "已撤销布局"
        } else {
            guard let result = WindowTilingMath.targetFrame(for: action, current: currentFrame, displays: displays) else {
                if action == .nextDisplay || action == .previousDisplay {
                    QuickToastHUDController.shared.show(text: "仅检测到单块屏幕", symbol: "display")
                }
                return
            }
            undoHistory.record(windowKey: windowKey, frame: currentFrame)
            targetFrame = result.frame
            toastLabel = result.label
        }

        applyFrame(targetFrame, to: window, appElement: appElement)
        let targetScreen = screenForAXRect(targetFrame, displays: displays)
        let icon: String = {
            switch action {
            case .leftCycle: return "rectangle.lefthalf.filled"
            case .rightCycle: return "rectangle.righthalf.filled"
            case .maximize: return "arrow.up.left.and.arrow.down.right"
            case .reasonableSize: return "rectangle.center.inset.filled"
            case .center: return "align.horizontal.center"
            case .nextDisplay, .previousDisplay: return "display.2"
            case .undo: return "arrow.uturn.backward"
            }
        }()
        QuickToastHUDController.shared.show(text: toastLabel, symbol: icon, on: targetScreen)
    }

    static func activateApplicationReliably(bundleID: String) {
        let myPID = ProcessInfo.processInfo.processIdentifier
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first(where: { !$0.isTerminated && $0.processIdentifier != myPID }) else {
            return
        }
        activateApplicationReliably(app, targetWindow: nil)
    }

    @discardableResult
    static func activateBrowserWindowReliably(
        bundleID: String,
        preferredTitle: String,
        cachedElement: AXUIElement? = nil,
        existingToken: UInt64? = nil
    ) -> UInt64 {
        if let existingToken, !isActivationTokenCurrent(existingToken) {
            return existingToken
        }
        let token = existingToken ?? bumpActivationToken()
        let myPID = ProcessInfo.processInfo.processIdentifier
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first(where: { !$0.isTerminated && $0.processIdentifier != myPID }) else {
            return token
        }
        let pid = app.processIdentifier
        let needle = preferredTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        // 主线程先零 IPC 置前应用（< 0.5ms），跨进程 AX 查窗与置顶全部异步走 .userInteractive 队列
        activateAppKitOnly(app)
        if isAccessibilityTrusted {
            axFocusQueue.async {
                guard Self.isActivationTokenCurrent(token) else { return }
                let appEl = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(appEl, 0.20)
                let matchedWindow = Self.resolveBrowserWindow(
                    appEl: appEl,
                    preferredTitle: needle,
                    cachedElement: cachedElement
                )
                guard Self.isActivationTokenCurrent(token) else { return }
                Self.performAXRaise(appEl: appEl, targetWindow: matchedWindow)
            }
        }
        scheduleActivationConfirmation(app: app, pid: pid, token: token, resolveWindow: { appEl in
            Self.resolveBrowserWindow(appEl: appEl, preferredTitle: needle, cachedElement: cachedElement)
        })
        return token
    }

    static func activateApplicationReliably(_ app: NSRunningApplication, targetWindow: AXUIElement? = nil) {
        guard !app.isTerminated else { return }
        let token = bumpActivationToken()
        let pid = app.processIdentifier
        activateAppKitOnly(app)

        if isAccessibilityTrusted {
            axFocusQueue.async {
                guard Self.isActivationTokenCurrent(token) else { return }
                let appEl = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(appEl, 0.20)
                Self.performAXRaise(appEl: appEl, targetWindow: targetWindow)
            }
        }

        scheduleActivationConfirmation(app: app, pid: pid, token: token, resolveWindow: { _ in targetWindow })
    }

    private static func activateAppKitOnly(_ app: NSRunningApplication) {
        guard !app.isTerminated else { return }
        app.unhide()
        if NSApp.isActive {
            NSApp.yieldActivation(to: app)
        }
        _ = app.activate(options: [.activateIgnoringOtherApps])
    }

    private static func scheduleActivationConfirmation(
        app: NSRunningApplication,
        pid: pid_t,
        token: UInt64,
        resolveWindow: @escaping @Sendable (AXUIElement) -> AXUIElement?
    ) {
        // 35ms 后补发一次确认：解决多窗口应用（Chrome/VSCode/Finder）或后台 CGEventTap 触发时被旧窗盖住的问题
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.035) {
            guard Self.isActivationTokenCurrent(token), !app.isTerminated else { return }
            if !app.isActive {
                _ = app.activate(options: [.activateIgnoringOtherApps])
            }
            guard isAccessibilityTrusted else { return }
            axFocusQueue.async {
                guard Self.isActivationTokenCurrent(token) else { return }
                let appEl = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(appEl, 0.20)
                let win = resolveWindow(appEl)
                guard Self.isActivationTokenCurrent(token) else { return }
                Self.performAXRaise(appEl: appEl, targetWindow: win, unminimize: false)
            }
        }
        // 100ms 轻量兜底：仅当目标应用仍未成为前台时补发一次激活与置顶
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.100) {
            guard Self.isActivationTokenCurrent(token), !app.isTerminated, !app.isActive else { return }
            _ = app.activate(options: [.activateIgnoringOtherApps])
            guard isAccessibilityTrusted else { return }
            axFocusQueue.async {
                guard Self.isActivationTokenCurrent(token) else { return }
                let appEl = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(appEl, 0.20)
                let win = resolveWindow(appEl)
                guard Self.isActivationTokenCurrent(token) else { return }
                Self.performAXRaise(appEl: appEl, targetWindow: win, unminimize: false)
            }
        }
    }

    nonisolated private static func resolveBrowserWindow(
        appEl: AXUIElement,
        preferredTitle: String,
        cachedElement: AXUIElement?
    ) -> AXUIElement? {
        if let cachedElement {
            AXUIElementSetMessagingTimeout(cachedElement, 0.06)
            var ref: CFTypeRef?
            if AXUIElementCopyAttributeValue(cachedElement, kAXTitleAttribute as CFString, &ref) == .success {
                let cachedTitle = (ref as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if preferredTitle.isEmpty || cachedTitle == preferredTitle || cachedTitle.contains(preferredTitle) || preferredTitle.contains(cachedTitle) {
                    return cachedElement
                }
            }
        }
        var rawWindows: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &rawWindows) == .success,
              let windows = rawWindows as? [AXUIElement] else {
            return cachedElement
        }
        func windowTitle(_ el: AXUIElement) -> String {
            var ref: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, kAXTitleAttribute as CFString, &ref) == .success else { return "" }
            return (ref as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        func isStandard(_ el: AXUIElement) -> Bool {
            var ref: CFTypeRef?
            let sub = (AXUIElementCopyAttributeValue(el, kAXSubroleAttribute as CFString, &ref) == .success ? ref as? String : nil) ?? ""
            return sub.isEmpty || sub == (kAXStandardWindowSubrole as String)
        }
        if !preferredTitle.isEmpty {
            if let exact = windows.first(where: { windowTitle($0) == preferredTitle }) { return exact }
            if let partial = windows.first(where: {
                let t = windowTitle($0)
                return !t.isEmpty && (t.contains(preferredTitle) || preferredTitle.contains(t))
            }) {
                return partial
            }
        }
        return windows.first(where: isStandard) ?? cachedElement
    }

    nonisolated private static func performAXRaise(appEl: AXUIElement, targetWindow: AXUIElement?, unminimize: Bool = true) {
        if unminimize, let targetWindow {
            AXUIElementSetMessagingTimeout(targetWindow, 0.20)
            var minVal: CFTypeRef?
            if AXUIElementCopyAttributeValue(targetWindow, kAXMinimizedAttribute as CFString, &minVal) == .success,
               (minVal as? Bool) == true {
                AXUIElementSetAttributeValue(targetWindow, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            }
        }
        if let targetWindow {
            AXUIElementSetMessagingTimeout(targetWindow, 0.20)
            AXUIElementSetAttributeValue(targetWindow, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(targetWindow, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            AXUIElementPerformAction(targetWindow, kAXRaiseAction as CFString)
        }
        AXUIElementSetAttributeValue(appEl, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        if let targetWindow {
            AXUIElementPerformAction(targetWindow, kAXRaiseAction as CFString)
        }
    }

    // MARK: - 高频 App 一键 Toggle

    func toggleApp(bundleID: String, displayName: String) {
        let myPID = ProcessInfo.processInfo.processIdentifier
        let matching = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { !$0.isTerminated && $0.processIdentifier != myPID }

        if let running = matching.first {
            if running.isActive {
                running.hide()
                return
            }
            var targetWindow: AXUIElement?
            if Self.isAccessibilityTrusted {
                unminimizeFirstWindowIfNeeded(pid: running.processIdentifier)
                let appEl = AXUIElementCreateApplication(running.processIdentifier)
                AXUIElementSetMessagingTimeout(appEl, 0.15)
                targetWindow = focusedWindow(of: appEl)
            }
            Self.activateApplicationReliably(running, targetWindow: targetWindow)
            return
        }

        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            QuickToastHUDController.shared.show(text: "未找到应用：\(displayName)", symbol: "questionmark.app")
            return
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in }
    }

    // MARK: - 窗口枚举与聚焦

    nonisolated private static func windowItemID(pid: Int32, window: AXUIElement, appName: String) -> String {
        if let wid = axWindowNumber(for: window) {
            return "win:\(pid):\(wid)"
        }
        var rawRef: CFTypeRef?
        let rawTitle = (AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &rawRef) == .success ? rawRef as? String : nil)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = rawTitle.isEmpty ? appName : rawTitle
        return "win:\(pid):\(title)"
    }

    nonisolated static func currentFocusedWindowKey(pid: pid_t, appName: String) -> String? {
        if AXIsProcessTrusted() {
            let appElement = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appElement, 0.08)
            for attr in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
                var value: CFTypeRef?
                if AXUIElementCopyAttributeValue(appElement, attr as CFString, &value) == .success,
                   let value, CFGetTypeID(value) == AXUIElementGetTypeID() {
                    let win = value as! AXUIElement
                    AXUIElementSetMessagingTimeout(win, 0.08)
                    return Self.windowItemID(pid: pid, window: win, appName: appName)
                }
            }
            var rawWindows: CFTypeRef?
            if AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &rawWindows) == .success,
               let windows = rawWindows as? [AXUIElement] {
                if let standard = windows.first(where: { win in
                    var subRef: CFTypeRef?
                    let subrole = (AXUIElementCopyAttributeValue(win, kAXSubroleAttribute as CFString, &subRef) == .success ? subRef as? String : nil) ?? ""
                    return subrole.isEmpty || subrole == (kAXStandardWindowSubrole as String)
                }) {
                    return Self.windowItemID(pid: pid, window: standard, appName: appName)
                }
            }
        }

        // 兜底：从当前屏幕可见 Z-order 窗口列表中取前台应用最顶层窗口
        let onScreen = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for info in onScreen {
            guard (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  ownerPID == pid,
                  let wid = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let dict = info[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: dict as CFDictionary),
                  rect.width >= 60, rect.height >= 40 else { continue }
            return "win:\(pid):\(wid)"
        }
        return nil
    }

    func currentFocusedWindowKey() -> String? {
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return nil
        }
        return Self.currentFocusedWindowKey(pid: front.processIdentifier, appName: front.localizedName ?? "应用")
    }

    func enumerateWindows() -> [SwitcherItem] {
        Self.scanWindowsSnapshot(
            displays: Self.currentDisplays(),
            myPID: ProcessInfo.processInfo.processIdentifier
        ).items
    }

    nonisolated static func scanWindowsSnapshot(
        displays: [DisplayGeometry],
        myPID: pid_t
    ) -> (items: [SwitcherItem], axByID: [String: AXUIElement]) {
        // 优先用 .optionOnScreenOnly 为当前屏幕可见窗口赋予真实 Z-order（0 ..< N）
        let onScreenList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var zOrderByWindowID: [UInt32: Int] = [:]
        var boundsByWindowID: [UInt32: ScreenRect] = [:]
        var nextOnScreenOrder = 0
        for info in onScreenList {
            guard (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let wid = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let dict = info[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: dict as CFDictionary),
                  rect.width >= 60, rect.height >= 40 else { continue }
            if zOrderByWindowID[wid] == nil {
                zOrderByWindowID[wid] = nextOnScreenOrder
                nextOnScreenOrder += 1
            }
            boundsByWindowID[wid] = ScreenRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height)
        }

        // 再用 .optionAll 补充最小化 / 其它 Space 窗口的 bounds 与排后 Z-order（10_000 起）
        let cgList = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for (idx, info) in cgList.enumerated() {
            guard (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let wid = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let dict = info[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: dict as CFDictionary),
                  rect.width >= 60, rect.height >= 40 else { continue }
            if zOrderByWindowID[wid] == nil {
                zOrderByWindowID[wid] = 10_000 + idx
            }
            if boundsByWindowID[wid] == nil {
                boundsByWindowID[wid] = ScreenRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height)
            }
        }

        // 无辅助功能权限时降级为 CGWindowList 可见窗口。
        guard AXIsProcessTrusted() else {
            var fallback: [(item: SwitcherItem, order: Int)] = []
            for (idx, info) in cgList.enumerated() {
                guard (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                      let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                      pid != myPID,
                      let wid = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                      let app = NSRunningApplication(processIdentifier: pid),
                      app.activationPolicy == .regular,
                      let rect = boundsByWindowID[wid] else { continue }
                let appName = app.localizedName ?? "应用"
                let bundleID = app.bundleIdentifier ?? ""
                let rawTitle = (info[kCGWindowName as String] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let title = rawTitle.isEmpty ? appName : rawTitle
                let displayName = WindowTilingMath.displayContaining(rect, in: displays)?.name ?? ""
                let item = SwitcherItem(
                    id: "win:\(pid):\(wid)",
                    title: title,
                    subtitle: appName,
                    appName: appName,
                    bundleID: bundleID,
                    displayName: displayName,
                    kind: .window(
                        pid: pid,
                        windowNumber: wid,
                        bundleID: bundleID,
                        appName: appName,
                        title: title,
                        displayName: displayName,
                        isMinimized: false
                    )
                )
                fallback.append((item, zOrderByWindowID[wid] ?? (10_000 + idx)))
            }
            return (fallback.sorted { $0.order < $1.order }.map(\.item), [:])
        }

        let appTargets: [(pid: pid_t, appName: String, bundleID: String)] = NSWorkspace.shared.runningApplications
            .filter { !$0.isTerminated && $0.activationPolicy == .regular && $0.processIdentifier != myPID }
            .map { ($0.processIdentifier, $0.localizedName ?? "应用", $0.bundleIdentifier ?? "") }

        let lock = NSLock()
        var collected: [(item: SwitcherItem, element: AXUIElement, order: Int)] = []
        let zOrders = zOrderByWindowID
        let boundsMap = boundsByWindowID

        func copyString(_ attr: String, on el: AXUIElement) -> String? {
            var v: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return nil }
            return v as? String
        }
        func copyBool(_ attr: String, on el: AXUIElement) -> Bool? {
            var v: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return nil }
            return v as? Bool
        }
        func copyFrame(on el: AXUIElement) -> ScreenRect? {
            var posRef: CFTypeRef?
            var sizeRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
                  AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
                  let posRef, let sizeRef,
                  CFGetTypeID(posRef) == AXValueGetTypeID(),
                  CFGetTypeID(sizeRef) == AXValueGetTypeID() else { return nil }
            var point = CGPoint.zero
            var size = CGSize.zero
            guard AXValueGetValue(posRef as! AXValue, .cgPoint, &point),
                  AXValueGetValue(sizeRef as! AXValue, .cgSize, &size) else { return nil }
            return ScreenRect(x: point.x, y: point.y, width: size.width, height: size.height)
        }

        // 并发跨进程扫描各应用窗口，避免单个慢应用串行拖慢整个快照
        DispatchQueue.concurrentPerform(iterations: appTargets.count) { appIdx in
            let target = appTargets[appIdx]
            let appEl = AXUIElementCreateApplication(target.pid)
            AXUIElementSetMessagingTimeout(appEl, 0.06)

            var rawWindows: CFTypeRef?
            guard AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &rawWindows) == .success,
                  let windows = rawWindows as? [AXUIElement] else { return }

            var localEntries: [(item: SwitcherItem, element: AXUIElement, order: Int)] = []
            for (winIdx, win) in windows.enumerated() {
                AXUIElementSetMessagingTimeout(win, 0.05)
                let subrole = copyString(kAXSubroleAttribute, on: win) ?? ""
                if !subrole.isEmpty && subrole != (kAXStandardWindowSubrole as String) && subrole != (kAXDialogSubrole as String) {
                    continue
                }
                let frame = copyFrame(on: win)
                let isMinimized = copyBool(kAXMinimizedAttribute, on: win) ?? false
                if !isMinimized, let frame, (frame.width < 60 || frame.height < 40) {
                    continue
                }
                let rawTitle = (copyString(kAXTitleAttribute, on: win) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let title = rawTitle.isEmpty ? target.appName : rawTitle
                let wid = axWindowNumber(for: win) ?? 0
                let itemID = wid != 0 ? "win:\(target.pid):\(wid)" : "win:\(target.pid):\(title)"
                let rect = (wid != 0 ? boundsMap[wid] : nil) ?? frame
                let displayName = rect.flatMap { WindowTilingMath.displayContaining($0, in: displays)?.name } ?? ""
                let order = wid != 0 ? (zOrders[wid] ?? (20_000 + appIdx * 100 + winIdx)) : (20_000 + appIdx * 100 + winIdx)

                let subtitle = isMinimized ? "\(target.appName) · 已最小化" : target.appName
                let item = SwitcherItem(
                    id: itemID,
                    title: title,
                    subtitle: subtitle,
                    appName: target.appName,
                    bundleID: target.bundleID,
                    displayName: displayName,
                    kind: .window(
                        pid: target.pid,
                        windowNumber: wid,
                        bundleID: target.bundleID,
                        appName: target.appName,
                        title: title,
                        displayName: displayName,
                        isMinimized: isMinimized
                    )
                )
                localEntries.append((item, win, order))
            }

            if !localEntries.isEmpty {
                lock.lock()
                collected.append(contentsOf: localEntries)
                lock.unlock()
            }
        }

        // 去重（防止极少数应用 AX 返回重复引用）
        var seen = Set<String>()
        var items: [SwitcherItem] = []
        var axByID: [String: AXUIElement] = [:]
        for entry in collected.sorted(by: { $0.order < $1.order }) {
            guard seen.insert(entry.item.id).inserted else { continue }
            items.append(entry.item)
            axByID[entry.item.id] = entry.element
        }
        return (items, axByID)
    }

    static func isStandardMokukuWindow(_ window: NSWindow) -> Bool {
        !(window is NSPanel)
            && window.styleMask.contains(.titled)
            && window.level == .normal
            && (window.isVisible || window.isMiniaturized)
            && window.windowNumber > 0
            && window.frame.width >= 200
            && window.frame.height >= 160
    }

    static func mokukuStandardWindows(displays: [DisplayGeometry]) -> [SwitcherItem] {
        guard let app = NSApp else { return [] }
        let myPID = ProcessInfo.processInfo.processIdentifier
        let bundleID = Bundle.main.bundleIdentifier ?? "com.kojyufu.mokuku"
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        var items: [SwitcherItem] = []
        for window in app.windows where isStandardMokukuWindow(window) {
            let wid = UInt32(window.windowNumber)
            let rawTitle = window.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = rawTitle.isEmpty ? "Mokuku" : rawTitle
            let rect = primaryHeight > 0
                ? ScreenRect.appKitToAX(
                    x: window.frame.minX,
                    y: window.frame.minY,
                    width: window.frame.width,
                    height: window.frame.height,
                    primaryHeight: primaryHeight
                )
                : ScreenRect(x: window.frame.minX, y: window.frame.minY, width: window.frame.width, height: window.frame.height)
            let displayName = WindowTilingMath.displayContaining(rect, in: displays)?.name ?? ""
            let subtitle = window.isMiniaturized ? "Mokuku · 已最小化" : "Mokuku"
            items.append(SwitcherItem(
                id: "win:\(myPID):\(wid)",
                title: title,
                subtitle: subtitle,
                appName: "Mokuku",
                bundleID: bundleID,
                displayName: displayName,
                kind: .window(
                    pid: myPID,
                    windowNumber: wid,
                    bundleID: bundleID,
                    appName: "Mokuku",
                    title: title,
                    displayName: displayName,
                    isMinimized: window.isMiniaturized
                )
            ))
        }
        return items
    }

    static func currentMokukuFocusedWindowKey() -> String? {
        guard let app = NSApp, let window = app.keyWindow ?? app.mainWindow,
              isStandardMokukuWindow(window) else {
            return nil
        }
        return "win:\(ProcessInfo.processInfo.processIdentifier):\(UInt32(window.windowNumber))"
    }

    func focusWindow(pid: Int32, windowNumber: UInt32, title: String, cachedElement: AXUIElement? = nil) {
        let token = Self.bumpActivationToken()
        let myPID = ProcessInfo.processInfo.processIdentifier
        if pid == myPID {
            guard let app = NSApp else { return }
            let target = app.windows.first { win in
                Self.isStandardMokukuWindow(win) && windowNumber != 0 && UInt32(win.windowNumber) == windowNumber
            } ?? app.windows.first { win in
                let t = win.title.trimmingCharacters(in: .whitespacesAndNewlines)
                return Self.isStandardMokukuWindow(win) && !title.isEmpty && t == title
            }
            if let target {
                if target.isMiniaturized { target.deminiaturize(nil) }
                app.activate(ignoringOtherApps: true)
                target.makeKeyAndOrderFront(nil)
            }
            return
        }
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return }
        Self.activateAppKitOnly(app)

        if Self.isAccessibilityTrusted {
            Self.axFocusQueue.async {
                guard Self.isActivationTokenCurrent(token) else { return }
                let appEl = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(appEl, 0.20)
                let resolved = Self.resolveTargetWindow(
                    appEl: appEl,
                    windowNumber: windowNumber,
                    title: title,
                    cachedElement: cachedElement
                )
                guard Self.isActivationTokenCurrent(token) else { return }
                Self.performAXRaise(appEl: appEl, targetWindow: resolved)
            }
        }

        Self.scheduleActivationConfirmation(app: app, pid: pid, token: token) { appEl in
            Self.resolveTargetWindow(appEl: appEl, windowNumber: windowNumber, title: title, cachedElement: cachedElement)
        }
    }

    nonisolated private static func resolveTargetWindow(
        appEl: AXUIElement,
        windowNumber: UInt32,
        title: String,
        cachedElement: AXUIElement?
    ) -> AXUIElement? {
        if let cachedElement {
            AXUIElementSetMessagingTimeout(cachedElement, 0.08)
            if windowNumber == 0 || axWindowNumber(for: cachedElement) == windowNumber {
                return cachedElement
            }
        }
        var rawWindows: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &rawWindows) == .success,
              let windows = rawWindows as? [AXUIElement] else {
            return cachedElement
        }
        if windowNumber != 0, let matched = windows.first(where: { axWindowNumber(for: $0) == windowNumber }) {
            return matched
        }
        if !title.isEmpty, let matched = windows.first(where: { win in
            var ref: CFTypeRef?
            let t = (AXUIElementCopyAttributeValue(win, kAXTitleAttribute as CFString, &ref) == .success ? ref as? String : nil)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return t == title
        }) {
            return matched
        }
        let standard = windows.first(where: { win in
            var ref: CFTypeRef?
            let sub = (AXUIElementCopyAttributeValue(win, kAXSubroleAttribute as CFString, &ref) == .success ? ref as? String : nil) ?? ""
            return sub.isEmpty || sub == (kAXStandardWindowSubrole as String)
        })
        return standard ?? cachedElement
    }

    // MARK: - 私有 AX 辅助

    private func focusedWindow(of appElement: AXUIElement) -> AXUIElement? {
        for attr in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            var value: CFTypeRef?
            if AXUIElementCopyAttributeValue(appElement, attr as CFString, &value) == .success,
               let value, CFGetTypeID(value) == AXUIElementGetTypeID() {
                let win = value as! AXUIElement
                AXUIElementSetMessagingTimeout(win, 0.25)
                return win
            }
        }
        return nil
    }

    private func axFrame(of window: AXUIElement) -> ScreenRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef,
              CFGetTypeID(posRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posRef as! AXValue, .cgPoint, &point),
              AXValueGetValue(sizeRef as! AXValue, .cgSize, &size) else { return nil }
        return ScreenRect(x: point.x, y: point.y, width: size.width, height: size.height)
    }

    private func applyFrame(_ rect: ScreenRect, to window: AXUIElement, appElement: AXUIElement) {
        // 某些 Electron/浏览器应用开启 AXEnhancedUserInterface 后会拒绝/动画拖慢 resize，临时关闭后恢复。
        let enhancedAttr = "AXEnhancedUserInterface" as CFString
        var oldEnhanced: CFTypeRef?
        let hadEnhanced = AXUIElementCopyAttributeValue(appElement, enhancedAttr, &oldEnhanced) == .success
            && (oldEnhanced as? Bool) == true
        if hadEnhanced {
            AXUIElementSetAttributeValue(appElement, enhancedAttr, kCFBooleanFalse)
        }
        defer {
            if hadEnhanced {
                AXUIElementSetAttributeValue(appElement, enhancedAttr, kCFBooleanTrue)
            }
        }

        // size → position → size：避免跨不同分辨率显示器时被旧屏边界裁切。
        setSize(CGSize(width: rect.width, height: rect.height), on: window)
        setPosition(CGPoint(x: rect.x, y: rect.y), on: window)
        setSize(CGSize(width: rect.width, height: rect.height), on: window)
    }

    private func setPosition(_ point: CGPoint, on window: AXUIElement) {
        var mutable = point
        if let val = AXValueCreate(.cgPoint, &mutable) {
            AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, val)
        }
    }

    private func setSize(_ size: CGSize, on window: AXUIElement) {
        var mutable = size
        if let val = AXValueCreate(.cgSize, &mutable) {
            AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, val)
        }
    }

    private func axTitle(of element: AXUIElement) -> String? {
        axStringAttribute(kAXTitleAttribute, on: element)
    }

    private func axStringAttribute(_ attr: String, on element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private func axBoolAttribute(_ attr: String, on element: AXUIElement) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &value) == .success else { return nil }
        return value as? Bool
    }

    private func stableWindowKey(pid: pid_t, element: AXUIElement, fallbackTitle: String) -> String {
        if let wid = axWindowNumber(for: element) {
            return "win:\(pid):\(wid)"
        }
        return "win:\(pid):\(fallbackTitle)"
    }

    private func unminimizeFirstWindowIfNeeded(pid: pid_t) {
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.15)
        var rawWindows: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &rawWindows) == .success,
              let windows = rawWindows as? [AXUIElement], !windows.isEmpty else { return }
        let anyVisible = windows.contains { axBoolAttribute(kAXMinimizedAttribute, on: $0) != true }
        if !anyVisible, let first = windows.first {
            AXUIElementSetAttributeValue(first, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
    }

    private func screenForAXRect(_ rect: ScreenRect, displays: [DisplayGeometry]) -> NSScreen? {
        guard let matched = WindowTilingMath.displayContaining(rect, in: displays) else { return nil }
        let screens = NSScreen.screens
        return screens.first { screen in
            let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
            return id.map(String.init) == matched.id
        }
    }
}
