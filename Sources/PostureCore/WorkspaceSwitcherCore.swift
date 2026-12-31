import Foundation

// MARK: - 多浏览器标签页适配（Chrome / Edge / Safari）

public enum SupportedBrowser: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case chrome
    case edge
    case safari

    public var bundleID: String {
        switch self {
        case .chrome: return "com.google.Chrome"
        case .edge: return "com.microsoft.edgemac"
        case .safari: return "com.apple.Safari"
        }
    }

    public var appName: String {
        switch self {
        case .chrome: return "Google Chrome"
        case .edge: return "Microsoft Edge"
        case .safari: return "Safari"
        }
    }

    public var displayName: String {
        switch self {
        case .chrome: return "Chrome"
        case .edge: return "Edge"
        case .safari: return "Safari"
        }
    }

    public var isChromium: Bool {
        switch self {
        case .chrome, .edge: return true
        case .safari: return false
        }
    }
}

// MARK: - 速切触发键模式（支持替换系统 ⌘Tab / 保留系统用 ⌥Tab / 双支持）

public enum SwitcherTriggerMode: String, CaseIterable, Codable, Equatable, Sendable {
    case commandTab
    case optionTab
    case both

    public var displayTitle: String {
        switch self {
        case .commandTab: return "⌘ Tab（替换系统切窗）"
        case .optionTab: return "⌥ Tab（保留系统 ⌘ Tab）"
        case .both: return "⌘ Tab 与 ⌥ Tab"
        }
    }

    public var badge: String {
        switch self {
        case .commandTab: return "⌘"
        case .optionTab: return "⌥"
        case .both: return "⌘ / ⌥"
        }
    }
}

// MARK: - 插件语义版本比较（支持独立热更新判断）

public enum PluginVersionCompare {
    public static func isNewer(_ remote: String, than local: String) -> Bool {
        let r = parse(remote)
        let l = parse(local)
        guard !r.isEmpty else { return false }
        let count = max(r.count, l.count)
        for i in 0..<count {
            let rv = i < r.count ? r[i] : 0
            let lv = i < l.count ? l[i] : 0
            if rv != lv { return rv > lv }
        }
        return false
    }

    private static func parse(_ version: String) -> [Int] {
        let cleaned = version
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .drop(while: { $0 == "v" || $0 == "V" })
            .prefix(while: { $0.isNumber || $0 == "." })
        guard !cleaned.isEmpty else { return [] }
        return cleaned.split(separator: ".").compactMap { Int($0) }
    }
}

// MARK: - 速切手势状态机（无脑轻按一次秒切，长按/连按才弹面板，打字粘性搜索）

public enum SwitcherGestureAction: Equatable, Sendable {
    case prepareAndArmPanel(reverse: Bool)
    case commitImmediate(reverse: Bool)
    case showPanelNow
    case step(delta: Int)
    case commitSelected
    case enterSearch(initialText: String)
    case none
}

public enum SwitcherModifierKind: String, Sendable {
    case command
    case option
}

/// 事件钩子按键会话与代次状态（纯值类型，便于确定性单测覆盖竞态与孤儿释放）。
public struct SwitcherTapSessionState: Sendable {
    public private(set) var isPanelOpen: Bool = false
    public private(set) var isHoldMode: Bool = false
    public private(set) var holdSessionActive: Bool = false
    public private(set) var activeModifier: SwitcherModifierKind = .command
    public private(set) var generation: UInt64 = 0
    private var releasedGenerations: Set<UInt64> = []
    private var lastTabDownUptime: Double = 0
    private var swallowedTabKeyDown: Bool = false

    public init() {}

    public mutating func onTriggerTabDown(modifier: SwitcherModifierKind, at uptime: Double) -> UInt64 {
        let isOrphanHold = holdSessionActive
            && activeModifier == modifier
            && !isPanelOpen
            && (uptime - lastTabDownUptime) > 1.0
        if holdSessionActive && activeModifier == modifier && !isOrphanHold {
            lastTabDownUptime = uptime
            swallowedTabKeyDown = true
            return generation
        }
        generation &+= 1
        holdSessionActive = true
        activeModifier = modifier
        releasedGenerations.remove(generation)
        lastTabDownUptime = uptime
        swallowedTabKeyDown = true
        return generation
    }

    public mutating func consumeSwallowedTabKeyUp() -> Bool {
        guard swallowedTabKeyDown else { return false }
        swallowedTabKeyDown = false
        return true
    }

