import Foundation
import PostureCore

struct WorkspaceClipboardChecks {
    func hotkeySpecAndCodable() throws {
        expectTrue(HotkeySpec.cmdCtrlLeft.isValid)
        expectTrue(HotkeySpec.cmdShiftC.isValid)
        expectTrue(HotkeySpec.optTab.isValid)
        expectFalse(HotkeySpec(keyCode: 8, modifiers: []).isValid)
        expectFalse(HotkeySpec(keyCode: 200, modifiers: [.command]).isValid)

        expectEqual(HotkeySpec.cmdCtrlLeft.displayString, "⌃⌘←")
        expectEqual(HotkeySpec.cmdShiftC.displayString, "⇧⌘C")
        expectEqual(HotkeySpec.cmdCtrlOptRight.displayString, "⌃⌥⌘→")
        expectEqual(HotkeySpec.optTab.displayString, "⌥Tab")
        expectEqual(HotkeySpec.cmdShiftC.displayTokens, ["⇧", "⌘", "C"])
        expectEqual(HotkeySpec.cmdCtrlOptRight.spacedDisplayString, "⌃ ⌥ ⌘ →")
        expectEqual(HotkeySpec.cmdCtrlC.modifiers.carbonFlags, 256 | 4096)

        let data = try JSONEncoder().encode(HotkeySpec.cmdCtrlOptLeft)
        let decoded = try JSONDecoder().decode(HotkeySpec.self, from: data)
        expectEqual(decoded, HotkeySpec.cmdCtrlOptLeft)
    }

    func windowTilingCoordinatesAndCycle() throws {
        // 主屏 1920x1080（逻辑像素），副屏在右侧 1470x956（顶部对齐）。
        let mainFrame = ScreenRect.appKitToAX(x: 0, y: 0, width: 1920, height: 1080, primaryHeight: 1080)
        expectEqual(mainFrame, ScreenRect(x: 0, y: 0, width: 1920, height: 1080))
        let back = ScreenRect.axToAppKit(mainFrame, primaryHeight: 1080)
        expectEqual(back.x, 0, accuracy: 0.01)
        expectEqual(back.y, 0, accuracy: 0.01)
        expectEqual(back.width, 1920, accuracy: 0.01)
        expectEqual(back.height, 1080, accuracy: 0.01)

        let visibleMain = ScreenRect(x: 0, y: 25, width: 1920, height: 1055)
        let mainDisplay = DisplayGeometry(id: "main", name: "P275MV", frame: mainFrame, visibleFrame: visibleMain)
        let extFrame = ScreenRect(x: 1920, y: 0, width: 1470, height: 956)
        let extVisible = ScreenRect(x: 1920, y: 37, width: 1470, height: 919)
        let extDisplay = DisplayGeometry(id: "builtin", name: "内建屏", frame: extFrame, visibleFrame: extVisible)
        let displays = [extDisplay, mainDisplay]

        expectEqual(WindowTilingMath.sortedDisplays(displays).map(\.id), ["main", "builtin"])

        // 左半屏循环：1/2 -> 2/3 -> 1/3 -> 1/2
        let initial = ScreenRect(x: 200, y: 120, width: 900, height: 600)
        let left1 = WindowTilingMath.targetFrame(for: .leftCycle, current: initial, displays: displays)
        expectNotNil(left1)
        expectEqual(left1!.label, "左 1/2")
        expectEqual(left1!.frame, ScreenRect(x: 0, y: 25, width: 960, height: 1055))

        let left2 = WindowTilingMath.targetFrame(for: .leftCycle, current: left1!.frame, displays: displays)
        expectEqual(left2?.label, "左 2/3")
        expectEqual(left2?.frame.width ?? 0, 1280, accuracy: 1)

        let left3 = WindowTilingMath.targetFrame(for: .leftCycle, current: left2!.frame, displays: displays)
        expectEqual(left3?.label, "左 1/3")
        expectEqual(left3?.frame.width ?? 0, 640, accuracy: 1)

        let left4 = WindowTilingMath.targetFrame(for: .leftCycle, current: left3!.frame, displays: displays)
        expectEqual(left4?.label, "左 1/2")

        // 右半屏循环：1/2 -> 2/3 -> 1/3
        let right1 = WindowTilingMath.targetFrame(for: .rightCycle, current: initial, displays: displays)
        expectEqual(right1?.label, "右 1/2")
        expectEqual(right1?.frame, ScreenRect(x: 960, y: 25, width: 960, height: 1055))

        let right2 = WindowTilingMath.targetFrame(for: .rightCycle, current: right1!.frame, displays: displays)
        expectEqual(right2?.label, "右 2/3")
        expectEqual(right2?.frame.x ?? 0, 640, accuracy: 1)

        // 最大化 / 合理大小 / 居中
        let maxRes = WindowTilingMath.targetFrame(for: .maximize, current: initial, displays: displays)
        expectEqual(maxRes?.frame, visibleMain)
        expectEqual(maxRes?.label, "最大化")

        let reason = WindowTilingMath.targetFrame(for: .reasonableSize, current: initial, displays: displays)
        expectNotNil(reason)
        expectTrue(reason!.frame.width >= 900 && reason!.frame.width <= 1360)
        expectEqual(reason!.frame.midX, visibleMain.midX, accuracy: 1.5)

        let centered = WindowTilingMath.targetFrame(for: .center, current: ScreenRect(x: 10, y: 40, width: 800, height: 500), displays: displays)
        expectEqual(centered?.frame.midX ?? 0, visibleMain.midX, accuracy: 1.0)
        expectEqual(centered?.frame.midY ?? 0, visibleMain.midY, accuracy: 1.0)

        // 跨屏投递与边界钳制
        let movedMax = WindowTilingMath.targetFrame(for: .nextDisplay, current: visibleMain, displays: displays)
        expectEqual(movedMax?.frame, extVisible)
        expectEqual(movedMax?.label, "移至 内建屏")

        let movedBack = WindowTilingMath.targetFrame(for: .previousDisplay, current: ScreenRect(x: 2000, y: 100, width: 900, height: 600), displays: displays)
        expectNotNil(movedBack)
        expectTrue(movedBack!.frame.x >= visibleMain.x && movedBack!.frame.maxX <= visibleMain.maxX)
        expectTrue(movedBack!.frame.y >= visibleMain.y && movedBack!.frame.maxY <= visibleMain.maxY)

        // 单屏不支持跨屏
        expectNil(WindowTilingMath.targetFrame(for: .nextDisplay, current: initial, displays: [mainDisplay]))
    }

