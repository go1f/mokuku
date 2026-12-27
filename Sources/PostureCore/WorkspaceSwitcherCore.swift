import Foundation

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
        displayName: String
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

public struct ChromeTabRecord: Equatable, Sendable {
    public let windowID: Int
    public let tabIndex: Int
    public let isActive: Bool
    public let title: String
    public let url: String
    public let displayName: String

    public init(
        windowID: Int,
        tabIndex: Int,
        isActive: Bool,
        title: String,
        url: String,
        displayName: String = ""
    ) {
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
            if url.hasPrefix("chrome://") {
                return String(url.dropFirst("chrome://".count).prefix { $0 != "/" })
            }
            return ""
        }
        return h.hasPrefix("www.") ? String(h.dropFirst(4)) : h
    }

    public var mruKey: String {
        "chrome:\(windowID):\(url)"
    }
}

/// 窗口粒度 + Chrome 最近访问标签页的统一 MRU 排序与模糊搜索内核。
public struct SwitcherMRUTracker: Sendable {
    public static let chromeBundleID = "com.google.Chrome"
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

    /// 融合普通窗口与 Chrome 最近访问标签页，按「当前焦点置顶 → MRU 降序 → 原 Z-order」返回列表。
    public func buildOrderedItems(
        windows: [SwitcherItem],
        chromeTabs: [ChromeTabRecord],
        includeChromeTabs: Bool,
        activeWindowKey: String?,
        activeChromeTabKey: String?
    ) -> [SwitcherItem] {
        var combined: [(item: SwitcherItem, isCurrent: Bool, score: Double, originalOrder: Int)] = []
        var orderCounter = 0

        let mergeChrome = includeChromeTabs && !chromeTabs.isEmpty

        for win in windows {
            if mergeChrome && win.bundleID == Self.chromeBundleID {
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
            combined.append((updated, isCurrent, score, orderCounter))
            orderCounter += 1
        }

        if mergeChrome {
            var seenIDs = Set<String>()
            // 按 MRU 去重；若同窗同 URL 出现多条则追加 #tabIndex 保证 ID 唯一。
            for tab in chromeTabs {
                var itemID = tab.mruKey
                if seenIDs.contains(itemID) {
                    itemID = "\(tab.mruKey)#\(tab.tabIndex)"
                }
                seenIDs.insert(itemID)
                let score = chromeTabScores[tab.mruKey] ?? chromeTabScores[itemID] ?? 0
                let isCurrent = (activeChromeTabKey != nil && (tab.mruKey == activeChromeTabKey || itemID == activeChromeTabKey))
                let title = tab.title.trimmingCharacters(in: .whitespacesAndNewlines)
                let host = tab.host
                let subtitle = host.isEmpty ? "Chrome 标签页" : host
                let item = SwitcherItem(
                    id: itemID,
                    title: title.isEmpty ? (host.isEmpty ? tab.url : host) : title,
                    subtitle: subtitle,
                    appName: "Google Chrome",
                    bundleID: Self.chromeBundleID,
                    displayName: tab.displayName,
                    kind: .chromeTab(
                        windowID: tab.windowID,
                        tabIndex: tab.tabIndex,
                        title: title,
                        url: tab.url,
                        host: host,
                        displayName: tab.displayName
                    ),
                    lastActiveAt: score,
                    isChromeTab: true
                )
                combined.append((item, isCurrent, score, orderCounter))
                orderCounter += 1
            }
        }

        combined.sort { a, b in
            if a.isCurrent != b.isCurrent { return a.isCurrent && !b.isCurrent }
            if a.score != b.score { return a.score > b.score }
            return a.originalOrder < b.originalOrder
        }
        return combined.map(\.item)
    }

    public static func initialSelectionIndex(itemCount: Int) -> Int {
        itemCount >= 2 ? 1 : 0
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

    /// 解析以 `\u{1E}` 分隔记录、`\u{1F}` 分隔字段的 Chrome AppleScript 输出。
    /// 每条记录 5 个字段：`windowID`, `tabIndex`, `isActive(1|0)`, `title`, `url`。
    public static func parseChromeTabsOutput(_ raw: String) -> [ChromeTabRecord] {
        guard !raw.isEmpty else { return [] }
        var records: [ChromeTabRecord] = []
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
            records.append(ChromeTabRecord(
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