    public mutating func onModifierFlagsChanged(activeModifierStillHeld: Bool) -> UInt64? {
        guard holdSessionActive, !activeModifierStillHeld else { return nil }
        return releaseCurrentSession()
    }

    public mutating func onTapDisabled(activeModifierStillHeld: Bool) -> UInt64? {
        guard holdSessionActive, !activeModifierStillHeld else { return nil }
        return releaseCurrentSession()
    }

    public mutating func setPanelState(open: Bool, holdMode: Bool, forGeneration: UInt64? = nil) {
        isPanelOpen = open
        isHoldMode = holdMode
        if !open && (forGeneration == nil || forGeneration == generation) {
            holdSessionActive = false
        }
    }

    public func isGenerationRecordedReleased(_ gen: UInt64) -> Bool {
        releasedGenerations.contains(gen)
    }

    public mutating func resetAll() {
        isPanelOpen = false
        isHoldMode = false
        holdSessionActive = false
        swallowedTabKeyDown = false
        lastTabDownUptime = 0
    }

    private mutating func releaseCurrentSession() -> UInt64 {
        holdSessionActive = false
        releasedGenerations.insert(generation)
        if releasedGenerations.count > 64 {
            releasedGenerations.removeAll(keepingCapacity: true)
            releasedGenerations.insert(generation)
        }
        return generation
    }
}

public struct SwitcherGestureMachine: Sendable {
    public enum State: Equatable, Sendable {
        case idle
        case armedNoPanel
        case panelHold
        case stickySearch
    }

    public let panelDelaySeconds: Double
    public private(set) var state: State = .idle
    private var armedAt: Double = 0
    private var armedReverse: Bool = false

    public init(panelDelaySeconds: Double = 0.12) {
        self.panelDelaySeconds = max(0.02, panelDelaySeconds)
    }

    public var isPanelVisibleState: Bool {
        state == .panelHold || state == .stickySearch
    }

    public mutating func onTriggerTab(
        reverse: Bool,
        modifierAlreadyReleased: Bool,
        at now: Double
    ) -> SwitcherGestureAction {
        switch state {
        case .idle:
            if modifierAlreadyReleased {
                // 轻按瞬间修饰键已松开：零闪烁直接秒切回上一个窗口/标签页！
                state = .idle
                return .commitImmediate(reverse: reverse)
            }
            state = .armedNoPanel
            armedAt = now
            armedReverse = reverse
            return .prepareAndArmPanel(reverse: reverse)

        case .armedNoPanel:
            // 在 120ms 缓冲期内再次按 Tab：立刻展开面板并再步进一项
            state = .panelHold
            return .step(delta: reverse ? -1 : 1)

        case .panelHold, .stickySearch:
            return .step(delta: reverse ? -1 : 1)
        }
    }

    public mutating func onPanelGraceElapsed(at now: Double) -> SwitcherGestureAction {
        guard state == .armedNoPanel, (now - armedAt) >= panelDelaySeconds else {
            return .none
        }
        state = .panelHold
        return .showPanelNow
    }

    public mutating func onModifierReleased(at now: Double) -> SwitcherGestureAction {
        switch state {
        case .armedNoPanel, .panelHold:
            state = .idle
            return .commitSelected
        case .stickySearch, .idle:
            return .none
        }
    }

    public mutating func onTypeToSearch(_ text: String) -> SwitcherGestureAction {
        switch state {
        case .armedNoPanel, .panelHold:
            state = .stickySearch
            return .enterSearch(initialText: text)
        case .stickySearch:
            return .enterSearch(initialText: text)
        case .idle:
            return .none
        }
    }

    public mutating func enterStickySearchDirectly() {
        state = .stickySearch
    }

    public mutating func reset() {
        state = .idle
        armedAt = 0
        armedReverse = false
    }
}

// MARK: - 速切条目模型

public enum SwitcherItemKind: Equatable, Sendable {
    case window(
        pid: Int32,
        windowNumber: UInt32,
        bundleID: String,
        appName: String,
        title: String,
        displayName: String,
        isMinimized: Bool
    )
    case chromeTab(
        windowID: Int,
        tabIndex: Int,
        title: String,
        url: String,
        host: String,
        displayName: String,
        browser: SupportedBrowser
    )
}