    func windowUndoHistoryDedupAndCap() throws {
        var history = WindowUndoHistory(maxDepth: 3)
        history.record(windowKey: "w1", frame: ScreenRect(x: 0, y: 0, width: 100, height: 100))
        history.record(windowKey: "w1", frame: ScreenRect(x: 1, y: 2, width: 100, height: 100)) // 去重
        expectEqual(history.depth(for: "w1"), 1)
        history.record(windowKey: "w1", frame: ScreenRect(x: 200, y: 0, width: 200, height: 200))
        history.record(windowKey: "w1", frame: ScreenRect(x: 400, y: 0, width: 300, height: 300))
        history.record(windowKey: "w1", frame: ScreenRect(x: 600, y: 0, width: 400, height: 400))
        expectEqual(history.depth(for: "w1"), 3)
        expectEqual(history.pop(windowKey: "w1")?.x ?? -1, 600, accuracy: 0.1)
        expectEqual(history.pop(windowKey: "w1")?.x ?? -1, 400, accuracy: 0.1)
        expectEqual(history.pop(windowKey: "w1")?.x ?? -1, 200, accuracy: 0.1)
        expectNil(history.pop(windowKey: "w1"))
    }

    func switcherMRUAndChromeParsing() throws {
        let raw = "101\u{1F}1\u{1F}1\u{1F}GitHub, Pull Request\u{1F}https://github.com/go1f/mokuku\u{1E}" +
                  "101\u{1F}2\u{1F}0\u{1F}Docs\nGuide\u{1F}https://www.apple.com/macos/\u{1E}" +
                  "102\u{1F}1\u{1F}0\u{1F}Local Tab\u{1F}chrome://settings/\u{1E}"
        let parsed = SwitcherMRUTracker.parseChromeTabsOutput(raw)
        expectEqual(parsed.count, 3)
        expectEqual(parsed[0].title, "GitHub, Pull Request")
        expectEqual(parsed[0].host, "github.com")
        expectTrue(parsed[0].isActive)
        expectEqual(parsed[1].host, "apple.com")
        expectEqual(parsed[1].title, "Docs Guide")
        expectEqual(parsed[2].host, "settings")

        let winA = SwitcherItem(
            id: "win:10:1", title: "Mokuku — Project A", subtitle: "Antigravity",
            appName: "Antigravity", bundleID: "com.google.antigravity", displayName: "P275MV",
            kind: .window(pid: 10, windowNumber: 1, bundleID: "com.google.antigravity", appName: "Antigravity", title: "Mokuku — Project A", displayName: "P275MV", isMinimized: false)
        )
        let winB = SwitcherItem(
            id: "win:10:2", title: "Raycast — Project B", subtitle: "Antigravity",
            appName: "Antigravity", bundleID: "com.google.antigravity", displayName: "内建屏",
            kind: .window(pid: 10, windowNumber: 2, bundleID: "com.google.antigravity", appName: "Antigravity", title: "Raycast — Project B", displayName: "内建屏", isMinimized: false)
        )
        let winChrome = SwitcherItem(
            id: "win:20:3", title: "Chrome Window", subtitle: "Google Chrome",
            appName: "Google Chrome", bundleID: SwitcherMRUTracker.chromeBundleID, displayName: "P275MV",
            kind: .window(pid: 20, windowNumber: 3, bundleID: SwitcherMRUTracker.chromeBundleID, appName: "Google Chrome", title: "Chrome Window", displayName: "P275MV", isMinimized: false)
        )

        var tracker = SwitcherMRUTracker()
        tracker.recordWindowFocus(key: "win:10:1", at: 100)
        tracker.recordChromeTabFocus(key: parsed[1].mruKey, at: 200)
        tracker.recordWindowFocus(key: "win:10:2", at: 300)

        let merged = tracker.buildOrderedItems(
            windows: [winA, winB, winChrome],
            chromeTabs: parsed,
            includeChromeTabs: true,
            activeWindowKey: "win:10:2",
            activeChromeTabKey: nil
        )
        // Chrome 普通窗口应被 3 个标签页替代，共 2 + 3 = 5 项。
        expectEqual(merged.count, 5)
        expectFalse(merged.contains(where: { $0.id == "win:20:3" }))
        expectEqual(merged[0].id, "win:10:2")
        expectEqual(merged[1].id, parsed[1].mruKey)
        expectEqual(merged[2].id, "win:10:1")
        expectEqual(SwitcherMRUTracker.initialSelectionIndex(itemCount: merged.count), 1)

        // 关闭 Chrome 融合时保留原始 Chrome 窗口。
        let noChrome = tracker.buildOrderedItems(
            windows: [winA, winB, winChrome],
            chromeTabs: parsed,
            includeChromeTabs: false,
            activeWindowKey: "win:10:2",
            activeChromeTabKey: nil
        )
        expectEqual(noChrome.count, 3)
        expectTrue(noChrome.contains(where: { $0.id == "win:20:3" }))

        // 模糊搜索
        let filtered = SwitcherMRUTracker.filter(items: merged, query: "apple")
        expectEqual(filtered.count, 1)
        expectEqual(filtered[0].id, parsed[1].mruKey)
        let subseq = SwitcherMRUTracker.filter(items: merged, query: "mkk")
        expectTrue(subseq.contains(where: { $0.id == "win:10:1" }))
    }

