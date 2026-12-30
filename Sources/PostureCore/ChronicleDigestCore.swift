import Foundation

/// L5 每日 ~2KB Markdown 切片蒸馏输入（纯粹面向 AI 读取，零情绪化修饰）。
public struct ChronicleDigestInput: Equatable, Sendable {
    public struct AppDuration: Equatable, Sendable {
        public let appName: String
        public let minutes: Double
        public let eventCount: Int

        public init(appName: String, minutes: Double, eventCount: Int) {
            self.appName = appName
            self.minutes = minutes
            self.eventCount = eventCount
        }
    }

    public struct GitCommitItem: Equatable, Sendable {
        public let repo: String
        public let subject: String
        public let shortHash: String

        public init(repo: String, subject: String, shortHash: String) {
            self.repo = repo
            self.subject = subject
            self.shortHash = shortHash
        }
    }

    public struct AISessionItem: Equatable, Sendable {
        public let source: String
        public let title: String

        public init(source: String, title: String) {
            self.source = source
            self.title = title
        }
    }

    public let day: String
    public let totalEvents: Int
    public let totalKeyframes: Int
    public let postureSamples: Int
    public let seatedRatio: Double?
    public let strainMinutes: Double
    public let medianHeadRollDeg: Double?
    public let medianShoulderTiltDeg: Double?
    public let keystrokes: Int
    public let backspaces: Int
    public let mouseClicks: Int
    public let scrollEvents: Int
    public let secureBlockedEvents: Int
    public let utteranceCount: Int
    public let clipboardCount: Int
    public let highlights: [String]
    public let topApps: [AppDuration]
    public let gitCommits: [GitCommitItem]
    public let aiSessions: [AISessionItem]

    public init(
        day: String,
        totalEvents: Int = 0,
        totalKeyframes: Int = 0,
        postureSamples: Int = 0,
        seatedRatio: Double? = nil,
        strainMinutes: Double = 0,
        medianHeadRollDeg: Double? = nil,
        medianShoulderTiltDeg: Double? = nil,
        keystrokes: Int = 0,
        backspaces: Int = 0,
        mouseClicks: Int = 0,
        scrollEvents: Int = 0,
        secureBlockedEvents: Int = 0,
        utteranceCount: Int = 0,
        clipboardCount: Int = 0,
        highlights: [String] = [],
        topApps: [AppDuration] = [],
        gitCommits: [GitCommitItem] = [],
        aiSessions: [AISessionItem] = []
    ) {
        self.day = day
        self.totalEvents = totalEvents
        self.totalKeyframes = totalKeyframes
        self.postureSamples = postureSamples
        self.seatedRatio = seatedRatio
        self.strainMinutes = strainMinutes
        self.medianHeadRollDeg = medianHeadRollDeg
        self.medianShoulderTiltDeg = medianShoulderTiltDeg
        self.keystrokes = keystrokes
        self.backspaces = backspaces
        self.mouseClicks = mouseClicks
        self.scrollEvents = scrollEvents
        self.secureBlockedEvents = secureBlockedEvents
        self.utteranceCount = utteranceCount
        self.clipboardCount = clipboardCount
        self.highlights = highlights
        self.topApps = topApps
        self.gitCommits = gitCommits
        self.aiSessions = aiSessions
    }
}

