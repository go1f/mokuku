import Foundation
import PostureCore

struct ChronicleInputChecks {
    func secretRedaction() throws {
        let sample = """
        openai=sk-proj-1234567890abcdefghijklmnop
        gh=ghp_1234567890abcdefghij1234567890
        aws=AKIAIOSFODNN7EXAMPLE
        Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U
        -----BEGIN RSA PRIVATE KEY-----
        MIIEowIBAAKCAQEAnFakeKeyBody123456
        -----END RSA PRIVATE KEY-----
        今天跟同事讨论飞书审批流程，没有密钥。
        """
        let result = SecretRedactor.redact(sample)
        try expect(result.redactedCount >= 5, "Expected at least 5 secrets redacted, got \(result.redactedCount)")
        try expect(!result.text.contains("sk-proj-1234567890"), "OpenAI key leaked")
        try expect(!result.text.contains("ghp_1234567890"), "GitHub token leaked")
        try expect(!result.text.contains("AKIAIOSFODNN7EXAMPLE"), "AWS key leaked")
        try expect(!result.text.contains("eyJhbGciOiJIUzI1NiJ9"), "JWT leaked")
        try expect(!result.text.contains("MIIEowIBAAKCAQEAnFakeKeyBody"), "Private key leaked")
        try expect(result.text.contains("[REDACTED:API_KEY]"), "Missing API_KEY marker")
        try expect(result.text.contains("[REDACTED:TOKEN]"), "Missing TOKEN marker")
        try expect(result.text.contains("[REDACTED:PRIVATE_KEY]"), "Missing PRIVATE_KEY marker")
        try expect(result.text.contains("今天跟同事讨论飞书审批流程，没有密钥。"), "Normal Chinese text altered")

        let clean = SecretRedactor.redact("重构 Swift 共享传感层")
        try expect(clean.redactedCount == 0 && clean.text == "重构 Swift 共享传感层", "Clean prose should be untouched")

        try expect(SecretRedactor.isLikelyPasswordContext(role: "AXSecureTextField", subrole: nil, title: nil, description: nil, placeholder: nil), "AXSecureTextField must match")
        try expect(SecretRedactor.isLikelyPasswordContext(role: "AXTextField", subrole: nil, title: "请输入登录密码", description: nil, placeholder: nil), "Password label must match")
        try expect(!SecretRedactor.isLikelyPasswordContext(role: "AXTextField", subrole: nil, title: "搜索文档", description: nil, placeholder: "输入关键词"), "Search field should not match")
    }