    func clipboardStoreDedupPinAndPersistence() throws {
        var store = ClipboardHistoryStore(maxItems: 10)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        let textEntry = ClipboardEntry(createdAt: t0, kind: .text, contentHash: "h_txt", text: "Hello\nWorld", sourceAppName: "Xcode")
        expectTrue(store.upsert(textEntry).isEmpty)
        expectEqual(textEntry.summaryTitle, "Hello World")

        let imgEntry = ClipboardEntry(createdAt: t0.addingTimeInterval(1), kind: .image, contentHash: "h_img", imageFileName: "a.png", imageWidth: 800, imageHeight: 600, byteSize: 1024, sourceAppName: "macshot")
        expectTrue(store.upsert(imgEntry).isEmpty)
        expectEqual(imgEntry.summaryTitle, "图片 800×600")

        let fileEntry = ClipboardEntry(createdAt: t0.addingTimeInterval(2), kind: .files, contentHash: "h_file", filePaths: ["/tmp/a.pdf", "/tmp/b.pdf"], sourceAppName: "访达")
        expectTrue(store.upsert(fileEntry).isEmpty)
        expectEqual(fileEntry.summaryTitle, "a.pdf 等 2 项")

        // 置顶第一条文本项，并重复插入图片验证去重与孤立 blob 返还。
        store.togglePin(id: textEntry.id)
        let dupImg = ClipboardEntry(createdAt: t0.addingTimeInterval(10), kind: .image, contentHash: "h_img", imageFileName: "a_dup.png", imageWidth: 800, imageHeight: 600)
        let orphans = store.upsert(dupImg)
        expectEqual(orphans, ["a_dup.png"])
        expectEqual(store.entries.count, 3)
        expectEqual(store.entries[0].id, textEntry.id) // 置顶项始终在前
        expectEqual(store.entries[1].contentHash, "h_img") // 去重后浮到非置顶首位

        // 填充至超过 maxItems=10，确认置顶项不被淘汰且返回淘汰图片的 blob。
        var evictedBlobs: [String] = []
        for i in 0..<10 {
            let e = ClipboardEntry(
                createdAt: t0.addingTimeInterval(Double(20 + i)),
                kind: i == 5 ? .image : .text,
                contentHash: "fill_\(i)",
                text: "item \(i)",
                imageFileName: i == 5 ? "keep_me.png" : nil
            )
            evictedBlobs.append(contentsOf: store.upsert(e))
        }
        expectEqual(store.entries.count, 10)
        expectTrue(store.entries.contains(where: { $0.id == textEntry.id }))
        expectTrue(evictedBlobs.contains("a.png"))
        expectFalse(evictedBlobs.contains("keep_me.png"))

        // 搜索过滤（含类型关键词）
        expectEqual(store.filtered(query: "item 9").count, 1)
        expectEqual(store.filtered(query: "hello").count, 1)
        expectEqual(store.filtered(query: "图片").count, 1)

        // JSON 编码/解码往返
        let encoded = try store.encode()
        let restored = try ClipboardHistoryStore.decode(encoded, maxItems: 10)
        expectEqual(restored.entries.count, store.entries.count)
        expectEqual(restored.entries.first?.id, textEntry.id)
        expectTrue(restored.entries.first?.pinned == true)

        // 清空非置顶保留置顶
        _ = store.clear(keepPinned: true)
        expectEqual(store.entries.count, 1)
        expectEqual(store.entries[0].id, textEntry.id)
    }

