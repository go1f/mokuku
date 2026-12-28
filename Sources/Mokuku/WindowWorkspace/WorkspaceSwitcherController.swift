import AppKit
import CoreGraphics
import Foundation
import PostureCore

enum SwitcherModifier: Sendable {
    case command
    case option

    var cgFlag: CGEventFlags {
        switch self {
        case .command: return .maskCommand
        case .option: return .maskAlternate
        }
    }
}

/// 拦截 `⌘+Tab` / `⌥+Tab` 的底层 CGEventTap：
/// - 同步追踪每次按键代次（`generation`）的修饰键松开状态，确保「无脑轻按一次」在主线程切窗时零延迟、零面板闪烁秒切；
/// - 仅在开启速切器且已授辅助功能权限时启用。
final class OptionTabEventTap: @unchecked Sendable {
    var onTriggerTab: ((Bool, UInt64, SwitcherModifier) -> Void)?
    var onModifierReleased: ((UInt64) -> Void)?
    var onNavigationKey: ((UInt16, Bool) -> Bool)? // (keyCode, isShift) -> 是否消费
    var onTypeToSearch: ((String) -> Void)?

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private let stateLock = NSLock()
    private var _isSuspended = false
    private var _isPanelOpen = false
    private var _isHoldMode = false
    private var _triggerMode: SwitcherTriggerMode = .commandTab
    private var _holdSessionActive = false
    private var _activeModifier: SwitcherModifier = .command
    private var _generation: UInt64 = 0
    private var _releasedGenerations: Set<UInt64> = []

    func setSuspended(_ suspended: Bool) {
        stateLock.lock()
        _isSuspended = suspended
        stateLock.unlock()
    }

    func setTriggerMode(_ mode: SwitcherTriggerMode) {
        stateLock.lock()
        _triggerMode = mode
        stateLock.unlock()
    }

    func setPanelState(open: Bool, holdMode: Bool) {
        stateLock.lock()
        _isPanelOpen = open
        _isHoldMode = holdMode
        if !open {
            _holdSessionActive = false
        }
        stateLock.unlock()
    }

    func isGenerationReleased(_ generation: UInt64, modifier: SwitcherModifier) -> Bool {
        stateLock.lock()
        let recorded = _releasedGenerations.contains(generation)
        stateLock.unlock()
        if recorded { return true }
        let liveFlags = CGEventSource.flagsState(.hidSystemState)
        return !liveFlags.contains(modifier.cgFlag)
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
        stateLock.lock()
        _holdSessionActive = false
        stateLock.unlock()
    }