    func utteranceBufferLifecycle() throws {
        var buf = UtteranceBuffer(flushIdleSeconds: 4.0, maxCharacters: 1024)

        // 打字 + 退格 + 回车提交
        try expect(buf.appendKey(characters: "hi", keyCode: 4, isCommandOrControl: false, appBundle: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh", at: 10.0) == nil, "Should buffer")
        try expect(buf.appendKey(characters: "x", keyCode: 7, isCommandOrControl: false, appBundle: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh", at: 10.2) == nil, "Should buffer")
        try expect(buf.appendKey(characters: "", keyCode: 51, isCommandOrControl: false, appBundle: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh", at: 10.4) == nil, "Backspace")
        let u1 = buf.appendKey(characters: "\r", keyCode: 36, isCommandOrControl: false, appBundle: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh", at: 10.6)
        try expect(u1?.text == "hi" && u1?.source == "keyboard", "Expected committed 'hi', got \(String(describing: u1))")

        // 空闲提交 + API Key 脱敏
        _ = buf.appendKey(characters: "key=sk-proj-1234567890abcdefghijklmnop", keyCode: 0, isCommandOrControl: false, appBundle: "com.app.a", appName: "A", windowTitle: "W1", at: 20.0)
        try expect(buf.flushIfIdle(at: 22.0) == nil, "Should not flush before idle")
        let u2 = buf.flushIfIdle(at: 24.5)
        try expect(u2 != nil && !u2!.text.contains("sk-proj-1234567890") && u2!.redactedCount >= 1, "Idle utterance must redact secrets")

        // 切应用时自动提交前一条
        _ = buf.appendKey(characters: "hello", keyCode: 4, isCommandOrControl: false, appBundle: "com.app.a", appName: "A", windowTitle: "W1", at: 30.0)
        let u3 = buf.appendKey(characters: "w", keyCode: 13, isCommandOrControl: false, appBundle: "com.app.b", appName: "B", windowTitle: "W2", at: 30.5)
        try expect(u3?.text == "hello" && u3?.appName == "A", "App switch must flush prior utterance")

        // Secure Input 立即清空缓冲区
        buf.onSecureInputActivated()
        try expect(buf.isEmpty && buf.flushIfIdle(at: 99.0, force: true) == nil, "Secure input must discard pending buffer")

        // 中文 IME 上屏替换同应用 ASCII 拼音残留
        _ = buf.appendKey(characters: "nihao", keyCode: 45, isCommandOrControl: false, appBundle: "com.lark", appName: "Feishu", windowTitle: "Chat", at: 40.0)
        let uIME = buf.ingestAXCommittedText("你好世界", appBundle: "com.lark", appName: "Feishu", windowTitle: "Chat", at: 40.8)
        try expect(uIME?.text == "你好世界" && uIME?.source == "ime_ax", "IME commit should replace pinyin")
        try expect(buf.isEmpty, "ASCII pinyin buffer should be cleared after IME commit")

        // AX 增量提取
        try expect(UtteranceBuffer.extractCommittedDelta(previous: "hello", current: "hello 世界") == " 世界", "Suffix delta")
        try expect(UtteranceBuffer.extractCommittedDelta(previous: "ab", current: "aX中b") == "X中", "Middle insertion delta")
        try expect(UtteranceBuffer.extractCommittedDelta(previous: "abc", current: "ab") == nil, "Deletion returns nil")
    }

    func inputRhythmAggregation() throws {
        var bucket = InputRhythmBucket()
        try expect(bucket.flush(at: 100.0, force: true) == nil, "Empty bucket returns nil")

        bucket.recordKey(keyCode: 0, isBackspace: false, shortcutCategory: nil, isSecure: false, at: 10.0)
        bucket.recordKey(keyCode: 1, isBackspace: false, shortcutCategory: nil, isSecure: false, at: 10.1)
        bucket.recordKey(keyCode: 51, isBackspace: true, shortcutCategory: nil, isSecure: false, at: 10.3)
        bucket.recordKey(keyCode: 8, isBackspace: false, shortcutCategory: "copy", isSecure: false, at: 10.6)
        bucket.recordKey(keyCode: 0, isBackspace: false, shortcutCategory: nil, isSecure: true, at: 11.0)
        bucket.recordMouseClick(at: 12.0)
        bucket.recordScroll(at: 13.0)
        bucket.recordPointerMove(dx: 30, dy: 40, at: 14.0)

        try expect(bucket.flush(at: 20.0, minWindowSeconds: 30.0) == nil, "Should wait for 30s window")
        guard let summary = bucket.flush(at: 41.0, minWindowSeconds: 30.0) else {
            throw Failure("Expected rhythm summary")
        }
        try expect(summary.keystrokes == 4, "Expected 4 non-secure keys")
        try expect(summary.backspaces == 1, "Expected 1 backspace")
        try expect(abs(summary.backspaceRatio - 0.25) < 0.001, "Expected 0.25 backspace ratio")
        try expect(summary.shortcuts == 1 && summary.shortcutBreakdown["copy"] == 1, "Expected copy shortcut count")
        try expect(summary.secureBlockedEvents == 1, "Expected 1 secure blocked event")
        try expect(summary.mouseClicks == 1 && summary.scrollEvents == 1, "Expected click & scroll")
        try expect(abs(summary.pointerDistancePx - 50) < 0.1, "Expected 50px pointer distance")
        try expect(summary.interKeyMedianMs != nil && summary.interKeyP90Ms != nil, "Expected latency percentiles")
        try expect(bucket.isEmpty, "Bucket should reset after flush")

        // 批量合入指针/点击/滚轮增量（避免高频事件逐条唤醒主线程）
        bucket.mergePointerDeltas(clicks: 3, scrolls: 5, pointerDistancePx: 120.4, earliestAt: 50.0)
        bucket.mergePointerDeltas(clicks: 2, scrolls: 1, pointerDistancePx: 30.2, earliestAt: 60.0)
        try expect(bucket.flush(at: 70.0, minWindowSeconds: 30.0) == nil, "Merged deltas should respect window start 50.0")
        guard let merged = bucket.flush(at: 81.0, minWindowSeconds: 30.0) else {
            throw Failure("Expected merged rhythm summary")
        }
        try expect(abs(merged.windowStart - 50.0) < 0.001, "Expected earliestAt as windowStart")
        try expect(merged.mouseClicks == 5, "Expected 5 merged clicks")
        try expect(merged.scrollEvents == 6, "Expected 6 merged scrolls")
        try expect(abs(merged.pointerDistancePx - 151.0) < 0.1, "Expected rounded merged pointer distance 151")
        try expect(bucket.isEmpty, "Bucket should reset after merged flush")
    }

    func hiddenBubbleCadence() throws {
        var gate = HiddenBubbleGate(minWaitSeconds: 90, interruptionMinWaitSeconds: 25, cooldownSeconds: 300, displaySeconds: 5)
        try expect(!gate.shouldShow(taskID: 1, waitedSeconds: 30, protectedInterruption: false, at: 100), "Short normal wait blocked")
        try expect(gate.shouldShow(taskID: 1, waitedSeconds: 95, protectedInterruption: false, at: 200), "Normal wait >= 90s allowed")
        try expect(!gate.shouldShow(taskID: 2, waitedSeconds: 120, protectedInterruption: true, at: 350), "Cooldown blocks another bubble")
        try expect(!gate.shouldShow(taskID: 1, waitedSeconds: 300, protectedInterruption: false, at: 550), "Same task extended cooldown")
        try expect(gate.shouldShow(taskID: 2, waitedSeconds: 30, protectedInterruption: true, at: 550), "Interruption wait >= 25s allowed after cooldown")
    }

    func dailyDigestBuilder() throws {
        let empty = ChronicleDigestBuilder.buildMarkdown(ChronicleDigestInput(day: "2026-12-30"))
        try expect(empty.contains("2026-12-30"), "Digest must include day header")
        try expect(empty.contains("当日无坐姿采样") && empty.contains("当日无应用切换记录") && empty.contains("当日无 Git 提交"), "Empty digest should emit clean fallbacks")
        try expect(empty.utf8.count <= 2400, "Empty digest must respect byte budget")

        let hugeCommits = (1...30).map { i in
            ChronicleDigestInput.GitCommitItem(repo: "mokuku-very-long-repo-\(i)", subject: String(repeating: "修复性能与体验问题", count: 6), shortHash: "abcdef\(i)")
        }
        let rich = ChronicleDigestInput(
            day: "2026-12-30",
            totalEvents: 420,
            totalKeyframes: 12,
            postureSamples: 60,
            seatedRatio: 0.85,
            strainMinutes: 4.5,
            medianHeadRollDeg: -1.8,
            medianShoulderTiltDeg: 0.7,
            keystrokes: 3200,
            backspaces: 160,
            mouseClicks: 540,
            scrollEvents: 900,
            secureBlockedEvents: 8,
            utteranceCount: 42,
            clipboardCount: 19,
            highlights: ["修复活动监视器误报", "整理 V2.6 每日切片结构"],
            topApps: [
                .init(appName: "Xcode", minutes: 95.5, eventCount: 30),
                .init(appName: "Google Chrome", minutes: 42.0, eventCount: 45)
            ],
            gitCommits: hugeCommits,
            aiSessions: [.init(source: "dsh", title: "规划 V2.6 外部产出钩子")]
        )
        let md = ChronicleDigestBuilder.buildMarkdown(rich, maxBytes: 2400)
        try expect(md.contains("## L1 身体与坐姿") && md.contains("85%"), "Rich digest must contain L1 section")
        try expect(md.contains("Xcode: 95.5 min"), "Rich digest must contain L2 app summary")
        try expect(md.contains("## L3 输入节奏与剪贴板") && md.contains("5.0%"), "Rich digest must contain L3 backspace ratio")
        try expect(md.contains("### 近期焦点摘录") && md.contains("修复活动监视器误报"), "Rich digest must contain highlights")
        try expect(md.contains("## L5 外部产出") && md.contains("Git 提交"), "Rich digest must contain L5 section")
        try expect(md.utf8.count <= 2400, "Rich digest must strictly stay within 2400 bytes, got \(md.utf8.count)")
    }

    private struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw Failure(message) }
    }
}
