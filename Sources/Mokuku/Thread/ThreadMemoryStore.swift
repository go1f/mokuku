import Darwin
import Foundation

// MARK: - 忙碌主线记忆 & 省流分应用窗口规则

/// 墨咕长期记住的「用户正在忙碌的主线」摘要，仅存本地，用于跨会话理解上下文。
enum MainlineUpdateKind: Sendable {
    /// 用户真实独立切入该主线一次（计入 distinctEpisodes）
    case episodeStart
    /// 活跃心跳/切窗/离座/退出时的时长增量结账（不递增 distinctEpisodes）
    case durationHeartbeat
    /// 大模型异步润色或补充摘要/关键词（只递增 semanticUpdates，绝不虚增进入次数）
    case semanticPolish
}

struct MainlineMemory: Codable, Equatable, Identifiable, Sendable {
    let id: String
    var shortTitle: String
    var summary: String
    var apps: [String]
    var keywords: [String]
    var totalFocusSeconds: Double
    var sessionHits: Int
    var distinctEpisodes: Int
    var semanticUpdates: Int
    var lastActiveAt: Date
    var confidence: Double

    enum CodingKeys: String, CodingKey {
        case id
        case shortTitle
        case summary
        case apps
        case keywords
        case totalFocusSeconds
        case sessionHits
        case distinctEpisodes
        case semanticUpdates
        case lastActiveAt
        case confidence
    }

    init(
        id: String = UUID().uuidString,
        shortTitle: String,
        summary: String = "",
        apps: [String] = [],
        keywords: [String] = [],
        totalFocusSeconds: Double = 0,
        sessionHits: Int = 1,
        distinctEpisodes: Int? = nil,
        semanticUpdates: Int = 0,
        lastActiveAt: Date = Date(),
        confidence: Double = 0.75
    ) {
        self.id = id
        self.shortTitle = shortTitle
        self.summary = summary
        self.apps = apps
        self.keywords = keywords
        self.totalFocusSeconds = totalFocusSeconds
        self.sessionHits = sessionHits
        self.distinctEpisodes = max(0, distinctEpisodes ?? sessionHits)
        self.semanticUpdates = max(0, semanticUpdates)
        self.lastActiveAt = lastActiveAt
        self.confidence = confidence
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.shortTitle = try c.decode(String.self, forKey: .shortTitle)
        self.summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        self.apps = try c.decodeIfPresent([String].self, forKey: .apps) ?? []
        self.keywords = try c.decodeIfPresent([String].self, forKey: .keywords) ?? []
        self.totalFocusSeconds = try c.decodeIfPresent(Double.self, forKey: .totalFocusSeconds) ?? 0
        let decodedHits = try c.decodeIfPresent(Int.self, forKey: .sessionHits) ?? 1
        self.sessionHits = max(0, decodedHits)
        self.distinctEpisodes = max(0, try c.decodeIfPresent(Int.self, forKey: .distinctEpisodes) ?? decodedHits)
        self.semanticUpdates = max(0, try c.decodeIfPresent(Int.self, forKey: .semanticUpdates) ?? 0)
        self.lastActiveAt = try c.decodeIfPresent(Date.self, forKey: .lastActiveAt) ?? Date()
        self.confidence = try c.decodeIfPresent(Double.self, forKey: .confidence) ?? 0.75
    }
}

/// 分应用本地窗口规则匹配后的结构化结果。
struct AppliedRuleResult: Equatable, Sendable {
    let cleanedTitle: String
    let shouldIgnore: Bool
    let ruleID: String
    let confidence: Double
}

/// 由大模型提炼并沉淀到本机的「省流分应用窗口识别规则」。
struct AppRecognitionRule: Codable, Equatable, Identifiable, Sendable {
    enum PreferredSource: String, Codable, CaseIterable, Sendable {
        case windowTitle
        case section
        case documentHint
        case webHostHint
        case firstClue
    }

    let id: String
    var appName: String
    var bundleID: String?
    var stripSuffixes: [String]
    var stripPrefixes: [String]
    var preferredSource: PreferredSource
    var ignoreTitles: [String]
    var rationale: String
    var confidence: Double
    var learnedCount: Int
    var updatedAt: Date
    var enabled: Bool

    static func canonicalID(bundleID: String?, appName: String) -> String {
        if let bundle = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines), !bundle.isEmpty {
            return bundle.lowercased()
        }
        return appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    init(
        id: String? = nil,
        appName: String,
        bundleID: String? = nil,
        stripSuffixes: [String] = [],
        stripPrefixes: [String] = [],
        preferredSource: PreferredSource = .windowTitle,
        ignoreTitles: [String] = [],
        rationale: String = "",
        confidence: Double = 0.75,
        learnedCount: Int = 1,
        updatedAt: Date = Date(),
        enabled: Bool = true
    ) {
        let trimmedBundle = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBundle = (trimmedBundle?.isEmpty == false) ? trimmedBundle : nil
        let cleanApp = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitID = id?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let explicitID, !explicitID.isEmpty {
            self.id = explicitID.lowercased()
        } else {
            self.id = Self.canonicalID(bundleID: cleanBundle, appName: cleanApp)
        }
        self.appName = cleanApp
        self.bundleID = cleanBundle
        self.stripSuffixes = stripSuffixes
        self.stripPrefixes = stripPrefixes
        self.preferredSource = preferredSource
        self.ignoreTitles = ignoreTitles
        self.rationale = rationale
        self.confidence = min(1.0, max(0.0, confidence))
        self.learnedCount = max(1, learnedCount)
        self.updatedAt = updatedAt
        self.enabled = enabled
    }