    func multiBrowserFusion() throws {
        let chromeRaw = "1\u{1F}1\u{1F}1\u{1F}Chrome Doc\u{1F}https://developer.apple.com\u{1E}"
        let edgeRaw = "2\u{1F}1\u{1F}0\u{1F}Edge Portal\u{1F}https://edge.example.com\u{1E}"
        let safariRaw = "3\u{1F}1\u{1F}0\u{1F}Safari Blog\u{1F}https://webkit.org\u{1E}"
        let tabs = SwitcherMRUTracker.parseBrowserTabsOutput(chromeRaw, browser: .chrome)
            + SwitcherMRUTracker.parseBrowserTabsOutput(edgeRaw, browser: .edge)
            + SwitcherMRUTracker.parseBrowserTabsOutput(safariRaw, browser: .safari)

        let winChrome = SwitcherItem(id: "w1", title: "Chrome", subtitle: "", appName: "Google Chrome", bundleID: SupportedBrowser.chrome.bundleID, displayName: "", kind: .window(pid: 1, windowNumber: 1, bundleID: SupportedBrowser.chrome.bundleID, appName: "Google Chrome", title: "Chrome", displayName: "", isMinimized: false))
        let winEdge = SwitcherItem(id: "w2", title: "Edge", subtitle: "", appName: "Microsoft Edge", bundleID: SupportedBrowser.edge.bundleID, displayName: "", kind: .window(pid: 2, windowNumber: 2, bundleID: SupportedBrowser.edge.bundleID, appName: "Microsoft Edge", title: "Edge", displayName: "", isMinimized: false))
        let winSafari = SwitcherItem(id: "w3", title: "Safari", subtitle: "", appName: "Safari", bundleID: SupportedBrowser.safari.bundleID, displayName: "", kind: .window(pid: 3, windowNumber: 3, bundleID: SupportedBrowser.safari.bundleID, appName: "Safari", title: "Safari", displayName: "", isMinimized: false))

        var tracker = SwitcherMRUTracker()
        tracker.recordChromeTabFocus(key: tabs[1].mruKey, at: 500)
        tracker.recordChromeTabFocus(key: tabs[2].mruKey, at: 300)

        let merged = tracker.buildOrderedItems(
            windows: [winChrome, winEdge, winSafari],
            browserTabs: tabs,
            enabledBrowsers: [.chrome, .edge, .safari],
            activeWindowKey: nil,
            activeBrowserTabKeys: [.chrome: tabs[0].mruKey]
        )
        expectEqual(merged.count, 3)
        expectEqual(merged[0].bundleID, SupportedBrowser.chrome.bundleID)
        expectEqual(merged[1].bundleID, SupportedBrowser.edge.bundleID)
        expectEqual(merged[2].bundleID, SupportedBrowser.safari.bundleID)
        expectTrue(merged[1].subtitle.contains("Edge"))
        expectTrue(merged[2].subtitle.contains("Safari"))

        // 若 Safari 未返回标签页（如未授权），应保留 Safari 原生窗口而不消失
        let partial = tracker.buildOrderedItems(
            windows: [winChrome, winEdge, winSafari],
            browserTabs: Array(tabs.prefix(2)),
            enabledBrowsers: [.chrome, .edge, .safari],
            activeWindowKey: nil,
            activeBrowserTabKeys: [:]
        )
        expectTrue(partial.contains(where: { $0.id == "w3" }))

        // 前台是非浏览器应用（如 Antigravity）时，各浏览器的活跃标签页不得抢占 index 0
        let winAG = SwitcherItem(id: "win:99:1", title: "Antigravity", subtitle: "", appName: "Antigravity", bundleID: "com.google.antigravity", displayName: "", kind: .window(pid: 99, windowNumber: 1, bundleID: "com.google.antigravity", appName: "Antigravity", title: "Antigravity", displayName: "", isMinimized: false))
        var mru = SwitcherMRUTracker()
        mru.recordWindowFocus(key: "win:99:1", at: 100)
        mru.recordChromeTabFocus(key: tabs[0].mruKey, at: 90)
        let frontAG = mru.buildOrderedItems(
            windows: [winAG, winChrome, winEdge, winSafari],
            browserTabs: tabs,
            enabledBrowsers: [.chrome, .edge, .safari],
            activeWindowKey: "win:99:1",
            activeBrowserTabKeys: [.chrome: tabs[0].mruKey, .edge: tabs[1].mruKey, .safari: tabs[2].mruKey],
            activeAppBundleID: "com.google.antigravity"
        )
        expectEqual(frontAG[0].id, "win:99:1")
        expectEqual(frontAG[1].id, tabs[0].mruKey)

        // 连续模拟 A -> B -> 轻按切回 A -> 轻按切回 B（含窗口 <-> Chrome 标签页互切）
        mru.recordChromeTabFocus(key: tabs[0].mruKey, at: 200)
        let atB = mru.buildOrderedItems(
            windows: [winAG, winChrome],
            browserTabs: [tabs[0]],
            enabledBrowsers: [.chrome],
            activeWindowKey: nil,
            activeBrowserTabKeys: [.chrome: tabs[0].mruKey],
            activeAppBundleID: SupportedBrowser.chrome.bundleID
        )
        expectEqual(atB[0].id, tabs[0].mruKey)
        expectEqual(atB[SwitcherMRUTracker.initialSelectionIndex(itemCount: atB.count)].id, "win:99:1")

        mru.recordWindowFocus(key: "win:99:1", at: 300)
        let backAtA = mru.buildOrderedItems(
            windows: [winAG, winChrome],
            browserTabs: [tabs[0]],
            enabledBrowsers: [.chrome],
            activeWindowKey: "win:99:1",
            activeBrowserTabKeys: [.chrome: tabs[0].mruKey],
            activeAppBundleID: "com.google.antigravity"
        )
        expectEqual(backAtA[0].id, "win:99:1")
        expectEqual(backAtA[SwitcherMRUTracker.initialSelectionIndex(itemCount: backAtA.count)].id, tabs[0].mruKey)

        // V2.6：浏览器标签页浏览态上限 3 个（优先活跃/MRU），其它应用窗口全部保留；搜索仍能命中第 8 个标签页
        let manyTabsRaw = (1...8).map { idx in
            "10\u{1F}\(idx)\u{1F}\(idx == 8 ? 1 : 0)\u{1F}Tab \(idx)\u{1F}https://site\(idx).example.com\u{1E}"
        }.joined()
        let manyTabs = SwitcherMRUTracker.parseBrowserTabsOutput(manyTabsRaw, browser: .chrome)
        let appWindows = [
            SwitcherItem(id: "app:1", title: "Xcode", subtitle: "", appName: "Xcode", bundleID: "com.apple.dt.Xcode", displayName: "", kind: .window(pid: 101, windowNumber: 1, bundleID: "com.apple.dt.Xcode", appName: "Xcode", title: "Xcode", displayName: "", isMinimized: false)),
            SwitcherItem(id: "app:2", title: "Finder", subtitle: "", appName: "Finder", bundleID: "com.apple.finder", displayName: "", kind: .window(pid: 102, windowNumber: 2, bundleID: "com.apple.finder", appName: "Finder", title: "Finder", displayName: "", isMinimized: false)),
            SwitcherItem(id: "app:3", title: "Terminal", subtitle: "", appName: "Terminal", bundleID: "com.apple.Terminal", displayName: "", kind: .window(pid: 103, windowNumber: 3, bundleID: "com.apple.Terminal", appName: "Terminal", title: "Terminal", displayName: "", isMinimized: false))
        ]
        var capTracker = SwitcherMRUTracker()
        capTracker.recordChromeTabFocus(key: manyTabs[0].mruKey, at: 900)
        capTracker.recordChromeTabFocus(key: manyTabs[1].mruKey, at: 800)
        let fullOrdered = capTracker.buildOrderedItems(
            windows: appWindows,
            browserTabs: manyTabs,
            enabledBrowsers: [.chrome],
            activeWindowKey: "app:1",
            activeBrowserTabKeys: [.chrome: manyTabs[7].mruKey],
            activeAppBundleID: "com.apple.dt.Xcode"
        )
        let capped = SwitcherMRUTracker.capBrowserTabs(fullOrdered, maxTotal: 3)
        expectEqual(capped.count, 6)
        expectEqual(capped.filter(\.isChromeTab).count, 3)
        expectEqual(capped.filter { !$0.isChromeTab }.count, 3)
        // 无分数时活跃标签 Tab 8 应胜出非活跃标签，排在 Tab 1/Tab 2 之后占据第 3 个名额
        expectTrue(capped.contains(where: { $0.id == manyTabs[0].mruKey }))
        expectTrue(capped.contains(where: { $0.id == manyTabs[1].mruKey }))
        expectTrue(capped.contains(where: { $0.id == manyTabs[7].mruKey }))
        // 模糊搜索从全量列表中仍能找回未进入浏览态前 3 的 Tab 5
        expectEqual(SwitcherMRUTracker.filter(items: fullOrdered, query: "site5").map(\.id), [manyTabs[4].mruKey])
    }

