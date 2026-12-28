import Foundation

// MARK: - 敏感信息脱敏（默认自动保护密码框、API Key、JWT、私钥与授权头）

public struct RedactionResult: Equatable, Sendable {
    public let text: String
    public let redactedCount: Int
    public let kinds: [String]

    public init(text: String, redactedCount: Int, kinds: [String]) {
        self.text = text
        self.redactedCount = redactedCount
        self.kinds = kinds
    }
}

public enum SecretRedactor {
    private struct Rule {
        let kind: String
        let regex: NSRegularExpression
        let replacement: String
    }

    private static let rules: [Rule] = {
        let defs: [(String, String, String)] = [
            (
                "private_key",
                #"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z ]*PRIVATE KEY-----"#,
                "[REDACTED:PRIVATE_KEY]"
            ),
            (
                "jwt",
                #"\beyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b"#,
                "[REDACTED:JWT]"
            ),
            (
                "api_key",
                #"\b(?:sk-proj-|sk-ant-|sk-|pk_live_|rk_live_)[A-Za-z0-9_-]{16,}\b"#,
                "[REDACTED:API_KEY]"
            ),
            (
                "api_key",
                #"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b"#,
                "[REDACTED:API_KEY]"
            ),
            (
                "api_key",
                #"\bAIza[0-9A-Za-z_-]{35}\b"#,
                "[REDACTED:API_KEY]"
            ),
            (
                "token",
                #"\b(?:gh[pousr]_[A-Za-z0-9_]{20,}|github_pat_[A-Za-z0-9_]{20,})\b"#,
                "[REDACTED:TOKEN]"
            ),
            (
                "token",
                #"\b(?:xox[baprs]-[0-9A-Za-z-]{10,}|cli_[a-f0-9]{16})\b"#,
                "[REDACTED:TOKEN]"
            ),
            (
                "auth",
                #"(?i)\b(Bearer|Basic)\s+[A-Za-z0-9._~+/=-]{16,}"#,
                "$1 [REDACTED:AUTH]"
            ),
            (
                "secret",
                #"(?i)\b((?:api[_-]?key|secret|token|password|passwd|access[_-]?key)\s*[:=]\s*["']?)[A-Za-z0-9._~+/=-]{12,}(["']?)"#,
                "$1[REDACTED:SECRET]$2"
            )
        ]
        return defs.compactMap { kind, pattern, replacement in
            guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
            return Rule(kind: kind, regex: regex, replacement: replacement)
        }
    }()

    private static let passwordKeywords: [String] = [
        "password", "passcode", "密码", "口令", "验证码", "otp", "pin", "cvv", "secret", "私钥"
    ]

    public static func redact(_ input: String) -> RedactionResult {
        guard !input.isEmpty else {
            return RedactionResult(text: "", redactedCount: 0, kinds: [])
        }
        var current = input
        var total = 0
        var matchedKinds: [String] = []
        for rule in rules {
            let range = NSRange(current.startIndex..<current.endIndex, in: current)
            let matches = rule.regex.numberOfMatches(in: current, options: [], range: range)
            if matches > 0 {
                current = rule.regex.stringByReplacingMatches(
                    in: current,
                    options: [],
                    range: range,
                    withTemplate: rule.replacement
                )
                total += matches
                if !matchedKinds.contains(rule.kind) {
                    matchedKinds.append(rule.kind)
                }
            }
        }
        return RedactionResult(text: current, redactedCount: total, kinds: matchedKinds)
    }

    public static func isLikelyPasswordContext(
        role: String?,
        subrole: String?,
        title: String?,
        description: String?,
        placeholder: String?
    ) -> Bool {
        if role == "AXSecureTextField" || subrole == "AXSecureTextField" {
            return true
        }
        let combined = [title, description, placeholder]
            .compactMap { $0 }
            .joined(separator: " ")
            .lowercased()
        guard !combined.isEmpty else { return false }
        return passwordKeywords.contains { combined.contains($0) }
    }
}

