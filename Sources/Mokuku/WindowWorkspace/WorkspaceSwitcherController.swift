import AppKit
import CoreGraphics
import Foundation
import PostureCore

/// 拦截 `⌥ + Tab` 的底层 CGEventTap，仅在开启速切器且已授辅助功能权限时启用。
final class OptionTabEventTap: @unchecked Sendable {
    var onOptionTab: ((Bool) -> Void)?
    var onOptionReleased: (() -> Void)?
    var onNavigationKey: ((UInt16, Bool) -> Bool)? // (keyCode, isShift) -> 是否消费
    var onTypeToSearch: ((String) -> Void)?

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private let stateLock = NSLock()
    private var _isSuspended = false
    private var _isPanelOpen = false
    private var _isHoldMode = false

    func setSuspended(_ suspended: Bool) {
        stateLock.lock()
        _isSuspended = suspended
        stateLock.unlock()
    }

    func setPanelState(open: Bool, holdMode: Bool) {
        stateLock.lock()
        _isPanelOpen = open
        _isHoldMode = holdMode
        stateLock.unlock()
    }

    var isRunning: Bool {
        eventTap != nil
    }

    @discardableResult
    func start() -> Bool {
        stop()
        guard !WindowWorkspaceExtension.disableSystemHooksForTesting, AXIsProcessTrusted() else {
            return false
        }
        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.flagsChanged.rawValue)
        let refcon = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, cgEvent, refcon in
                guard let refcon else { return Unmanaged.passUnretained(cgEvent) }
                let mgr = Unmanaged<OptionTabEventTap>.fromOpaque(refcon).takeUnretainedValue()
                return mgr.handle(type: type, event: cgEvent)
            },
            userInfo: refcon
        ) else {
            return false
        }
        eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    func stop() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let src = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
        }
        eventTap = nil
        runLoopSource = nil
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        stateLock.lock()
        let suspended = _isSuspended
        let panelOpen = _isPanelOpen
        let holdMode = _isHoldMode
        stateLock.unlock()

        if suspended { return Unmanaged.passUnretained(event) }

        if type == .flagsChanged {
            let flags = event.flags
            if panelOpen && holdMode && !flags.contains(.maskAlternate) {
                DispatchQueue.main.async { [weak self] in
                    self?.onOptionReleased?()
                }
            }
            return Unmanaged.passUnretained(event)
        }

        guard type == .keyDown else { return Unmanaged.passUnretained(event) }

        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags
        let hasOption = flags.contains(.maskAlternate)
        let hasShift = flags.contains(.maskShift)
        let hasCommandOrControl = flags.contains(.maskCommand) || flags.contains(.maskControl)

        // 呼出或步进：`⌥ + Tab` / `⌥ + ⇧ + Tab`
        if keyCode == 48 && hasOption && !hasCommandOrControl {
            DispatchQueue.main.async { [weak self] in
                self?.onOptionTab?(hasShift)
            }
            return nil
        }

        // 仅在「按住 ⌥」未进入搜索输入框时拦截方向键、Esc、Return 及首字符切搜索态。
        if panelOpen && holdMode {
            if keyCode == 53 || keyCode == 36 || keyCode == 125 || keyCode == 126 {
                DispatchQueue.main.async { [weak self] in
                    _ = self?.onNavigationKey?(keyCode, hasShift)
                }
                return nil
            }
            if !hasCommandOrControl, let ns = NSEvent(cgEvent: event),
               let chars = ns.charactersIgnoringModifiers, !chars.isEmpty,
               chars.rangeOfCharacter(from: .alphanumerics) != nil {
                DispatchQueue.main.async { [weak self] in
                    self?.onTypeToSearch?(chars)
                }
                return nil
            }
        }

        return Unmanaged.passUnretained(event)
    }
}

/// 窗口级 MRU 速切器主控（融合 Chrome 最近访问标签页，支持按住 ⌥ 连按 Tab 或直接打字粘性搜索）。
@MainActor
final class WorkspaceSwitcherController: ObservableObject {
    @Published private(set) var allItems: [SwitcherItem] = []
    @Published private(set) var filteredItems: [SwitcherItem] = []
    @Published var selectedIndex: Int = 0
    @Published var query: String = "" {
        didSet {
            if oldValue != query { applyFilter(resetSelection: true) }
        }
    }
    @Published var isSearchActive: Bool = false
    @Published private(set) var chromeStatus: ChromeAutomationStatus = .idle