    func switcherGestureQuickTap() throws {
        // 1. 轻按瞬间已松开：零闪烁直接秒切
        var gm = SwitcherGestureMachine(panelDelaySeconds: 0.12)
        expectEqual(gm.onTriggerTab(reverse: false, modifierAlreadyReleased: true, at: 1.0), .commitImmediate(reverse: false))
        expectEqual(gm.state, .idle)

        // 2. 120ms 缓冲期内松开修饰键：不弹面板直接秒切
        expectEqual(gm.onTriggerTab(reverse: false, modifierAlreadyReleased: false, at: 2.0), .prepareAndArmPanel(reverse: false))
        expectEqual(gm.state, .armedNoPanel)
        expectEqual(gm.onModifierReleased(at: 2.06), .commitSelected)
        expectEqual(gm.state, .idle)

        // 3. 长按超过 120ms：展开面板 -> 再按 Tab 步进 -> 松开提交
        expectEqual(gm.onTriggerTab(reverse: false, modifierAlreadyReleased: false, at: 3.0), .prepareAndArmPanel(reverse: false))
        expectEqual(gm.onPanelGraceElapsed(at: 3.13), .showPanelNow)
        expectEqual(gm.state, .panelHold)
        expectEqual(gm.onTriggerTab(reverse: false, modifierAlreadyReleased: false, at: 3.20), .step(delta: 1))
        expectEqual(gm.onModifierReleased(at: 3.30), .commitSelected)
        expectEqual(gm.state, .idle)

        // 4. 按住后打字进入粘性搜索：松开修饰键绝不自动提交
        expectEqual(gm.onTriggerTab(reverse: false, modifierAlreadyReleased: false, at: 4.0), .prepareAndArmPanel(reverse: false))
        expectEqual(gm.onTypeToSearch("f"), .enterSearch(initialText: "f"))
        expectEqual(gm.state, .stickySearch)
        expectEqual(gm.onModifierReleased(at: 4.20), .none)
        expectEqual(gm.state, .stickySearch)
    }

