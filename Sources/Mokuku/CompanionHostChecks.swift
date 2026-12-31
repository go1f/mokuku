import AppKit
import CoreText
import SwiftUI
import PostureCore

@MainActor
enum CompanionHostChecks {
    static func run() {
        let app = NSApplication.shared
        Task { @MainActor in
            do {
                try await check()
                print("PASS extensions: background catalog, preview shortcut, native menus, settings routes, artwork and restart")
                exit(0)
            } catch {
                fputs("Extension check failed: \(error)\n", stderr)
                exit(1)
            }
        }
        app.run()
    }

    private struct CheckFailure: LocalizedError {
        let detail: String
        var errorDescription: String? { detail }
    }

    private static func require(_ condition: @autoclosure () -> Bool,
                                _ detail: String = "Unexpected host state", line: UInt = #line) throws {
        guard condition() else { throw CheckFailure(detail: "Line \(line): \(detail)") }
    }

    private static func check() async throws {
        let prevWindowHooks = WindowWorkspaceExtension.disableSystemHooksForTesting
        let prevClipHooks = ClipboardExtension.disableSystemHooksForTesting
        let prevClipSensorHooks = ClipboardSensorService.disableSystemHooksForTesting
        let prevInputSensorHooks = InputSensorService.disableSystemHooksForTesting
        let prevLaunchAtLoginHooks = LaunchAtLoginManager.disableSystemHooksForTesting
        let prevExternalOutputHooks = ExternalOutputCollector.disableSystemHooksForTesting
        let prevClipDir = ClipboardExtension.testStorageDirectory
        let prevUsageURL = UsageTracker.testStorageURL
        let tempClipDir = FileManager.default.temporaryDirectory.appendingPathComponent("mokuku-clip-check-" + UUID().uuidString, isDirectory: true)
        let tempUsageURL = tempClipDir.appendingPathComponent("usage-counts.json")
        WindowWorkspaceExtension.disableSystemHooksForTesting = true
        ClipboardExtension.disableSystemHooksForTesting = true
        ClipboardSensorService.disableSystemHooksForTesting = true
        InputSensorService.disableSystemHooksForTesting = true
        LaunchAtLoginManager.disableSystemHooksForTesting = true
        ExternalOutputCollector.disableSystemHooksForTesting = true
        ClipboardExtension.testStorageDirectory = tempClipDir
        UsageTracker.testStorageURL = tempUsageURL
        defer {
            WindowWorkspaceExtension.disableSystemHooksForTesting = prevWindowHooks
            ClipboardExtension.disableSystemHooksForTesting = prevClipHooks
            ClipboardSensorService.disableSystemHooksForTesting = prevClipSensorHooks
            InputSensorService.disableSystemHooksForTesting = prevInputSensorHooks
            LaunchAtLoginManager.disableSystemHooksForTesting = prevLaunchAtLoginHooks
            ExternalOutputCollector.disableSystemHooksForTesting = prevExternalOutputHooks
            ClipboardExtension.testStorageDirectory = prevClipDir
            UsageTracker.testStorageURL = prevUsageURL
            try? FileManager.default.removeItem(at: tempClipDir)
        }
        let valid = await WindowReader.check()
        try require(valid)
        let eventSourceValid = ContextEventSource.check()
        try require(eventSourceValid, "ContextEventSource.check failed")
        let feishuValid = InterruptionAndFeishuAnalyzer.check()
        try require(feishuValid, "InterruptionAndFeishuAnalyzer.check failed")
        let presenceValid = CompanionPresenceHub.check()
        try require(presenceValid, "CompanionPresenceHub.check failed")
        try require(SystemLifecycleService.check(), "SystemLifecycleService.check failed")
        try require(VisionSensorService.check(), "VisionSensorService.check failed")
        try require(WorkspaceSensorService.check(), "WorkspaceSensorService.check failed")
        try require(ClipboardSensorService.check(), "ClipboardSensorService.check failed")
        try require(InputSensorService.check(), "InputSensorService.check failed")
        try require(UsageTracker.check(), "UsageTracker.check failed")
        try require(LaunchAtLoginManager.check(), "LaunchAtLoginManager.check failed")
        try require(ExternalOutputCollector.check(), "ExternalOutputCollector.check failed")
        do {
            let panel = NSPanel(contentRect: NSRect(x: -4000, y: -4000, width: 320, height: 240),
                                styleMask: [.titled, .closable], backing: .buffered, defer: false)
            let stdWin = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 360, height: 260),
                                  styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
            stdWin.isReleasedWhenClosed = false
            panel.isReleasedWhenClosed = false
            stdWin.orderBack(nil)
            panel.orderBack(nil)
            defer { stdWin.close(); panel.close() }
            try require(!WindowAXController.isStandardMokukuWindow(panel), "NSPanel must never enter Mokuku switcher window list")
            try require(WindowAXController.isStandardMokukuWindow(stdWin), "Standard titled NSWindow should enter Mokuku switcher window list")
        }
        // 核验多浏览器标签页激活脚本：Chromium window id 为 text，且 > 30-bit 不可裸写整数
        let chromeScript = BrowserTabBridge.activateTabScript(
            for: .chrome,
            windowID: 1614154925,
            tabIndex: 2,
            tabURL: "https://example.com/a\"b\\c"
        )
        try require(chromeScript.contains("set targetWID to \"1614154925\""), "Chrome script must quote window ID")
        try require(chromeScript.contains("((id of w) as text) is targetWID"), "Chrome script must compare window ID as text")
        try require(chromeScript.contains("set active tab index of matchedWin to chosenIdx"), "Chrome script must activate tab")
        try require(chromeScript.contains("a\\\"b\\\\c"), "Chrome script must escape quotes and backslashes")
        let edgeScript = BrowserTabBridge.activateTabScript(for: .edge, windowID: 534321489, tabIndex: 1, tabURL: "https://github.com/")
        try require(edgeScript.contains("((id of w) as text) is targetWID") && edgeScript.contains("set minimized of matchedWin to false"), "Edge script must handle text id and unminimize")
        let safariScript = BrowserTabBridge.activateTabScript(for: .safari, windowID: 42, tabIndex: 3, tabURL: "https://webkit.org/")
        try require(safariScript.contains("set current tab of matchedWin to tab chosenIdx of matchedWin") && safariScript.contains("set miniaturized of matchedWin to false"), "Safari script must switch current tab and unminiaturize")
        let extLoaderValid = try await ExternalPluginLoader.check()
        try require(extLoaderValid, "ExternalPluginLoader.check failed")
        let pluginUpdaterValid = try await PluginUpdater.check()
        try require(pluginUpdaterValid, "PluginUpdater.check failed")
        let chronicleValid = await ChronicleStore.check()
        try require(chronicleValid, "ChronicleStore.check failed")
        let memoryValid = await ThreadMemoryStore.check()
        try require(memoryValid, "ThreadMemoryStore.check failed")
        let ledgerValid = await AttentionLedger.check()
        try require(ledgerValid, "AttentionLedger.check failed")
        let engineValid = await ContextEngine.check()
        try require(engineValid, "ContextEngine.check failed")
        let semanticValid = await SemanticWorker.check()
        try require(semanticValid, "SemanticWorker.check failed")
        try require(MotionCoordinator.check(), "MotionCoordinator.check failed")
        _ = DesktopPetController.visibilityChecks()
        _ = DesktopPetController.hoverAndDragChecks()
        _ = DesktopPetController.fullScreenChecks()

