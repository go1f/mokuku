import AppKit
import ApplicationServices
import Carbon
import Foundation
import PostureCore

enum BrowserAutomationStatus: Equatable, Sendable {
    case idle
    case authorized
    case denied
    case notRunning
    case notInstalled

    var shortLabel: String {
        switch self {
        case .idle: return "未授权"
        case .authorized: return "已就绪"
        case .denied: return "已拒绝"
        case .notRunning: return "未运行"
        case .notInstalled: return "未安装"
        }
    }

    var description: String { shortLabel }
}

typealias ChromeAutomationStatus = BrowserAutomationStatus
typealias ChromeTabBridge = BrowserTabBridge

/// 异步多浏览器（Google Chrome / Microsoft Edge / Safari）标签页桥接器：
/// - 所有 AppleScript 与权限探测均在独立串行队列执行，绝不阻塞主线程；
/// - 点击「授权」时优先调用 `AEDeterminePermissionToAutomateTarget(..., askUserIfNeeded: true)` 主动唤起原生授权弹窗；
///   若已被拒绝或需要人工勾选，自动打开「系统设置 → 隐私与安全性 → 自动化」；
/// - 严格遵守测试开关：测试模式下永不调用 AppleScript 或弹窗。
final class BrowserTabBridge: @unchecked Sendable {
    // 双队列彻底隔离：切标签走 .userInteractive 专属快道，绝不被后台 refresh 阻塞
    private let activateQueue = DispatchQueue(label: "com.kojyufu.mokuku.browser-activate", qos: .userInteractive)
    private let refreshQueue = DispatchQueue(label: "com.kojyufu.mokuku.browser-refresh", qos: .utility)
    private let lock = NSLock()
    private var _tabsByBrowser: [SupportedBrowser: [BrowserTabRecord]] = [:]
    private var _activeKeyByBrowser: [SupportedBrowser: String] = [:]
    private var _statusByBrowser: [SupportedBrowser: BrowserAutomationStatus] = [:]
    private var _activationEpochByBrowser: [SupportedBrowser: UInt64] = [:]

    func markOptimisticActiveTab(browser: SupportedBrowser, tabKey: String) {
        lock.lock()
        _activeKeyByBrowser[browser] = tabKey
        _activationEpochByBrowser[browser] = (_activationEpochByBrowser[browser] ?? 0) &+ 1
        lock.unlock()
    }