    private let settings: WindowWorkspaceSettings
    private let axController: WindowAXController
    private weak var chronicleBus: ChronicleBus?
    let chromeBridge = ChromeTabBridge()
    private let eventTap = OptionTabEventTap()
    private var mruTracker = SwitcherMRUTracker(maxEntries: 300)
    private var panelController: WorkspaceSwitcherPanelController?
    private var workspaceObserver: NSObjectProtocol?
    private var pollTimer: Timer?
    private var suspensionToken: UUID?
    private var isOpen = false
    private var isHoldMode = false
    private var lastTrackedWindowKey: String?
    private var lastTrackedChromeTabKey: String?
    private var isStarted = false

    init(settings: WindowWorkspaceSettings, axController: WindowAXController, chronicleBus: ChronicleBus? = nil) {
        self.settings = settings
        self.axController = axController
        self.chronicleBus = chronicleBus
        self.panelController = WorkspaceSwitcherPanelController(controller: self)
        bindEventTap()
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true

        suspensionToken = GlobalHotkeyCenter.shared.observeSuspension { [weak self] suspended in
            self?.eventTap.setSuspended(suspended)
        }

        guard !WindowWorkspaceExtension.disableSystemHooksForTesting else { return }

        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                self?.handleAppActivated(notification)
            }
        }

        // 低频轮询前台窗口标题/窗口变更与 Chrome 活动标签，保持 MRU 精确新鲜。
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.sampleCurrentFocus()
            }
        }

        syncEventTapState()
        sampleCurrentFocus()
    }

    func syncEventTapState() {
        guard !WindowWorkspaceExtension.disableSystemHooksForTesting else {
            eventTap.stop()
            return
        }
        if settings.switcherEnabled {
            if !eventTap.isRunning {
                eventTap.start()
            }
        } else {
            eventTap.stop()
            close()
        }
        if !settings.includeChromeTabs {
            chromeBridge.clearCache()
            chromeStatus = .idle
        }
    }

    func stop() {
        isStarted = false
        eventTap.stop()
        pollTimer?.invalidate()
        pollTimer = nil
        if let workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
            self.workspaceObserver = nil
        }
        if let suspensionToken {
            GlobalHotkeyCenter.shared.removeSuspensionObserver(suspensionToken)
            self.suspensionToken = nil
        }
        close()
    }

    func probeChromeAutomation() {
        chromeBridge.refresh { [weak self] tabs, activeKey, status in
            Task { @MainActor in
                guard let self else { return }
                self.chromeStatus = status
                if let activeKey, activeKey != self.lastTrackedChromeTabKey {
                    self.lastTrackedChromeTabKey = activeKey
                    self.mruTracker.recordChromeTabFocus(key: activeKey, at: Date().timeIntervalSinceReferenceDate)
                }
                if self.isOpen {
                    self.rebuildList(preserveSelection: true, overrideTabs: tabs, overrideActiveTabKey: activeKey)
                }
            }
        }
    }

    /// 菜单或手动触发打开（直接进入搜索模式）。
    func openInteractive() {
        sampleCurrentFocus()
        isOpen = true
        isHoldMode = false
        isSearchActive = true
        query = ""
        rebuildList(preserveSelection: false, overrideTabs: nil, overrideActiveTabKey: nil)
        eventTap.setPanelState(open: true, holdMode: false)
        panelController?.show(activateForTyping: true)
        if settings.includeChromeTabs {
            probeChromeAutomation()
        }
    }

    func handleOptionTab(reverse: Bool) {
        if !isOpen {
            sampleCurrentFocus()
            isOpen = true
            isHoldMode = true
            isSearchActive = false
            query = ""
            rebuildList(preserveSelection: false, overrideTabs: nil, overrideActiveTabKey: nil)
            if reverse && filteredItems.count > 1 {
                selectedIndex = filteredItems.count - 1
            }
            eventTap.setPanelState(open: true, holdMode: true)
            panelController?.show(activateForTyping: false)
            if settings.includeChromeTabs {
                probeChromeAutomation()
            }
        } else {
            stepSelection(delta: reverse ? -1 : 1)
        }
    }

    func stepSelection(delta: Int) {
        guard !filteredItems.isEmpty else { return }
        let count = filteredItems.count
        selectedIndex = (selectedIndex + delta + count) % count
    }

    func enterSearchMode(initialText: String = "") {
        guard isOpen else { return }
        isHoldMode = false
        isSearchActive = true
        if !initialText.isEmpty {
            query += initialText
        }
        eventTap.setPanelState(open: true, holdMode: false)
        panelController?.focusSearchField()
    }

    func commitSelection(at index: Int? = nil) {
        let targetIndex = index ?? selectedIndex
        guard targetIndex >= 0, targetIndex < filteredItems.count else {
            close()
            return
        }
        let item = filteredItems[targetIndex]
        close()

        let now = Date().timeIntervalSinceReferenceDate
        switch item.kind {
        case let .window(pid, windowNumber, _, _, title, _, _):
            mruTracker.recordWindowFocus(key: item.id, at: now)
            lastTrackedWindowKey = item.id
            axController.focusWindow(pid: pid, windowNumber: windowNumber, title: title)
            chronicleBus?.emit(ChronicleIncomingEvent(
                domain: "attention",
                kind: "switcher_jump",
                appBundle: "com.kojyufu.mokuku",
                appName: "窗口与速切",
                title: title
            ))
        case let .chromeTab(windowID, tabIndex, _, url, _, _):
            let key = "chrome:\(windowID):\(url)"
            mruTracker.recordChromeTabFocus(key: key, at: now)
            lastTrackedChromeTabKey = key
            chromeBridge.activateTab(windowID: windowID, tabIndex: tabIndex)
            chronicleBus?.emit(ChronicleIncomingEvent(
                domain: "attention",
                kind: "switcher_jump",
                appBundle: SwitcherMRUTracker.chromeBundleID,
                appName: "Chrome Tab",
                title: item.title
            ))
        }
    }

    func close() {
        isOpen = false
        isHoldMode = false
        isSearchActive = false
        query = ""
        eventTap.setPanelState(open: false, holdMode: false)
        panelController?.hide()
    }

    private func bindEventTap() {
        eventTap.onOptionTab = { [weak self] reverse in
            self?.handleOptionTab(reverse: reverse)
        }
        eventTap.onOptionReleased = { [weak self] in
            guard let self, self.isOpen, self.isHoldMode else { return }
            self.commitSelection()
        }
        eventTap.onNavigationKey = { [weak self] keyCode, _ in
            guard let self, self.isOpen else { return false }
            switch keyCode {
            case 53: self.close(); return true
            case 36: self.commitSelection(); return true
            case 125: self.stepSelection(delta: 1); return true
            case 126: self.stepSelection(delta: -1); return true
            default: return false
            }
        }
        eventTap.onTypeToSearch = { [weak self] chars in
            self?.enterSearchMode(initialText: chars)
        }
    }

    private func handleAppActivated(_ notification: Notification) {
        sampleCurrentFocus()
        guard settings.includeChromeTabs,
              let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.bundleIdentifier == SwitcherMRUTracker.chromeBundleID else {
            return
        }
        probeChromeAutomation()
    }

    private func sampleCurrentFocus() {
        guard !WindowWorkspaceExtension.disableSystemHooksForTesting else { return }
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return
        }
        let now = Date().timeIntervalSinceReferenceDate
        if let winKey = axController.currentFocusedWindowKey(), winKey != lastTrackedWindowKey {
            lastTrackedWindowKey = winKey
            mruTracker.recordWindowFocus(key: winKey, at: now)
        }
        if settings.includeChromeTabs && front.bundleIdentifier == SwitcherMRUTracker.chromeBundleID {
            chromeBridge.refresh { [weak self] _, activeKey, status in
                Task { @MainActor in
                    guard let self else { return }
                    self.chromeStatus = status
                    if let activeKey, activeKey != self.lastTrackedChromeTabKey {
                        self.lastTrackedChromeTabKey = activeKey
                        self.mruTracker.recordChromeTabFocus(key: activeKey, at: Date().timeIntervalSinceReferenceDate)
                    }
                }
            }
        }
    }

    private func rebuildList(preserveSelection: Bool, overrideTabs: [ChromeTabRecord]?, overrideActiveTabKey: String?) {
        let windows = axController.enumerateWindows()
        let tabs = settings.includeChromeTabs ? (overrideTabs ?? chromeBridge.cachedTabs) : []
        let activeTabKey = settings.includeChromeTabs ? (overrideActiveTabKey ?? chromeBridge.activeTabKey ?? lastTrackedChromeTabKey) : nil
        let activeWindowKey = axController.currentFocusedWindowKey() ?? lastTrackedWindowKey

        allItems = mruTracker.buildOrderedItems(
            windows: windows,
            chromeTabs: tabs,
            includeChromeTabs: settings.includeChromeTabs,
            activeWindowKey: activeWindowKey,
            activeChromeTabKey: activeTabKey
        )
        applyFilter(resetSelection: !preserveSelection)
    }

    private func applyFilter(resetSelection: Bool) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        filteredItems = SwitcherMRUTracker.filter(items: allItems, query: trimmed)
        if filteredItems.isEmpty {
            selectedIndex = 0
        } else if resetSelection {
            selectedIndex = trimmed.isEmpty
                ? SwitcherMRUTracker.initialSelectionIndex(itemCount: filteredItems.count)
                : 0
        } else {
            selectedIndex = min(selectedIndex, filteredItems.count - 1)
        }
    }
}