public struct SwitcherItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let subtitle: String
    public let appName: String
    public let bundleID: String
    public let displayName: String
    public let kind: SwitcherItemKind
    public let lastActiveAt: Double
    public let isChromeTab: Bool

    public var isBrowserTab: Bool { isChromeTab }

    public init(
        id: String,
        title: String,
        subtitle: String,
        appName: String,
        bundleID: String,
        displayName: String,
        kind: SwitcherItemKind,
        lastActiveAt: Double = 0,
        isChromeTab: Bool = false
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.appName = appName
        self.bundleID = bundleID
        self.displayName = displayName
        self.kind = kind
        self.lastActiveAt = lastActiveAt
        self.isChromeTab = isChromeTab
    }
}

public typealias BrowserTabRecord = ChromeTabRecord

public struct ChromeTabRecord: Equatable, Sendable {
    public let browser: SupportedBrowser
    public let windowID: Int
    public let tabIndex: Int
    public let isActive: Bool
    public let title: String
    public let url: String
    public let displayName: String

    public init(
        browser: SupportedBrowser = .chrome,
        windowID: Int,
        tabIndex: Int,
        isActive: Bool,
        title: String,
        url: String,
        displayName: String = ""
    ) {
        self.browser = browser
        self.windowID = windowID
        self.tabIndex = tabIndex
        self.isActive = isActive
        self.title = title
        self.url = url
        self.displayName = displayName
    }

    public var host: String {
        guard let components = URLComponents(string: url),
              let h = components.host, !h.isEmpty else {
            for scheme in ["chrome://", "edge://", "favorites://"] {
                if url.hasPrefix(scheme) {
                    return String(url.dropFirst(scheme.count).prefix { $0 != "/" })
                }
            }
            return ""
        }
        return h.hasPrefix("www.") ? String(h.dropFirst(4)) : h
    }

    public var mruKey: String {
        "\(browser.rawValue):\(windowID):\(url)"
    }
}

/// 窗口粒度 + 多浏览器（Chrome / Edge / Safari）最近访问标签页的统一 MRU 排序与模糊搜索内核。
public struct SwitcherMRUTracker: Sendable {
    public static let chromeBundleID = SupportedBrowser.chrome.bundleID
    public let maxEntries: Int
    private var windowScores: [String: Double] = [:]
    private var chromeTabScores: [String: Double] = [:]

    public init(maxEntries: Int = 300) {
        self.maxEntries = max(10, maxEntries)
    }

    public mutating func recordWindowFocus(key: String, at timestamp: Double) {
        guard !key.isEmpty else { return }
        windowScores[key] = timestamp
        trim(&windowScores)
    }

    public mutating func recordChromeTabFocus(key: String, at timestamp: Double) {
        guard !key.isEmpty else { return }
        chromeTabScores[key] = timestamp
        trim(&chromeTabScores)
    }

    public func scoreForWindow(key: String) -> Double {
        windowScores[key] ?? 0
    }

    public func scoreForChromeTab(key: String) -> Double {
        chromeTabScores[key] ?? 0
    }

    private func trim(_ dict: inout [String: Double]) {
        guard dict.count > maxEntries else { return }
        let sorted = dict.sorted { $0.value > $1.value }.prefix(maxEntries)
        dict = Dictionary(uniqueKeysWithValues: sorted.map { ($0.key, $0.value) })
    }

    /// 兼容旧签名（仅 Chrome）。
    public func buildOrderedItems(
        windows: [SwitcherItem],
        chromeTabs: [ChromeTabRecord],
        includeChromeTabs: Bool,
        activeWindowKey: String?,
        activeChromeTabKey: String?
    ) -> [SwitcherItem] {
        let enabled: Set<SupportedBrowser> = includeChromeTabs ? [.chrome] : []
        let activeKeys: [SupportedBrowser: String] = activeChromeTabKey.map { [.chrome: $0] } ?? [:]
        return buildOrderedItems(
            windows: windows,
            browserTabs: chromeTabs,
            enabledBrowsers: enabled,
            activeWindowKey: activeWindowKey,
            activeBrowserTabKeys: activeKeys
        )
    }

