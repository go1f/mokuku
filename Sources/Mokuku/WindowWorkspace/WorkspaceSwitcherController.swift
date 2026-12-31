import AppKit
import CoreGraphics
import Foundation
import PostureCore

typealias SwitcherModifier = SwitcherModifierKind

extension SwitcherModifierKind {
    var cgFlag: CGEventFlags {
        switch self {
        case .command: return .maskCommand
        case .option: return .maskAlternate
        }
    }
}

/// 拦截 `⌘+Tab` / `⌥+Tab` 的底层 CGEventTap：
/// - 运行在独立 `.userInteractive` 后台 `Thread` + `CFRunLoop` 中，彻底与主线程解耦，绝不拖慢全系统键盘与输入法；
/// - 回调内纯 CoreGraphics + 锁操作（< 0.05ms），不碰 AppKit；
/// - 同步追踪每次按键代次（`generation`）的修饰键松开状态，确保「无脑轻按一次」在主线程切窗时零延迟、零面板闪烁秒切；
/// - 仅在开启速切器且已授辅助功能权限时启用。
final class OptionTabEventTap: @unchecked Sendable {
    var onTriggerTab: ((Bool, UInt64, SwitcherModifier) -> Void)?
    var onModifierReleased: ((UInt64) -> Void)?
    var onNavigationKey: ((UInt16, Bool) -> Bool)? // (keyCode, isShift) -> 是否消费
    var onTypeToSearch: ((String) -> Void)?

    private let tapLifecycleLock = NSLock()
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var tapRunLoop: CFRunLoop?
    private var tapThread: Thread?
    private let stateLock = NSLock()
    private var _isSuspended = false
    private var _triggerMode: SwitcherTriggerMode = .commandTab
    private var _sessionState = SwitcherTapSessionState()

    deinit {
        stop()
    }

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

    func setPanelState(open: Bool, holdMode: Bool, forGeneration: UInt64? = nil) {
        stateLock.lock()
        _sessionState.setPanelState(open: open, holdMode: holdMode, forGeneration: forGeneration)
        stateLock.unlock()
    }

    func isGenerationReleased(_ generation: UInt64, modifier: SwitcherModifier) -> Bool {
        stateLock.lock()
        let recorded = _sessionState.isGenerationRecordedReleased(generation)
        stateLock.unlock()
        if recorded { return true }
        let liveFlags = CGEventSource.flagsState(.hidSystemState)
        return !liveFlags.contains(modifier.cgFlag)
    }