public enum ChronicleDigestBuilder {
    /// 生成面向本地 AI 读取的紧凑每日 Markdown 切片，严格控制在 `maxBytes`（默认 2400 字节）以内。
    public static func buildMarkdown(_ input: ChronicleDigestInput, maxBytes: Int = 2400) -> String {
        let budget = max(512, maxBytes)
        var sections: [String] = []

        sections.append("# Mokuku Daily Digest · \(input.day)")
        sections.append("- 总事件: \(input.totalEvents) | 关键帧: \(input.totalKeyframes)")

        // L1 身体与坐姿
        var bodyLines: [String] = ["", "## L1 身体与坐姿"]
        if input.postureSamples > 0 {
            let seated = input.seatedRatio.map { String(format: "%.0f%%", min(100, max(0, $0 * 100))) } ?? "—"
            let roll = input.medianHeadRollDeg.map { String(format: "%+.1f°", $0) } ?? "—"
            let shoulder = input.medianShoulderTiltDeg.map { String(format: "%+.1f°", $0) } ?? "—"
            bodyLines.append("- 采样: \(input.postureSamples) 批 | 在座率: \(seated) | 应变: \(String(format: "%.1f", max(0, input.strainMinutes))) 分钟")
            bodyLines.append("- 头部偏斜中位: \(roll) | 肩线倾斜中位: \(shoulder)")
        } else {
            bodyLines.append("- 当日无坐姿采样")
        }
        sections.append(bodyLines.joined(separator: "\n"))

        // L2 注意力与应用分布
        var attnLines: [String] = ["", "## L2 专注与应用（Top 8）"]
        if input.topApps.isEmpty {
            attnLines.append("- 当日无应用切换记录")
        } else {
            for item in input.topApps.prefix(8) {
                let name = cleanLine(item.appName, limit: 28)
                attnLines.append("- \(name): \(String(format: "%.1f", max(0, item.minutes))) min（\(item.eventCount) 次）")
            }
        }
        sections.append(attnLines.joined(separator: "\n"))

        // L3 输入节奏与剪贴板
        var inputLines: [String] = ["", "## L3 输入节奏与剪贴板"]
        let bsRatio = input.keystrokes > 0 ? String(format: "%.1f%%", Double(input.backspaces) * 100.0 / Double(input.keystrokes)) : "0%"
        inputLines.append("- 击键: \(input.keystrokes)（退格 \(bsRatio)）| 点击: \(input.mouseClicks) | 滚动: \(input.scrollEvents)")
        inputLines.append("- 语句: \(input.utteranceCount) 条 | 剪贴板: \(input.clipboardCount) 条 | 密码保护拦截: \(input.secureBlockedEvents) 次")
        if !input.highlights.isEmpty {
            inputLines.append("### 近期焦点摘录")
            for snippet in input.highlights.prefix(6) {
                inputLines.append("- \(cleanLine(snippet, limit: 48))")
            }
        }
        sections.append(inputLines.joined(separator: "\n"))

        // L5 外部产出（Git + AI 会话）
        var outputLines: [String] = ["", "## L5 外部产出"]
        if input.gitCommits.isEmpty && input.aiSessions.isEmpty {
            outputLines.append("- 当日无 Git 提交或 AI 会话记录")
        } else {
            if !input.gitCommits.isEmpty {
                outputLines.append("### Git 提交（\(input.gitCommits.count)）")
                for c in input.gitCommits.prefix(10) {
                    let repo = cleanLine(c.repo, limit: 24)
                    let subj = cleanLine(c.subject, limit: 64)
                    outputLines.append("- [\(repo)@\(c.shortHash.prefix(7))] \(subj)")
                }
            }
            if !input.aiSessions.isEmpty {
                outputLines.append("### AI 会话（\(input.aiSessions.count)）")
                for s in input.aiSessions.prefix(8) {
                    let src = cleanLine(s.source, limit: 16)
                    let title = cleanLine(s.title, limit: 56)
                    outputLines.append("- [\(src)] \(title)")
                }
            }
        }
        sections.append(outputLines.joined(separator: "\n"))

        var result = sections.joined(separator: "\n") + "\n"
        if result.utf8.count <= budget {
            return result
        }

        // 超出字节预算时按 UTF-8 安全逐行裁剪，并追加截断标记
        let suffix = "\n…(truncated)\n"
        let maxBody = max(64, budget - suffix.utf8.count)
        let lines = result.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var kept: [String] = []
        var used = 0
        for line in lines {
            let lineBytes = line.utf8.count + 1
            if used + lineBytes > maxBody { break }
            kept.append(line)
            used += lineBytes
        }
        result = kept.joined(separator: "\n") + suffix
        if result.utf8.count > budget {
            let prefixBytes = Array(result.utf8.prefix(budget))
            result = String(decoding: prefixBytes, as: UTF8.self)
        }
        return result
    }

    private static func cleanLine(_ raw: String, limit: Int) -> String {
        let single = raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if single.count <= limit { return single }
        return String(single.prefix(max(1, limit - 1))) + "…"
    }