    private func matchedModifier(for flags: CGEventFlags, mode: SwitcherTriggerMode) -> SwitcherModifier? {
        let hasCmd = flags.contains(.maskCommand)
        let hasOpt = flags.contains(.maskAlternate)
        let hasCtrl = flags.contains(.maskControl)
        guard !hasCtrl else { return nil }
        switch mode {
        case .commandTab:
            return (hasCmd && !hasOpt) ? .command : nil
        case .optionTab:
            return (hasOpt && !hasCmd) ? .option : nil
        case .both:
            if hasCmd && !hasOpt { return .command }
            if hasOpt && !hasCmd { return .option }
            return nil
        }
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
        let mode = _triggerMode
        let sessionActive = _holdSessionActive
        let activeMod = _activeModifier
        let currentGen = _generation
        stateLock.unlock()

        if suspended { return Unmanaged.passUnretained(event) }

        if type == .flagsChanged {
            if sessionActive && !event.flags.contains(activeMod.cgFlag) {
                stateLock.lock()
                _holdSessionActive = false
                _releasedGenerations.insert(currentGen)
                if _releasedGenerations.count > 64 {
                    _releasedGenerations.removeAll(keepingCapacity: true)
                    _releasedGenerations.insert(currentGen)
                }
                stateLock.unlock()
                DispatchQueue.main.async { [weak self] in
                    self?.onModifierReleased?(currentGen)
                }
            }
            return Unmanaged.passUnretained(event)
        }

        guard type == .keyDown else { return Unmanaged.passUnretained(event) }

        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags
        let hasShift = flags.contains(.maskShift)
        let hasCommandOrControl = flags.contains(.maskCommand) || flags.contains(.maskControl)

        if keyCode == 48, let mod = matchedModifier(for: flags, mode: mode) {
            stateLock.lock()
            let gen: UInt64
            if _holdSessionActive && _activeModifier == mod {
                gen = _generation
            } else {
                _generation &+= 1
                gen = _generation
                _holdSessionActive = true
                _activeModifier = mod
                _releasedGenerations.remove(gen)
            }
            stateLock.unlock()
            DispatchQueue.main.async { [weak self] in
                self?.onTriggerTab?(hasShift, gen, mod)
            }
            return nil
        }

        // 仅在「按住修饰键」未进入搜索输入框时拦截方向键、Esc、Return 及首字符切搜索态。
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

/// 窗口级 MRU 速切器主控（融合 Chrome / Edge / Safari 最近访问标签页，支持 `⌘Tab` / `⌥Tab` 轻按秒切与长按选窗）。
@MainActor
final class WorkspaceSwitcherController: ObservableObject {
    @Published private(set) var allItems: [SwitcherItem] = []
    @Published private(set) var filteredItems: [SwitcherItem] = []
    @Published var selectedIndex: Int = 0
    @Published var hoveredIndex: Int? = nil
    @Published private(set) var keyboardScrollToken: Int = 0
    @Published var query: String = "" {
        didSet {
            if oldValue != query { applyFilter(resetSelection: true) }
        }
    }
    @Published var isSearchActive: Bool = false
    @Published private(set) var browserStatuses: [SupportedBrowser: BrowserAutomationStatus] = [:]

    var chromeStatus: BrowserAutomationStatus {
        browserStatuses[.chrome] ?? browserBridge.status(for: .chrome)
    }

    var triggerBadge: String {
        settings.triggerMode.badge
    }

    private let settings: WindowWorkspaceSettings
    private let axController: WindowAXController
    private weak var chronicleBus: ChronicleBus?
    private weak var workspaceService: WorkspaceSensorService?
    private weak var usageTracker: UsageTracker?
    let browserBridge = BrowserTabBridge()
    var chromeBridge: BrowserTabBridge { browserBridge }
    private let eventTap = OptionTabEventTap()
    private var mruTracker = SwitcherMRUTracker(maxEntries: 300)
    private var gesture = SwitcherGestureMachine(panelDelaySeconds: 0.12)
    private var panelController: WorkspaceSwitcherPanelController?
    private var panelRevealWorkItem: DispatchWorkItem?
    private var workspaceObserver: NSObjectProtocol?
    private var pollTimer: Timer?
    private var suspensionToken: UUID?
    private var activeGeneration: UInt64 = 0
    private var activeModifier: SwitcherModifier = .command
    private var isOpen = false
    private var isPanelShown = false
    private var isHoldMode = false
    private var openPointerLocation: CGPoint = .zero
    private var pointerMovedSinceOpen = false
    private var lastTrackedWindowKey: String?
    private var lastTrackedBrowserTabKeys: [SupportedBrowser: String] = [:]
    private var lastCommitAt: TimeInterval = 0
    private var lastCommittedKey: String?
    private var lastBrowserRefreshAt: [SupportedBrowser: TimeInterval] = [:]
    private var isStarted = false

    init(
        settings: WindowWorkspaceSettings,
        axController: WindowAXController,
        workspace: WorkspaceSensorService? = nil,
        chronicleBus: ChronicleBus? = nil,
        usage: UsageTracker? = nil
    ) {
        self.settings = settings
        self.axController = axController
        self.workspaceService = workspace
        self.chronicleBus = chronicleBus
        self.usageTracker = usage
        self.panelController = WorkspaceSwitcherPanelController(controller: self)
        self.browserStatuses = browserBridge.allStatuses()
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

        workspaceService?.setObserver(id: "window-workspace") { [weak self] obs in
            self?.handleWorkspaceObservation(obs)
        }

        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.sampleCurrentFocus()
            }
        }

        syncEventTapState()
        sampleCurrentFocus()
        refreshEnabledBrowsers()
    }