// MARK: - L3 语句组句缓冲区（支持英文直录与中文 IME 上屏差量替换）

public struct CommittedUtterance: Equatable, Sendable {
    public let timestamp: Double
    public let appBundle: String
    public let appName: String
    public let windowTitle: String
    public let text: String
    public let source: String
    public let redactedCount: Int
    public let characterCount: Int
    public let durationSeconds: Double

    public init(
        timestamp: Double,
        appBundle: String,
        appName: String,
        windowTitle: String,
        text: String,
        source: String,
        redactedCount: Int,
        characterCount: Int,
        durationSeconds: Double
    ) {
        self.timestamp = timestamp
        self.appBundle = appBundle
        self.appName = appName
        self.windowTitle = windowTitle
        self.text = text
        self.source = source
        self.redactedCount = redactedCount
        self.characterCount = characterCount
        self.durationSeconds = durationSeconds
    }
}

public struct UtteranceBuffer: Sendable {
    public var flushIdleSeconds: Double
    public var maxCharacters: Int

    private var buffer: String = ""
    private var appBundle: String = ""
    private var appName: String = ""
    private var windowTitle: String = ""
    private var firstKeyAt: Double = 0
    private var lastKeyAt: Double = 0

    public init(flushIdleSeconds: Double = 4.0, maxCharacters: Int = 1024) {
        self.flushIdleSeconds = max(0.5, flushIdleSeconds)
        self.maxCharacters = max(16, maxCharacters)
    }

    public var isEmpty: Bool { buffer.isEmpty }
    public var pendingText: String { buffer }

    /// 检测到密码框或 Secure Event Input 时立即丢弃缓冲区，绝不落盘。
    public mutating func onSecureInputActivated() {
        reset()
    }

    public mutating func appendKey(
        characters: String,
        keyCode: UInt16,
        isCommandOrControl: Bool,
        appBundle: String,
        appName: String,
        windowTitle: String,
        at now: Double
    ) -> CommittedUtterance? {
        var flushed: CommittedUtterance?

        if !buffer.isEmpty && (appBundle != self.appBundle || windowTitle != self.windowTitle) {
            flushed = commitCurrent(at: now, source: "keyboard")
        }

        if isCommandOrControl {
            if keyCode == 36 || keyCode == 76 {
                return commitCurrent(at: now, source: "keyboard") ?? flushed
            }
            return flushed
        }

        // Backspace / Delete
        if keyCode == 51 {
            if !buffer.isEmpty {
                buffer.removeLast()
                lastKeyAt = now
                if buffer.isEmpty { reset() }
            }
            return flushed
        }

        // Return / Enter / Tab / Escape -> 提交当前语句
        if keyCode == 36 || keyCode == 76 || keyCode == 48 || keyCode == 53 {
            return commitCurrent(at: now, source: "keyboard") ?? flushed
        }

        let printable = characters.filter { ch in
            guard let scalar = ch.unicodeScalars.first else { return false }
            return ch.unicodeScalars.count > 1 || scalar.value >= 0x20 && scalar.value != 0x7F
        }
        guard !printable.isEmpty else { return flushed }

        if buffer.isEmpty {
            self.appBundle = appBundle
            self.appName = appName
            self.windowTitle = windowTitle
            firstKeyAt = now
        }
        buffer.append(printable)
        lastKeyAt = now

        if buffer.count >= maxCharacters {
            return commitCurrent(at: now, source: "keyboard") ?? flushed
        }
        return flushed
    }