    func pluginVersionCompare() throws {
        expectTrue(PluginVersionCompare.isNewer("2.5.1", than: "2.5.0"))
        expectTrue(PluginVersionCompare.isNewer("1.10.0", than: "1.2.0"))
        expectTrue(PluginVersionCompare.isNewer("v1.0.1", than: "1.0.0"))
        expectFalse(PluginVersionCompare.isNewer("2.5.0", than: "2.5.0"))
        expectFalse(PluginVersionCompare.isNewer("2.4.9", than: "2.5.0"))
    }

    func switcherTapSessionRaces() throws {
        var state = SwitcherTapSessionState()

        // 1. 快速连按两代竞态：gen 1 的延迟 close 不得抹掉 gen 2 的 holdSessionActive
        let g1 = state.onTriggerTabDown(modifier: .command, at: 10.00)
        expectEqual(g1, 1)
        expectTrue(state.holdSessionActive)
        expectTrue(state.consumeSwallowedTabKeyUp())
        expectFalse(state.consumeSwallowedTabKeyUp())
        let rel1 = state.onModifierFlagsChanged(activeModifierStillHeld: false)
        expectEqual(rel1, 1)
        expectTrue(state.isGenerationRecordedReleased(1))
        expectFalse(state.holdSessionActive)

        // gen 2 已按下，但 gen 1 的主线程 commitSelection 晚到并调用 setPanelState(open: false, forGeneration: 1)
        let g2 = state.onTriggerTabDown(modifier: .command, at: 10.05)
        expectEqual(g2, 2)
        expectTrue(state.holdSessionActive)
        state.setPanelState(open: false, holdMode: false, forGeneration: 1)
        expectTrue(state.holdSessionActive)
        let rel2 = state.onModifierFlagsChanged(activeModifierStillHeld: false)
        expectEqual(rel2, 2)
        expectTrue(state.isGenerationRecordedReleased(2))

        // 2. onTapDisabled 在修饰键已松开时释放卡死会话
        let g3 = state.onTriggerTabDown(modifier: .command, at: 11.00)
        expectEqual(g3, 3)
        expectNil(state.onTapDisabled(activeModifierStillHeld: true))
        expectTrue(state.holdSessionActive)
        expectEqual(state.onTapDisabled(activeModifierStillHeld: false), 3)
        expectFalse(state.holdSessionActive)

        // 3. 孤儿超时（!isPanelOpen && > 1.0s）自动开启新代次
        let g4 = state.onTriggerTabDown(modifier: .command, at: 20.00)
        expectEqual(g4, 4)
        let g5 = state.onTriggerTabDown(modifier: .command, at: 21.50)
        expectEqual(g5, 5)
        expectTrue(state.holdSessionActive)
    }

