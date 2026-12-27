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
}