    /// 接收来自 AX 焦点元素的中文/IME 上屏增量。
    /// 若同一应用内当前缓冲区里残留的是纯 ASCII 拼音草稿，则丢弃草稿直接提交干净中文上屏内容。
    public mutating func ingestAXCommittedText(
        _ committedDelta: String,
        appBundle: String,
        appName: String,
        windowTitle: String,
        at now: Double
    ) -> CommittedUtterance? {
        let trimmed = committedDelta.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let containsNonASCII = trimmed.unicodeScalars.contains { $0.value > 0x7F }
        if containsNonASCII && self.appBundle == appBundle {
            let bufferIsASCII = buffer.unicodeScalars.allSatisfy { $0.value <= 0x7F }
            if bufferIsASCII {
                reset()
            }
        }

        let duration = (firstKeyAt > 0 && now >= firstKeyAt && self.appBundle == appBundle)
            ? max(0, now - firstKeyAt)
            : 0
        let redacted = SecretRedactor.redact(String(trimmed.prefix(maxCharacters)))
        guard !redacted.text.isEmpty else { return nil }
        return CommittedUtterance(
            timestamp: now,
            appBundle: appBundle,
            appName: appName,
            windowTitle: windowTitle,
            text: redacted.text,
            source: "ime_ax",
            redactedCount: redacted.redactedCount,
            characterCount: trimmed.count,
            durationSeconds: duration
        )
    }

    public mutating func flushIfIdle(at now: Double, force: Bool = false) -> CommittedUtterance? {
        guard !buffer.isEmpty else { return nil }
        if force || (now - lastKeyAt) >= flushIdleSeconds {
            return commitCurrent(at: now, source: "keyboard")
        }
        return nil
    }

    /// 从前后两次 AX 文本框快照提取新增上屏片段；纯删除或无变化返回 nil。
    public static func extractCommittedDelta(
        previous: String,
        current: String,
        maxChars: Int = 512
    ) -> String? {
        guard current != previous, current.count > previous.count else { return nil }
        if current.hasPrefix(previous) {
            let delta = String(current.dropFirst(previous.count))
            return delta.isEmpty ? nil : String(delta.prefix(maxChars))
        }
        // 处理光标插在中间输入的情况：剥离最长公共前缀与后缀。
        let prevChars = Array(previous)
        let currChars = Array(current)
        var prefix = 0
        while prefix < prevChars.count && prefix < currChars.count && prevChars[prefix] == currChars[prefix] {
            prefix += 1
        }
        var suffix = 0
        while suffix < (prevChars.count - prefix) &&
                suffix < (currChars.count - prefix) &&
                prevChars[prevChars.count - 1 - suffix] == currChars[currChars.count - 1 - suffix] {
            suffix += 1
        }
        let end = currChars.count - suffix
        guard end > prefix else { return nil }
        let inserted = String(currChars[prefix..<end])
        return inserted.isEmpty ? nil : String(inserted.prefix(maxChars))
    }

    private mutating func commitCurrent(at now: Double, source: String) -> CommittedUtterance? {
        let trimmed = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        let bundle = appBundle
        let name = appName
        let title = windowTitle
        let start = firstKeyAt
        reset()
        guard !trimmed.isEmpty else { return nil }
        let redacted = SecretRedactor.redact(trimmed)
        guard !redacted.text.isEmpty else { return nil }
        return CommittedUtterance(
            timestamp: now,
            appBundle: bundle,
            appName: name,
            windowTitle: title,
            text: redacted.text,
            source: source,
            redactedCount: redacted.redactedCount,
            characterCount: trimmed.count,
            durationSeconds: start > 0 && now >= start ? now - start : 0
        )
    }

    private mutating func reset() {
        buffer = ""
        appBundle = ""
        appName = ""
        windowTitle = ""
        firstKeyAt = 0
        lastKeyAt = 0
    }
}

// MARK: - L3 输入节奏 30 秒聚合桶

public struct InputRhythmSummary: Codable, Equatable, Sendable {
    public let windowStart: Double
    public let windowEnd: Double
    public let durationSeconds: Double
    public let keystrokes: Int
    public let backspaces: Int
    public let backspaceRatio: Double
    public let shortcuts: Int
    public let shortcutBreakdown: [String: Int]
    public let mouseClicks: Int
    public let scrollEvents: Int
    public let pointerDistancePx: Double
    public let secureBlockedEvents: Int
    public let interKeyMedianMs: Double?
    public let interKeyP90Ms: Double?