        // 验证 ObjC 运行时插件自动发现（零硬编码挂载全部 5 个内置插件）
        let discovered = PluginRegistry.discoverBuiltInRegistrations()
        let expectedIDs = ["posture", "thread", "window-workspace", "clipboard-history", "chronicle"]
        try require(discovered.map(\.id) == expectedIDs, "Expected discovered plugins \(expectedIDs), got \(discovered.map(\.id))")
        try require(PostureExtension.registration.builtIn && PostureExtension.registration.symbol == "figure.seated.side")
        try require(MokukuThread.registration.builtIn && MokukuThread.registration.id == "thread" && MokukuThread.registration.title == "刚才干嘛来着？" && MokukuThread.registration.symbol == "sparkles")
        try require(WindowWorkspaceExtension.registration.builtIn && WindowWorkspaceExtension.registration.id == "window-workspace" && WindowWorkspaceExtension.registration.title == "切窗不迷路！")
        try require(ClipboardExtension.registration.builtIn && ClipboardExtension.registration.id == "clipboard-history" && ClipboardExtension.registration.title == "刚才复制了啥？")
        try require(ChronicleExtension.registration.builtIn && ChronicleExtension.registration.id == "chronicle" && ChronicleExtension.registration.title == "偷记小本本" && ChronicleExtension.registration.symbol == "cylinder.split.1x2")

        let wsSuite = "mokuku.ws.check." + UUID().uuidString
        let wsDefaults = UserDefaults(suiteName: wsSuite)!
        defer { wsDefaults.removePersistentDomain(forName: wsSuite) }
        let wsSettings = WindowWorkspaceSettings(defaults: wsDefaults)
        try require(wsSettings.appToggles.allSatisfy { $0.hotkey == nil }, "Default app toggle slots must have no pre-bound hotkeys")
        let clipSettings = ClipboardSettings(defaults: wsDefaults)
        try require(clipSettings.hotkey == .cmdShiftC && clipSettings.autoPasteOnSelect && clipSettings.skipConcealedEntries)