    /// 多浏览器融合排序：「当前焦点置顶 → MRU 降序 → 原 Z-order」。
    /// 仅当某浏览器已启用 **且实际返回了标签页** 时才折叠它的原生窗口条目，未授权/未读到标签页时保留原生窗口条目。
    public func buildOrderedItems(
        windows: [SwitcherItem],
        browserTabs: [BrowserTabRecord],
        enabledBrowsers: Set<SupportedBrowser>,
        activeWindowKey: String?,
        activeBrowserTabKeys: [SupportedBrowser: String],
        activeAppBundleID: String? = nil
    ) -> [SwitcherItem] {
        var combined: [(item: SwitcherItem, isCurrent: Bool, score: Double, isActiveTab: Bool, originalOrder: Int)] = []
        var orderCounter = 0

        let activeMergedBrowsers = Set(
            browserTabs
                .filter { enabledBrowsers.contains($0.browser) }
                .map(\.browser)
        )
        let mergedBundleIDs = Set(activeMergedBrowsers.map(\.bundleID))
        let resolvedFrontBundleID = activeAppBundleID ?? activeWindowKey.flatMap { key in
            windows.first(where: { $0.id == key })?.bundleID
        }

        for win in windows {
            if mergedBundleIDs.contains(win.bundleID) {
                continue
            }
            let score = windowScores[win.id] ?? win.lastActiveAt
            let isCurrent = (activeWindowKey != nil && win.id == activeWindowKey)
            let updated = SwitcherItem(
                id: win.id,
                title: win.title,
                subtitle: win.subtitle,
                appName: win.appName,
                bundleID: win.bundleID,
                displayName: win.displayName,
                kind: win.kind,
                lastActiveAt: score,
                isChromeTab: false
            )
            combined.append((updated, isCurrent, score, false, orderCounter))
            orderCounter += 1
        }

        if !activeMergedBrowsers.isEmpty {
            var seenIDs = Set<String>()
            for tab in browserTabs where activeMergedBrowsers.contains(tab.browser) {
                var itemID = tab.mruKey
                if seenIDs.contains(itemID) {
                    itemID = "\(tab.mruKey)#\(tab.tabIndex)"
                }
                seenIDs.insert(itemID)
                let score = chromeTabScores[tab.mruKey] ?? chromeTabScores[itemID] ?? 0
                let activeKeyForBrowser = activeBrowserTabKeys[tab.browser]
                let browserIsFrontmost: Bool = {
                    if let resolvedFrontBundleID {
                        return resolvedFrontBundleID == tab.browser.bundleID
                    }
                    return activeWindowKey == nil
                }()
                let isCurrent = browserIsFrontmost && activeKeyForBrowser != nil &&
                    (tab.mruKey == activeKeyForBrowser || itemID == activeKeyForBrowser)
                let title = tab.title.trimmingCharacters(in: .whitespacesAndNewlines)
                let host = tab.host
                let subtitle = host.isEmpty
                    ? "\(tab.browser.displayName) 标签页"
                    : "\(tab.browser.displayName) · \(host)"
                let item = SwitcherItem(
                    id: itemID,
                    title: title.isEmpty ? (host.isEmpty ? tab.url : host) : title,
                    subtitle: subtitle,
                    appName: tab.browser.appName,
                    bundleID: tab.browser.bundleID,
                    displayName: tab.displayName,
                    kind: .chromeTab(
                        windowID: tab.windowID,
                        tabIndex: tab.tabIndex,
                        title: title,
                        url: tab.url,
                        host: host,
                        displayName: tab.displayName,
                        browser: tab.browser
                    ),
                    lastActiveAt: score,
                    isChromeTab: true
                )
                combined.append((item, isCurrent, score, tab.isActive, orderCounter))
                orderCounter += 1
            }
        }

        if !combined.contains(where: \.isCurrent), let frontBundle = resolvedFrontBundleID {
            if mergedBundleIDs.contains(frontBundle) {
                let candidateIdx = combined.indices
                    .filter { combined[$0].item.bundleID == frontBundle }
                    .max { a, b in
                        let ea = combined[a]
                        let eb = combined[b]
                        if ea.isActiveTab != eb.isActiveTab { return !ea.isActiveTab && eb.isActiveTab }
                        if ea.score != eb.score { return ea.score < eb.score }
                        return ea.originalOrder > eb.originalOrder
                    }
                if let candidateIdx {
                    combined[candidateIdx].isCurrent = true
                }
            } else {
                let candidateIdx = combined.indices
                    .filter { combined[$0].item.bundleID == frontBundle }
                    .max { a, b in
                        let ea = combined[a]
                        let eb = combined[b]
                        if ea.score != eb.score { return ea.score < eb.score }
                        return ea.originalOrder > eb.originalOrder
                    }
                if let candidateIdx {
                    combined[candidateIdx].isCurrent = true
                }
            }
        }

        combined.sort { a, b in
            if a.isCurrent != b.isCurrent { return a.isCurrent && !b.isCurrent }
            if a.score != b.score { return a.score > b.score }
            if a.score == 0 && a.item.isChromeTab && b.item.isChromeTab && a.isActiveTab != b.isActiveTab {
                return a.isActiveTab && !b.isActiveTab
            }
            return a.originalOrder < b.originalOrder
        }
        return combined.map(\.item)
    }