    func cachedTabCount(for browser: SupportedBrowser) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return _tabsByBrowser[browser]?.count ?? 0
    }

    func warmUpScriptingRuntime() {
        guard !WindowWorkspaceExtension.disableSystemHooksForTesting else { return }
        refreshQueue.async {
            _ = NSAppleScript(source: "return 1")?.compileAndReturnError(nil)
        }
    }

    func isLikelyAlreadyActive(browser: SupportedBrowser, windowID: Int, tabKey: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard _activeKeyByBrowser[browser] == tabKey, let tabs = _tabsByBrowser[browser] else { return false }
        let windowIDs = Set(tabs.map(\.windowID))
        return windowIDs.count == 1 && windowIDs.contains(windowID)
    }

    var cachedTabs: [BrowserTabRecord] {
        lock.lock()
        defer { lock.unlock() }
        return _tabsByBrowser.values.flatMap { $0 }
    }

    var activeTabKey: String? {
        activeTabKey(for: .chrome)
    }

    func activeTabKey(for browser: SupportedBrowser) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return _activeKeyByBrowser[browser]
    }

    var activeTabKeys: [SupportedBrowser: String] {
        lock.lock()
        defer { lock.unlock() }
        return _activeKeyByBrowser
    }

    var status: BrowserAutomationStatus {
        status(for: .chrome)
    }

    func status(for browser: SupportedBrowser) -> BrowserAutomationStatus {
        lock.lock()
        defer { lock.unlock() }
        return _statusByBrowser[browser] ?? (Self.isInstalled(browser) ? .idle : .notInstalled)
    }

    func allStatuses() -> [SupportedBrowser: BrowserAutomationStatus] {
        var result: [SupportedBrowser: BrowserAutomationStatus] = [:]
        for browser in SupportedBrowser.allCases {
            result[browser] = status(for: browser)
        }
        return result
    }

    static func isInstalled(_ browser: SupportedBrowser) -> Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: browser.bundleID) != nil
    }

    static func isRunning(_ browser: SupportedBrowser) -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: browser.bundleID)
            .filter { !$0.isTerminated }
            .isEmpty
    }

    static func isChromeRunning() -> Bool {
        isRunning(.chrome)
    }

    static func openAutomationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
            NSWorkspace.shared.open(url)
        }
    }

    func clearCache(for browser: SupportedBrowser? = nil) {
        lock.lock()
        if let browser {
            _tabsByBrowser[browser] = nil
            _activeKeyByBrowser[browser] = nil
        } else {
            _tabsByBrowser.removeAll()
            _activeKeyByBrowser.removeAll()
        }
        lock.unlock()
    }

    /// 主动发起 macOS 自动化权限弹窗；未运行时弹出清晰确认框引导启动，仅此前明确拒绝（-1743）才提供系统设置入口。
    func requestAuthorizationAndRefresh(
        for browser: SupportedBrowser,
        completion: @escaping @Sendable ([BrowserTabRecord], String?, BrowserAutomationStatus) -> Void
    ) {
        if WindowWorkspaceExtension.disableSystemHooksForTesting {
            completion([], nil, .idle)
            return
        }
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: browser.bundleID) else {
            setStatus(.notInstalled, for: browser, clearTabs: true)
            completion([], nil, .notInstalled)
            return
        }
        guard Self.isRunning(browser) else {
            setStatus(.notRunning, for: browser, clearTabs: true)
            DispatchQueue.main.async { [weak self] in
                guard let self else {
                    completion([], nil, .notRunning)
                    return
                }
                let alert = NSAlert()
                alert.messageText = "请先打开 \(browser.displayName)"
                alert.informativeText = "目标浏览器运行后，系统才能弹出授权确认框。"
                alert.addButton(withTitle: "打开并授权")
                alert.addButton(withTitle: "取消")
                NSApp.activate(ignoringOtherApps: true)
                let response = alert.runModal()
                guard response == .alertFirstButtonReturn else {
                    completion([], nil, .notRunning)
                    return
                }
                let config = NSWorkspace.OpenConfiguration()
                config.activates = false
                NSWorkspace.shared.openApplication(at: appURL, configuration: config) { [weak self] _, _ in
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        self?.requestAuthorizationAndRefresh(for: browser, completion: completion)
                    }
                }
            }
            return
        }

        refreshQueue.async { [weak self] in
            guard let self else { return }
            let targetDesc = NSAppleEventDescriptor(bundleIdentifier: browser.bundleID)
            var aeStatus: OSStatus = noErr
            if let aePointer = targetDesc.aeDesc {
                aeStatus = AEDeterminePermissionToAutomateTarget(
                    aePointer,
                    AEEventClass(typeWildCard),
                    AEEventID(typeWildCard),
                    true
                )
            }

            if aeStatus == noErr {
                self.refresh(for: browser, completion: completion)
                return
            }

            if aeStatus == OSStatus(errAEEventNotPermitted) {
                self.setStatus(.denied, for: browser, clearTabs: true)
                DispatchQueue.main.async {
                    let alert = NSAlert()
                    alert.messageText = "此前已拒绝控制 \(browser.displayName)"
                    alert.informativeText = "在「系统设置 → 隐私与安全性 → 自动化 → Mokuku」中打开 \(browser.displayName) 开关即可。"
                    alert.addButton(withTitle: "打开系统设置")
                    alert.addButton(withTitle: "取消")
                    NSApp.activate(ignoringOtherApps: true)
                    if alert.runModal() == .alertFirstButtonReturn {
                        Self.openAutomationSettings()
                    }
                }
                completion([], nil, .denied)
                return
            }

            if aeStatus == OSStatus(procNotFound) {
                self.setStatus(.notRunning, for: browser, clearTabs: true)
                DispatchQueue.main.async { [weak self] in
                    guard let self else {
                        completion([], nil, .notRunning)
                        return
                    }
                    let alert = NSAlert()
                    alert.messageText = "请先打开 \(browser.displayName)"
                    alert.informativeText = "目标浏览器运行后，系统才能弹出授权确认框。"
                    alert.addButton(withTitle: "打开并授权")
                    alert.addButton(withTitle: "取消")
                    NSApp.activate(ignoringOtherApps: true)
                    guard alert.runModal() == .alertFirstButtonReturn else {
                        completion([], nil, .notRunning)
                        return
                    }
                    let config = NSWorkspace.OpenConfiguration()
                    config.activates = false
                    NSWorkspace.shared.openApplication(at: appURL, configuration: config) { [weak self] _, _ in
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            self?.requestAuthorizationAndRefresh(for: browser, completion: completion)
                        }
                    }
                }
                return
            }

            if aeStatus == OSStatus(errAEEventWouldRequireUserConsent) {
                self.setStatus(.idle, for: browser, clearTabs: true)
                completion([], nil, .idle)
                return
            }

            // 其它未知返回仍尝试执行一次刷新（避免系统差异误判）
            self.refresh(for: browser, completion: completion)
        }
    }

    func refreshAll(
        enabledBrowsers: Set<SupportedBrowser>,
        completion: @escaping @Sendable ([BrowserTabRecord], [SupportedBrowser: String], [SupportedBrowser: BrowserAutomationStatus]) -> Void
    ) {
        let targets = SupportedBrowser.allCases.filter { enabledBrowsers.contains($0) }
        if targets.isEmpty || WindowWorkspaceExtension.disableSystemHooksForTesting {
            completion(cachedTabs, activeTabKeys, allStatuses())
            return
        }
        let group = DispatchGroup()
        for browser in targets {
            group.enter()
            refresh(for: browser) { _, _, _ in
                group.leave()
            }
        }
        group.notify(queue: .main) { [weak self] in
            guard let self else { return }
            completion(self.cachedTabs, self.activeTabKeys, self.allStatuses())
        }
    }

    func refresh(
        for browser: SupportedBrowser = .chrome,
        completion: @escaping @Sendable ([BrowserTabRecord], String?, BrowserAutomationStatus) -> Void
    ) {
        if WindowWorkspaceExtension.disableSystemHooksForTesting {
            completion([], nil, .idle)
            return
        }
        guard Self.isInstalled(browser) else {
            setStatus(.notInstalled, for: browser, clearTabs: true)
            completion([], nil, .notInstalled)
            return
        }
        guard Self.isRunning(browser) else {
            setStatus(.notRunning, for: browser, clearTabs: true)
            completion([], nil, .notRunning)
            return
        }

        refreshQueue.async { [weak self] in
            guard let self else { return }
            // 后台静默预检：未授权时绝不突兀弹出系统确认框
            let targetDesc = NSAppleEventDescriptor(bundleIdentifier: browser.bundleID)
            if let aePointer = targetDesc.aeDesc {
                let preflight = AEDeterminePermissionToAutomateTarget(
                    aePointer,
                    AEEventClass(typeWildCard),
                    AEEventID(typeWildCard),
                    false
                )
                if preflight == OSStatus(errAEEventWouldRequireUserConsent) {
                    self.setStatus(.idle, for: browser, clearTabs: true)
                    completion([], nil, .idle)
                    return
                }
                if preflight == OSStatus(errAEEventNotPermitted) {
                    self.setStatus(.denied, for: browser, clearTabs: true)
                    completion([], nil, .denied)
                    return
                }
                if preflight == OSStatus(procNotFound) {
                    self.setStatus(.notRunning, for: browser, clearTabs: true)
                    completion([], nil, .notRunning)
                    return
                }
            }

            self.lock.lock()
            let startEpoch = self._activationEpochByBrowser[browser] ?? 0
            self.lock.unlock()

            let scriptSource = Self.readTabsScript(for: browser)
            var errorDict: NSDictionary?
            let result = NSAppleScript(source: scriptSource)?.executeAndReturnError(&errorDict)

            if let errorDict {
                let code = (errorDict[NSAppleScript.errorNumber] as? NSNumber)?.intValue ?? 0
                let newStatus: BrowserAutomationStatus = (code == -1743 || code == -1744) ? .denied : .idle
                self.setStatus(newStatus, for: browser, clearTabs: newStatus == .denied)
                self.lock.lock()
                let cached = self._tabsByBrowser[browser] ?? []
                let activeKey = self._activeKeyByBrowser[browser]
                self.lock.unlock()
                completion(cached, activeKey, newStatus)
                return
            }

            let raw = result?.stringValue ?? ""
            let parsed = SwitcherMRUTracker.parseBrowserTabsOutput(raw, browser: browser)
            let parsedActiveKey = parsed.first(where: { $0.isActive })?.mruKey

            self.lock.lock()
            self._tabsByBrowser[browser] = parsed
            self._statusByBrowser[browser] = .authorized
            let effectiveActiveKey: String?
            if (self._activationEpochByBrowser[browser] ?? 0) == startEpoch {
                self._activeKeyByBrowser[browser] = parsedActiveKey
                effectiveActiveKey = parsedActiveKey
            } else {
                // 刷新期间发生了新的主动切标签：保留乐观 activeKey，绝不回滚成旧标签
                effectiveActiveKey = self._activeKeyByBrowser[browser]
            }
            self.lock.unlock()
            completion(parsed, effectiveActiveKey, .authorized)
        }
    }

    func activateTab(
        browser: SupportedBrowser = .chrome,
        windowID: Int,
        tabIndex: Int,
        tabURL: String = "",
        tabTitle: String = "",
        alreadyOptimisticallyActivated: Bool = false,
        activationToken: UInt64? = nil,
        completion: (@Sendable (Bool) -> Void)? = nil
    ) {
        if WindowWorkspaceExtension.disableSystemHooksForTesting {
            completion?(false)
            return
        }
        guard Self.isRunning(browser) else {
            completion?(false)
            return
        }

        activateQueue.async {
            if let token = activationToken, !WindowAXController.isActivationTokenCurrent(token) {
                completion?(false)
                return
            }
            let scriptSource = Self.activateTabScript(
                for: browser,
                windowID: windowID,
                tabIndex: tabIndex,
                tabURL: tabURL
            )
            var errorDict: NSDictionary?
            let result = NSAppleScript(source: scriptSource)?.executeAndReturnError(&errorDict)
            let reply = result?.stringValue ?? ""
            let ok = errorDict == nil && reply.hasPrefix("OK|")
            let matchedTitle = ok ? String(reply.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines) : ""
            let preferredTitle = matchedTitle.isEmpty ? tabTitle : matchedTitle
            if let token = activationToken, !WindowAXController.isActivationTokenCurrent(token) {
                completion?(ok)
                return
            }
            Task { @MainActor in
                if let token = activationToken, !WindowAXController.isActivationTokenCurrent(token) {
                    return
                }
                let isFront = NSRunningApplication.runningApplications(withBundleIdentifier: browser.bundleID)
                    .contains(where: { $0.isActive })
                let needsRaise = !alreadyOptimisticallyActivated || !isFront || (ok && !matchedTitle.isEmpty && matchedTitle != tabTitle)
                if needsRaise {
                    WindowAXController.activateBrowserWindowReliably(
                        bundleID: browser.bundleID,
                        preferredTitle: preferredTitle,
                        existingToken: activationToken
                    )
                }
            }
            completion?(ok)
        }
    }

    static func escapeAppleScriptString(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private func setStatus(_ status: BrowserAutomationStatus, for browser: SupportedBrowser, clearTabs: Bool) {
        lock.lock()
        _statusByBrowser[browser] = status
        if clearTabs {
            _tabsByBrowser[browser] = nil
            _activeKeyByBrowser[browser] = nil
        }
        lock.unlock()
    }

    private static func readTabsScript(for browser: SupportedBrowser) -> String {
        if browser.isChromium {
            return """
            set recSep to ASCII character 30
            set fldSep to ASCII character 31
            set outText to ""
            tell application "\(browser.appName)"
                repeat with w in windows
                    set wid to id of w
                    set actIdx to active tab index of w
                    set tIdx to 0
                    repeat with t in tabs of w
                        set tIdx to tIdx + 1
                        set isAct to "0"
                        if tIdx = actIdx then set isAct to "1"
                        set tTitle to ""
                        try
                            set tTitle to title of t
                        end try
                        set tURL to ""
                        try
                            set tURL to URL of t
                        end try
                        set outText to outText & wid & fldSep & tIdx & fldSep & isAct & fldSep & tTitle & fldSep & tURL & recSep
                    end repeat
                end repeat
            end tell
            return outText
            """
        }
        // Safari 词典差异：`current tab`、`name`、`index of current tab`
        return """
        set recSep to ASCII character 30
        set fldSep to ASCII character 31
        set outText to ""
        tell application "Safari"
            repeat with w in windows
                set wid to id of w
                set actIdx to 0
                try
                    set actIdx to index of current tab of w
                end try
                set tIdx to 0
                repeat with t in tabs of w
                    set tIdx to tIdx + 1
                    set isAct to "0"
                    if tIdx = actIdx then set isAct to "1"
                    set tTitle to ""
                    try
                        set tTitle to name of t
                    end try
                    set tURL to ""
                    try
                        set tURL to URL of t
                    end try
                    set outText to outText & wid & fldSep & tIdx & fldSep & isAct & fldSep & tTitle & fldSep & tURL & recSep
                end repeat
            end repeat
        end tell
        return outText
        """
    }

    static func activateTabScript(
        for browser: SupportedBrowser,
        windowID: Int,
        tabIndex: Int,
        tabURL: String = ""
    ) -> String {
        let escapedURL = escapeAppleScriptString(tabURL)
        let safeIndex = max(1, tabIndex)
        if browser.isChromium {
            return """
            set targetWID to "\(windowID)"
            set targetIdx to \(safeIndex)
            set targetURL to "\(escapedURL)"
            tell application "\(browser.appName)"
                set matchedWin to missing value
                set chosenIdx to 0
                repeat with w in windows
                    if ((id of w) as text) is targetWID then
                        set matchedWin to w
                        set tabCount to count of tabs of w
                        if targetIdx ≥ 1 and targetIdx ≤ tabCount then
                            if targetURL is "" then
                                set chosenIdx to targetIdx
                            else
                                try
                                    if ((URL of tab targetIdx of w) as text) is targetURL then
                                        set chosenIdx to targetIdx
                                    end if
                                end try
                            end if
                        end if
                        if chosenIdx is 0 and targetURL is not "" then
                            set scanIdx to 0
                            repeat with t in tabs of w
                                set scanIdx to scanIdx + 1
                                try
                                    if ((URL of t) as text) is targetURL then
                                        set chosenIdx to scanIdx
                                        exit repeat
                                    end if
                                end try
                            end repeat
                        end if
                        if chosenIdx is 0 and targetIdx ≥ 1 and targetIdx ≤ tabCount then
                            set chosenIdx to targetIdx
                        end if
                        exit repeat
                    end if
                end repeat
                if matchedWin is missing value and targetURL is not "" then
                    repeat with w in windows
                        set scanIdx to 0
                        repeat with t in tabs of w
                            set scanIdx to scanIdx + 1
                            try
                                if ((URL of t) as text) is targetURL then
                                    set matchedWin to w
                                    set chosenIdx to scanIdx
                                    exit repeat
                                end if
                            end try
                        end repeat
                        if matchedWin is not missing value then exit repeat
                    end repeat
                end if
                if matchedWin is missing value or chosenIdx is 0 then
                    return "MISS"
                end if
                set active tab index of matchedWin to chosenIdx
                try
                    set minimized of matchedWin to false
                end try
                try
                    set index of matchedWin to 1
                end try
                set matchedTitle to ""
                try
                    set matchedTitle to (name of matchedWin) as text
                end try
                activate
                return "OK|" & matchedTitle
            end tell
            """
        }
        return """
        set targetWID to "\(windowID)"
        set targetIdx to \(safeIndex)
        set targetURL to "\(escapedURL)"
        tell application "Safari"
            set matchedWin to missing value
            set chosenIdx to 0
            repeat with w in windows
                if ((id of w) as text) is targetWID then
                    set matchedWin to w
                    set tabCount to count of tabs of w
                    if targetIdx ≥ 1 and targetIdx ≤ tabCount then
                        if targetURL is "" then
                            set chosenIdx to targetIdx
                        else
                            try
                                if ((URL of tab targetIdx of w) as text) is targetURL then
                                    set chosenIdx to targetIdx
                                end if
                            end try
                        end if
                    end if
                    if chosenIdx is 0 and targetURL is not "" then
                        set scanIdx to 0
                        repeat with t in tabs of w
                            set scanIdx to scanIdx + 1
                            try
                                if ((URL of t) as text) is targetURL then
                                    set chosenIdx to scanIdx
                                    exit repeat
                                end if
                            end try
                        end repeat
                    end if
                    if chosenIdx is 0 and targetIdx ≥ 1 and targetIdx ≤ tabCount then
                        set chosenIdx to targetIdx
                    end if
                    exit repeat
                end if
            end repeat
            if matchedWin is missing value and targetURL is not "" then
                repeat with w in windows
                    set scanIdx to 0
                    repeat with t in tabs of w
                        set scanIdx to scanIdx + 1
                        try
                            if ((URL of t) as text) is targetURL then
                                set matchedWin to w
                                set chosenIdx to scanIdx
                                exit repeat
                            end if
                        end try
                    end repeat
                    if matchedWin is not missing value then exit repeat
                end repeat
            end if
            if matchedWin is missing value or chosenIdx is 0 then
                return "MISS"
            end if
            set current tab of matchedWin to tab chosenIdx of matchedWin
            try
                set miniaturized of matchedWin to false
            end try
            try
                set index of matchedWin to 1
            end try
            set matchedTitle to ""
            try
                set matchedTitle to (name of matchedWin) as text
            end try
            activate
            return "OK|" & matchedTitle
        end tell
        """
    }
}