        try await checkHUD()
        try await checkHiddenCompanionSuppressesOrbit()
        try await checkNewExtensions(defaults: wsDefaults, storageDir: tempClipDir)
        let suite = "mokuku.check." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let pureCatalog = Data(#"{"schema":1,"extensions":[{"id":"posture","apiVersion":1},{"id":"thread","apiVersion":1},{"id":"test-boat","apiVersion":1},{"id":"unknown","apiVersion":1}]}"#.utf8)
        let catalog = try ExtensionCatalog.decode(pureCatalog)
        let duplicate = Data(#"{"schema":1,"extensions":[{"id":"posture","apiVersion":1},{"id":"posture","apiVersion":1}]}"#.utf8)
        try require((try? ExtensionCatalog.decode(duplicate)) == nil)
        let posture = PostureExtension.registration
        var oldOutput: BubbleOutput?
        var allowPreview = true
        var previewsOpened = 0
        let tracked = ExtensionRegistration(id: posture.id, title: posture.title, detail: posture.detail, symbol: posture.symbol) {
            oldOutput = $0.bubbles
            var instance = posture.activate($0)
            instance.openWindow = { previewsOpened += 1 }
            instance.allowsCompanionShortcut = { allowPreview }
            return instance
        }
        let boat = ExtensionRegistration(id: "test-boat", title: "纸船", detail: "", symbol: "sailboat") { _ in
            ActiveExtension(artwork: CompanionArtwork(id: "test-boat", title: "纸船") { rect in
                let sail = NSBezierPath()
                sail.move(to: CGPoint(x: rect.minX, y: rect.minY))
                sail.line(to: CGPoint(x: rect.midX, y: rect.maxY))
                sail.line(to: CGPoint(x: rect.maxX, y: rect.minY))
                sail.close()
                NSColor.windowBackgroundColor.setFill()
                sail.fill()
            })
        }
        let host = CompanionHost(registrations: [tracked, boat], defaults: defaults, presentsOnScreen: false,
                                 fetchCatalog: { try await Task.sleep(for: .milliseconds(75)); return catalog })
        let extensions = host.extensions
        try require(host.appearance.pet?.mergedContextMenuItems().map(\.title) == ["打开设置…"], "Cat right-click must only contain 打开设置…")
        try require(extensions.installedEntries.isEmpty && host.availableArtwork.map(\.id) == ["cat"])
        try require(host.statusMenu.minimumWidth >= 200 && host.statusMenu.items.filter { !$0.isSeparatorItem }.map(\.title) == ["设置…", "退出 Mokuku"])
        extensions.install(posture.id)
        try require(extensions.installed.isEmpty)

        host.settingsPage = .extensions
        let refresh = extensions.requestCatalog(onlyIfIdle: true)!
        host.settingsPage = .companion
        host.settingsPage = .extensions
        try require(extensions.catalog.isEmpty && host.settingsPage == .extensions)
        await refresh.value
        try require(extensions.requestCatalog(onlyIfIdle: true) == nil)
        try require(extensions.catalogStatus == .loaded && extensions.catalog.map(\.id) == ["posture", "test-boat"])
        extensions.install(posture.id)
        try require(extensions.installed[posture.id] == false && extensions.active[posture.id] == nil)
        extensions.setEnabled(true, for: posture.id)
        let submenu = host.statusMenu.item(withTitle: posture.title)!.submenu!
        try require(submenu.items.first?.title == "打开监测窗口" && submenu.items.allSatisfy { $0.view == nil })
        host.output.onOpenMonitor()
        try require(previewsOpened == 1)
        allowPreview = false
        host.output.onOpenMonitor()
        try require(previewsOpened == 1)
        host.openPrimaryWindow()
        try require(previewsOpened == 2)
        let settingsItem = host.statusMenu.item(withTitle: "设置…")!
        try require(NSApp.sendAction(settingsItem.action!, to: settingsItem.target, from: settingsItem))
        let window = host.settingsWindow!
        window.contentView?.layoutSubtreeIfNeeded()
        try require(window.styleMask.contains(.fullSizeContentView), "Settings must extend into the title bar")
        host.showUpdateSettings()
        try require(host.settingsPage == .updates && host.settingsWindow === window)
        let pluginSettings = submenu.item(withTitle: "坐姿设置…")!
        try require(NSApp.sendAction(pluginSettings.action!, to: pluginSettings.target, from: pluginSettings))
        try require(host.settingsWindow === window && host.settingsPage == .configuration(posture.id))
        if let path = ProcessInfo.processInfo.environment["MOKUKU_SETTINGS_RENDER_DIR"] {
            let folder = URL(fileURLWithPath: path, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for (page, filename) in [(CompanionHost.SettingsPage.companion, "companion"),
                                     (.extensions, "extensions"), (.updates, "updates"), (.configuration(posture.id), "posture")] {
                host.settingsPage = page
                if filename == "posture" { window.setContentSize(NSSize(width: 750, height: 855)) }
                try await Task.sleep(for: .milliseconds(80))
                if let view = window.contentView {
                    view.layoutSubtreeIfNeeded()
                    if let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                        view.cacheDisplay(in: view.bounds, to: bitmap)
                        try bitmap.representation(using: .png, properties: [:])?
                            .write(to: folder.appendingPathComponent(filename + ".png"))
                    }
                }
            }
        }
        window.close()
        try require(host.settingsWindow == nil && window.contentView == nil, "Closing settings window must release contentView to stop hidden TimelineView")
        host.showSettings()
        try require(host.settingsWindow != nil && host.settingsWindow !== window, "Reopening settings must recreate window cleanly")

        let sample = BubbleSnapshot(alerts: [
            BubbleMessage(id: "head", title: "", message: "头向左扶正", seconds: 5, recovering: false)
        ], ongoingIDs: ["head"])
        oldOutput!.publish(sample)
        func activeIDs() -> [String] { host.output.snapshot["activeAlertIDs"] as? [String] ?? [] }
        try require(activeIDs() == ["posture/head"])
        extensions.setEnabled(false, for: posture.id)
        oldOutput!.publish(sample)
        try require(activeIDs().isEmpty && host.settingsPage == .extensions && host.statusMenu.item(withTitle: posture.title) == nil)

        extensions.install(boat.id)
        try require(host.availableArtwork.map(\.id) == ["cat"])
        extensions.setEnabled(true, for: boat.id)
        try require(host.availableArtwork.map(\.id) == ["cat", "test-boat"] && host.appearance.selectedID == "test-boat")
        host.adopt(.cat)
        try require(host.appearance.selectedID == "cat")
        host.adopt(host.availableArtwork[1])
        host.shutdown()

        let restored = CompanionHost(registrations: [tracked, boat], defaults: defaults, presentsOnScreen: false,
                                     fetchCatalog: { throw ExtensionCatalog.CatalogError.unavailable })
        await restored.extensions.requestCatalog()?.value
        try require(restored.extensions.catalogStatus == .failed)
        try require(restored.appearance.selectedID == "test-boat" && restored.extensions.installed[posture.id] == false)
        restored.extensions.setEnabled(false, for: boat.id)
        try require(restored.availableArtwork.map(\.id) == ["cat"] && restored.appearance.selectedID == "cat")
        let firstQuip = restored.currentCompanionQuip
        restored.petCompanionInSettings()
        try require(restored.currentCompanionQuip != firstQuip, "Petting companion should advance quip")
        restored.shutdown()

        // 离线内置插件直开核验（远程商店失败时仍可秒启内置插件，严格隔离临时目录不碰用户真实数据）
        let offlineSuite = "mokuku.offline." + UUID().uuidString
        let offlineDefaults = UserDefaults(suiteName: offlineSuite)!
        let offlineStorageDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mokuku-offline-storage-\(UUID().uuidString)", isDirectory: true)
        MokukuThread.testStorageDirectory = offlineStorageDir
        ChronicleExtension.testStorageDirectory = offlineStorageDir
        defer {
            MokukuThread.testStorageDirectory = nil
            ChronicleExtension.testStorageDirectory = nil
            offlineDefaults.removePersistentDomain(forName: offlineSuite)
            try? FileManager.default.removeItem(at: offlineStorageDir)
        }
        let offlineThread = MokukuThread.registration
        let offlineChronicle = ChronicleExtension.registration
        let offlineWS = WindowWorkspaceExtension.registration
        let offlineClip = ClipboardExtension.registration
        let offlinePosture = ExtensionRegistration(
            id: posture.id, title: posture.title, detail: posture.detail, symbol: posture.symbol, builtIn: true,
            activate: posture.activate
        )
        let offlineHost = CompanionHost(
            registrations: [offlinePosture, offlineThread, offlineWS, offlineClip, offlineChronicle],
            defaults: offlineDefaults,
            presentsOnScreen: false,
            fetchCatalog: { throw ExtensionCatalog.CatalogError.unavailable }
        )
        await offlineHost.extensions.requestCatalog()?.value
        try require(offlineHost.extensions.catalogStatus == .failed)
        try require(offlineHost.extensions.availableBuiltInEntries.map(\.id) == ["posture", "thread", "window-workspace", "clipboard-history", "chronicle"])
        offlineHost.extensions.installAndEnable("thread")
        try require(offlineHost.extensions.installed["thread"] == true && offlineHost.extensions.active["thread"] != nil)
        offlineHost.extensions.installAndEnable("chronicle")
        try require(offlineHost.extensions.installed["chronicle"] == true && offlineHost.extensions.active["chronicle"] != nil)
        try require(offlineHost.extensions.availableBuiltInEntries.map(\.id) == ["posture", "window-workspace", "clipboard-history"])
        offlineHost.chronicleBus.emit(ChronicleIncomingEvent(
            domain: "input", kind: "utterance", appBundle: "com.apple.dt.Xcode",
            appName: "Xcode", title: "文本输入", bodyText: "Mokuku V2.5 验证", durationSeconds: 2.5
        ))
        try await Task.sleep(for: .milliseconds(120))
        if let path = ProcessInfo.processInfo.environment["MOKUKU_V2_RENDER_DIR"] {
            let folder = URL(fileURLWithPath: path, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            offlineHost.extensions.installAndEnable("window-workspace")
            offlineHost.extensions.installAndEnable("clipboard-history")
            offlineHost.showSettings()
            if let win = offlineHost.settingsWindow {
                for (page, name, size) in [
                    (CompanionHost.SettingsPage.companion, "mokuku-companion", NSSize(width: 780, height: 640)),
                    (.extensions, "mokuku-extensions", NSSize(width: 780, height: 780)),
                    (.configuration("window-workspace"), "mokuku-window-workspace", NSSize(width: 780, height: 920)),
                    (.configuration("clipboard-history"), "mokuku-clipboard", NSSize(width: 780, height: 560)),
                    (.configuration("chronicle"), "mokuku-chronicle", NSSize(width: 780, height: 760)),
                    (.configuration("thread"), "mokuku-thread", NSSize(width: 780, height: 900))
                ] {
                    win.setContentSize(size)
                    offlineHost.settingsPage = page
                    try await Task.sleep(for: .milliseconds(150))
                    if let view = win.contentView {
                        view.layoutSubtreeIfNeeded()
                        if let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                            view.cacheDisplay(in: view.bounds, to: bitmap)
                            try bitmap.representation(using: .png, properties: [:])?
                                .write(to: folder.appendingPathComponent(name + ".png"))
                        }
                    }
                }
            }
            let monModel = DiagnosticModel(demo: true)
            let monDesktop = DesktopCoordinator(model: monModel)
            let monView = NSHostingView(rootView: MonitorWindowView(model: monModel, desktop: monDesktop))
            let monWin = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 780, height: 540),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            monWin.contentView = monView
            monWin.orderFront(nil)
            try await Task.sleep(for: .milliseconds(120))
            monView.layoutSubtreeIfNeeded()
            if let bitmap = monView.bitmapImageRepForCachingDisplay(in: monView.bounds) {
                monView.cacheDisplay(in: monView.bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])?
                    .write(to: folder.appendingPathComponent("v2-monitor.png"))
            }
            monWin.orderOut(nil)
            monDesktop.shutdown()
            monModel.shutdown()
        }
        offlineHost.shutdown()
    }

    private static func checkHUD() async throws {
        var trace = FocusTrace()
        let task = FocusItem("预览", "青屿付款期限.pdf")
        let finance = FocusItem("飞书", "青屿付款期限 · 财务确认 - 飞书")
        let deck = FocusItem("Keynote", "青屿新品提案")
        trace.observe(task, at: 0)
        trace.observe(finance, at: 3)
        trace.observe(finance, at: 4)
        try require(trace.items.count == 1 && trace.current == finance && trace.started == 0)
        trace.observe(deck, at: 6)
        trace.observe(deck, at: 7)
        try require(trace.candidate != nil && trace.current == finance)
        trace.observe(finance, at: 7.5)
        try require(trace.candidate == nil)
        trace.observe(deck, at: 9)
        trace.observe(deck, at: 11)
        try require(trace.items.map(\.id) == [1,0])
        trace.observe(task, at: 12)
        trace.observe(task, at: 13)
        try require(trace.items.count == 2 && trace.items.last?.candidate == true)
        trace.observe(task, at: 14)
        try require(trace.items.map(\.id) == [0,1] && trace.items[0].resumed && trace.items[0].note.contains("财务确认"))
        try require(FocusItem("A", "CK-123 改布局").matches(FocusItem("B", "fix ck-123")))
        try require(!FocusItem("A", "CK-125 改布局").matches(FocusItem("B", "CK-123 改布局")))
        try require(!FocusItem("A", "青屿付款期限").matches(FocusItem("B", "青屿新品提案")))
        try require(FocusItem("A", "\u{2063}青屿付款期限 - 飞书云文档").matches(task))
        let file = FocusItem("Sublime Text", "/tmp/QA57/Mokuku 更新说明.txt — Sublime Text (UNREGISTERED)")
        try require(file.subject == "Mokuku 更新说明.txt")
        try require(file.matches(FocusItem("Chrome", "Mokuku 更新说明 - Google Chrome")))
        try require(!file.matches(FocusItem("TextEdit", "桌面伙伴安装指南.txt")))
        let project = FocusItem("Google Chrome", "go1f/mokuku")
        let alternate = FocusItem("Microsoft Edge", "GitHub - go1f/mokuku · GitHub")
        var browsers = FocusTrace()
        for (step, sample) in [project, alternate, FocusItem("Microsoft Edge", "Apple"), alternate].enumerated() {
            let start = Double(step * 5)
            browsers.observe(sample, at: start)
            browsers.observe(sample, at: start + 3)
            try require(browsers.items.first?.id == [0,0,1,0][step])
        }
        try require(browsers.items.first?.note == "上次停在 Microsoft Edge")
        try require(HUDRehearsal.frame(8).last?.candidate == true && HUDRehearsal.frame(24).isEmpty)
        try require(HUDRehearsal.snapshot(14).primaryReturn != nil && HUDRehearsal.snapshot(14).recent.count == 2)
        try require(HUDRehearsal.snapshot(30) == .empty)
        let screen = CGRect(x: -1440, y: 112, width: 1440, height: 873)
        let richSnap = HUDRehearsal.snapshot(14)
        for left in [true, false] {
            let orbitRect = HUDLayout.frame(in: screen, left: left)
            try require(screen.contains(orbitRect))
            try require(orbitRect.height >= screen.height * 0.88 && orbitRect.width <= screen.width * 0.58)
            let perchOpen = HUDLayout.companionPerch(phase: .open, left: left, title: "星轨概念回归", taskID: 1)
            let perchFolded = HUDLayout.companionPerch(phase: .folded, left: left, title: "星轨概念回归", taskID: 1)
            try require(perchOpen != nil && perchFolded == nil)
            // 最多 3 项并行（未来 / 当下 / 过去），文字抱在圆圈内
            let openSpecs = HUDLayout.nodeSpecs(for: richSnap, left: left)
            try require(openSpecs.count <= 3, "Max 3 parallel tasks allowed, got \(openSpecs.count)")
        }
        let samplePast = ContextTask(id: 1, title: "2026 Q4 校对上线公告与灰度排期.pdf", sourceApp: "飞书", canReturn: true)
        let msg1 = MokukuThread.pastBubbleMessage(for: samplePast, waitingSeconds: 10)
        let msg2 = MokukuThread.pastBubbleMessage(for: samplePast, waitingSeconds: 180)
        let msg3 = MokukuThread.pastBubbleMessage(for: samplePast, waitingSeconds: 360)
        try require(msg1 == "↩ 刚才\n校对上线公告", "Unexpected condensed past bubble: \(msg1)")
        try require(msg2 == "还记得吗\n校对上线公告", "Unexpected condensed past bubble: \(msg2)")
        try require(msg3 == "慢慢嚟\n校对上线公告", "Unexpected condensed past bubble: \(msg3)")
        let polishedPast = ContextTask(id: 2, title: "2026 Q4 非常长的原始窗口标题.pdf", sourceApp: "Google Chrome", canReturn: true, shortTitle: "青屿付款")
        try require(MokukuThread.pastBubbleMessage(for: polishedPast, waitingSeconds: 5) == "↩ 刚才\n青屿付款", "displayTitle should take precedence in past bubble")
        try require(HUDLayout.compactTitle("飞书云文档 - 确认海外对账单付款期限", maxUnits: 7.5).count <= 8)
        let suite = "Mokuku.Thread.Check." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let tempCheckDir = FileManager.default.temporaryDirectory.appendingPathComponent("mokuku-v22-check-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempCheckDir) }
        let presence = CompanionPresenceHub(defaults: defaults)
        let pet = DesktopPetController(defaults: defaults, presentsOnScreen: false, coveredDisplays: { [] })
        pet.setEnabled(true)
        defer { pet.shutdown() }
        let thread = MokukuThread(
            companion: pet,
            presence: presence,
            defaults: defaults,
            coveredDisplays: { [] },
            useKeychain: false,
            memoryStorageURL: tempCheckDir.appendingPathComponent("memory.json"),
            attentionStorageURL: tempCheckDir.appendingPathComponent("attention-ledger.json")
        )
        try require(thread.trafficMode == .off, "Default traffic mode must be .off for zero unsolicited requests")
        try require(thread.modelBaseURL.isEmpty && thread.modelName.isEmpty, "Fresh install must keep model URL and name empty")
        // 核验捆绑字体 LXGWMarkerGothic-Regular 完整覆盖项目内核心粤语与口语字形（零缺字回退）
        try require(MokukuTheme.markerGothicRegistered, "Bundled LXGWMarkerGothic-Regular font failed to register")
        let ctFont = CTFontCreateWithName(MokukuTheme.markerGothicPostScriptName as CFString, 20, nil)
        let cantoneseCheck = Array("慢慢嚟唔使急差一啲啲就咁好喇返啦盯咗冇嘅喺嘢")
        var utf16 = cantoneseCheck.flatMap { Array(String($0).utf16) }
        var glyphs = [CGGlyph](repeating: 0, count: utf16.count)
        let allMapped = CTFontGetGlyphsForCharacters(ctFont, &utf16, &glyphs, utf16.count)
        try require(allMapped && !glyphs.contains(0), "Bundled font is missing Cantonese glyphs")
        // 核验 2.5.x 老版本升级无感补全默认地址且尊重升级后的主动清空与自定义地址
        do {
            let migSuite = "Mokuku.Migration.Check." + UUID().uuidString
            let migDefaults = UserDefaults(suiteName: migSuite)!
            defer { migDefaults.removePersistentDomain(forName: migSuite) }
            migDefaults.set("unlimited", forKey: "thread.model.trafficMode")
            let upgraded = MokukuThread(defaults: migDefaults, useKeychain: false,
                                        memoryStorageURL: tempCheckDir.appendingPathComponent("mig-mem1.json"),
                                        attentionStorageURL: tempCheckDir.appendingPathComponent("mig-att1.json"))
            try require(upgraded.modelBaseURL == "http://127.0.0.1:3425/v1" && upgraded.modelName == "group/bg-worker",
                        "Legacy 2.5.x upgrade must auto-fill local Magpie defaults")
            upgraded.modelBaseURL = ""
            let reopened = MokukuThread(defaults: migDefaults, useKeychain: false,
                                        memoryStorageURL: tempCheckDir.appendingPathComponent("mig-mem2.json"),
                                        attentionStorageURL: tempCheckDir.appendingPathComponent("mig-att2.json"))
            try require(reopened.modelBaseURL.isEmpty, "Cleared model URL must stay empty after migration flag is set")

            let customSuite = "Mokuku.Custom.Check." + UUID().uuidString
            let customDefaults = UserDefaults(suiteName: customSuite)!
            defer { customDefaults.removePersistentDomain(forName: customSuite) }
            customDefaults.set("unlimited", forKey: "thread.model.trafficMode")
            customDefaults.set("https://custom.example/v1", forKey: "thread.model.baseURL")
            let customThread = MokukuThread(defaults: customDefaults, useKeychain: false,
                                            memoryStorageURL: tempCheckDir.appendingPathComponent("mig-mem3.json"),
                                            attentionStorageURL: tempCheckDir.appendingPathComponent("mig-att3.json"))
            try require(customThread.modelBaseURL == "https://custom.example/v1", "Existing custom URL must not be overwritten")
        }
        thread.applyLocalMagpiePreset()
        try require(thread.modelBaseURL == "http://127.0.0.1:3425/v1" && thread.modelName == "group/bg-worker" && thread.trafficMode == .smart)
        thread.openPayloadPreview()
        try require(thread.showPayloadPreview && thread.previewPayloadText.contains("group/bg-worker") && !thread.previewPayloadText.contains("Bearer"))
        thread.showPayloadPreview = false
        thread.trafficMode = .off
        thread.start()
        try require(presence.brainConnected, "Starting MokukuThread must connect brain to CompanionPresenceHub")
        try require(pet.mergedContextMenuItems().isEmpty, "MokukuThread must not pollute cat right-click menu")
        try require(!thread.statusSubmenu.items.isEmpty)
        try require(thread.phase == .folded && !thread.isOrbitVisible)

        // V2.2 眼睛 × 脑子共鸣端到端验证：离座 135 秒后回座，星轨自动柔和展开并带朱红手写旁白「返嚟啦？」
        presence.setEyesConnected(true)
        thread.setSnapshotForCheck(ContextSnapshot(
            revision: 3,
            current: ContextTask(id: 11, title: "Mokuku V2.2 架构联调", sourceApp: "Xcode", shortTitle: "墨咕联调"),
            primaryReturn: ContextTask(id: 10, title: "青屿合同评审群", sourceApp: "飞书", canReturn: true, shortTitle: "青屿合同"),
            recent: [],
            candidate: nil,
            justInterrupted: false,
            isDemo: false,
            structuralRevision: 3
        ))
        presence.reportCameraPresence(faceDetected: false, postureStrained: false, at: 0)
        presence.reportCameraPresence(faceDetected: false, postureStrained: false, at: 16)
        try require(!presence.isSeated, "Should transition to away after 15s debounce")
        presence.reportCameraPresence(faceDetected: true, postureStrained: false, at: 150)
        presence.reportCameraPresence(faceDetected: true, postureStrained: false, at: 152)
        try require(presence.isSeated, "Should settle back to seated")
        try require(thread.phase == .open && thread.isOrbitVisible, "Return to desk after >=2m away should bloom orbit")
        try require(thread.activeResonanceAside == "返嚟啦？", "Expected vermilion Cantonese aside on away return, got \(String(describing: thread.activeResonanceAside))")
        thread.foldOrbit()
        try require(thread.phase == .folded)

        thread.toggleDemo()
        try require(thread.demo && thread.phase == .open && thread.isOrbitVisible)
        try require(thread.panel.ignoresMouseEvents && !thread.panel.canBecomeKey && !thread.panel.isKeyWindow)
        thread.foldOrbit()
        try require(thread.phase == .folded)
        thread.toggleDemo()
        let orbitDetachDeadline = Date().addingTimeInterval(2.0)
        while thread.panel.contentView != nil && Date() < orbitDetachDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        try require(thread.panel.contentView == nil, "Folding orbit HUD must detach hostingView (isVisible=\(thread.panel.isVisible), isOrbitVisible=\(thread.isOrbitVisible), alpha=\(thread.panel.alphaValue), phase=\(thread.phase), view=\(String(describing: thread.panel.contentView)))")
        // 核验语义模型端到端（可选回环 Mock 环境变量）：归并 + 长期记忆提炼 + 分应用省流规则沉淀 + Opt-In 脱敏导出
        if let mockURL = ProcessInfo.processInfo.environment["MOKUKU_SEMANTIC_MOCK_URL"] {
            let mockCfg = SemanticServiceConfig(baseURL: mockURL, model: "mock-v22", trafficMode: .unlimited)
            let conn = await thread.semantic.testConnection(config: mockCfg, apiKey: "")
            try require(conn.ok, "Mock semantic connection failed: \(conn.summary)")
            try require(conn.summary.contains("青屿付款"), "Unexpected mock connection summary: \(conn.summary)")

            // 端到端链路：ContextEngine 产生两项跨应用任务 → SemanticWorker 异步回环请求 → 归并并产出短标题「青屿付款」+ 记忆 + 规则
            let liveEngine = ContextEngine(selfPID: -1, selfBundleID: "test.self")
            _ = await liveEngine.observeSignal(ContextSignal(timestamp: 0, pid: 101, appName: "DSH", windowTitle: "确认青屿付款条款", trigger: .activation))
            _ = await liveEngine.observeSignal(ContextSignal(timestamp: 3, pid: 101, appName: "DSH", windowTitle: "确认青屿付款条款", trigger: .heartbeat))
            let chromeSig = ContextSignal(
                timestamp: 5, pid: 102, bundleID: "com.google.Chrome", appName: "Google Chrome",
                windowTitle: "青屿合同原文.pdf - Google Chrome", webHostHint: "docs.example.com/contract",
                clues: ["青屿合同原文", "付款条款"], trigger: .activation
            )
            _ = await liveEngine.observeSignal(chromeSig)
            let beforeMerge = await liveEngine.observeSignal(ContextSignal(
                timestamp: 8, pid: 102, bundleID: "com.google.Chrome", appName: "Google Chrome",
                windowTitle: "青屿合同原文.pdf - Google Chrome", webHostHint: "docs.example.com/contract",
                clues: ["青屿合同原文", "付款条款"], trigger: .heartbeat
            ))
            try require(beforeMerge.current != nil && beforeMerge.primaryReturn != nil, "Expected two tasks before semantic merge")

            let worker = SemanticWorker()
            await worker.updateConfig(mockCfg, apiKey: "")
            let merged: (SemanticJudgment?, SemanticUsageStats) = await withCheckedContinuation { cont in
                Task {
                    await worker.submit(snapshot: beforeMerge, signal: chromeSig) { judgment, stats in
                        cont.resume(returning: (judgment, stats))
                    }
                }
            }
            try require(merged.0?.relation == .sameAsTask && merged.0?.shortTitle == "青屿付款", "Unexpected worker submit judgment: \(String(describing: merged.0))")
            try require(merged.1.requestCount == 1 && merged.1.promptTokens == 195 && merged.1.completionTokens == 28, "Unexpected usage stats: \(merged.1)")
            let afterMerge = await liveEngine.applySemanticJudgment(merged.0!)
            try require(afterMerge.current?.displayTitle == "青屿付款" && afterMerge.primaryReturn == nil, "Cross-app merge should unify tasks under 青屿付款")

            // 验证主线记忆与分应用规则落盘 + 本地零 token 命中 + Opt-In 脱敏包
            if let summary = merged.0?.mainlineSummary {
                await thread.memoryStore.upsertMainline(
                    shortTitle: merged.0?.shortTitle ?? "青屿付款",
                    summary: summary,
                    app: "Google Chrome",
                    keywords: merged.0?.mainlineKeywords ?? [],
                    focusSecondsDelta: 180,
                    confidence: 0.9
                )
            }
            if let rule = merged.0?.suggestedAppRule {
                await thread.memoryStore.upsertAppRule(rule)
                let localHit = await thread.memoryStore.applyLocalRule(to: chromeSig)
                try require(localHit != nil && localHit?.cleanedTitle == "青屿合同原文.pdf", "Learned Chrome rule should clean suffix locally")
            }
        }
        // 为设置截图填充直观演示记忆、省流规则与四轨正交注意力反差样本（仅限独立临时测试目录）
        await thread.memoryStore.upsertMainline(
            shortTitle: "墨咕 V2.3",
            summary: "四轨正交注意力观测与高风险锚点防沉海护航",
            app: "Xcode",
            keywords: ["Mokuku", "Thread", "AttentionLedger"],
            focusSecondsDelta: 2400,
            confidence: 0.92
        )
        await thread.memoryStore.upsertAppRule(AppRecognitionRule(
            appName: "飞书",
            bundleID: "com.electron.lark",
            stripSuffixes: [" - 飞书云文档", " - 飞书"],
            stripPrefixes: ["(1) "],
            preferredSource: .firstClue,
            ignoreTitles: ["消息", "搜索", "未读"],
            rationale: "飞书壳子标题优先取深层群聊/文档线索，零 token 剥离未读角标",
            confidence: 0.94,
            learnedCount: 5
        ))
        let demoDay = Date()
        for i in 0..<20 {
            await thread.attentionLedger.recordActiveDuration(key: "docs", displayLabel: "查阅技术资料", appName: "Chrome", secondsDelta: 120, isNewEpisode: true, date: demoDay)
            await thread.attentionLedger.recordActiveDuration(key: "docs", displayLabel: "查阅技术资料", appName: "Chrome", secondsDelta: 60, isNewEpisode: false, date: demoDay)
            _ = i
        }
        for i in 0..<30 {
            await thread.attentionLedger.recordActiveDuration(key: "feishu-chat", displayLabel: "回复飞书消息", appName: "飞书", secondsDelta: 120, isNewEpisode: true, date: demoDay)
            await thread.attentionLedger.recordInterruptionEvent(sourceKey: "feishu-chat", displayLabel: "飞书·消息", kind: .quickChat, at: Double(i * 100), date: demoDay)
        }
        for i in 0..<2 {
            await thread.attentionLedger.recordActiveDuration(key: "meeting", displayLabel: "参加会议", appName: "飞书会议", secondsDelta: 120, isNewEpisode: true, date: demoDay)
            for _ in 0..<29 {
                await thread.attentionLedger.recordActiveDuration(key: "meeting", displayLabel: "参加会议", appName: "飞书会议", secondsDelta: 120, isNewEpisode: false, date: demoDay)
            }
            await thread.attentionLedger.recordInterruptionEvent(sourceKey: "meeting", displayLabel: "飞书·会议", kind: .incomingCall, at: Double(10_000 + i * 4000), date: demoDay)
        }
        let noticeKey = AttentionLedger.taskKey(title: "上线公告", app: "飞书")
        await thread.attentionLedger.recordTaskInterrupted(taskID: 301, taskKey: noticeKey, displayLabel: "上线公告", appName: "飞书", bySourceKey: "call", sourceLabel: "飞书·会议", kind: .incomingCall, focusedSecondsBefore: 600, at: 500, date: demoDay)
        await thread.attentionLedger.recordTaskResumed(taskID: 301, at: 1460, date: demoDay)
        await thread.attentionLedger.recordTaskInterrupted(taskID: 302, taskKey: noticeKey, displayLabel: "上线公告", appName: "飞书", bySourceKey: "call", sourceLabel: "飞书·会议", kind: .incomingCall, focusedSecondsBefore: 600, at: 2000, date: demoDay)
        await thread.attentionLedger.recordTaskAbandoned(taskID: 302, date: demoDay)
        await thread.attentionLedger.recordTaskInterrupted(taskID: 303, taskKey: noticeKey, displayLabel: "上线公告", appName: "飞书", bySourceKey: "chat", sourceLabel: "飞书·消息", kind: .quickChat, focusedSecondsBefore: 180, at: 3000, date: demoDay)
        await thread.attentionLedger.recordTaskAbandoned(taskID: 303, date: demoDay)
        thread.refreshMemoryUI()
        try await Task.sleep(for: .milliseconds(100))
        // 核验用户纠偏（刚才判断错了 → 刚才那件已经做完了）
        let corrEngine = ContextEngine(selfPID: -1, selfBundleID: "test.self")
        _ = await corrEngine.observeSignal(ContextSignal(timestamp: 0, pid: 201, appName: "飞书", windowTitle: "上线公告", trigger: .activation))
        _ = await corrEngine.observeSignal(ContextSignal(timestamp: 3, pid: 201, appName: "飞书", windowTitle: "上线公告", trigger: .heartbeat))
        _ = await corrEngine.observeSignal(ContextSignal(timestamp: 5, pid: 202, appName: "Xcode", windowTitle: "修登录跳转", trigger: .activation))
        let beforeCorr = await corrEngine.observeSignal(ContextSignal(timestamp: 8, pid: 202, appName: "Xcode", windowTitle: "修登录跳转", trigger: .heartbeat))
        try require(beforeCorr.primaryReturn != nil)
        let afterCorr = await corrEngine.applyUserCorrection(.pastCompleted, at: 9)
        try require(afterCorr.primaryReturn == nil && afterCorr.current?.title == "修登录跳转")
        if let dir = ProcessInfo.processInfo.environment["MOKUKU_THREAD_SETTINGS_RENDER"] {
            let hostView = NSHostingView(rootView: ThreadSettings(thread: thread))
            let win = NSWindow(
                contentRect: NSRect(x: -4000, y: -4000, width: 620, height: 1120),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            win.contentView = hostView
            win.orderFront(nil)
            hostView.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(150))
            hostView.layoutSubtreeIfNeeded()
            if let bitmap = hostView.bitmapImageRepForCachingDisplay(in: hostView.bounds) {
                hostView.cacheDisplay(in: hostView.bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir))
            }
            win.orderOut(nil)
        }
        thread.stop()
        try require(!thread.panel.isVisible)
        try require(pet.mergedContextMenuItems().isEmpty)
        if let path = ProcessInfo.processInfo.environment["MOKUKU_THREAD_RENDER"] {
            let demoSnap = HUDRehearsal.snapshot(14)
            let preview = HUDOrbitView(
                snapshot: demoSnap,
                left: false,
                demo: true,
                animateStars: false,
                resonanceAside: "返嚟啦？"
            )
            try NativeViewRender.png(preview, size: HUDLayout.baseSize, to: URL(fileURLWithPath: path))
            let pair = HStack(spacing: 16) {
                preview
                    .frame(width: HUDLayout.baseSize.width, height: HUDLayout.baseSize.height)
                    .padding(16)
                    .background(Color.white)
                preview
                    .frame(width: HUDLayout.baseSize.width, height: HUDLayout.baseSize.height)
                    .padding(16)
                    .background(Color(red: 0.11, green: 0.115, blue: 0.13))
            }
            try NativeViewRender.png(pair, size: CGSize(width: (HUDLayout.baseSize.width + 32) * 2 + 16, height: HUDLayout.baseSize.height + 32), to: URL(fileURLWithPath: path + ".pair.png"))
        }
    }

    private static func checkHiddenCompanionSuppressesOrbit() async throws {
        @MainActor final class MockStage: CompanionStage {
            var onReminderChanged: ([String]) -> Void = { _ in }
            var onHUDInterrupted: () -> Void = {}
            var contextMenuProvider: (() -> [NSMenuItem])? = nil
            var visibleReminderMessages: [String] = []
            var isHiddenOrTucked: Bool = true
            var userHidden: Bool = false
            private var visibilityHandler: (@MainActor (Bool) -> Void)?
            func setVisibilityObserver(id: String, handler: (@MainActor (Bool) -> Void)?) {
                visibilityHandler = handler
            }
            func setContextMenuProvider(id: String, provider: (@MainActor () -> [NSMenuItem])?) {}
            func setHUDInterruptedObserver(id: String, handler: (@MainActor () -> Void)?) {}
            func setHUDBubbleSuppressed(_ value: Bool) {}
            func followHUD(center: CGPoint?, left: Bool, emphasis: Bool, scale: CGFloat) -> Bool { false }
            func hopHUD(returning: Bool) {}
            func emitVisibility(_ hidden: Bool) {
                isHiddenOrTucked = hidden
                visibilityHandler?(hidden)
            }
        }

        let suite = "mokuku.hidden.check." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("mokuku-hidden-\(UUID().uuidString)", isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tmpDir)
        }
        let stage = MockStage()
        let thread = MokukuThread(
            companion: stage,
            bubbles: nil,
            defaults: defaults,
            useKeychain: false,
            memoryStorageURL: tmpDir.appendingPathComponent("mem.json"),
            attentionStorageURL: tmpDir.appendingPathComponent("att.json")
        )
        thread.start()
        defer { thread.stop() }
        thread.setSnapshotForCheck(HUDRehearsal.snapshot(12))
        thread.bloomOrbit()
        try require(thread.phase == .folded && !thread.isOrbitVisible, "Orbit HUD must stay suppressed while companion is hidden or tucked")
        stage.emitVisibility(false)
        thread.bloomOrbit()
        try require(thread.phase == .open, "Orbit HUD should be allowed once companion is visible")
        stage.emitVisibility(true)
        try require(thread.phase == .folded && !thread.isOrbitVisible, "Folding companion away must collapse open orbit HUD")
    }

    private static func checkNewExtensions(defaults: UserDefaults, storageDir: URL) async throws {
        let catalogData = Data(#"{"schema":1,"extensions":[{"id":"posture","apiVersion":1},{"id":"thread","apiVersion":1},{"id":"window-workspace","apiVersion":1},{"id":"clipboard-history","apiVersion":1},{"id":"chronicle","apiVersion":1}]}"#.utf8)
        let parsedCatalog = try ExtensionCatalog.decode(catalogData)
        try require(parsedCatalog.extensions.count == 5)

        let localHost = CompanionHost(
            registrations: [WindowWorkspaceExtension.registration, ClipboardExtension.registration],
            defaults: defaults,
            presentsOnScreen: false,
            fetchCatalog: { parsedCatalog }
        )
        defer { localHost.shutdown() }

        let mgr = localHost.extensions
        mgr.installAndEnable(WindowWorkspaceExtension.id)
        mgr.installAndEnable(ClipboardExtension.id)
        try require(mgr.active[WindowWorkspaceExtension.id]?.configuration != nil)
        try require(mgr.active[ClipboardExtension.id]?.configuration != nil)

        let wsMenu = mgr.active[WindowWorkspaceExtension.id]?.makeMenu?()
        try require(wsMenu != nil && wsMenu!.items.contains(where: { $0.title == "打开窗口与标签速切" }))
        let clipMenu = mgr.active[ClipboardExtension.id]?.makeMenu?()
        try require(clipMenu != nil && clipMenu!.items.contains(where: { $0.title == "打开剪贴板历史" }))

        let wsInstance = WindowWorkspaceExtension(defaults: defaults, openSettings: {})
        wsInstance.start()
        defer { wsInstance.stop() }
        // 核验盲按快路径：未展开面板时零 @Published 污染，仅在 revealPanelNow 时同步给 UI
        let winA = SwitcherItem(id: "win:101:1", title: "Window A", subtitle: "AppA", appName: "AppA", bundleID: "com.test.a", displayName: "", kind: .window(pid: 101, windowNumber: 1, bundleID: "com.test.a", appName: "AppA", title: "Window A", displayName: "", isMinimized: false))
        let winB = SwitcherItem(id: "win:102:2", title: "Window B", subtitle: "AppB", appName: "AppB", bundleID: "com.test.b", displayName: "", kind: .window(pid: 102, windowNumber: 2, bundleID: "com.test.b", appName: "AppB", title: "Window B", displayName: "", isMinimized: false))
        wsInstance.switcher.injectCachedWindowsForCheck([winA, winB])
        wsInstance.switcher.prepareSessionForCheck(reverse: false)
        try require(!wsInstance.switcher.isPanelShownForCheck, "Panel must remain hidden during quick-tap preparation")
        try require(wsInstance.switcher.sessionItemIDsForCheck == ["win:101:1", "win:102:2"], "Session items should populate directly from cache")
        let expectedInitial = SwitcherMRUTracker.initialSelectionIndex(
            items: [winA, winB],
            activeWindowKey: nil,
            activeAppBundleID: NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        )
        try require(wsInstance.switcher.sessionSelectedIndexForCheck == expectedInitial, "Initial quick-tap selection should match frontmost window state")
        try require(wsInstance.switcher.filteredItems.isEmpty, "Quick-tap session preparation must not touch @Published filteredItems")
        wsInstance.switcher.revealPanelNow()
        try require(wsInstance.switcher.isPanelShownForCheck && wsInstance.switcher.filteredItems.map(\.id) == ["win:101:1", "win:102:2"], "revealPanelNow must publish session items to UI")
        wsInstance.switcher.close()

        // 核验快按竞态修复：gen=1 停留在 armedNoPanel，随后 gen=2 以已松开修饰键到来，必须重置手势、不残留面板并稳定往返 A <-> B
        wsInstance.switcher.handleTriggerTabForCheck(generation: 1, modifier: .command, alreadyReleasedOverride: false)
        try require(wsInstance.switcher.isOpenForCheck && !wsInstance.switcher.isPanelShownForCheck, "gen=1 should enter armedNoPanel without showing panel")
        wsInstance.switcher.handleTriggerTabForCheck(generation: 2, modifier: .command, alreadyReleasedOverride: true)
        try require(!wsInstance.switcher.isOpenForCheck && !wsInstance.switcher.isPanelShownForCheck, "gen=2 immediate commit must close session cleanly without lingering panel")
        let firstCommitted = wsInstance.switcher.lastCommittedKeyForCheck
        try require(firstCommitted == "win:101:1" || firstCommitted == "win:102:2", "gen=2 must commit a valid window")
        let expectedSecond = firstCommitted == "win:101:1" ? "win:102:2" : "win:101:1"
        wsInstance.switcher.handleTriggerTabForCheck(generation: 3, modifier: .command, alreadyReleasedOverride: true)
        try require(wsInstance.switcher.lastCommittedKeyForCheck == expectedSecond, "gen=3 quick tap must toggle to the opposite window (got \(wsInstance.switcher.lastCommittedKeyForCheck ?? "nil"), expected \(expectedSecond))")
        wsInstance.switcher.handleTriggerTabForCheck(generation: 4, modifier: .command, alreadyReleasedOverride: true)
        try require(wsInstance.switcher.lastCommittedKeyForCheck == firstCommitted, "gen=4 quick tap must toggle back to the first window")
        let wsConfigView = NSHostingView(rootView: WindowWorkspaceSettingsView(ext: wsInstance))
        wsConfigView.frame = NSRect(x: 0, y: 0, width: 520, height: 600)
        wsConfigView.layoutSubtreeIfNeeded()

        let clipInstance = ClipboardExtension(defaults: defaults, storageDirectory: storageDir, openSettings: {})
        clipInstance.start()
        defer { clipInstance.stop() }
        let clipConfigView = NSHostingView(rootView: ClipboardSettingsView(ext: clipInstance))
        clipConfigView.frame = NSRect(x: 0, y: 0, width: 520, height: 420)
        clipConfigView.layoutSubtreeIfNeeded()

        mgr.setEnabled(false, for: WindowWorkspaceExtension.id)
        mgr.setEnabled(false, for: ClipboardExtension.id)
        try require(mgr.active[WindowWorkspaceExtension.id] == nil)
        try require(mgr.active[ClipboardExtension.id] == nil)
    }
}
