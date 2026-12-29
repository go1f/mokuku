import AppKit
import AVFoundation
import ImageIO
import PostureCore
import SwiftUI
import Vision

/// 「录己（Chronicle）」：纯粹给 AI 读的静默个人上下文底座。
/// - 零主界面、零监控仪表盘、零弹窗打扰；
/// - 复用宿主共享 `VisionSensorService`、`WorkspaceSensorService`、`ClipboardSensorService`、`InputSensorService`、`SystemLifecycleService` 与 `ChronicleBus`；
/// - 通过原生 SQLite3 + FTS5（`0o600`）与低分辨率 HEIC 关键帧归档 L1 生理特征 + L2 工作流事件 + L3 全量脱敏输入/剪贴板/OCR。
@MainActor
enum ChronicleExtension {
    static let id = "chronicle"
    static let title = "偷记小本本"
    static var testStorageDirectory: URL?

    static var registration: ExtensionRegistration {
        ExtensionRegistration(
            id: id,
            title: title,
            detail: "给本机 AI 读的静默日常记忆库，不打扰你工作。",
            symbol: "cylinder.split.1x2",
            builtIn: true
        ) { context in
            let dir = ChronicleExtension.testStorageDirectory
            let controller = ChronicleController(
                vision: context.vision,
                workspace: context.workspace,
                clipboard: context.clipboard,
                input: context.input,
                lifecycle: context.lifecycle,
                presence: context.presence,
                chronicleBus: context.chronicleBus,
                usage: context.usage,
                defaults: context.defaults,
                databaseURL: dir?.appendingPathComponent("chronicle.db"),
                blobsURL: dir?.appendingPathComponent("chronicle-blobs", isDirectory: true)
            )
            controller.start()
            return ActiveExtension(
                configuration: { AnyView(ChronicleSettings(controller: controller)) },
                makeMenu: { controller.statusSubmenu },
                stop: { controller.stop() }
            )
        }
    }
}

@objc(MokukuChroniclePluginModule)
@MainActor
final class ChroniclePluginModule: MokukuPluginModule {
    override class var sortOrder: Int { 50 }
    override class func makeRegistration() -> ExtensionRegistration {
        ChronicleExtension.registration
    }
}

@MainActor
final class ChronicleController: ObservableObject {
    private static let consumerID = "chronicle"
    private static let bodyFlushInterval: Double = 30.0
    private static let eventKeyframeCooldown: Double = 45.0
    private static let ocrQueue = DispatchQueue(label: "com.kojyufu.mokuku.chronicle.ocr", qos: .utility)

    let store: ChronicleStore
    private let defaults: UserDefaults
    private let vision: VisionSensorService
    private let workspace: WorkspaceSensorService
    private let clipboard: ClipboardSensorService
    private let input: InputSensorService
    private let lifecycle: SystemLifecycleService
    private let presence: CompanionPresenceHub
    private let chronicleBus: ChronicleBus
    private weak var usageTracker: UsageTracker?

    private var started = false
    private var tickTask: Task<Void, Never>?
    private var lastKeyframeAt: Double = 0
    private var lastEventKeyframeAt: Double = -100
    private var lastBodyFlushAt: Double = 0
    private var lastExternalOutputScanAt: Double = -600
    private var lastDigestWriteAt: Double = -3600
    private var lastPrunedDay: String = ""
    private var lastActiveApp: String = ""
    private var lastActiveTitle: String = ""
    private var lastClipboardHash: String = ""
    private var lastWasStrained: Bool = false
    private let externalOutputCollector = ExternalOutputCollector()

    // 30 秒生理特征聚合桶（绝不按 6Hz 写库）
    private var bodySamples = 0
    private var bodySeatedSamples = 0
    private var rollSamples: [Double] = []
    private var shoulderSamples: [Double] = []
    private var lumaSamples: [Double] = []
    private var strainSeconds = 0.0
    private var lastSampleTimestamp: Double = 0

    let statusSubmenu: NSMenu = {
        let menu = NSMenu(title: "偷记小本本")
        menu.autoenablesItems = false
        return menu
    }()

    @Published var recordBodyTelemetry: Bool {
        didSet {
            guard oldValue != recordBodyTelemetry else { return }
            defaults.set(recordBodyTelemetry, forKey: "chronicle.recordBodyTelemetry")
            syncVisionLease()
        }
    }

    @Published var recordKeyframes: Bool {
        didSet {
            guard oldValue != recordKeyframes else { return }
            defaults.set(recordKeyframes, forKey: "chronicle.recordKeyframes")
            syncVisionLease()
        }
    }

