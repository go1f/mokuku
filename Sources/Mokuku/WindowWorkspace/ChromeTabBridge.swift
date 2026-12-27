import AppKit
import Foundation
import PostureCore

enum ChromeAutomationStatus: Equatable, Sendable {
    case idle
    case authorized
    case denied
    case chromeNotRunning

    var description: String {
        switch self {
        case .idle: return "未检查"
        case .authorized: return "已授权"
        case .denied: return "未授权（请在系统设置 → 隐私与安全性 → 自动化 中允许 Mokuku 控制 Google Chrome）"
        case .chromeNotRunning: return "Chrome 未运行"
        }
    }
}

/// 异步 Google Chrome 标签页桥接器：
/// - 所有 AppleScript 均在独立串行队列执行，绝不阻塞主线程；
/// - 使用 ASCII `\u{1E}` / `\u{1F}` 分隔符避免标题含逗号/换行导致解析错位；
/// - 严格遵守测试开关：测试模式下永不调用 AppleScript。
final class ChromeTabBridge: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.kojyufu.mokuku.chrome-tabs", qos: .userInitiated)
    private let lock = NSLock()
    private var _cachedTabs: [ChromeTabRecord] = []
    private var _activeTabKey: String?
    private var _status: ChromeAutomationStatus = .idle

    var cachedTabs: [ChromeTabRecord] {
        lock.lock()
        defer { lock.unlock() }
        return _cachedTabs
    }

    var activeTabKey: String? {
        lock.lock()
        defer { lock.unlock() }
        return _activeTabKey
    }

    var status: ChromeAutomationStatus {
        lock.lock()
        defer { lock.unlock() }
        return _status
    }

    static func isChromeRunning() -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: SwitcherMRUTracker.chromeBundleID)
            .filter { !$0.isTerminated }
            .isEmpty
    }

    func clearCache() {
        lock.lock()
        _cachedTabs = []
        _activeTabKey = nil
        lock.unlock()
    }

    func refresh(completion: @escaping @Sendable ([ChromeTabRecord], String?, ChromeAutomationStatus) -> Void) {
        if WindowWorkspaceExtension.disableSystemHooksForTesting {
            completion([], nil, .idle)
            return
        }
        guard Self.isChromeRunning() else {
            lock.lock()
            _cachedTabs = []
            _activeTabKey = nil
            _status = .chromeNotRunning
            lock.unlock()
            completion([], nil, .chromeNotRunning)
            return
        }

        queue.async { [weak self] in
            guard let self else { return }
            let scriptSource = """
            set recSep to ASCII character 30
            set fldSep to ASCII character 31
            set outText to ""
            tell application "Google Chrome"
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

            var errorDict: NSDictionary?
            let script = NSAppleScript(source: scriptSource)
            let result = script?.executeAndReturnError(&errorDict)

            if let errorDict {
                let code = (errorDict[NSAppleScript.errorNumber] as? NSNumber)?.intValue ?? 0
                let newStatus: ChromeAutomationStatus = (code == -1743 || code == -1744) ? .denied : .idle
                self.lock.lock()
                self._status = newStatus
                if newStatus == .denied {
                    self._cachedTabs = []
                    self._activeTabKey = nil
                }
                let cached = self._cachedTabs
                let activeKey = self._activeTabKey
                self.lock.unlock()
                completion(cached, activeKey, newStatus)
                return
            }

            let raw = result?.stringValue ?? ""
            let parsed = SwitcherMRUTracker.parseChromeTabsOutput(raw)
            let activeKey = parsed.first(where: { $0.isActive })?.mruKey

            self.lock.lock()
            self._cachedTabs = parsed
            self._activeTabKey = activeKey
            self._status = .authorized
            self.lock.unlock()
            completion(parsed, activeKey, .authorized)
        }
    }

    func activateTab(windowID: Int, tabIndex: Int) {
        if WindowWorkspaceExtension.disableSystemHooksForTesting { return }
        guard Self.isChromeRunning() else { return }

        queue.async {
            let scriptSource = """
            tell application "Google Chrome"
                activate
                repeat with w in windows
                    if (id of w) is \(windowID) then
                        set active tab index of w to \(tabIndex)
                        set index of w to 1
                        exit repeat
                    end if
                end repeat
            end tell
            """
            var errorDict: NSDictionary?
            NSAppleScript(source: scriptSource)?.executeAndReturnError(&errorDict)
        }
    }
}