    /// 纯本地毫秒级规则执行：按首选字段取源文本，剥离前后缀，判断忽略列表并返回干净主题。
    func apply(to signal: ContextSignal) -> AppliedRuleResult? {
        guard enabled, !signal.isSensitive, !signal.isTransientDialog else {
            return nil
        }
        guard matches(signal: signal) else {
            return nil
        }

        let rawSource: String
        switch preferredSource {
        case .windowTitle:
            rawSource = signal.windowTitle
        case .section:
            rawSource = signal.section
        case .documentHint:
            rawSource = signal.documentHint
        case .webHostHint:
            rawSource = signal.webHostHint
        case .firstClue:
            rawSource = signal.clues.first ?? ""
        }

        var working = Self.collapseWhitespace(rawSource)
        guard !working.isEmpty else { return nil }

        if Self.matchesIgnored(working, ignoreTitles: ignoreTitles) {
            return AppliedRuleResult(
                cleanedTitle: "",
                shouldIgnore: true,
                ruleID: id,
                confidence: confidence
            )
        }

        let sortedPrefixes = stripPrefixes
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .sorted { $0.count > $1.count }

        let sortedSuffixes = stripSuffixes
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .sorted { $0.count > $1.count }

        var strippedAny = false
        let boundarySeparators = CharacterSet(charactersIn: " \t\n\r-—–|·:：")

        for _ in 0..<3 {
            var changed = false
            for prefix in sortedPrefixes {
                if working.lowercased().hasPrefix(prefix.lowercased()) {
                    working = String(working.dropFirst(prefix.count))
                        .trimmingCharacters(in: boundarySeparators)
                    changed = true
                    strippedAny = true
                    break
                }
            }
            if !changed { break }
        }

        for _ in 0..<3 {
            var changed = false
            for suffix in sortedSuffixes {
                if working.lowercased().hasSuffix(suffix.lowercased()) {
                    working = String(working.dropLast(suffix.count))
                        .trimmingCharacters(in: boundarySeparators)
                    changed = true
                    strippedAny = true
                    break
                }
            }
            if !changed { break }
        }

        working = Self.collapseWhitespace(working)
        if working.isEmpty {
            return strippedAny
                ? AppliedRuleResult(cleanedTitle: "", shouldIgnore: true, ruleID: id, confidence: confidence)
                : nil
        }

        if Self.matchesIgnored(working, ignoreTitles: ignoreTitles) {
            return AppliedRuleResult(
                cleanedTitle: "",
                shouldIgnore: true,
                ruleID: id,
                confidence: confidence
            )
        }

        let clipped = String(working.prefix(64)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clipped.isEmpty else { return nil }

        return AppliedRuleResult(
            cleanedTitle: clipped,
            shouldIgnore: false,
            ruleID: id,
            confidence: confidence
        )
    }

    func matches(signal: ContextSignal) -> Bool {
        let signalBundle = signal.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let signalApp = signal.appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let ruleBundle = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let ruleApp = appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if !ruleBundle.isEmpty && !signalBundle.isEmpty {
            return ruleBundle == signalBundle
        }
        if !signalBundle.isEmpty && id == signalBundle {
            return true
        }
        if !ruleApp.isEmpty && !signalApp.isEmpty && ruleApp == signalApp {
            return true
        }
        if !signalApp.isEmpty && id == signalApp {
            return true
        }
        return false
    }

    private static func matchesIgnored(_ text: String, ignoreTitles: [String]) -> Bool {
        let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        return ignoreTitles.contains {
            let target = $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !target.isEmpty && lower == target
        }
    }

    private static func collapseWhitespace(_ raw: String) -> String {
        let normalizedScalars = raw.unicodeScalars.compactMap { scalar -> UnicodeScalar? in
            if scalar == "\t" || scalar == "\n" || scalar == "\r" {
                return " "
            }
            if scalar.properties.generalCategory == .format ||
               scalar.properties.generalCategory == .control {
                return nil
            }
            return scalar
        }
        return String(String.UnicodeScalarView(normalizedScalars))
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// 记忆库快照，供 UI 与语义层只读消费。
struct ThreadMemorySnapshot: Codable, Equatable, Sendable {
    let mainlines: [MainlineMemory]
    let appRules: [AppRecognitionRule]
    let localRuleHits: Int
    let estimatedTokensSaved: Int

    init(
        mainlines: [MainlineMemory] = [],
        appRules: [AppRecognitionRule] = [],
        localRuleHits: Int = 0,
        estimatedTokensSaved: Int = 0
    ) {
        self.mainlines = mainlines
        self.appRules = appRules
        self.localRuleHits = localRuleHits
        self.estimatedTokensSaved = estimatedTokensSaved
    }

    static let empty = ThreadMemorySnapshot()
}

// MARK: - 本地持久化记忆库

actor ThreadMemoryStore {
    private static let maxMainlines = 16
    private static let maxAppRules = 40
    private static let minRuleConfidence = 0.55
    private static let staleWindowSeconds: TimeInterval = 14 * 24 * 60 * 60
    private static let tokensSavedPerLocalHit = 220
    private static let maxRuleTerms = 12

    private struct PersistedState: Codable {
        var schemaVersion: Int = 1
        var mainlines: [MainlineMemory] = []
        var appRules: [AppRecognitionRule] = []
        var localRuleHits: Int = 0
        var estimatedTokensSaved: Int = 0
    }

    private let storageURL: URL
    private var mainlines: [MainlineMemory] = []
    private var appRules: [AppRecognitionRule] = []
    private var localRuleHits: Int = 0
    private var estimatedTokensSaved: Int = 0

    static func defaultStorageURL() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Mokuku", isDirectory: true)
            .appendingPathComponent("thread-memory.json", isDirectory: false)
    }

    private static let systemNoiseAppNames: [String] = [
        "活动监视器", "activity monitor",
        "系统设置", "system settings",
        "系统偏好设置", "system preferences",
        "控制台", "console",
        "磁盘工具", "disk utility",
        "强制退出", "force quit",
        "系统信息", "system information",
        "通知中心", "notification center",
        "raycast", "spotlight"
    ]

    static func isSystemNoiseMemory(_ text: String) -> Bool {
        let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        if ContextEventSource.isSystemAlertNoise(lower) {
            return true
        }
        return systemNoiseAppNames.contains { lower == $0 || lower.contains($0) }
    }

    init(storageURL: URL? = nil) {
        let resolvedURL = storageURL ?? Self.defaultStorageURL()
        self.storageURL = resolvedURL
        if let state = Self.loadState(from: resolvedURL) {
            let cleanedMainlines = state.mainlines.filter {
                !Self.isSystemNoiseMemory($0.shortTitle) && !Self.isSystemNoiseMemory($0.summary)
            }
            let cleanedRules = state.appRules.filter {
                !Self.isSystemNoiseMemory($0.appName) && !Self.isSystemNoiseMemory($0.bundleID ?? "")
            }
            self.mainlines = cleanedMainlines
            self.appRules = cleanedRules
            self.localRuleHits = max(0, state.localRuleHits)
            self.estimatedTokensSaved = max(0, state.estimatedTokensSaved)
            // 升级后若检测到历史脏记忆（如「内存占用高」/「活动监视器」），立即自动净化落盘。
            if cleanedMainlines.count != state.mainlines.count || cleanedRules.count != state.appRules.count {
                let sanitizedState = PersistedState(
                    schemaVersion: 1,
                    mainlines: cleanedMainlines,
                    appRules: cleanedRules,
                    localRuleHits: max(0, state.localRuleHits),
                    estimatedTokensSaved: max(0, state.estimatedTokensSaved)
                )
                Self.persistState(sanitizedState, to: resolvedURL)
            }
        }
    }

    func snapshot() -> ThreadMemorySnapshot {
        ThreadMemorySnapshot(
            mainlines: mainlines,
            appRules: appRules,
            localRuleHits: localRuleHits,
            estimatedTokensSaved: estimatedTokensSaved
        )
    }

    func upsertMainline(
        shortTitle: String,
        summary: String,
        app: String,
        keywords: [String],
        focusSecondsDelta: Double,
        confidence: Double,
        updateKind: MainlineUpdateKind = .episodeStart,
        now: Date = Date()
    ) {
        let cleanTitle = Self.cleanText(shortTitle, maxLength: 28)
        guard !cleanTitle.isEmpty,
              !ContextEventSource.isSensitiveText(cleanTitle),
              !Self.isSystemNoiseMemory(cleanTitle) else { return }

        let cleanSummary = (ContextEventSource.isSensitiveText(summary) || Self.isSystemNoiseMemory(summary))
            ? ""
            : Self.cleanText(summary, maxLength: 140)
        if !summary.isEmpty && Self.isSystemNoiseMemory(summary) {
            return
        }
        let cleanApp = Self.cleanText(app, maxLength: 40)
        let cleanKeywords = Self.cleanTermList(keywords, maxItems: 12, maxLength: 24)
            .filter { !ContextEventSource.isSensitiveText($0) }
        let delta = max(0, focusSecondsDelta)
        let clampedConfidence = min(1.0, max(0.0, confidence))

        if let idx = findMatchingMainlineIndex(shortTitle: cleanTitle, keywords: cleanKeywords) {
            var existing = mainlines[idx]
            if updateKind != .durationHeartbeat {
                if clampedConfidence >= existing.confidence {
                    existing.shortTitle = cleanTitle
                }
                if !cleanSummary.isEmpty {
                    existing.summary = cleanSummary
                }
                if !cleanApp.isEmpty {
                    existing.apps = Self.mergeUnique(existing.apps, [cleanApp], maxItems: 6)
                }
                existing.keywords = Self.mergeUnique(existing.keywords, cleanKeywords, maxItems: 12)
                existing.confidence = min(1.0, max(existing.confidence, clampedConfidence) + (updateKind == .episodeStart ? 0.02 : 0.01))
            } else if !cleanApp.isEmpty {
                existing.apps = Self.mergeUnique(existing.apps, [cleanApp], maxItems: 6)
            }
            existing.totalFocusSeconds += delta
            existing.lastActiveAt = max(existing.lastActiveAt, now)
            switch updateKind {
            case .episodeStart:
                existing.distinctEpisodes += 1
                existing.sessionHits += 1
            case .durationHeartbeat:
                break
            case .semanticPolish:
                existing.semanticUpdates += 1
            }
            mainlines[idx] = existing
        } else {
            if updateKind == .durationHeartbeat && delta < 20 {
                return
            }
            let item = MainlineMemory(
                id: UUID().uuidString,
                shortTitle: cleanTitle,
                summary: cleanSummary,
                apps: cleanApp.isEmpty ? [] : [cleanApp],
                keywords: cleanKeywords,
                totalFocusSeconds: delta,
                sessionHits: 1,
                distinctEpisodes: 1,
                semanticUpdates: updateKind == .semanticPolish ? 1 : 0,
                lastActiveAt: now,
                confidence: clampedConfidence
            )
            mainlines.append(item)
        }

        pruneAndCapMainlines(now: now)
        persist()
    }

    func upsertAppRule(_ rule: AppRecognitionRule) {
        guard rule.confidence >= Self.minRuleConfidence else { return }
        guard !rule.id.isEmpty, !rule.appName.isEmpty else { return }
        guard !ContextEventSource.isSensitiveApp(bundleID: rule.bundleID, appName: rule.appName) else {
            return
        }

        let cleanSuffixes = Self.cleanAffixList(rule.stripSuffixes, maxItems: Self.maxRuleTerms, maxLength: 40)
            .filter { !ContextEventSource.isSensitiveText($0) }
        let cleanPrefixes = Self.cleanAffixList(rule.stripPrefixes, maxItems: Self.maxRuleTerms, maxLength: 40)
            .filter { !ContextEventSource.isSensitiveText($0) }
        let cleanIgnores = Self.cleanTermList(rule.ignoreTitles, maxItems: Self.maxRuleTerms, maxLength: 40)
            .filter { !ContextEventSource.isSensitiveText($0) }
        let cleanRationale = ContextEventSource.isSensitiveText(rule.rationale)
            ? ""
            : Self.cleanText(rule.rationale, maxLength: 120)

        let canonicalID = AppRecognitionRule.canonicalID(bundleID: rule.bundleID, appName: rule.appName)

        if let idx = appRules.firstIndex(where: {
            $0.id == canonicalID ||
            $0.id == rule.id ||
            ($0.bundleID != nil && rule.bundleID != nil && $0.bundleID?.lowercased() == rule.bundleID?.lowercased())
        }) {
            var existing = appRules[idx]
            if existing.bundleID == nil, let b = rule.bundleID, !b.isEmpty {
                existing.bundleID = b
            }
            existing.stripSuffixes = Self.mergeUniqueAffixes(existing.stripSuffixes, cleanSuffixes, maxItems: Self.maxRuleTerms)
            existing.stripPrefixes = Self.mergeUniqueAffixes(existing.stripPrefixes, cleanPrefixes, maxItems: Self.maxRuleTerms)
            existing.ignoreTitles = Self.mergeUnique(existing.ignoreTitles, cleanIgnores, maxItems: Self.maxRuleTerms)
            if rule.confidence >= existing.confidence {
                existing.preferredSource = rule.preferredSource
            }
            if !cleanRationale.isEmpty {
                existing.rationale = cleanRationale
            }
            existing.confidence = min(1.0, max(existing.confidence, rule.confidence))
            existing.learnedCount += max(1, rule.learnedCount)
            existing.updatedAt = max(existing.updatedAt, rule.updatedAt)
            // 保留用户的启用/禁用开关状态，不被模型建议静默覆盖。
            appRules[idx] = existing
        } else {
            let normalized = AppRecognitionRule(
                id: canonicalID,
                appName: rule.appName,
                bundleID: rule.bundleID,
                stripSuffixes: cleanSuffixes,
                stripPrefixes: cleanPrefixes,
                preferredSource: rule.preferredSource,
                ignoreTitles: cleanIgnores,
                rationale: cleanRationale,
                confidence: rule.confidence,
                learnedCount: max(1, rule.learnedCount),
                updatedAt: rule.updatedAt,
                enabled: rule.enabled
            )
            appRules.append(normalized)
        }

        if appRules.count > Self.maxAppRules {
            appRules.sort { lhs, rhs in
                if lhs.enabled != rhs.enabled { return lhs.enabled && !rhs.enabled }
                if lhs.learnedCount != rhs.learnedCount { return lhs.learnedCount > rhs.learnedCount }
                if lhs.confidence != rhs.confidence { return lhs.confidence > rhs.confidence }
                return lhs.updatedAt > rhs.updatedAt
            }
            appRules = Array(appRules.prefix(Self.maxAppRules))
        }

        persist()
    }

    func applyLocalRule(to signal: ContextSignal) -> AppliedRuleResult? {
        guard !signal.isSensitive, !signal.isTransientDialog else { return nil }
        guard !ContextEventSource.isSensitiveApp(bundleID: signal.bundleID, appName: signal.appName) else {
            return nil
        }

        let signalBundle = signal.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let candidates = appRules
            .filter { $0.enabled && $0.confidence >= Self.minRuleConfidence && $0.matches(signal: signal) }
            .sorted { lhs, rhs in
                let lhsExactBundle = !signalBundle.isEmpty && lhs.bundleID?.lowercased() == signalBundle
                let rhsExactBundle = !signalBundle.isEmpty && rhs.bundleID?.lowercased() == signalBundle
                if lhsExactBundle != rhsExactBundle { return lhsExactBundle && !rhsExactBundle }
                if lhs.confidence != rhs.confidence { return lhs.confidence > rhs.confidence }
                return lhs.learnedCount > rhs.learnedCount
            }

        for rule in candidates {
            if let result = rule.apply(to: signal) {
                localRuleHits += 1
                estimatedTokensSaved += Self.tokensSavedPerLocalHit
                persist()
                return result
            }
        }
        return nil
    }

    func setRuleEnabled(_ enabled: Bool, id: String) {
        let key = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let idx = appRules.firstIndex(where: { $0.id == key }) else { return }
        guard appRules[idx].enabled != enabled else { return }
        appRules[idx].enabled = enabled
        persist()
    }

    func deleteMainline(id: String) {
        let before = mainlines.count
        mainlines.removeAll { $0.id == id }
        if mainlines.count != before {
            persist()
        }
    }

    func deleteRule(id: String) {
        let key = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let before = appRules.count
        appRules.removeAll { $0.id == key || $0.id == id }
        if appRules.count != before {
            persist()
        }
    }

    func clearAll() {
        mainlines.removeAll()
        appRules.removeAll()
        localRuleHits = 0
        estimatedTokensSaved = 0
        persist()
    }

    /// 按近度 × 专注时长排序，返回最相关的正在忙碌主线，供大模型上下文参考。
    func promptMemories(limit: Int = 6) -> [MainlineMemory] {
        promptMemories(limit: limit, now: Date())
    }

    func promptMemories(limit: Int, now: Date) -> [MainlineMemory] {
        guard limit > 0 else { return [] }
        let sorted = mainlines.sorted { lhs, rhs in
            Self.relevanceScore(for: lhs, now: now) > Self.relevanceScore(for: rhs, now: now)
        }
        return Array(sorted.prefix(limit))
    }

    // MARK: - 内部合并、裁剪与安全持久化

    private func findMatchingMainlineIndex(shortTitle: String, keywords: [String]) -> Int? {
        let lowerTitle = shortTitle.lowercased()
        if let exact = mainlines.firstIndex(where: { $0.shortTitle.lowercased() == lowerTitle }) {
            return exact
        }

        let incomingSet = Set(keywords.map { $0.lowercased() })
        guard incomingSet.count >= 2 else { return nil }

        var bestIndex: Int?
        var bestOverlap: Double = 0

        for (index, item) in mainlines.enumerated() {
            let existingSet = Set(item.keywords.map { $0.lowercased() })
            guard existingSet.count >= 2 else { continue }
            let intersection = incomingSet.intersection(existingSet).count
            guard intersection >= 2 else { continue }
            let union = incomingSet.union(existingSet).count
            let jaccard = Double(intersection) / Double(max(1, union))
            let containment = Double(intersection) / Double(min(incomingSet.count, existingSet.count))
            if jaccard >= 0.5 || containment >= 0.6 {
                let score = max(jaccard, containment)
                if score > bestOverlap {
                    bestOverlap = score
                    bestIndex = index
                }
            }
        }
        return bestIndex
    }

    private func pruneAndCapMainlines(now: Date) {
        mainlines.removeAll { item in
            let age = now.timeIntervalSince(item.lastActiveAt)
            guard age > Self.staleWindowSeconds else { return false }
            // 超过 14 天不活跃且低权重的主线自动清理。
            let isLowWeight = item.totalFocusSeconds < 1800 && item.distinctEpisodes < 5 && item.confidence < 0.85
            return isLowWeight
        }

        if mainlines.count > Self.maxMainlines {
            mainlines.sort { lhs, rhs in
                Self.relevanceScore(for: lhs, now: now) > Self.relevanceScore(for: rhs, now: now)
            }
            mainlines = Array(mainlines.prefix(Self.maxMainlines))
        }
    }

    private static func relevanceScore(for item: MainlineMemory, now: Date) -> Double {
        let ageHours = max(0, now.timeIntervalSince(item.lastActiveAt) / 3600.0)
        let recency = 1.0 / (1.0 + ageHours / 18.0)
        let focusMinutes = max(0, item.totalFocusSeconds) / 60.0
        let focusWeight = log2(1.0 + focusMinutes) + 0.25 * Double(min(item.distinctEpisodes, 20))
        return recency * max(0.5, focusWeight) * max(0.4, item.confidence)
    }

    private static func cleanText(_ raw: String, maxLength: Int) -> String {
        let normalizedScalars = raw.unicodeScalars.compactMap { scalar -> UnicodeScalar? in
            if scalar == "\t" || scalar == "\n" || scalar == "\r" {
                return " "
            }
            if scalar.properties.generalCategory == .format ||
               scalar.properties.generalCategory == .control {
                return nil
            }
            return scalar
        }
        let cleaned = String(String.UnicodeScalarView(normalizedScalars))
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(cleaned.prefix(maxLength)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func cleanAffix(_ raw: String, maxLength: Int) -> String {
        let normalizedScalars = raw.unicodeScalars.compactMap { scalar -> UnicodeScalar? in
            if scalar == "\t" || scalar == "\n" || scalar == "\r" {
                return " "
            }
            if scalar.properties.generalCategory == .format ||
               scalar.properties.generalCategory == .control {
                return nil
            }
            return scalar
        }
        var collapsed = ""
        collapsed.reserveCapacity(normalizedScalars.count)
        var lastWasSpace = false
        for scalar in normalizedScalars {
            if scalar == " " {
                if !lastWasSpace {
                    collapsed.append(" ")
                    lastWasSpace = true
                }
            } else {
                collapsed.unicodeScalars.append(scalar)
                lastWasSpace = false
            }
        }
        guard !collapsed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ""
        }
        return String(collapsed.prefix(maxLength))
    }

    private static func cleanAffixList(_ raw: [String], maxItems: Int, maxLength: Int) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for item in raw {
            let cleaned = cleanAffix(item, maxLength: maxLength)
            guard !cleaned.isEmpty else { continue }
            let key = cleaned.trimmingCharacters(in: .whitespaces).lowercased()
            if seen.insert(key).inserted {
                result.append(cleaned)
                if result.count >= maxItems { break }
            }
        }
        return result
    }

    private static func mergeUniqueAffixes(_ existing: [String], _ incoming: [String], maxItems: Int) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for item in existing + incoming {
            let key = item.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !key.isEmpty else { continue }
            if seen.insert(key).inserted {
                result.append(item)
                if result.count >= maxItems { break }
            }
        }
        return result
    }

    private static func cleanTermList(_ raw: [String], maxItems: Int, maxLength: Int) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for item in raw {
            let cleaned = cleanText(item, maxLength: maxLength)
            guard !cleaned.isEmpty else { continue }
            let key = cleaned.lowercased()
            if seen.insert(key).inserted {
                result.append(cleaned)
                if result.count >= maxItems { break }
            }
        }
        return result
    }