    func ensureActive() {
        guard !WindowWorkspaceExtension.disableSystemHooksForTesting, AXIsProcessTrusted() else { return }
        tapLifecycleLock.lock()
        let tap = eventTap
        tapLifecycleLock.unlock()
        guard let tap else {
            _ = start()
            return
        }
        if !CFMachPortIsValid(tap) {
            _ = start()
            return
        }
        if !CGEvent.tapIsEnabled(tap: tap) {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
    }

    var isRunning: Bool {
        tapLifecycleLock.lock()
        defer { tapLifecycleLock.unlock() }
        return eventTap != nil
    }

    @discardableResult
    func start() -> Bool {
        stop()
        guard !WindowWorkspaceExtension.disableSystemHooksForTesting, AXIsProcessTrusted() else {
            return false
        }
        final class StartBox: @unchecked Sendable { var started = false }
        let box = StartBox()
        let semaphore = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            guard let self else {
                semaphore.signal()
                return
            }
            let mask: CGEventMask =
                (1 << CGEventType.keyDown.rawValue) |
                (1 << CGEventType.keyUp.rawValue) |
                (1 << CGEventType.flagsChanged.rawValue)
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
                semaphore.signal()
                return
            }
            let rl = CFRunLoopGetCurrent()
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            self.tapLifecycleLock.lock()
            self.eventTap = tap
            self.runLoopSource = source
            self.tapRunLoop = rl
            self.tapLifecycleLock.unlock()

            CFRunLoopAddSource(rl, source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            box.started = true
            semaphore.signal()

            CFRunLoopRun()

            self.tapLifecycleLock.lock()
            let matchesCurrent = (self.eventTap === tap)
            if matchesCurrent {
                self.eventTap = nil
                self.runLoopSource = nil
                self.tapRunLoop = nil
                self.tapThread = nil
            }
            self.tapLifecycleLock.unlock()
            if let source, let rl {
                CFRunLoopRemoveSource(rl, source, .commonModes)
            }
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        thread.name = "com.kojyufu.mokuku.switcher-tap"
        thread.qualityOfService = .userInteractive
        tapLifecycleLock.lock()
        tapThread = thread
        tapLifecycleLock.unlock()
        thread.start()
        _ = semaphore.wait(timeout: .now() + 1.0)
        if !box.started {
            tapLifecycleLock.lock()
            if tapThread === thread { tapThread = nil }
            tapLifecycleLock.unlock()
        }
        return box.started
    }

    func stop() {
        tapLifecycleLock.lock()
        let tap = eventTap
        let src = runLoopSource
        let rl = tapRunLoop
        eventTap = nil
        runLoopSource = nil
        tapRunLoop = nil
        tapThread = nil
        tapLifecycleLock.unlock()

        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let src, let rl {
            CFRunLoopRemoveSource(rl, src, .commonModes)
        }
        if let tap {
            CFMachPortInvalidate(tap)
        }
        if let rl {
            CFRunLoopStop(rl)
        }
        stateLock.lock()
        _sessionState.resetAll()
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
            tapLifecycleLock.lock()
            let tap = eventTap
            tapLifecycleLock.unlock()
            if let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            let liveFlags = CGEventSource.flagsState(.hidSystemState)
            stateLock.lock()
            let activeStillHeld = liveFlags.contains(_sessionState.activeModifier.cgFlag)
            let releasedGen = _sessionState.onTapDisabled(activeModifierStillHeld: activeStillHeld)
            stateLock.unlock()
            if let releasedGen {
                DispatchQueue.main.async { [weak self] in
                    self?.onModifierReleased?(releasedGen)
                }
            }
            return Unmanaged.passUnretained(event)
        }

        if type == .keyUp {
            let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            guard keyCode == 48 else { return Unmanaged.passUnretained(event) }
            stateLock.lock()
            let shouldSwallow = _sessionState.consumeSwallowedTabKeyUp()
            stateLock.unlock()
            return shouldSwallow ? nil : Unmanaged.passUnretained(event)
        }

        stateLock.lock()
        let suspended = _isSuspended
        let panelOpen = _sessionState.isPanelOpen
        let holdMode = _sessionState.isHoldMode
        let mode = _triggerMode
        let sessionActive = _sessionState.holdSessionActive
        let activeMod = _sessionState.activeModifier
        stateLock.unlock()

        if suspended { return Unmanaged.passUnretained(event) }

        if type == .flagsChanged {
            if sessionActive && !event.flags.contains(activeMod.cgFlag) {
                stateLock.lock()
                let releasedGen = _sessionState.onModifierFlagsChanged(activeModifierStillHeld: false)
                stateLock.unlock()
                if let releasedGen {
                    DispatchQueue.main.async { [weak self] in
                        self?.onModifierReleased?(releasedGen)
                    }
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
            let uptime = ProcessInfo.processInfo.systemUptime
            stateLock.lock()
            let gen = _sessionState.onTriggerTabDown(modifier: mod, at: uptime)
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
            if !hasCommandOrControl {
                var length = 0
                var buf = [UniChar](repeating: 0, count: 8)
                event.keyboardGetUnicodeString(maxStringLength: 8, actualStringLength: &length, unicodeString: &buf)
                if length > 0 {
                    let chars = String(utf16CodeUnits: buf, count: length)
                    if chars.rangeOfCharacter(from: .alphanumerics) != nil {
                        DispatchQueue.main.async { [weak self] in
                            self?.onTypeToSearch?(chars)
                        }
                        return nil
                    }
                }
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
    private let windowScanQueue = DispatchQueue(label: "com.kojyufu.mokuku.window-scan", qos: .userInitiated)
    private let focusSampleQueue = DispatchQueue(label: "com.kojyufu.mokuku.focus-sample", qos: .userInteractive)
    private var mruTracker = SwitcherMRUTracker(maxEntries: 300)
    private var gesture = SwitcherGestureMachine(panelDelaySeconds: 0.12)
    private var panelController: WorkspaceSwitcherPanelController?
    private var panelRevealWorkItem: DispatchWorkItem?
    private var windowScanWorkItem: DispatchWorkItem?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var appWindowObservers: [NSObjectProtocol] = []
    private var pollTimer: Timer?
    private var suspensionToken: UUID?
    private var activeGeneration: UInt64 = 0
    private var activeModifier: SwitcherModifier = .command
    private var isOpen = false
    private var isPanelShown = false
    private var isHoldMode = false
    private var openPointerLocation: CGPoint = .zero
    private var pointerMovedSinceOpen = false
    // 纯内存快切会话态：盲按时零 @Published 更新，绝不触发 SwiftUI 重算；fullOrderedItems 保留全量用于搜索
    private var fullOrderedItems: [SwitcherItem] = []
    private var sessionItems: [SwitcherItem] = []
    private var sessionSelectedIndex: Int = 0
    private var cachedWindows: [SwitcherItem] = []
    private var cachedAXByID: [String: AXUIElement] = [:]
    private var windowScanInFlight = false
    private var pendingWindowScan = false
    private var focusSampleInFlight = false
    private var lastTrackedWindowKey: String?
    private var lastTrackedWindowPID: pid_t = 0
    private var lastTrackedBrowserTabKeys: [SupportedBrowser: String] = [:]
    private var lastCommitAt: TimeInterval = 0
    private var lastCommittedKey: String?
    private var lastCommittedBundleID: String?
    private var lastCommitLeavingBundleID: String?
    private var pendingBrowserActivationUntil: [SupportedBrowser: TimeInterval] = [:]
    private var lastBrowserRefreshAt: [SupportedBrowser: TimeInterval] = [:]
    private var isStarted = false

    func injectCachedWindowsForCheck(_ windows: [SwitcherItem]) {
        cachedWindows = windows
    }

    func prepareSessionForCheck(reverse: Bool = false) {
        prepareSessionFast(reverse: reverse)
    }

    func handleTriggerTabForCheck(
        reverse: Bool = false,
        generation: UInt64,
        modifier: SwitcherModifier = .command,
        alreadyReleasedOverride: Bool? = nil
    ) {
        handleTriggerTab(
            reverse: reverse,
            generation: generation,
            modifier: modifier,
            alreadyReleasedOverride: alreadyReleasedOverride
        )
    }

    func handleModifierReleasedForCheck(generation: UInt64) {
        handleModifierReleased(generation: generation)
    }

    var activeGenerationForCheck: UInt64 { activeGeneration }
    var lastCommittedKeyForCheck: String? { lastCommittedKey }
    var sessionItemIDsForCheck: [String] { sessionItems.map(\.id) }
    var sessionSelectedIndexForCheck: Int { sessionSelectedIndex }
    var isPanelShownForCheck: Bool { isPanelShown }
    var isOpenForCheck: Bool { isOpen }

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

        let nc = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(nc.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                self?.handleAppActivated(notification)
            }
        })
        for name in [
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification,
        ] {
            workspaceObservers.append(nc.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.scheduleWindowSnapshotRefresh(debounceSeconds: 0.06)
                }
            })
        }
        for name in [
            NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.sessionDidBecomeActiveNotification,
        ] {
            workspaceObservers.append(nc.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.settings.switcherEnabled else { return }
                    self.eventTap.ensureActive()
                    self.scheduleWindowSnapshotRefresh(debounceSeconds: 0.25)
                }
            })
        }

        for name in [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didBecomeMainNotification,
        ] {
            appWindowObservers.append(NotificationCenter.default.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                MainActor.assumeIsolated {
                    guard let self,
                          let window = notification.object as? NSWindow,
                          WindowAXController.isStandardMokukuWindow(window) else {
                        return
                    }
                    let myPID = ProcessInfo.processInfo.processIdentifier
                    let key = "win:\(myPID):\(UInt32(window.windowNumber))"
                    let now = Date().timeIntervalSinceReferenceDate
                    let withinCommitGrace = (now - self.lastCommitAt) < 0.15
                    if !withinCommitGrace || key == self.lastCommittedKey {
                        self.lastTrackedWindowKey = key
                        self.lastTrackedWindowPID = myPID
                        self.mruTracker.recordWindowFocus(key: key, at: now)
                    }
                }
            })
        }

        workspaceService?.setObserver(id: "window-workspace") { [weak self] obs in
            self?.handleWorkspaceObservation(obs)
        }

        pollTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.settings.switcherEnabled {
                    self.eventTap.ensureActive()
                }
                // 用户积极打字期间主动跳过后台 AX 窗口轮询，避免干扰前台输入法与编辑器主线程。
                guard InputSensorService.secondsSinceLastKeystroke() >= 2.0 else { return }
                self.sampleCurrentFocus()
                self.scheduleWindowSnapshotRefresh(debounceSeconds: 0)
            }
        }

        syncEventTapState()
        browserBridge.warmUpScriptingRuntime()
        sampleCurrentFocus()
        scheduleWindowSnapshotRefresh(debounceSeconds: 0)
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
        windowScanWorkItem?.cancel()
        windowScanWorkItem = nil
        eventTap.stop()
        workspaceService?.setObserver(id: "window-workspace", handler: nil)
        workspaceService?.release(consumerID: "window-workspace")
        pollTimer?.invalidate()
        pollTimer = nil
        let nc = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers {
            nc.removeObserver(obs)
        }
        workspaceObservers.removeAll()
        for obs in appWindowObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        appWindowObservers.removeAll()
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
        prepareSessionFast(reverse: false)
        isOpen = true
        isPanelShown = true
        isHoldMode = false
        isSearchActive = true
        hoveredIndex = nil
        openPointerLocation = NSEvent.mouseLocation
        pointerMovedSinceOpen = false
        gesture.enterStickySearchDirectly()
        query = ""
        allItems = fullOrderedItems
        filteredItems = sessionItems
        selectedIndex = sessionSelectedIndex
        keyboardScrollToken &+= 1
        eventTap.setPanelState(open: true, holdMode: false, forGeneration: activeGeneration)
        panelController?.show(activateForTyping: true)
        scheduleWindowSnapshotRefresh(debounceSeconds: 0)
        refreshEnabledBrowsers()
    }

    func handleTriggerTab(
        reverse: Bool,
        generation: UInt64,
        modifier: SwitcherModifier,
        alreadyReleasedOverride: Bool? = nil
    ) {
        if isPanelShown && isSearchActive {
            stepSelection(delta: reverse ? -1 : 1)
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let isNewSession = (generation != activeGeneration) || (!isOpen && gesture.state == .idle)
        if isNewSession {
            panelRevealWorkItem?.cancel()
            panelRevealWorkItem = nil
            if isPanelShown {
                panelController?.hide()
            }
            gesture.reset()
            isOpen = false
            isPanelShown = false
            isHoldMode = false
            isSearchActive = false
            activeGeneration = generation
            activeModifier = modifier
            // 盲按快路径：零同步 CGWindowList/AX IPC，零 @Published 触发
            prepareSessionFast(reverse: reverse)
        }

        let alreadyReleased = alreadyReleasedOverride ?? eventTap.isGenerationReleased(generation, modifier: modifier)
        let action = gesture.onTriggerTab(
            reverse: reverse,
            modifierAlreadyReleased: alreadyReleased,
            at: now
        )

        switch action {
        case .commitImmediate:
            panelRevealWorkItem?.cancel()
            panelRevealWorkItem = nil
            commitSelection(at: sessionSelectedIndex)

        case .prepareAndArmPanel:
            isOpen = true
            isPanelShown = false
            isHoldMode = true
            eventTap.setPanelState(open: true, holdMode: true, forGeneration: generation)
            // 盲按 120ms 缓冲期内绝不触发浏览器刷新，避免阻塞紧随其后的切标签快道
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
                    self.commitSelection(at: self.sessionSelectedIndex)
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

    func revealPanelNow() {
        isPanelShown = true
        isSearchActive = false
        hoveredIndex = nil
        openPointerLocation = NSEvent.mouseLocation
        pointerMovedSinceOpen = false
        if !query.isEmpty { query = "" }
        allItems = fullOrderedItems
        filteredItems = sessionItems
        selectedIndex = sessionSelectedIndex
        keyboardScrollToken &+= 1
        panelController?.show(activateForTyping: false)
        // 仅在真正展开面板后才异步刷新后台窗口与浏览器标签缓存
        scheduleWindowSnapshotRefresh(debounceSeconds: 0)
        refreshEnabledBrowsers()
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
        sessionSelectedIndex = selectedIndex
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
        let wasShown = isPanelShown
        isHoldMode = false
        isSearchActive = true
        isPanelShown = true
        if !wasShown {
            allItems = fullOrderedItems
            filteredItems = sessionItems
            selectedIndex = sessionSelectedIndex
            panelController?.show(activateForTyping: true)
            scheduleWindowSnapshotRefresh(debounceSeconds: 0)
            refreshEnabledBrowsers()
        }
        if !initialText.isEmpty {
            query += initialText
        }
        eventTap.setPanelState(open: true, holdMode: false, forGeneration: activeGeneration)
        panelController?.focusSearchField()
    }

    func commitSelection(at index: Int? = nil) {
        panelRevealWorkItem?.cancel()
        panelRevealWorkItem = nil

        let finishingGeneration = activeGeneration
        let wasPanelShown = isPanelShown
        let wasSearchActive = isSearchActive
        let sourceItems = wasPanelShown ? filteredItems : sessionItems
        let targetIndex = index ?? (wasPanelShown ? selectedIndex : sessionSelectedIndex)
        guard targetIndex >= 0, targetIndex < sourceItems.count else {
            close()
            return
        }
        let item = sourceItems[targetIndex]
        let leavingItem = sourceItems.first
        lastCommitLeavingBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? leavingItem?.bundleID

        // 第一步：先切窗/乐观置顶（最关键路径，零额外开销！）
        switch item.kind {
        case let .window(pid, windowNumber, _, _, title, _, _):
            axController.focusWindow(
                pid: pid,
                windowNumber: windowNumber,
                title: title,
                cachedElement: cachedAXByID[item.id]
            )
        case let .chromeTab(windowID, tabIndex, title, url, _, _, browser):
            let key = "\(browser.rawValue):\(windowID):\(url)"
            browserBridge.markOptimisticActiveTab(browser: browser, tabKey: key)
            pendingBrowserActivationUntil[browser] = Date().timeIntervalSinceReferenceDate + 0.8
            let optimistic = !WindowWorkspaceExtension.disableSystemHooksForTesting
            var activationToken: UInt64?
            if optimistic {
                let needle = title.trimmingCharacters(in: .whitespacesAndNewlines)
                let candidates = cachedWindows.filter { $0.bundleID == browser.bundleID && !$0.isChromeTab }
                let matchedCachedAX: AXUIElement? = {
                    if !needle.isEmpty,
                       let exact = candidates.first(where: { $0.title.trimmingCharacters(in: .whitespacesAndNewlines) == needle }) {
                        return cachedAXByID[exact.id]
                    }
                    if !needle.isEmpty,
                       let partial = candidates.first(where: {
                           let t = $0.title.trimmingCharacters(in: .whitespacesAndNewlines)
                           return !t.isEmpty && (t.contains(needle) || needle.contains(t))
                       }) {
                        return cachedAXByID[partial.id]
                    }
                    return candidates.first.flatMap { cachedAXByID[$0.id] }
                }()
                activationToken = WindowAXController.activateBrowserWindowReliably(
                    bundleID: browser.bundleID,
                    preferredTitle: title,
                    cachedElement: matchedCachedAX
                )
            }
            let cachedCount = browserBridge.cachedTabCount(for: browser)
            let onlySingleTabAndActive = cachedCount == 1 && browserBridge.isLikelyAlreadyActive(browser: browser, windowID: windowID, tabKey: key)
            if !onlySingleTabAndActive {
                let issuedToken = activationToken
                browserBridge.activateTab(
                    browser: browser,
                    windowID: windowID,
                    tabIndex: tabIndex,
                    tabURL: url,
                    tabTitle: title,
                    alreadyOptimisticallyActivated: optimistic,
                    activationToken: issuedToken
                ) { [weak self] _ in
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        Task { @MainActor [weak self] in
                            guard let self, self.settings.isBrowserEnabled(browser) else { return }
                            if let issuedToken, !WindowAXController.isActivationTokenCurrent(issuedToken) {
                                return
                            }
                            self.pendingBrowserActivationUntil[browser] = nil
                            let refreshCommitStamp = self.lastCommitAt
                            self.browserBridge.refresh(for: browser) { [weak self] _, activeKey, status in
                                Task { @MainActor [weak self] in
                                    guard let self else { return }
                                    self.browserStatuses[browser] = status
                                    guard self.lastCommitAt == refreshCommitStamp else { return }
                                    let now = Date().timeIntervalSinceReferenceDate
                                    guard !self.isBrowserActivationPending(browser, now: now) else { return }
                                    if let activeKey {
                                        self.lastTrackedBrowserTabKeys[browser] = activeKey
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        // 第二步：更新 MRU 状态并收尾会话（无面板态零 @Published 触碰）
        let now = Date().timeIntervalSinceReferenceDate
        if let leaving = leavingItem, leaving.id != item.id {
            switch leaving.kind {
            case .window:
                mruTracker.recordWindowFocus(key: leaving.id, at: now - 0.001)
            case let .chromeTab(windowID, _, _, url, _, _, browser):
                let leavingKey = "\(browser.rawValue):\(windowID):\(url)"
                mruTracker.recordChromeTabFocus(key: leavingKey, at: now - 0.001)
            }
        }
        lastCommitAt = now
        switch item.kind {
        case let .window(pid, _, bundleID, _, _, _, _):
            mruTracker.recordWindowFocus(key: item.id, at: now)
            lastTrackedWindowKey = item.id
            lastTrackedWindowPID = pid
            lastCommittedKey = item.id
            lastCommittedBundleID = bundleID
        case let .chromeTab(windowID, _, _, url, _, _, browser):
            let key = "\(browser.rawValue):\(windowID):\(url)"
            mruTracker.recordChromeTabFocus(key: key, at: now)
            lastTrackedBrowserTabKeys[browser] = key
            lastCommittedKey = key
            lastCommittedBundleID = browser.bundleID
        }

        if wasPanelShown {
            close(forGeneration: finishingGeneration)
        } else {
            isOpen = false
            isPanelShown = false
            isHoldMode = false
            isSearchActive = false
            fullOrderedItems = []
            sessionItems = []
            sessionSelectedIndex = 0
            gesture.reset()
            eventTap.setPanelState(open: false, holdMode: false, forGeneration: finishingGeneration)
        }

        // 第三步：异步记账与延迟刷新窗口快照
        let trackAction: String
        if wasSearchActive {
            trackAction = "switcher.search_commit"
        } else if wasPanelShown {
            trackAction = "switcher.panel_commit"
        } else {
            trackAction = "switcher.quick_tap"
        }
        usageTracker?.track(trackAction, surface: "switcher")
        chronicleBus?.emit(ChronicleIncomingEvent(
            domain: "attention",
            kind: "switcher_jump",
            appBundle: item.bundleID.isEmpty ? "com.kojyufu.mokuku" : item.bundleID,
            appName: item.isChromeTab ? item.subtitle : "切窗不迷路！",
            title: item.title
        ))
        scheduleWindowSnapshotRefresh(debounceSeconds: 0.2)
    }

    func close(forGeneration: UInt64? = nil) {
        panelRevealWorkItem?.cancel()
        panelRevealWorkItem = nil
        let targetGen = forGeneration ?? activeGeneration
        let hadPanel = isPanelShown
        isOpen = false
        isPanelShown = false
        isHoldMode = false
        isSearchActive = false
        hoveredIndex = nil
        pointerMovedSinceOpen = false
        fullOrderedItems = []
        sessionItems = []
        sessionSelectedIndex = 0
        if hadPanel || !query.isEmpty {
            query = ""
        }
        gesture.reset()
        eventTap.setPanelState(open: false, holdMode: false, forGeneration: targetGen)
        if hadPanel {
            panelController?.hide()
        }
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

    private func isWithinCommitGrace(now: TimeInterval, frontBundleID: String?) -> Bool {
        guard (now - lastCommitAt) < 0.45 else { return false }
        guard let frontBundleID else { return true }
        return frontBundleID == lastCommitLeavingBundleID || frontBundleID == lastCommittedBundleID
    }

    private func isBrowserActivationPending(_ browser: SupportedBrowser, now: TimeInterval) -> Bool {
        (pendingBrowserActivationUntil[browser] ?? 0) > now
    }

    private func handleWorkspaceObservation(_ obs: WorkspaceObservation) {
        guard !WindowWorkspaceExtension.disableSystemHooksForTesting, settings.switcherEnabled else { return }
        sampleCurrentFocus()
        scheduleWindowSnapshotRefresh(debounceSeconds: 0.12)
        if let bundleID = obs.signal.bundleID,
           let browser = SupportedBrowser.allCases.first(where: { $0.bundleID == bundleID }),
           settings.isBrowserEnabled(browser) {
            let now = Date().timeIntervalSinceReferenceDate
            guard !isBrowserActivationPending(browser, now: now) else { return }
            if now - (lastBrowserRefreshAt[browser] ?? 0) >= 0.3 {
                lastBrowserRefreshAt[browser] = now
                browserBridge.refresh(for: browser) { [weak self] _, activeKey, status in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.browserStatuses[browser] = status
                        let callbackNow = Date().timeIntervalSinceReferenceDate
                        guard !self.isBrowserActivationPending(browser, now: callbackNow) else { return }
                        if let activeKey, activeKey != self.lastTrackedBrowserTabKeys[browser] {
                            self.lastTrackedBrowserTabKeys[browser] = activeKey
                            self.mruTracker.recordChromeTabFocus(key: activeKey, at: callbackNow)
                        }
                    }
                }
            }
        }
    }

    private func handleAppActivated(_ notification: Notification) {
        if settings.switcherEnabled {
            eventTap.ensureActive()
        }
        let now = Date().timeIntervalSinceReferenceDate
        if let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
            let bundleID = app.bundleIdentifier
            if !isWithinCommitGrace(now: now, frontBundleID: bundleID) {
                let pid = app.processIdentifier
                let isMergedBrowser = bundleID.flatMap { bid in
                    SupportedBrowser.allCases.first(where: { $0.bundleID == bid })
                }.map { settings.isBrowserEnabled($0) && browserBridge.cachedTabCount(for: $0) > 0 } ?? false
                if !isMergedBrowser {
                    let matching = cachedWindows.filter {
                        if case .window(let wpid, _, _, _, _, _, _) = $0.kind { return wpid == pid }
                        return false
                    }
                    if let matched = (lastTrackedWindowPID == pid ? matching.first(where: { $0.id == lastTrackedWindowKey }) : nil) ?? matching.first {
                        lastTrackedWindowKey = matched.id
                        lastTrackedWindowPID = pid
                        mruTracker.recordWindowFocus(key: matched.id, at: now)
                    }
                }
            }
        }
        sampleCurrentFocus()
        scheduleWindowSnapshotRefresh(debounceSeconds: 0.06)
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let bundleID = app.bundleIdentifier,
              let browser = SupportedBrowser.allCases.first(where: { $0.bundleID == bundleID }),
              settings.isBrowserEnabled(browser) else {
            return
        }
        guard !isBrowserActivationPending(browser, now: now) else { return }
        lastBrowserRefreshAt[browser] = now
        browserBridge.refresh(for: browser) { [weak self] _, activeKey, status in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.browserStatuses[browser] = status
                let callbackNow = Date().timeIntervalSinceReferenceDate
                guard !self.isBrowserActivationPending(browser, now: callbackNow) else { return }
                if let activeKey, activeKey != self.lastTrackedBrowserTabKeys[browser] {
                    self.lastTrackedBrowserTabKeys[browser] = activeKey
                    self.mruTracker.recordChromeTabFocus(key: activeKey, at: callbackNow)
                }
            }
        }
    }

    private func sampleCurrentFocus() {
        guard !WindowWorkspaceExtension.disableSystemHooksForTesting else { return }
        guard let front = NSWorkspace.shared.frontmostApplication else { return }
        let myPID = ProcessInfo.processInfo.processIdentifier
        let now = Date().timeIntervalSinceReferenceDate
        let inGrace = isWithinCommitGrace(now: now, frontBundleID: front.bundleIdentifier)
        if front.processIdentifier == myPID {
            if let winKey = WindowAXController.currentMokukuFocusedWindowKey(), winKey != lastTrackedWindowKey {
                if !inGrace || winKey == lastCommittedKey {
                    lastTrackedWindowKey = winKey
                    lastTrackedWindowPID = myPID
                    mruTracker.recordWindowFocus(key: winKey, at: now)
                }
            }
            return
        }
        if !focusSampleInFlight {
            focusSampleInFlight = true
            let pid = front.processIdentifier
            let appName = front.localizedName ?? "应用"
            let bundleID = front.bundleIdentifier
            focusSampleQueue.async { [weak self] in
                let winKey = WindowAXController.currentFocusedWindowKey(pid: pid, appName: appName)
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.focusSampleInFlight = false
                    let sampleNow = Date().timeIntervalSinceReferenceDate
                    let sampleInGrace = self.isWithinCommitGrace(now: sampleNow, frontBundleID: bundleID)
                    if let winKey, winKey != self.lastTrackedWindowKey {
                        if !sampleInGrace || winKey == self.lastCommittedKey {
                            self.lastTrackedWindowKey = winKey
                            self.lastTrackedWindowPID = pid
                            self.mruTracker.recordWindowFocus(key: winKey, at: sampleNow)
                        }
                    }
                }
            }
        }
        if let bundleID = front.bundleIdentifier,
           let browser = SupportedBrowser.allCases.first(where: { $0.bundleID == bundleID }),
           settings.isBrowserEnabled(browser),
           !inGrace,
           !isBrowserActivationPending(browser, now: now) {
            if now - (lastBrowserRefreshAt[browser] ?? 0) >= 0.3 {
                lastBrowserRefreshAt[browser] = now
                browserBridge.refresh(for: browser) { [weak self] _, activeKey, status in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.browserStatuses[browser] = status
                        let callbackNow = Date().timeIntervalSinceReferenceDate
                        guard !self.isBrowserActivationPending(browser, now: callbackNow) else { return }
                        if let activeKey, activeKey != self.lastTrackedBrowserTabKeys[browser] {
                            self.lastTrackedBrowserTabKeys[browser] = activeKey
                            self.mruTracker.recordChromeTabFocus(key: activeKey, at: callbackNow)
                        }
                    }
                }
            }
        }
    }

    private func scheduleWindowSnapshotRefresh(debounceSeconds: Double) {
        guard !WindowWorkspaceExtension.disableSystemHooksForTesting else { return }
        windowScanWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.performBackgroundWindowScan()
            }
        }
        windowScanWorkItem = work
        if debounceSeconds <= 0 {
            performBackgroundWindowScan()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + debounceSeconds, execute: work)
        }
    }

    private func performBackgroundWindowScan() {
        guard !WindowWorkspaceExtension.disableSystemHooksForTesting else { return }
        if windowScanInFlight {
            pendingWindowScan = true
            return
        }
        windowScanInFlight = true
        pendingWindowScan = false
        let displays = WindowAXController.currentDisplays()
        let myPID = ProcessInfo.processInfo.processIdentifier
        windowScanQueue.async { [weak self] in
            let snap = WindowAXController.scanWindowsSnapshot(displays: displays, myPID: myPID)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.cachedWindows = snap.items
                self.cachedAXByID = snap.axByID
                self.windowScanInFlight = false
                if self.isPanelShown {
                    self.rebuildList(preserveSelection: true)
                }
                if self.pendingWindowScan {
                    self.pendingWindowScan = false
                    self.performBackgroundWindowScan()
                }
            }
        }
    }

    /// 盲按快路径：100% 纯内存构建 `fullOrderedItems` / `sessionItems`（浏览器标签页浏览态上限 3 个），零同步 IPC、零 @Published 更新
    private func prepareSessionFast(reverse: Bool) {
        let myPID = ProcessInfo.processInfo.processIdentifier
        var windows: [SwitcherItem]
        if !cachedWindows.isEmpty {
            windows = cachedWindows
        } else if !WindowWorkspaceExtension.disableSystemHooksForTesting {
            let snap = WindowAXController.scanWindowsSnapshot(
                displays: WindowAXController.currentDisplays(),
                myPID: myPID
            )
            cachedWindows = snap.items
            cachedAXByID = snap.axByID
            windows = snap.items
        } else {
            windows = []
        }

        // 实时并入 Mokuku 自身标准窗口（设置、摄像头预览等），绝不包含 NSPanel 浮层
        if !WindowWorkspaceExtension.disableSystemHooksForTesting {
            let ownWindows = WindowAXController.mokukuStandardWindows(displays: WindowAXController.currentDisplays())
            if !ownWindows.isEmpty {
                windows = windows.filter {
                    if case .window(let pid, _, _, _, _, _, _) = $0.kind { return pid != myPID }
                    return true
                }
                windows.append(contentsOf: ownWindows)
            }
        }

        let enabled = settings.enabledBrowsers
        let tabs = enabled.isEmpty ? [] : browserBridge.cachedTabs
        let now = Date().timeIntervalSinceReferenceDate
        let front = NSWorkspace.shared.frontmostApplication
        let inGrace = isWithinCommitGrace(now: now, frontBundleID: front?.bundleIdentifier)

        var activeTabs: [SupportedBrowser: String] = [:]
        for browser in enabled {
            if let key = lastTrackedBrowserTabKeys[browser] ?? browserBridge.activeTabKey(for: browser) {
                activeTabs[browser] = key
            }
        }
        if inGrace,
           let committedKey = lastCommittedKey,
           let committedBundle = lastCommittedBundleID,
           let committedBrowser = SupportedBrowser.allCases.first(where: { $0.bundleID == committedBundle }),
           enabled.contains(committedBrowser) {
            activeTabs[committedBrowser] = committedKey
        }

        let activeWindowKey: String?
        let frontBundleID: String?
        if inGrace, let committedKey = lastCommittedKey {
            activeWindowKey = committedKey
            frontBundleID = lastCommittedBundleID ?? front?.bundleIdentifier
        } else if let front, front.processIdentifier == myPID {
            frontBundleID = front.bundleIdentifier
            let ownKey = WindowAXController.currentMokukuFocusedWindowKey()
            if let ownKey, windows.contains(where: { $0.id == ownKey }) {
                activeWindowKey = ownKey
            } else {
                activeWindowKey = windows.first(where: {
                    if case .window(let pid, _, _, _, _, _, _) = $0.kind { return pid == myPID }
                    return false
                })?.id ?? ownKey
            }
        } else if let front {
            frontBundleID = front.bundleIdentifier
            let frontPID = front.processIdentifier
            if lastTrackedWindowPID == frontPID,
               let key = lastTrackedWindowKey,
               windows.contains(where: { $0.id == key }) {
                activeWindowKey = key
            } else {
                activeWindowKey = windows
                    .filter {
                        if case .window(let pid, _, _, _, _, _, _) = $0.kind { return pid == frontPID }
                        return false
                    }
                    .max { mruTracker.scoreForWindow(key: $0.id) < mruTracker.scoreForWindow(key: $1.id) }?.id
            }
        } else {
            activeWindowKey = lastTrackedWindowKey
            frontBundleID = lastCommittedBundleID
        }

        let ordered = mruTracker.buildOrderedItems(
            windows: windows,
            browserTabs: tabs,
            enabledBrowsers: enabled,
            activeWindowKey: activeWindowKey,
            activeBrowserTabKeys: activeTabs,
            activeAppBundleID: frontBundleID
        )
        fullOrderedItems = ordered
        let capped = SwitcherMRUTracker.capBrowserTabs(ordered, maxTotal: 3)
        sessionItems = capped
        if capped.isEmpty {
            sessionSelectedIndex = 0
        } else if reverse && capped.count > 1 {
            sessionSelectedIndex = capped.count - 1
        } else {
            sessionSelectedIndex = SwitcherMRUTracker.initialSelectionIndex(
                items: capped,
                activeWindowKey: activeWindowKey,
                activeAppBundleID: frontBundleID
            )
        }
    }

    private func rebuildList(preserveSelection: Bool) {
        prepareSessionFast(reverse: false)
        allItems = fullOrderedItems
        applyFilter(resetSelection: !preserveSelection)
    }

    private func applyFilter(resetSelection: Bool) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            filteredItems = SwitcherMRUTracker.capBrowserTabs(allItems, maxTotal: 3)
        } else {
            filteredItems = SwitcherMRUTracker.filter(items: allItems, query: trimmed)
        }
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