    public init(
        windowStart: Double,
        windowEnd: Double,
        durationSeconds: Double,
        keystrokes: Int,
        backspaces: Int,
        backspaceRatio: Double,
        shortcuts: Int,
        shortcutBreakdown: [String: Int],
        mouseClicks: Int,
        scrollEvents: Int,
        pointerDistancePx: Double,
        secureBlockedEvents: Int,
        interKeyMedianMs: Double?,
        interKeyP90Ms: Double?
    ) {
        self.windowStart = windowStart
        self.windowEnd = windowEnd
        self.durationSeconds = durationSeconds
        self.keystrokes = keystrokes
        self.backspaces = backspaces
        self.backspaceRatio = backspaceRatio
        self.shortcuts = shortcuts
        self.shortcutBreakdown = shortcutBreakdown
        self.mouseClicks = mouseClicks
        self.scrollEvents = scrollEvents
        self.pointerDistancePx = pointerDistancePx
        self.secureBlockedEvents = secureBlockedEvents
        self.interKeyMedianMs = interKeyMedianMs
        self.interKeyP90Ms = interKeyP90Ms
    }
}

public struct InputRhythmBucket: Sendable {
    private static let maxIntervalSamples = 500
    private var windowStart: Double = 0
    private var lastKeyAt: Double = 0
    private var keystrokes = 0
    private var backspaces = 0
    private var shortcuts = 0
    private var shortcutBreakdown: [String: Int] = [:]
    private var mouseClicks = 0
    private var scrollEvents = 0
    private var pointerDistancePx = 0.0
    private var secureBlockedEvents = 0
    private var interKeyIntervalsMs: [Double] = []

    public init() {}

    public var isEmpty: Bool {
        keystrokes == 0 && backspaces == 0 && shortcuts == 0 &&
            mouseClicks == 0 && scrollEvents == 0 && pointerDistancePx < 1 &&
            secureBlockedEvents == 0
    }

    public mutating func recordKey(
        keyCode: UInt16,
        isBackspace: Bool,
        shortcutCategory: String?,
        isSecure: Bool,
        at now: Double
    ) {
        ensureWindowStart(now)
        if isSecure {
            secureBlockedEvents += 1
            return
        }
        keystrokes += 1
        if isBackspace || keyCode == 51 {
            backspaces += 1
        }
        if let shortcutCategory, !shortcutCategory.isEmpty {
            shortcuts += 1
            shortcutBreakdown[shortcutCategory, default: 0] += 1
        }
        if lastKeyAt > 0 && now >= lastKeyAt {
            let deltaMs = (now - lastKeyAt) * 1000.0
            if deltaMs >= 1 && deltaMs <= 5000 && interKeyIntervalsMs.count < Self.maxIntervalSamples {
                interKeyIntervalsMs.append(deltaMs)
            }
        }
        lastKeyAt = now
    }

    public mutating func recordMouseClick(at now: Double) {
        ensureWindowStart(now)
        mouseClicks += 1
    }

    public mutating func recordScroll(at now: Double) {
        ensureWindowStart(now)
        scrollEvents += 1
    }

    public mutating func recordPointerMove(dx: Double, dy: Double, at now: Double) {
        let dist = (dx * dx + dy * dy).squareRoot()
        guard dist.isFinite && dist > 0 else { return }
        ensureWindowStart(now)
        pointerDistancePx += min(dist, 5000)
    }

    public mutating func mergePointerDeltas(
        clicks: Int,
        scrolls: Int,
        pointerDistancePx: Double,
        earliestAt: Double
    ) {
        guard (clicks > 0 || scrolls > 0 || pointerDistancePx > 0), earliestAt > 0 else { return }
        ensureWindowStart(earliestAt)
        mouseClicks += max(0, clicks)
        scrollEvents += max(0, scrolls)
        if pointerDistancePx.isFinite && pointerDistancePx > 0 {
            self.pointerDistancePx += pointerDistancePx
        }
    }