    func switcherFallbackCurrentPinningAndSelection() throws {
        let chromeRaw = "1\u{1F}1\u{1F}1\u{1F}Docs\u{1F}https://docs.example.com\u{1E}" +
            "1\u{1F}2\u{1F}0\u{1F}Issue\u{1F}https://github.com/go1f/mokuku\u{1E}"
        let tabs = SwitcherMRUTracker.parseBrowserTabsOutput(chromeRaw, browser: .chrome)
        let winAG = SwitcherItem(
            id: "win:99:1", title: "Antigravity", subtitle: "", appName: "Antigravity",
            bundleID: "com.google.antigravity", displayName: "",
            kind: .window(pid: 99, windowNumber: 1, bundleID: "com.google.antigravity", appName: "Antigravity", title: "Antigravity", displayName: "", isMinimized: false)
        )
        let winChrome = SwitcherItem(
            id: "win:20:1", title: "Chrome", subtitle: "", appName: "Google Chrome",
            bundleID: SupportedBrowser.chrome.bundleID, displayName: "",
            kind: .window(pid: 20, windowNumber: 1, bundleID: SupportedBrowser.chrome.bundleID, appName: "Google Chrome", title: "Chrome", displayName: "", isMinimized: false)
        )
        let winFinder = SwitcherItem(
            id: "win:30:1", title: "Finder", subtitle: "", appName: "Finder",
            bundleID: "com.apple.finder", displayName: "",
            kind: .window(pid: 30, windowNumber: 1, bundleID: "com.apple.finder", appName: "Finder", title: "Finder", displayName: "", isMinimized: false)
        )

        var tracker = SwitcherMRUTracker()
        tracker.recordWindowFocus(key: "win:99:1", at: 500)
        tracker.recordChromeTabFocus(key: tabs[1].mruKey, at: 400)
        // 模拟浏览器当前标签 URL 刚变化导致 activeBrowserTabKeys 未命中：凭 activeAppBundleID 将 isActive 标签置顶至 index 0
        let orderedChrome = tracker.buildOrderedItems(
            windows: [winAG, winChrome, winFinder],
            browserTabs: tabs,
            enabledBrowsers: [.chrome],
            activeWindowKey: nil,
            activeBrowserTabKeys: [.chrome: "chrome:1:https://stale-url.example.com"],
            activeAppBundleID: SupportedBrowser.chrome.bundleID
        )
        expectEqual(orderedChrome[0].id, tabs[0].mruKey)
        expectEqual(orderedChrome[1].id, "win:99:1")
        expectEqual(
            SwitcherMRUTracker.initialSelectionIndex(
                items: orderedChrome,
                activeWindowKey: nil,
                activeAppBundleID: SupportedBrowser.chrome.bundleID
            ),
            1
        )

        // 模拟过期 activeWindowKey 不在列表中：仍凭 activeAppBundleID 把当前前台应用置顶至 index 0
        tracker.recordWindowFocus(key: "win:30:1", at: 300)
        let orderedStale = tracker.buildOrderedItems(
            windows: [winAG, winFinder],
            browserTabs: [],
            enabledBrowsers: [],
            activeWindowKey: "win:30:9999",
            activeBrowserTabKeys: [:],
            activeAppBundleID: "com.apple.finder"
        )
        expectEqual(orderedStale[0].id, "win:30:1")
        expectEqual(orderedStale[1].id, "win:99:1")
        expectEqual(
            SwitcherMRUTracker.initialSelectionIndex(
                items: orderedStale,
                activeWindowKey: "win:30:9999",
                activeAppBundleID: "com.apple.finder"
            ),
            1
        )

        // 当前前台应用完全不在列表中时，默认直接选 index 0（上一个有效窗口）
        expectEqual(
            SwitcherMRUTracker.initialSelectionIndex(
                items: [winAG, winFinder],
                activeWindowKey: "win:77:1",
                activeAppBundleID: "com.unknown.app"
            ),
            0
        )
    }
}