    private static func mergeUnique(_ existing: [String], _ incoming: [String], maxItems: Int) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for item in existing + incoming {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                result.append(trimmed)
                if result.count >= maxItems { break }
            }
        }
        return result
    }

    private func persist() {
        let state = PersistedState(
            schemaVersion: 1,
            mainlines: mainlines,
            appRules: appRules,
            localRuleHits: localRuleHits,
            estimatedTokensSaved: estimatedTokensSaved
        )
        Self.persistState(state, to: storageURL)
    }

    private static func persistState(_ state: PersistedState, to url: URL) {
        guard let data = try? SecureJSONStorage.encode(state) else { return }
        try? SecureJSONStorage.writeAtomically(data, to: url)
    }

    private static func loadState(from url: URL) -> PersistedState? {
        guard let data = try? SecureJSONStorage.read(from: url) else { return nil }
        return try? SecureJSONStorage.decode(PersistedState.self, from: data)
    }
}

// MARK: - 0o600 原子 JSON 持久化工具

enum SecureJSONStorage {
    enum StorageError: Error {
        case symlinkRejected
        case ioFailed
    }

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            try container.encode(formatter.string(from: date))
        }
        return try encoder.encode(value)
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = fractional.date(from: raw) {
                return d
            }
            let plain = ISO8601DateFormatter()
            plain.formatOptions = [.withInternetDateTime]
            if let d = plain.date(from: raw) {
                return d
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid ISO8601 date: \(raw)"
            )
        }
        return try decoder.decode(type, from: data)
    }

    static func read(from url: URL) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw StorageError.ioFailed }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw StorageError.symlinkRejected
        }
        return try handle.readToEnd() ?? Data()
    }

    static func writeAtomically(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try fm.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)

        var targetInfo = stat()
        if lstat(url.path, &targetInfo) == 0 && (targetInfo.st_mode & S_IFMT) == S_IFLNK {
            throw StorageError.symlinkRejected
        }

        let tmpURL = dir.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        let fd = open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw StorageError.ioFailed }

        var succeeded = false
        defer {
            if !succeeded {
                unlink(tmpURL.path)
            }
        }

        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()

        guard Darwin.rename(tmpURL.path, url.path) == 0 else {
            throw StorageError.ioFailed
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        succeeded = true
    }
}