    public mutating func flush(
        at now: Double,
        minWindowSeconds: Double = 30.0,
        force: Bool = false
    ) -> InputRhythmSummary? {
        guard !isEmpty else { return nil }
        let elapsed = max(0, now - windowStart)
        if !force && elapsed < minWindowSeconds {
            return nil
        }
        let sorted = interKeyIntervalsMs.sorted()
        let median = Self.percentile(sorted, p: 0.50)
        let p90 = Self.percentile(sorted, p: 0.90)
        let ratio = keystrokes > 0 ? Double(backspaces) / Double(keystrokes) : 0
        let summary = InputRhythmSummary(
            windowStart: windowStart,
            windowEnd: now,
            durationSeconds: elapsed,
            keystrokes: keystrokes,
            backspaces: backspaces,
            backspaceRatio: (ratio * 1000).rounded() / 1000,
            shortcuts: shortcuts,
            shortcutBreakdown: shortcutBreakdown,
            mouseClicks: mouseClicks,
            scrollEvents: scrollEvents,
            pointerDistancePx: pointerDistancePx.rounded(),
            secureBlockedEvents: secureBlockedEvents,
            interKeyMedianMs: median.map { ($0 * 10).rounded() / 10 },
            interKeyP90Ms: p90.map { ($0 * 10).rounded() / 10 }
        )
        reset()
        return summary
    }

    private mutating func ensureWindowStart(_ now: Double) {
        if windowStart <= 0 {
            windowStart = now
        }
    }

    private mutating func reset() {
        windowStart = 0
        lastKeyAt = 0
        keystrokes = 0
        backspaces = 0
        shortcuts = 0
        shortcutBreakdown.removeAll()
        mouseClicks = 0
        scrollEvents = 0
        pointerDistancePx = 0
        secureBlockedEvents = 0
        interKeyIntervalsMs.removeAll()
    }

    private static func percentile(_ sorted: [Double], p: Double) -> Double? {
        guard !sorted.isEmpty else { return nil }
        if sorted.count == 1 { return sorted[0] }
        let clamped = max(0, min(1, p))
        let pos = clamped * Double(sorted.count - 1)
        let lower = Int(pos.rounded(.down))
        let upper = Int(pos.rounded(.up))
        if lower == upper { return sorted[lower] }
        let weight = pos - Double(lower)
        return sorted[lower] * (1 - weight) + sorted[upper] * weight
    }
}

// MARK: - 隐藏/边缘收纳态：克制的偶发漫画气泡节流闸门

public struct HiddenBubbleGate: Sendable {
    public static let defaultDisplaySeconds: Double = 5.0

    public var minWaitSeconds: Double
    public var interruptionMinWaitSeconds: Double
    public var cooldownSeconds: Double
    public var displaySeconds: Double

    private var lastShownAt: Double = -Double.infinity
    private var lastShownTaskID: Int?
    private var lastShownTaskAt: Double = -Double.infinity

    public init(
        minWaitSeconds: Double = 90.0,
        interruptionMinWaitSeconds: Double = 25.0,
        cooldownSeconds: Double = 300.0,
        displaySeconds: Double = HiddenBubbleGate.defaultDisplaySeconds
    ) {
        self.minWaitSeconds = minWaitSeconds
        self.interruptionMinWaitSeconds = interruptionMinWaitSeconds
        self.cooldownSeconds = cooldownSeconds
        self.displaySeconds = displaySeconds
    }

    public mutating func shouldShow(
        taskID: Int,
        waitedSeconds: Double,
        protectedInterruption: Bool,
        at now: Double
    ) -> Bool {
        let requiredWait = protectedInterruption ? interruptionMinWaitSeconds : minWaitSeconds
        guard waitedSeconds >= requiredWait else { return false }
        if (now - lastShownAt) < cooldownSeconds {
            return false
        }
        if lastShownTaskID == taskID && (now - lastShownTaskAt) < cooldownSeconds * 2 {
            return false
        }
        lastShownAt = now
        lastShownTaskID = taskID
        lastShownTaskAt = now
        return true
    }

    public mutating func reset() {
        lastShownAt = -Double.infinity
        lastShownTaskID = nil
        lastShownTaskAt = -Double.infinity
    }
}