    /// 过滤未上屏残缺拼音碎片（如 "yiqi"、"fansikan"、"又是he"、"把用户shu'j"、"左侧的o'p"）、URL 与裸路径。
    public static func isMeaningfulHighlight(_ raw: String) -> Bool {
        let text = raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 4 else { return false }
        let lower = text.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("/") || lower.hasPrefix("~/") {
            return false
        }

        // 拦截中英混排的未上屏拼音尾巴（无空格紧邻汉字后的纯小写拼音/撇号）
        if hasUncommittedPinyinTail(text) {
            return false
        }

        var cjkCount = 0
        var hasLetter = false
        var hasUpper = false
        var hasLower = false
        var hasTechSymbol = false
        var allASCIIWordOrSpace = true
        var spaceCount = 0

        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) {
                cjkCount += 1
                allASCIIWordOrSpace = false
                continue
            }
            if scalar == " " || scalar == "\t" {
                spaceCount += 1
                continue
            }
            if (0x61...0x7A).contains(v) {
                hasLetter = true
                hasLower = true
                continue
            }
            if (0x30...0x39).contains(v) {
                continue
            }
            allASCIIWordOrSpace = false
            if (0x41...0x5A).contains(v) {
                hasLetter = true
                hasUpper = true
            } else if "._-/:(#".unicodeScalars.contains(scalar) {
                hasTechSymbol = true
            }
        }

        if cjkCount >= 2 { return true }
        if !hasLetter && cjkCount == 0 { return false }
        if (hasTechSymbol || (hasUpper && hasLower)) && text.count >= 6 { return true }
        if allASCIIWordOrSpace {
            return text.count >= 14 && spaceCount >= 2
        }
        return cjkCount >= 1 && text.count >= 4
    }

    private static func hasUncommittedPinyinTail(_ text: String) -> Bool {
        func isCJK(_ s: Unicode.Scalar) -> Bool {
            (0x4E00...0x9FFF).contains(s.value) || (0x3400...0x4DBF).contains(s.value)
        }
        let scalars = Array(text.unicodeScalars)
        // 规则 1：任意位置出现「汉字紧跟纯小写拼音+撇号片段」（如 "左侧的o'p"、"把用户shu'j"）
        for i in 0..<scalars.count where isCJK(scalars[i]) {
            var j = i + 1
            var lowerCount = 0
            var hasApostrophe = false
            while j < scalars.count {
                let v = scalars[j].value
                if (0x61...0x7A).contains(v) {
                    lowerCount += 1
                    j += 1
                } else if scalars[j] == "'" && lowerCount > 0 {
                    hasApostrophe = true
                    j += 1
                } else {
                    break
                }
            }
            if hasApostrophe && lowerCount >= 2 {
                return true
            }
        }
        // 规则 2：短句（<= 12 字符）末尾为「汉字无空格紧邻 1–6 个纯小写 ASCII 字母/撇号」（如 "又是he"、"为什么b"）
        if text.count <= 12, !scalars.isEmpty {
            var end = scalars.count - 1
            var tailCount = 0
            while end >= 0 {
                let s = scalars[end]
                if (0x61...0x7A).contains(s.value) || s == "'" {
                    tailCount += 1
                    end -= 1
                } else {
                    break
                }
            }
            if tailCount >= 1 && tailCount <= 6 && end >= 0 && isCJK(scalars[end]) {
                return true
            }
        }
        return false
    }

    private static let noiseAISessionDirNames: Set<String> = [
        "cache", "caches", "storage", "storages", "tempmediastorage",
        "logs", "log", "tmp", "temp", "blobs", "backup", "backups",
        "integrations", "kuku-tools", "kuku-topic-index",
        "plugins", "skills", "bin", "lib", "node_modules", "models", "state", "config"
    ]

    /// 识别本地 AI 缓存/存储/临时目录噪音会话名（兼顾目录名与历史落库标题 `"dsh 会话 · cache"`）。
    public static func isNoiseAISessionTitle(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let segment = trimmed.components(separatedBy: " · ").last?.trimmingCharacters(in: .whitespacesAndNewlines) ?? trimmed
        let lower = segment.lowercased()
        if noiseAISessionDirNames.contains(lower) { return true }
        if lower.hasPrefix("temp") || lower.hasPrefix("cache") { return true }
        return false
    }

    /// 兼容解析 V2.5–V2.6 历史 `body_state` 的 `bodyText`（形如 `"seated=1.00 roll=-2.1° shoulder=+0.8° strain=15s"`）。
    public static func parseLegacyBodyMetrics(from bodyText: String) -> (roll: Double?, shoulder: Double?, strainSeconds: Double?) {
        func extract(_ key: String) -> Double? {
            guard let range = bodyText.range(of: key) else { return nil }
            let tail = bodyText[range.upperBound...]
            var numStr = ""
            for ch in tail {
                if ch.isNumber || ch == "." || ((ch == "-" || ch == "+") && numStr.isEmpty) {
                    numStr.append(ch)
                } else {
                    break
                }
            }
            guard let val = Double(numStr), val.isFinite else { return nil }
            return val
        }
        return (
            roll: extract("roll="),
            shoulder: extract("shoulder="),
            strainSeconds: extract("strain=")
        )
    }
}