// MARK: - 离线确定性自检

extension ThreadMemoryStore {
    /// 全量自检：使用独立临时目录，绝不污染用户真实数据。
    static func check() async -> Bool {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory
            .appendingPathComponent("mokuku-thread-memory-check-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempDir) }

        let memoryURL = tempDir.appendingPathComponent("thread-memory.json")
        let baseNow = Date(timeIntervalSince1970: 1_800_000_000)

        // 1. 主线记忆：写入、合并、清理过期低权重、排序与持久化
        let store = ThreadMemoryStore(storageURL: memoryURL)
        await store.upsertMainline(
            shortTitle: "旧草稿清理",
            summary: "二十天前的低权重草稿",
            app: "Notes",
            keywords: ["草稿", "随笔"],
            focusSecondsDelta: 120,
            confidence: 0.6,
            now: baseNow.addingTimeInterval(-20 * 86_400)
        )
        await store.upsertMainline(
            shortTitle: "墨咕 V2.2 架构",
            summary: "升级深度 AX 感知与记忆存储",
            app: "Xcode",
            keywords: ["Mokuku", "Thread", "AXObserver", "Memory"],
            focusSecondsDelta: 900,
            confidence: 0.80,
            now: baseNow.addingTimeInterval(-600)
        )
        // 高关键词重合自动合并，并合并 app 与累计时长
        await store.upsertMainline(
            shortTitle: "墨咕记忆存储",
            summary: "实现 ThreadMemoryStore 与强脱敏器",
            app: "Cursor",
            keywords: ["Mokuku", "Thread", "Memory", "Redactor"],
            focusSecondsDelta: 600,
            confidence: 0.88,
            now: baseNow
        )
        await store.upsertMainline(
            shortTitle: "周会排期",
            summary: "确认下周发布窗口",
            app: "飞书",
            keywords: ["周会", "排期"],
            focusSecondsDelta: 180,
            confidence: 0.72,
            now: baseNow.addingTimeInterval(-3600)
        )

        let snap1 = await store.snapshot()
        guard snap1.mainlines.count == 2,
              !snap1.mainlines.contains(where: { $0.shortTitle == "旧草稿清理" }) else {
            return false
        }
        guard let merged = snap1.mainlines.first(where: { $0.shortTitle == "墨咕记忆存储" }),
              merged.sessionHits == 2,
              abs(merged.totalFocusSeconds - 1500) < 0.01,
              merged.apps.contains("Xcode"),
              merged.apps.contains("Cursor") else {
            return false
        }

        let ranked = await store.promptMemories(limit: 2, now: baseNow)
        guard ranked.count == 2, ranked[0].id == merged.id else {
            return false
        }

        // 验证 0o600 权限与跨实例重载一致性
        guard let memAttrs = try? fm.attributesOfItem(atPath: memoryURL.path),
              let memMode = memAttrs[.posixPermissions] as? NSNumber,
              (memMode.intValue & 0o777) == 0o600 else {
            return false
        }

        // 2. 分应用省流规则：低置信拒绝、合并递增 learnedCount、本地匹配与省 token 计数
        let lowConfidenceRule = AppRecognitionRule(
            appName: "Safari",
            bundleID: "com.apple.Safari",
            stripSuffixes: [" — Safari"],
            preferredSource: .windowTitle,
            confidence: 0.42
        )
        await store.upsertAppRule(lowConfidenceRule)
        guard await store.snapshot().appRules.isEmpty else { return false }

        let chromeRule1 = AppRecognitionRule(
            appName: "Google Chrome",
            bundleID: "com.google.Chrome",
            stripSuffixes: [" - Google Chrome"],
            stripPrefixes: ["(1) "],
            preferredSource: .windowTitle,
            ignoreTitles: ["新标签页", "New Tab"],
            rationale: "剥离 Chrome 窗口后缀与未读角标",
            confidence: 0.85,
            updatedAt: baseNow
        )
        let chromeRule2 = AppRecognitionRule(
            appName: "Google Chrome",
            bundleID: "com.google.Chrome",
            stripSuffixes: [" - Personal"],
            stripPrefixes: ["(2) "],
            preferredSource: .windowTitle,
            ignoreTitles: ["空白页"],
            rationale: "补充 Profile 后缀",
            confidence: 0.92,
            updatedAt: baseNow.addingTimeInterval(60)
        )
        await store.upsertAppRule(chromeRule1)
        await store.upsertAppRule(chromeRule2)

        let snapAfterRules = await store.snapshot()
        guard snapAfterRules.appRules.count == 1,
              let chromeRule = snapAfterRules.appRules.first,
              chromeRule.id == "com.google.chrome",
              chromeRule.learnedCount == 2,
              chromeRule.stripSuffixes.contains(" - Google Chrome"),
              chromeRule.stripSuffixes.contains(" - Personal"),
              chromeRule.ignoreTitles.contains("空白页") else {
            return false
        }

        let chromeSignal = ContextSignal(
            timestamp: 10,
            pid: 501,
            bundleID: "com.google.Chrome",
            appName: "Google Chrome",
            windowTitle: "(1) Mokuku 深度感知评审 - Personal - Google Chrome",
            trigger: .axTitle
        )
        guard let applied1 = await store.applyLocalRule(to: chromeSignal),
              !applied1.shouldIgnore,
              applied1.cleanedTitle == "Mokuku 深度感知评审",
              applied1.ruleID == "com.google.chrome" else {
            return false
        }

        let newTabSignal = ContextSignal(
            timestamp: 12,
            pid: 501,
            bundleID: "com.google.Chrome",
            appName: "Google Chrome",
            windowTitle: "新标签页 - Google Chrome",
            trigger: .axTitle
        )
        guard let appliedIgnore = await store.applyLocalRule(to: newTabSignal),
              appliedIgnore.shouldIgnore,
              appliedIgnore.cleanedTitle.isEmpty else {
            return false
        }

        let sensitiveSignal = ContextSignal(
            timestamp: 14,
            pid: 501,
            bundleID: "com.google.Chrome",
            appName: "Google Chrome",
            windowTitle: "Incognito",
            isSensitive: true,
            trigger: .axTitle
        )
        guard await store.applyLocalRule(to: sensitiveSignal) == nil else { return false }

        let statsSnap = await store.snapshot()
        guard statsSnap.localRuleHits == 2,
              statsSnap.estimatedTokensSaved == 440 else {
            return false
        }

        // 重载新实例验证持久化数据完整恢复
        let reloaded = ThreadMemoryStore(storageURL: memoryURL)
        let reloadedSnap = await reloaded.snapshot()
        guard reloadedSnap.mainlines.count == 2,
              reloadedSnap.appRules.count == 1,
              reloadedSnap.localRuleHits == 2,
              reloadedSnap.estimatedTokensSaved == 440 else {
            return false
        }

        // 禁用规则后不再命中，且重新 upsert 不会静默重新启用
        await store.setRuleEnabled(false, id: chromeRule.id)
        guard await store.applyLocalRule(to: chromeSignal) == nil else { return false }
        await store.upsertAppRule(chromeRule2)
        guard await store.snapshot().appRules.first?.enabled == false else { return false }

        await store.deleteMainline(id: merged.id)
        await store.deleteRule(id: chromeRule.id)
        guard await store.snapshot().mainlines.count == 1,
              await store.snapshot().appRules.isEmpty else {
            return false
        }
        await store.clearAll()
        guard await store.snapshot() == .empty else { return false }

        // 7. V2.3 抽样偏差修复校验：semanticPolish 不虚增 distinctEpisodes，durationHeartbeat 不虚增进入次数，旧 V2.2 JSON 无损解码
        let biasStoreURL = tempDir.appendingPathComponent("bias-memory.json")
        let biasStore = ThreadMemoryStore(storageURL: biasStoreURL)
        await biasStore.upsertMainline(
            shortTitle: "噪音标签页",
            summary: "频繁切页润色",
            app: "Chrome",
            keywords: ["标签"],
            focusSecondsDelta: 60,
            confidence: 0.8,
            updateKind: .episodeStart,
            now: baseNow
        )
        for _ in 0..<20 {
            await biasStore.upsertMainline(
                shortTitle: "噪音标签页",
                summary: "大模型重复润色",
                app: "Chrome",
                keywords: ["标签"],
                focusSecondsDelta: 0,
                confidence: 0.8,
                updateKind: .semanticPolish,
                now: baseNow
            )
        }
        await biasStore.upsertMainline(
            shortTitle: "核心架构开发",
            summary: "安静专注编码",
            app: "Xcode",
            keywords: ["架构"],
            focusSecondsDelta: 0,
            confidence: 0.8,
            updateKind: .episodeStart,
            now: baseNow
        )
        for _ in 0..<120 {
            await biasStore.upsertMainline(
                shortTitle: "核心架构开发",
                summary: "",
                app: "Xcode",
                keywords: [],
                focusSecondsDelta: 30,
                confidence: 0.8,
                updateKind: .durationHeartbeat,
                now: baseNow
            )
        }
        let biasSnap = await biasStore.snapshot()
        guard let noiseMem = biasSnap.mainlines.first(where: { $0.shortTitle == "噪音标签页" }),
              let coreMem = biasSnap.mainlines.first(where: { $0.shortTitle == "核心架构开发" }),
              noiseMem.distinctEpisodes == 1,
              noiseMem.sessionHits == 1,
              noiseMem.semanticUpdates == 20,
              coreMem.distinctEpisodes == 1,
              coreMem.semanticUpdates == 0,
              abs(coreMem.totalFocusSeconds - 3600) < 0.01 else {
            return false
        }
        let rankedBias = await biasStore.promptMemories(limit: 2, now: baseNow)
        guard rankedBias.first?.shortTitle == "核心架构开发" else {
            return false
        }

        // 旧 V2.2 JSON（缺少 distinctEpisodes 与 semanticUpdates）无损解码
        let legacyJSON = Data("""
        {
          "id": "legacy-1",
          "shortTitle": "旧主线",
          "summary": "V2.2 遗留格式",
          "apps": ["Xcode"],
          "keywords": ["legacy"],
          "totalFocusSeconds": 1200,
          "sessionHits": 4,
          "lastActiveAt": "2026-12-23T08:00:00.000Z",
          "confidence": 0.82
        }
        """.utf8)
        guard let decodedLegacy = try? SecureJSONStorage.decode(MainlineMemory.self, from: legacyJSON),
              decodedLegacy.distinctEpisodes == 4,
              decodedLegacy.semanticUpdates == 0,
              decodedLegacy.sessionHits == 4 else {
            return false
        }

        // 8. V2.3.1 自动净化「内存占用高」/「活动监视器」旧脏记忆并阻断再次写入
        let dirtyURL = tempDir.appendingPathComponent("dirty-memory.json")
        let dirtyJSON = Data("""
        {
          "schemaVersion": 1,
          "mainlines": [
            { "id": "dirty-1", "shortTitle": "内存占用高", "summary": "系统告警", "apps": ["活动监视器"], "keywords": [], "totalFocusSeconds": 60, "sessionHits": 5, "lastActiveAt": "2026-12-25T07:49:00.000Z", "confidence": 0.9 },
            { "id": "dirty-2", "shortTitle": "活动监视器", "summary": "", "apps": ["活动监视器"], "keywords": [], "totalFocusSeconds": 30, "sessionHits": 2, "lastActiveAt": "2026-12-25T07:50:00.000Z", "confidence": 0.8 },
            { "id": "clean-1", "shortTitle": "Mokuku 修复", "summary": "排查误报", "apps": ["Xcode"], "keywords": ["mokuku"], "totalFocusSeconds": 1800, "sessionHits": 3, "lastActiveAt": "2026-12-25T08:00:00.000Z", "confidence": 0.9 }
          ],
          "appRules": [
            { "id": "com.apple.activitymonitor", "appName": "活动监视器", "bundleID": "com.apple.ActivityMonitor", "stripSuffixes": [], "stripPrefixes": [], "preferredSource": "windowTitle", "ignoreTitles": [], "rationale": "", "confidence": 0.9, "learnedCount": 1, "updatedAt": "2026-12-25T08:00:00.000Z", "enabled": true }
          ],
          "localRuleHits": 0,
          "estimatedTokensSaved": 0
        }
        """.utf8)
        try? dirtyJSON.write(to: dirtyURL)
        let sanitizedStore = ThreadMemoryStore(storageURL: dirtyURL)
        let afterSanitize = await sanitizedStore.snapshot()
        guard afterSanitize.mainlines.map(\.shortTitle) == ["Mokuku 修复"],
              afterSanitize.appRules.isEmpty else {
            return false
        }
        await sanitizedStore.upsertMainline(shortTitle: "内存占用高", summary: "系统提示", app: "活动监视器", keywords: [], focusSecondsDelta: 100, confidence: 0.95)
        await sanitizedStore.upsertMainline(shortTitle: "正常任务", summary: "被内存占用高污染", app: "DeepSeek Harness", keywords: [], focusSecondsDelta: 100, confidence: 0.95)
        let afterReject = await sanitizedStore.snapshot()
        guard afterReject.mainlines.map(\.shortTitle) == ["Mokuku 修复"] else {
            return false
        }

        return true
    }
}