    /// 限制浏览态中浏览器标签页的展示数量（默认最近 3 个），避免标签页过多淹没其它应用；打字搜索仍检索全量列表。
    public static func capBrowserTabs(_ items: [SwitcherItem], maxTotal: Int = 3) -> [SwitcherItem] {
        guard maxTotal >= 0 else { return items }
        var keptTabs = 0
        var result: [SwitcherItem] = []
        result.reserveCapacity(items.count)
        for item in items {
            if item.isChromeTab {
                guard keptTabs < maxTotal else { continue }
                keptTabs += 1
            }
            result.append(item)
        }
        return result
    }

    public static func initialSelectionIndex(itemCount: Int) -> Int {
        itemCount >= 2 ? 1 : 0
    }

    public static func initialSelectionIndex(
        items: [SwitcherItem],
        activeWindowKey: String?,
        activeAppBundleID: String?
    ) -> Int {
        guard items.count > 1 else { return 0 }
        let first = items[0]
        if let activeWindowKey, first.id == activeWindowKey {
            return 1
        }
        if let activeAppBundleID, first.bundleID == activeAppBundleID {
            return 1
        }
        return 0
    }

    /// 空白分词模糊搜索：支持子串命中（加权）与子序列命中，按匹配分 + 原 MRU 顺序排序。
    public static func filter(items: [SwitcherItem], query: String) -> [SwitcherItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return items }
        let tokens = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty else { return items }

        var scored: [(item: SwitcherItem, matchScore: Int, index: Int)] = []
        for (idx, item) in items.enumerated() {
            let title = item.title.lowercased()
            let app = item.appName.lowercased()
            let sub = item.subtitle.lowercased()
            var total = 0
            var matchedAll = true

            for token in tokens {
                if title.hasPrefix(token) {
                    total += 120
                } else if title.contains(token) {
                    total += 80
                } else if app.hasPrefix(token) {
                    total += 70
                } else if app.contains(token) {
                    total += 55
                } else if sub.contains(token) {
                    total += 45
                } else if isSubsequence(token, of: "\(title) \(app) \(sub)") {
                    total += 20
                } else {
                    matchedAll = false
                    break
                }
            }

            if matchedAll {
                scored.append((item, total, idx))
            }
        }

        scored.sort { a, b in
            if a.matchScore != b.matchScore { return a.matchScore > b.matchScore }
            return a.index < b.index
        }
        return scored.map(\.item)
    }

    private static func isSubsequence(_ needle: String, of haystack: String) -> Bool {
        var ni = needle.startIndex
        var hi = haystack.startIndex
        while ni < needle.endIndex && hi < haystack.endIndex {
            if needle[ni] == haystack[hi] {
                ni = needle.index(after: ni)
            }
            hi = haystack.index(after: hi)
        }
        return ni == needle.endIndex
    }

    public static func parseChromeTabsOutput(_ raw: String) -> [ChromeTabRecord] {
        parseBrowserTabsOutput(raw, browser: .chrome)
    }

    /// 解析以 `\u{1E}` 分隔记录、`\u{1F}` 分隔字段的浏览器 AppleScript 输出。
    /// 每条记录 5 个字段：`windowID`, `tabIndex`, `isActive(1|0)`, `title`, `url`。
    public static func parseBrowserTabsOutput(_ raw: String, browser: SupportedBrowser) -> [BrowserTabRecord] {
        guard !raw.isEmpty else { return [] }
        var records: [BrowserTabRecord] = []
        for chunk in raw.split(separator: "\u{1E}", omittingEmptySubsequences: true) {
            let parts = chunk.split(separator: "\u{1F}", maxSplits: 4, omittingEmptySubsequences: false)
            guard parts.count == 5,
                  let windowID = Int(parts[0].trimmingCharacters(in: .whitespacesAndNewlines)),
                  let tabIndex = Int(parts[1].trimmingCharacters(in: .whitespacesAndNewlines)) else {
                continue
            }
            let activeRaw = parts[2].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let isActive = activeRaw == "1" || activeRaw == "true"
            let title = String(parts[3]).replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
            let url = String(parts[4]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !url.isEmpty else { continue }
            records.append(BrowserTabRecord(
                browser: browser,
                windowID: windowID,
                tabIndex: tabIndex,
                isActive: isActive,
                title: title,
                url: url
            ))
        }
        return records
    }
}