    func syncEventTapState() {
        eventTap.setTriggerMode(settings.triggerMode)
        guard !WindowWorkspaceExtension.disableSystemHooksForTesting else {
            eventTap.stop()
            workspaceService?.release(consumerID: "window-workspace")
            return
        }
        if settings.switcherEnabled {
            if !eventTap.isRunning {
                eventTap.start()
            }
            workspaceService?.acquire(consumerID: "window-workspace", titlesEnabled: AXIsProcessTrusted())
        } else {
            eventTap.stop()
            workspaceService?.release(consumerID: "window-workspace")
            close()
        }
        for browser in SupportedBrowser.allCases where !settings.isBrowserEnabled(browser) {
            browserBridge.clearCache(for: browser)
        }
        browserStatuses = browserBridge.allStatuses()
    }

    func stop() {
        isStarted = false
        panelRevealWorkItem?.cancel()
        panelRevealWorkItem = nil
        eventTap.stop()
        workspaceService?.setObserver(id: "window-workspace", handler: nil)
        workspaceService?.release(consumerID: "window-workspace")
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

    func authorizeBrowser(_ browser: SupportedBrowser) {
        usageTracker?.track("switcher.browser_authorize", surface: "settings", detail: browser.rawValue)
        browserBridge.requestAuthorizationAndRefresh(for: browser) { [weak self] _, activeKey, status in
            Task { @MainActor in
                guard let self else { return }
                self.browserStatuses[browser] = status
                if let activeKey, activeKey != self.lastTrackedBrowserTabKeys[browser] {
                    self.lastTrackedBrowserTabKeys[browser] = activeKey
                    self.mruTracker.recordChromeTabFocus(key: activeKey, at: Date().timeIntervalSinceReferenceDate)
                }
                if self.isPanelShown {
                    self.rebuildList(preserveSelection: true)
                }
            }
        }
    }

    func probeChromeAutomation() {
        authorizeBrowser(.chrome)
    }

    func refreshEnabledBrowsers() {
        let enabled = settings.enabledBrowsers
        guard !enabled.isEmpty else { return }
        browserBridge.refreshAll(enabledBrowsers: enabled) { [weak self] _, activeKeys, statuses in
            Task { @MainActor in
                guard let self else { return }
                self.browserStatuses = statuses
                let now = Date().timeIntervalSinceReferenceDate
                for (browser, key) in activeKeys where key != self.lastTrackedBrowserTabKeys[browser] {
                    self.lastTrackedBrowserTabKeys[browser] = key
                    self.mruTracker.recordChromeTabFocus(key: key, at: now)
                }
                if self.isPanelShown {
                    self.rebuildList(preserveSelection: true)
                }
            }
        }
    }

    /// 菜单或手动触发打开（直接进入搜索模式）。
    func openInteractive() {
        panelRevealWorkItem?.cancel()
        panelRevealWorkItem = nil
        sampleCurrentFocus()
        isOpen = true
        isPanelShown = true
        isHoldMode = false
        isSearchActive = true
        hoveredIndex = nil
        openPointerLocation = NSEvent.mouseLocation
        pointerMovedSinceOpen = false
        gesture.enterStickySearchDirectly()
        query = ""
        rebuildList(preserveSelection: false)
        keyboardScrollToken &+= 1
        eventTap.setPanelState(open: true, holdMode: false)
        panelController?.show(activateForTyping: true)
        refreshEnabledBrowsers()
    }

    func handleTriggerTab(reverse: Bool, generation: UInt64, modifier: SwitcherModifier) {
        let now = ProcessInfo.processInfo.systemUptime
        let isNewSession = (generation != activeGeneration) || (!isOpen && gesture.state == .idle)
        if isNewSession {
            activeGeneration = generation
            activeModifier = modifier
            sampleCurrentFocus()
            isSearchActive = false
            hoveredIndex = nil
            openPointerLocation = NSEvent.mouseLocation
            pointerMovedSinceOpen = false
            query = ""
            rebuildList(preserveSelection: false)
            if reverse && filteredItems.count > 1 {
                selectedIndex = filteredItems.count - 1
            }
        }

        let alreadyReleased = eventTap.isGenerationReleased(generation, modifier: modifier)
        let action = gesture.onTriggerTab(
            reverse: reverse,
            modifierAlreadyReleased: alreadyReleased,
            at: now
        )

        switch action {
        case .commitImmediate:
            panelRevealWorkItem?.cancel()
            panelRevealWorkItem = nil
            commitSelection(at: selectedIndex)

        case .prepareAndArmPanel:
            isOpen = true
            isPanelShown = false
            isHoldMode = true
            eventTap.setPanelState(open: true, holdMode: true)
            refreshEnabledBrowsers()
            schedulePanelReveal(for: generation, modifier: modifier)

        case .step(let delta):
            panelRevealWorkItem?.cancel()
            panelRevealWorkItem = nil
            if !isPanelShown {
                revealPanelNow()
            }
            stepSelection(delta: delta)

        case .showPanelNow:
            revealPanelNow()

        case .commitSelected:
            commitSelection()

        case .enterSearch(let initialText):
            enterSearchMode(initialText: initialText)

        case .none:
            break
        }
    }

    private func schedulePanelReveal(for generation: UInt64, modifier: SwitcherModifier) {
        panelRevealWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.activeGeneration == generation, self.isOpen, self.isHoldMode else { return }
                if self.eventTap.isGenerationReleased(generation, modifier: modifier) {
                    self.gesture.reset()
                    self.commitSelection(at: self.selectedIndex)
                    return
                }
                let action = self.gesture.onPanelGraceElapsed(at: ProcessInfo.processInfo.systemUptime)
                if action == .showPanelNow {
                    self.revealPanelNow()
                }
            }
        }
        panelRevealWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + gesture.panelDelaySeconds, execute: work)
    }

    private func revealPanelNow() {
        isPanelShown = true
        openPointerLocation = NSEvent.mouseLocation
        pointerMovedSinceOpen = false
        keyboardScrollToken &+= 1
        panelController?.show(activateForTyping: false)
    }

    func handleModifierReleased(generation: UInt64) {
        guard generation == activeGeneration else { return }
        panelRevealWorkItem?.cancel()
        panelRevealWorkItem = nil
        let action = gesture.onModifierReleased(at: ProcessInfo.processInfo.systemUptime)
        if action == .commitSelected {
            commitSelection()
        }
    }

    /// 键盘导航步进：仅此方法递增 `keyboardScrollToken`，保证鼠标滑过绝不触发 runaway scroll！
    func stepSelection(delta: Int) {
        guard !filteredItems.isEmpty else { return }
        let count = filteredItems.count
        selectedIndex = (selectedIndex + delta + count) % count
        hoveredIndex = nil
        keyboardScrollToken &+= 1
    }

    /// 鼠标悬停处理：只有指针真实位移 ≥ 6pt 后才高亮跟随，且绝不触碰 `keyboardScrollToken`！
    func handleRowHover(index: Int, hovering: Bool) {
        guard isPanelShown, hovering, index >= 0, index < filteredItems.count else {
            if !hovering && hoveredIndex == index {
                hoveredIndex = nil
            }
            return
        }
        let loc = NSEvent.mouseLocation
        if !pointerMovedSinceOpen {
            let moved = hypot(loc.x - openPointerLocation.x, loc.y - openPointerLocation.y)
            guard moved >= 6 else { return }
            pointerMovedSinceOpen = true
        }
        hoveredIndex = index
        if selectedIndex != index {
            selectedIndex = index
        }
    }

    func enterSearchMode(initialText: String = "") {
        guard isOpen else { return }
        panelRevealWorkItem?.cancel()
        panelRevealWorkItem = nil
        _ = gesture.onTypeToSearch(initialText)
        isHoldMode = false
        isSearchActive = true
        isPanelShown = true
        if !initialText.isEmpty {
            query += initialText
        }
        eventTap.setPanelState(open: true, holdMode: false)
        panelController?.focusSearchField()
    }

    func commitSelection(at index: Int? = nil) {
        panelRevealWorkItem?.cancel()
        panelRevealWorkItem = nil
        let targetIndex = index ?? selectedIndex
        guard targetIndex >= 0, targetIndex < filteredItems.count else {
            close()
            return
        }
        let item = filteredItems[targetIndex]
        let wasPanelShown = isPanelShown
        let wasSearchActive = isSearchActive
        let leavingItem = filteredItems.first
        close()

        let trackAction: String
        if wasSearchActive {
            trackAction = "switcher.search_commit"
        } else if wasPanelShown {
            trackAction = "switcher.panel_commit"
        } else {
            trackAction = "switcher.quick_tap"
        }
        usageTracker?.track(trackAction, surface: "switcher")

        let now = Date().timeIntervalSinceReferenceDate
        if let leaving = leavingItem, leaving.id != item.id {
            switch leaving.kind {
            case .window:
                if mruTracker.scoreForWindow(key: leaving.id) <= 0 {
                    mruTracker.recordWindowFocus(key: leaving.id, at: now - 0.001)
                }
            case let .chromeTab(windowID, _, _, url, _, _, browser):
                let leavingKey = "\(browser.rawValue):\(windowID):\(url)"
                if mruTracker.scoreForChromeTab(key: leavingKey) <= 0 {
                    mruTracker.recordChromeTabFocus(key: leavingKey, at: now - 0.001)
                }
            }
        }
        lastCommitAt = now
        switch item.kind {
        case let .window(pid, windowNumber, _, _, title, _, _):
            mruTracker.recordWindowFocus(key: item.id, at: now)
            lastTrackedWindowKey = item.id
            lastCommittedKey = item.id
            axController.focusWindow(pid: pid, windowNumber: windowNumber, title: title)
            chronicleBus?.emit(ChronicleIncomingEvent(
                domain: "attention",
                kind: "switcher_jump",
                appBundle: "com.kojyufu.mokuku",
                appName: "切窗不迷路！",
                title: title
            ))
        case let .chromeTab(windowID, tabIndex, title, url, _, _, browser):
            let key = "\(browser.rawValue):\(windowID):\(url)"
            mruTracker.recordChromeTabFocus(key: key, at: now)
            lastTrackedBrowserTabKeys[browser] = key
            lastCommittedKey = key
            browserBridge.activateTab(
                browser: browser,
                windowID: windowID,
                tabIndex: tabIndex,
                tabURL: url,
                tabTitle: title
            ) { [weak self] _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    Task { @MainActor in
                        guard let self, self.settings.isBrowserEnabled(browser) else { return }
                        self.browserBridge.refresh(for: browser) { [weak self] _, activeKey, status in
                            Task { @MainActor in
                                guard let self else { return }
                                self.browserStatuses[browser] = status
                                if let activeKey {
                                    self.lastTrackedBrowserTabKeys[browser] = activeKey
                                }
                            }
                        }
                    }
                }
            }
            chronicleBus?.emit(ChronicleIncomingEvent(
                domain: "attention",
                kind: "switcher_jump",
                appBundle: browser.bundleID,
                appName: "\(browser.displayName) Tab",
                title: item.title
            ))
        }
    }

    func close() {
        panelRevealWorkItem?.cancel()
        panelRevealWorkItem = nil
        isOpen = false
        isPanelShown = false
        isHoldMode = false
        isSearchActive = false
        hoveredIndex = nil
        pointerMovedSinceOpen = false
        query = ""
        gesture.reset()
        eventTap.setPanelState(open: false, holdMode: false)
        panelController?.hide()
    }

    private func bindEventTap() {
        eventTap.onTriggerTab = { [weak self] reverse, generation, modifier in
            self?.handleTriggerTab(reverse: reverse, generation: generation, modifier: modifier)
        }
        eventTap.onModifierReleased = { [weak self] generation in
            self?.handleModifierReleased(generation: generation)
        }
        eventTap.onNavigationKey = { [weak self] keyCode, _ in
            guard let self, self.isOpen else { return false }
            switch keyCode {
            case 53: self.close(); return true
            case 36: self.commitSelection(); return true
            case 125:
                if !self.isPanelShown { self.revealPanelNow() }
                self.stepSelection(delta: 1)
                return true
            case 126:
                if !self.isPanelShown { self.revealPanelNow() }
                self.stepSelection(delta: -1)
                return true
            default: return false
            }
        }
        eventTap.onTypeToSearch = { [weak self] chars in
            self?.enterSearchMode(initialText: chars)
        }
    }

    private func handleWorkspaceObservation(_ obs: WorkspaceObservation) {
        guard !WindowWorkspaceExtension.disableSystemHooksForTesting, settings.switcherEnabled else { return }
        sampleCurrentFocus()
        if let bundleID = obs.signal.bundleID,
           let browser = SupportedBrowser.allCases.first(where: { $0.bundleID == bundleID }),
           settings.isBrowserEnabled(browser) {
            let now = Date().timeIntervalSinceReferenceDate
            if now - (lastBrowserRefreshAt[browser] ?? 0) >= 0.3 {
                lastBrowserRefreshAt[browser] = now
                browserBridge.refresh(for: browser) { [weak self] _, activeKey, status in
                    Task { @MainActor in
                        guard let self else { return }
                        self.browserStatuses[browser] = status
                        if let activeKey, activeKey != self.lastTrackedBrowserTabKeys[browser] {
                            self.lastTrackedBrowserTabKeys[browser] = activeKey
                            self.mruTracker.recordChromeTabFocus(key: activeKey, at: Date().timeIntervalSinceReferenceDate)
                        }
                    }
                }
            }
        }
    }

    private func handleAppActivated(_ notification: Notification) {
        sampleCurrentFocus()
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let bundleID = app.bundleIdentifier,
              let browser = SupportedBrowser.allCases.first(where: { $0.bundleID == bundleID }),
              settings.isBrowserEnabled(browser) else {
            return
        }
        let now = Date().timeIntervalSinceReferenceDate
        lastBrowserRefreshAt[browser] = now
        browserBridge.refresh(for: browser) { [weak self] _, activeKey, status in
            Task { @MainActor in
                guard let self else { return }
                self.browserStatuses[browser] = status
                if let activeKey, activeKey != self.lastTrackedBrowserTabKeys[browser] {
                    self.lastTrackedBrowserTabKeys[browser] = activeKey
                    self.mruTracker.recordChromeTabFocus(key: activeKey, at: Date().timeIntervalSinceReferenceDate)
                }
            }
        }
    }

    private func sampleCurrentFocus() {
        guard !WindowWorkspaceExtension.disableSystemHooksForTesting else { return }
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return
        }
        let now = Date().timeIntervalSinceReferenceDate
        // 避免刚提交切窗的 150ms 过渡期内，尚未退出的旧前窗把 MRU 分数反向写回更高值
        let withinCommitGrace = (now - lastCommitAt) < 0.15
        if let winKey = axController.currentFocusedWindowKey(), winKey != lastTrackedWindowKey {
            if !withinCommitGrace || winKey == lastCommittedKey {
                lastTrackedWindowKey = winKey
                mruTracker.recordWindowFocus(key: winKey, at: now)
            }
        }
        if let bundleID = front.bundleIdentifier,
           let browser = SupportedBrowser.allCases.first(where: { $0.bundleID == bundleID }),
           settings.isBrowserEnabled(browser),
           !withinCommitGrace {
            if now - (lastBrowserRefreshAt[browser] ?? 0) >= 0.3 {
                lastBrowserRefreshAt[browser] = now
                browserBridge.refresh(for: browser) { [weak self] _, activeKey, status in
                    Task { @MainActor in
                        guard let self else { return }
                        self.browserStatuses[browser] = status
                        if let activeKey, activeKey != self.lastTrackedBrowserTabKeys[browser] {
                            self.lastTrackedBrowserTabKeys[browser] = activeKey
                            self.mruTracker.recordChromeTabFocus(key: activeKey, at: Date().timeIntervalSinceReferenceDate)
                        }
                    }
                }
            }
        }
    }

    private func rebuildList(preserveSelection: Bool) {
        let windows = axController.enumerateWindows()
        let enabled = settings.enabledBrowsers
        let tabs = enabled.isEmpty ? [] : browserBridge.cachedTabs
        var activeTabs: [SupportedBrowser: String] = [:]
        for browser in enabled {
            if let key = browserBridge.activeTabKey(for: browser) ?? lastTrackedBrowserTabKeys[browser] {
                activeTabs[browser] = key
            }
        }
        let activeWindowKey = axController.currentFocusedWindowKey() ?? lastTrackedWindowKey
        let frontBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier

        allItems = mruTracker.buildOrderedItems(
            windows: windows,
            browserTabs: tabs,
            enabledBrowsers: enabled,
            activeWindowKey: activeWindowKey,
            activeBrowserTabKeys: activeTabs,
            activeAppBundleID: frontBundleID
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
            keyboardScrollToken &+= 1
        } else {
            selectedIndex = min(selectedIndex, filteredItems.count - 1)
        }
    }
}