    @Published var keyframeIntervalMinutes: Int {
        didSet {
            let clamped = max(1, min(30, keyframeIntervalMinutes))
            if keyframeIntervalMinutes != clamped { keyframeIntervalMinutes = clamped; return }
            defaults.set(clamped, forKey: "chronicle.keyframeIntervalMinutes")
        }
    }

    @Published var keyframeRetentionDays: Int {
        didSet {
            let clamped = max(1, min(365, keyframeRetentionDays))
            if keyframeRetentionDays != clamped { keyframeRetentionDays = clamped; return }
            defaults.set(clamped, forKey: "chronicle.keyframeRetentionDays")
        }
    }

    @Published var recordWorkspaceEvents: Bool {
        didSet {
            guard oldValue != recordWorkspaceEvents else { return }
            defaults.set(recordWorkspaceEvents, forKey: "chronicle.recordWorkspaceEvents")
            syncWorkspaceLease()
        }
    }

    @Published var allowBackgroundCamera: Bool {
        didSet {
            guard oldValue != allowBackgroundCamera else { return }
            defaults.set(allowBackgroundCamera, forKey: "chronicle.allowBackgroundCamera")
            syncVisionLease()
        }
    }

    @Published var recordInputTelemetry: Bool {
        didSet {
            guard oldValue != recordInputTelemetry else { return }
            defaults.set(recordInputTelemetry, forKey: "chronicle.recordInputTelemetry")
            syncInputLease()
        }
    }

    @Published var recordClipboard: Bool {
        didSet {
            guard oldValue != recordClipboard else { return }
            defaults.set(recordClipboard, forKey: "chronicle.recordClipboard")
            syncClipboardLease()
        }
    }

    @Published var recordClipboardImageOCR: Bool {
        didSet {
            guard oldValue != recordClipboardImageOCR else { return }
            defaults.set(recordClipboardImageOCR, forKey: "chronicle.recordClipboardImageOCR")
        }
    }

    @Published var recordExternalOutputs: Bool {
        didSet {
            guard oldValue != recordExternalOutputs else { return }
            defaults.set(recordExternalOutputs, forKey: "chronicle.recordExternalOutputs")
            if recordExternalOutputs && started {
                scanExternalOutputsIfNeeded(force: true)
            }
        }
    }

    @Published private(set) var hasInputMonitoringAccess: Bool = false
    @Published private(set) var stats: ChronicleStats = .empty
    @Published private(set) var actionNotice: String = ""

    init(
        vision: VisionSensorService,
        workspace: WorkspaceSensorService,
        clipboard: ClipboardSensorService,
        input: InputSensorService,
        lifecycle: SystemLifecycleService,
        presence: CompanionPresenceHub,
        chronicleBus: ChronicleBus,
        usage: UsageTracker? = nil,
        defaults: UserDefaults = .standard,
        databaseURL: URL? = nil,
        blobsURL: URL? = nil
    ) {
        self.vision = vision
        self.workspace = workspace
        self.clipboard = clipboard
        self.input = input
        self.lifecycle = lifecycle
        self.presence = presence
        self.chronicleBus = chronicleBus
        self.usageTracker = usage
        self.defaults = defaults
        self.store = ChronicleStore(databaseURL: databaseURL, blobsDirectoryURL: blobsURL)

        self.recordBodyTelemetry = defaults.object(forKey: "chronicle.recordBodyTelemetry") as? Bool ?? true
        self.recordKeyframes = defaults.object(forKey: "chronicle.recordKeyframes") as? Bool ?? true
        self.keyframeIntervalMinutes = defaults.object(forKey: "chronicle.keyframeIntervalMinutes") as? Int ?? 5
        self.keyframeRetentionDays = defaults.object(forKey: "chronicle.keyframeRetentionDays") as? Int ?? 30
        self.recordWorkspaceEvents = defaults.object(forKey: "chronicle.recordWorkspaceEvents") as? Bool ?? true
        self.allowBackgroundCamera = defaults.object(forKey: "chronicle.allowBackgroundCamera") as? Bool ?? false
        self.recordInputTelemetry = defaults.object(forKey: "chronicle.recordInputTelemetry") as? Bool ?? true
        self.recordClipboard = defaults.object(forKey: "chronicle.recordClipboard") as? Bool ?? true
        self.recordClipboardImageOCR = defaults.object(forKey: "chronicle.recordClipboardImageOCR") as? Bool ?? true
        self.recordExternalOutputs = defaults.object(forKey: "chronicle.recordExternalOutputs") as? Bool ?? true
        self.hasInputMonitoringAccess = InputSensorService.hasListenEventAccess
        rebuildMenu()
    }

    func start() {
        guard !started else { return }
        started = true
        let now = ProcessInfo.processInfo.systemUptime
        lastBodyFlushAt = now
        lastKeyframeAt = now

        chronicleBus.setSink(id: Self.consumerID) { [weak self] event in
            self?.enqueue(event)
        }
        lifecycle.setObserver(id: Self.consumerID) { [weak self] event in
            self?.handleLifecycle(event)
        }
        presence.setEventHandler(id: Self.consumerID) { [weak self] event in
            self?.handlePresence(event)
        }
        vision.setFrameObserver(id: Self.consumerID) { [weak self] packet in
            self?.handleVisionPacket(packet)
        }
        workspace.setObserver(id: Self.consumerID) { [weak self] obs in
            self?.handleWorkspaceObservation(obs)
        }
        clipboard.setObserver(id: Self.consumerID) { [weak self] event in
            self?.handleClipboardEvent(event)
        }
        input.setUtteranceObserver(id: Self.consumerID) { [weak self] utterance in
            self?.handleUtterance(utterance)
        }
        input.setRhythmObserver(id: Self.consumerID) { [weak self] rhythm in
            self?.handleInputRhythm(rhythm)
        }
        input.setPasteShortcutObserver(id: Self.consumerID) { [weak self] paste in
            self?.handlePasteShortcut(paste)
        }

        syncVisionLease()
        syncWorkspaceLease()
        syncClipboardLease()
        syncInputLease()
        refreshInputMonitoringPermission()
        refreshStats()

        if recordExternalOutputs {
            Task { [weak self, store, externalOutputCollector] in
                let keys = await store.existingOutputKeys(since: Date().timeIntervalSince1970 - 86_400 * 2)
                externalOutputCollector.seedSeenKeys(keys)
                guard let self, self.started, self.recordExternalOutputs else { return }
                self.scanExternalOutputsIfNeeded(force: true)
            }
        }

        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled else { break }
                self?.periodicTick()
            }
        }
    }

    func stop() {
        guard started else { return }
        started = false
        tickTask?.cancel(); tickTask = nil
        flushBodyAggregate(force: true)

        chronicleBus.setSink(id: Self.consumerID, handler: nil)
        lifecycle.setObserver(id: Self.consumerID, handler: nil)
        presence.setEventHandler(id: Self.consumerID, handler: nil)
        vision.setFrameObserver(id: Self.consumerID, handler: nil)
        workspace.setObserver(id: Self.consumerID, handler: nil)
        clipboard.setObserver(id: Self.consumerID, handler: nil)
        input.setUtteranceObserver(id: Self.consumerID, handler: nil)
        input.setRhythmObserver(id: Self.consumerID, handler: nil)
        input.setPasteShortcutObserver(id: Self.consumerID, handler: nil)

        vision.release(consumerID: Self.consumerID)
        workspace.release(consumerID: Self.consumerID)
        clipboard.release(consumerID: Self.consumerID)
        input.release(consumerID: Self.consumerID)
    }

    func refreshInputMonitoringPermission() {
        hasInputMonitoringAccess = InputSensorService.hasListenEventAccess
        if started {
            syncInputLease()
        }
    }

    func requestInputMonitoringAccess() {
        InputSensorService.requestListenEventAccess()
        InputSensorService.openInputMonitoringSettings()
        refreshInputMonitoringPermission()
    }

    func refreshStats() {
        Task { [weak self, store] in
            let next = await store.stats(days: 30)
            guard let self else { return }
            self.stats = next
            self.rebuildMenu()
        }
    }

    func clearToday() {
        usageTracker?.track("chronicle.clear_today", surface: "settings")
        let today = ChronicleStore.dayKey(for: Date())
        Task { [weak self, store] in
            await store.clearDay(today)
            let next = await store.stats(days: 30)
            guard let self else { return }
            self.stats = next
            self.actionNotice = "已清空今日（\(today)）归档数据"
            self.rebuildMenu()
        }
    }

    func clearAll() {
        usageTracker?.track("chronicle.clear_all", surface: "settings")
        Task { [weak self, store] in
            await store.clearAll()
            let next = await store.stats(days: 30)
            guard let self else { return }
            self.stats = next
            self.actionNotice = "已清空全部录己归档与关键帧"
            self.rebuildMenu()
        }
    }

    func copyCLICommand() {
        usageTracker?.track("chronicle.copy_cli", surface: "settings")
        let cmd = "mokuku-chronicle stats --json"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cmd, forType: .string)
        actionNotice = "已复制：\(cmd)"
    }

    func enqueue(_ event: ChronicleIncomingEvent) {
        Task { [weak self, store] in
            _ = await store.recordEvent(event)
            guard let self, self.stats.totalEvents < 10 else { return }
            self.refreshStats()
        }
    }

    private func syncVisionLease() {
        guard started else { return }
        // 仅当用户显式允许后台独立开摄像头时才持有 lease；否则零额外耗电，搭便车订阅坐姿插件已启动的共享帧流。
        if allowBackgroundCamera && (recordBodyTelemetry || recordKeyframes) &&
            AVCaptureDevice.authorizationStatus(for: .video) == .authorized {
            var quiet = MonitorTuning()
            quiet.faceHertz = 3
            quiet.bodyHertz = 2
            vision.acquire(request: VisionConsumerRequest(
                id: Self.consumerID,
                backend: PoseWorker.isAvailable ? .mediaPipe : .appleVision,
                tuning: quiet,
                needsHands: false,
                needsOral: false,
                needsPreviewImage: false,
                needsFaceLandmarks: false,
                allowPermissionPrompt: false
            ))
        } else {
            vision.release(consumerID: Self.consumerID)
        }
    }

    private func syncWorkspaceLease() {
        guard started else { return }
        if recordWorkspaceEvents {
            workspace.acquire(consumerID: Self.consumerID, titlesEnabled: AXIsProcessTrusted())
        } else {
            workspace.release(consumerID: Self.consumerID)
        }
    }

    private func syncClipboardLease() {
        guard started else { return }
        if recordClipboard {
            clipboard.acquire(consumerID: Self.consumerID)
        } else {
            clipboard.release(consumerID: Self.consumerID)
        }
    }

    private func syncInputLease() {
        guard started else { return }
        input.acquire(
            consumerID: Self.consumerID,
            captureUtterances: recordInputTelemetry,
            captureRhythm: recordInputTelemetry
        )
    }

    // MARK: - V2.5.0 L3 全量脱敏输入 / 剪贴板 / OCR 采集

    private func handleUtterance(_ u: CommittedUtterance) {
        guard started, recordInputTelemetry else { return }
        enqueue(ChronicleIncomingEvent(
            domain: "input",
            kind: "utterance",
            appBundle: u.appBundle,
            appName: u.appName,
            title: "文本输入",
            bodyText: u.text,
            durationSeconds: u.durationSeconds,
            metadataJSON: "{\"source\":\"\(u.source)\",\"chars\":\(u.characterCount),\"redacted\":\(u.redactedCount)}"
        ))
    }

    private func handleInputRhythm(_ rhythm: InputRhythmSummary) {
        guard started, recordInputTelemetry else { return }
        let json: String
        if let data = try? JSONEncoder().encode(rhythm), let str = String(data: data, encoding: .utf8) {
            json = str
        } else {
            json = "{}"
        }
        enqueue(ChronicleIncomingEvent(
            domain: "input",
            kind: "rhythm_30s",
            appBundle: "com.kojyufu.mokuku",
            appName: "Mokuku",
            title: "keys=\(rhythm.keystrokes) bs=\(rhythm.backspaces) clicks=\(rhythm.mouseClicks)",
            durationSeconds: rhythm.durationSeconds,
            metadataJSON: json
        ))
    }

    private func handlePasteShortcut(_ paste: PasteShortcutEvent) {
        guard started, recordInputTelemetry || recordClipboard else { return }
        enqueue(ChronicleIncomingEvent(
            timestamp: paste.timestamp,
            domain: "input",
            kind: "clipboard_paste",
            appBundle: paste.appBundle,
            appName: paste.appName,
            title: paste.windowTitle.isEmpty ? "⌘V 粘贴" : paste.windowTitle,
            metadataJSON: "{\"hash\":\"\(lastClipboardHash)\"}"
        ))
    }

    private func handleClipboardEvent(_ event: ClipboardSensorEvent) {
        guard started, recordClipboard else { return }
        // 默认严格跳过密码管理器 ConcealedType / TransientType
        guard !event.isConcealed && !event.isTransient else { return }
        lastClipboardHash = event.contentHash

        switch event.kind {
        case .text:
            guard let text = event.text, !text.isEmpty else { return }
            let redacted = SecretRedactor.redact(String(text.prefix(2048)))
            enqueue(ChronicleIncomingEvent(
                timestamp: event.timestamp,
                domain: "input",
                kind: "clipboard_copy",
                appBundle: event.sourceBundleID ?? "",
                appName: event.sourceAppName ?? "",
                title: "剪贴板文本",
                bodyText: redacted.text,
                metadataJSON: "{\"hash\":\"\(event.contentHash)\",\"bytes\":\(event.byteSize),\"redacted\":\(redacted.redactedCount)}"
            ))

        case .files:
            let names = (event.filePaths ?? []).map { URL(fileURLWithPath: $0).lastPathComponent }
            let count = names.count
            enqueue(ChronicleIncomingEvent(
                timestamp: event.timestamp,
                domain: "input",
                kind: "clipboard_copy",
                appBundle: event.sourceBundleID ?? "",
                appName: event.sourceAppName ?? "",
                title: "剪贴板文件 (\(count))",
                bodyText: names.joined(separator: ", "),
                metadataJSON: "{\"hash\":\"\(event.contentHash)\",\"count\":\(count),\"bytes\":\(event.byteSize)}"
            ))

        case .image:
            let w = event.imageWidth ?? 0
            let h = event.imageHeight ?? 0
            enqueue(ChronicleIncomingEvent(
                timestamp: event.timestamp,
                domain: "input",
                kind: "clipboard_copy",
                appBundle: event.sourceBundleID ?? "",
                appName: event.sourceAppName ?? "",
                title: "剪贴板图片 (\(w)×\(h))",
                metadataJSON: "{\"hash\":\"\(event.contentHash)\",\"width\":\(w),\"height\":\(h),\"bytes\":\(event.byteSize)}"
            ))
            guard recordClipboardImageOCR,
                  let pngData = event.pngData,
                  w >= 32, h >= 32, w <= 4096, h <= 4096 else {
                return
            }
            let appBundle = event.sourceBundleID ?? ""
            let appName = event.sourceAppName ?? ""
            let contentHash = event.contentHash
            let ts = event.timestamp
            Self.ocrQueue.async { [weak self] in
                guard let recognized = Self.recognizeText(from: pngData), !recognized.isEmpty else { return }
                let redacted = SecretRedactor.redact(String(recognized.prefix(2048)))
                guard !redacted.text.isEmpty else { return }
                Task { @MainActor [weak self] in
                    self?.enqueue(ChronicleIncomingEvent(
                        timestamp: ts,
                        domain: "input",
                        kind: "clipboard_image_ocr",
                        appBundle: appBundle,
                        appName: appName,
                        title: "截图 OCR",
                        bodyText: redacted.text,
                        metadataJSON: "{\"hash\":\"\(contentHash)\",\"redacted\":\(redacted.redactedCount)}"
                    ))
                }
            }
        }
    }

    private nonisolated static func recognizeText(from pngData: Data) -> String? {
        guard let source = CGImageSourceCreateWithData(pngData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }
        let lines = (request.results ?? [])
            .compactMap { $0.topCandidates(1).first?.string.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    private func handleLifecycle(_ event: SystemLifecycleEvent) {
        let kind: String
        switch event {
        case .systemWillSleep: kind = "system_sleep"
        case .systemDidWake: kind = "system_wake"
        case .displayDidSleep: kind = "display_sleep"
        case .displayDidWake: kind = "display_wake"
        case .sessionDidResignActive: kind = "session_inactive"
        case .sessionDidBecomeActive: kind = "session_active"
        case .screenLocked: kind = "screen_locked"
        case .screenUnlocked: kind = "screen_unlocked"
        }
        if event == .screenLocked || event == .systemWillSleep {
            flushBodyAggregate(force: true)
        }
        enqueue(ChronicleIncomingEvent(
            domain: "lifecycle",
            kind: kind,
            appBundle: "com.kojyufu.mokuku",
            appName: "macOS",
            title: kind
        ))
    }

    private func handlePresence(_ event: PresenceEvent) {
        let now = ProcessInfo.processInfo.systemUptime
        switch event {
        case .returnedToDesk(let awaySeconds):
            enqueue(ChronicleIncomingEvent(
                domain: "body",
                kind: "return_to_desk",
                appBundle: "com.kojyufu.mokuku",
                appName: "Mokuku",
                title: "离座归来",
                durationSeconds: awaySeconds
            ))
            requestKeyframe(trigger: "return_to_desk", isEvent: true, at: now)

        case .fatigueBrainFog(let lateNight, let strains, let switches):
            enqueue(ChronicleIncomingEvent(
                domain: "body",
                kind: "fatigue_brain_fog",
                appBundle: "com.kojyufu.mokuku",
                appName: "Mokuku",
                title: lateNight ? "深夜疲态共振" : "日间疲态共振",
                metadataJSON: "{\"lateNight\":\(lateNight),\"strains\":\(strains),\"switches\":\(switches)}"
            ))

        case .flowBreakOpportunity(let mins):
            enqueue(ChronicleIncomingEvent(
                domain: "attention",
                kind: "flow_break_opportunity",
                appBundle: "com.kojyufu.mokuku",
                appName: "Mokuku",
                title: "深度专注 \(mins) 分钟后自然断点",
                durationSeconds: Double(mins * 60)
            ))
            if mins >= 30 {
                requestKeyframe(trigger: "deep_flow_30m", isEvent: true, at: now)
            }
        }
    }

    private func handleVisionPacket(_ packet: AnalysisPacket) {
        guard started, recordBodyTelemetry || recordKeyframes else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let obs = packet.observation
        bodySamples += 1
        let seated = obs.faceCount > 0
        if seated { bodySeatedSamples += 1 }
        if let roll = obs.roll { rollSamples.append(roll) }
        if let ls = obs.joints[.leftShoulder], let rs = obs.joints[.rightShoulder],
           ls.confidence >= 0.4, rs.confidence >= 0.4 {
            let deg = Geometry.lineAngle(from: ls.location, to: rs.location, imageSize: obs.imageSize)
            shoulderSamples.append(deg)
        }
        if let luma = packet.ambientLuma { lumaSamples.append(luma) }

        let strainedNow = (obs.roll.map { abs($0) >= 6.0 } ?? false)
        if lastSampleTimestamp > 0 && now >= lastSampleTimestamp && strainedNow {
            strainSeconds += min(2.0, now - lastSampleTimestamp)
        }
        lastSampleTimestamp = now

        if strainedNow && !lastWasStrained {
            requestKeyframe(trigger: "strain_onset", isEvent: true, at: now)
        }
        lastWasStrained = strainedNow

        if (now - lastBodyFlushAt) >= Self.bodyFlushInterval {
            flushBodyAggregate(force: false)
        }
    }

    private func handleWorkspaceObservation(_ obs: WorkspaceObservation) {
        guard started, recordWorkspaceEvents else { return }
        let sig = obs.signal
        if sig.isSensitive || sig.isTransientDialog || obs.enrichment.shouldIgnoreAsMicroSwitch {
            return
        }
        let subject = obs.enrichment.cleanSubject.isEmpty ? sig.windowTitle : obs.enrichment.cleanSubject
        lastActiveApp = sig.appName
        lastActiveTitle = subject
        let detailParts = [obs.enrichment.sceneTag, sig.webHostHint, sig.documentHint].filter { !$0.isEmpty }
        enqueue(ChronicleIncomingEvent(
            domain: "attention",
            kind: sig.trigger == .activation ? "app_activated" : "window_signal",
            appBundle: sig.bundleID ?? "",
            appName: sig.appName,
            title: subject,
            bodyText: detailParts.joined(separator: " · "),
            metadataJSON: "{\"interruption\":\"\(obs.enrichment.interruptionKind.rawValue)\",\"edited\":\(sig.isEdited)}"
        ))
    }

    private func periodicTick() {
        guard started else { return }
        let now = ProcessInfo.processInfo.systemUptime
        flushBodyAggregate(force: false)
        if recordKeyframes && vision.isRunning && presence.isSeated &&
            (now - lastKeyframeAt) >= Double(keyframeIntervalMinutes * 60) {
            requestKeyframe(trigger: "baseline_\(keyframeIntervalMinutes)m", isEvent: false, at: now)
        }
        let today = ChronicleStore.dayKey(for: Date())
        if today != lastPrunedDay {
            let previousDay = lastPrunedDay
            lastPrunedDay = today
            let days = keyframeRetentionDays
            Task { [store] in
                _ = await store.pruneOldKeyframes(retentionDays: days)
                if !previousDay.isEmpty {
                    _ = await store.writeDailyDigest(day: previousDay)
                }
            }
        }
        scanExternalOutputsIfNeeded(force: false)
        if (now - lastDigestWriteAt) >= 3600 {
            lastDigestWriteAt = now
            Task { [store] in
                _ = await store.writeDailyDigest(day: today)
            }
        }
        refreshStats()
    }

    func generateTodayDigestNow() {
        usageTracker?.track("chronicle.generate_digest", surface: "settings")
        let today = ChronicleStore.dayKey(for: Date())
        lastDigestWriteAt = ProcessInfo.processInfo.systemUptime
        Task { [weak self, store] in
            let url = await store.writeDailyDigest(day: today)
            guard let self else { return }
            self.actionNotice = url != nil ? "已更新今日切片（\(today).md）" : "生成切片失败"
        }
    }

    private func scanExternalOutputsIfNeeded(force: Bool) {
        guard recordExternalOutputs, !ExternalOutputCollector.disableSystemHooksForTesting else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard force || (now - lastExternalOutputScanAt) >= 600 else { return }
        lastExternalOutputScanAt = now
        externalOutputCollector.collectRecent { [weak self] events in
            guard !events.isEmpty else { return }
            Task { @MainActor [weak self] in
                guard let self, self.started, self.recordExternalOutputs else { return }
                for event in events {
                    self.enqueue(event)
                }
                self.refreshStats()
            }
        }
    }

    private func flushBodyAggregate(force: Bool) {
        guard recordBodyTelemetry, bodySamples > 0 else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard force || (now - lastBodyFlushAt) >= Self.bodyFlushInterval else { return }
        lastBodyFlushAt = now

        let seatedRatio = Double(bodySeatedSamples) / Double(max(1, bodySamples))
        let rollMed = Self.median(rollSamples)
        let shoulderMed = Self.median(shoulderSamples)
        let lumaMed = Self.median(lumaSamples)
        let strained = strainSeconds
        let count = bodySamples

        bodySamples = 0
        bodySeatedSamples = 0
        rollSamples.removeAll()
        shoulderSamples.removeAll()
        lumaSamples.removeAll()
        strainSeconds = 0

        var parts: [String] = [String(format: "seated=%.2f", seatedRatio)]
        if let rollMed { parts.append(String(format: "roll=%.1f°", rollMed)) }
        if let shoulderMed { parts.append(String(format: "shoulder=%.1f°", shoulderMed)) }
        if let lumaMed { parts.append(String(format: "luma=%.2f", lumaMed)) }
        if strained > 0 { parts.append(String(format: "strain=%.0fs", strained)) }

        var metaDict: [String: Any] = [
            "samples": count,
            "seatedRatio": (seatedRatio * 1000).rounded() / 1000,
            "strainSeconds": (strained * 10).rounded() / 10
        ]
        if let rollMed { metaDict["rollMedianDeg"] = (rollMed * 100).rounded() / 100 }
        if let shoulderMed { metaDict["shoulderMedianDeg"] = (shoulderMed * 100).rounded() / 100 }
        if let lumaMed { metaDict["lumaMedian"] = (lumaMed * 1000).rounded() / 1000 }
        let metaJSON: String
        if let data = try? JSONSerialization.data(withJSONObject: metaDict, options: [.sortedKeys]),
           let str = String(data: data, encoding: .utf8) {
            metaJSON = str
        } else {
            metaJSON = "{\"samples\":\(count),\"seatedRatio\":\(String(format: "%.3f", seatedRatio))}"
        }

        enqueue(ChronicleIncomingEvent(
            domain: "body",
            kind: "body_state",
            appBundle: "com.kojyufu.mokuku",
            appName: "Mokuku",
            title: seatedRatio >= 0.5 ? "在座生理切片" : "离座/弱可见切片",
            bodyText: parts.joined(separator: " "),
            durationSeconds: Self.bodyFlushInterval,
            metadataJSON: metaJSON
        ))
    }

    private func requestKeyframe(trigger: String, isEvent: Bool, at now: Double) {
        guard recordKeyframes, vision.isRunning else { return }
        if isEvent && (now - lastEventKeyframeAt) < Self.eventKeyframeCooldown { return }
        if isEvent { lastEventKeyframeAt = now }
        lastKeyframeAt = now
        let app = lastActiveApp
        let title = lastActiveTitle
        vision.captureKeyframe(maxWidth: 640, quality: 0.72) { [weak self, store] data, width, height, ext in
            guard let data, width > 0, height > 0 else { return }
            let controller = self
            Task {
                _ = await store.recordKeyframe(
                    data: data,
                    ext: ext,
                    width: width,
                    height: height,
                    triggerKind: trigger,
                    activeApp: app,
                    activeTitle: title
                )
                await MainActor.run { controller?.refreshStats() }
            }
        }
    }

    private func rebuildMenu() {
        statusSubmenu.removeAllItems()
        let info = NSMenuItem(
            title: "已归档 \(stats.totalEvents) 条事件 · \(stats.totalKeyframes) 张关键帧",
            action: nil,
            keyEquivalent: ""
        )
        info.isEnabled = false
        statusSubmenu.addItem(info)
        let copy = NSMenuItem(title: "复制 AI 查询命令", action: #selector(menuCopyCLI), keyEquivalent: "")
        copy.target = self
        statusSubmenu.addItem(copy)
    }

    @objc private func menuCopyCLI() { copyCLICommand() }

    private static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count % 2 == 1 { return sorted[mid] }
        return (sorted[mid - 1] + sorted[mid]) * 0.5
    }
}

@MainActor
private final class ChronicleSettingsUIState: ObservableObject {
    @Published var showAdvanced = false
    @Published var showCLI = false
}

struct ChronicleSettings: View {
    @ObservedObject var controller: ChronicleController
    @StateObject private var ui = ChronicleSettingsUIState()

    var body: some View {
        SettingsForm {
            Section {
                Toggle("坐姿与在座节奏", isOn: $controller.recordBodyTelemetry)
                Toggle("窗口切换与专注脉络", isOn: $controller.recordWorkspaceEvents)
                Toggle("定时低清关键帧", isOn: $controller.recordKeyframes)
                Toggle("键盘输入与打字节奏", isOn: $controller.recordInputTelemetry)
                Toggle("剪贴板文本与粘贴去向", isOn: $controller.recordClipboard)
                Toggle("识别截图文字", isOn: $controller.recordClipboardImageOCR)
                    .disabled(!controller.recordClipboard)
                Toggle("记录本地产出（Git 提交与 AI 会话）", isOn: $controller.recordExternalOutputs)
            } header: {
                Text("记录内容")
            } footer: {
                Text("所有数据仅存本机，自动跳过密码框与密码管理器，敏感密钥自动脱敏。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("权限") {
                LabeledContent("输入监控") {
                    HStack(spacing: 8) {
                        Text(controller.hasInputMonitoringAccess ? "已就绪" : "未授权")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(controller.hasInputMonitoringAccess ? .green : .secondary)
                        if !controller.hasInputMonitoringAccess {
                            Button("去授权") {
                                controller.requestInputMonitoringAccess()
                            }
                        }
                        Button("刷新") {
                            controller.refreshInputMonitoringPermission()
                        }
                    }
                }
            }
            .onAppear {
                controller.refreshInputMonitoringPermission()
            }

            Section("本机数据") {
                LabeledContent("事件（近 30 天）", value: "\(controller.stats.totalEvents) 条")
                LabeledContent("关键帧（近 30 天）", value: "\(controller.stats.totalKeyframes) 张")
                LabeledContent("占用空间", value: Self.formatBytes(controller.stats.databaseBytes + controller.stats.keyframesDirBytes))
                HStack(spacing: 10) {
                    Button("生成今日切片") { controller.generateTodayDigestNow() }
                    Button("刷新") { controller.refreshStats() }
                    Button("清空今日") { controller.clearToday() }
                    Button("清空全部", role: .destructive) { controller.clearAll() }
                }

                DisclosureGroup("高级选项", isExpanded: $ui.showAdvanced) {
                    Toggle("坐姿关闭时后台仍使用摄像头", isOn: $controller.allowBackgroundCamera)
                    Stepper("关键帧间隔：\(controller.keyframeIntervalMinutes) 分钟", value: $controller.keyframeIntervalMinutes, in: 1...30)
                    Stepper("关键帧保留：\(controller.keyframeRetentionDays) 天", value: $controller.keyframeRetentionDays, in: 1...365)
                }

                DisclosureGroup("本机 AI 查询命令", isExpanded: $ui.showCLI) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(verbatim: "mokuku-chronicle stats --json\nmokuku-chronicle digest --date \(ChronicleStore.dayKey(for: Date()))\nmokuku-chronicle timeline --domain output --limit 20 --json\nmokuku-chronicle timeline --domain input --limit 20 --json\nmokuku-chronicle query \"飞书\" --days 7 --json\nmokuku-chronicle keyframes --json\nmokuku-chronicle usage --json\nmokuku-chronicle export --days 7 --format markdown")
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .background(Color(nsColor: .textBackgroundColor))
                            .clipShape(RoundedRectangle(cornerRadius: 6))

                        HStack(spacing: 10) {
                            Button("复制命令") { controller.copyCLICommand() }
                            if !controller.actionNotice.isEmpty {
                                Text(controller.actionNotice)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.top, 4)
                }
            }
        }
    }

    private static func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}
