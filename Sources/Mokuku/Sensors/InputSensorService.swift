import AppKit
@preconcurrency import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import PostureCore

struct PasteShortcutEvent: Equatable, Sendable {
    let timestamp: Date
    let appBundle: String
    let appName: String
    let windowTitle: String
}

/// 宿主共享 L3 被动输入传感服务：
/// - `.listenOnly` + `.tailAppendEventTap` 运行在独立后台线程的 `CFRunLoop` 中，绝不阻塞主线程与系统输入法；
/// - 鼠标移动/滚轮/点击在 Tap 线程锁内直接聚合，仅在定时 flush 时一次性合入主线程，消除 `Task { @MainActor }` 风暴；
/// - 按键上下文读取宿主缓存，零同步跨进程 AX IPC；中文 IME 上屏差量采样改为后台队列 + 0.55s 尾随防抖；
/// - 严格遵循隐私默认：`IsSecureEventInputEnabled()` 开启时绝不读取键码/字符，仅递增 `secureBlockedEvents` 计数。
@MainActor
final class InputSensorService {
    nonisolated(unsafe) static var disableSystemHooksForTesting = false

    struct Lease: Equatable {
        var captureUtterances: Bool
        var captureRhythm: Bool
    }

    static var hasListenEventAccess: Bool {
        CGPreflightListenEventAccess()
    }

    nonisolated private static let keystrokeClockLock = NSLock()
    nonisolated(unsafe) private static var _lastKeystrokeUptime: Double = 0

    /// 供 `ContextEventSource` 与窗口轮询在用户积极打字期间主动退让（零锁竞争、O(1) 读取）。
    nonisolated static func secondsSinceLastKeystroke(now: Double = ProcessInfo.processInfo.systemUptime) -> Double {
        keystrokeClockLock.lock()
        let last = _lastKeystrokeUptime
        keystrokeClockLock.unlock()
        guard last > 0 else { return .infinity }
        return max(0, now - last)
    }

    nonisolated private static func markKeystroke(at uptime: Double) {
        keystrokeClockLock.lock()
        _lastKeystrokeUptime = uptime
        keystrokeClockLock.unlock()
    }

    @discardableResult
    static func requestListenEventAccess() -> Bool {
        CGRequestListenEventAccess()
    }

    static func openInputMonitoringSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
    }

    private let frontAppContextProvider: (@MainActor () -> (bundle: String, name: String, title: String)?)?
    private var leases: [String: Lease] = [:]
    private var utteranceObservers: [String: @MainActor (CommittedUtterance) -> Void] = [:]
    private var rhythmObservers: [String: @MainActor (InputRhythmSummary) -> Void] = [:]
    private var pasteObservers: [String: @MainActor (PasteShortcutEvent) -> Void] = [:]

    private var utteranceBuffer = UtteranceBuffer(flushIdleSeconds: 4.0, maxCharacters: 1024)
    private var rhythmBucket = InputRhythmBucket()
    private var flushTimer: Timer?

    private let tapLifecycleLock = NSLock()
    nonisolated(unsafe) private var eventTap: CFMachPort?
    nonisolated(unsafe) private var runLoopSource: CFRunLoopSource?
    nonisolated(unsafe) private var tapRunLoop: CFRunLoop?
    nonisolated(unsafe) private var tapThread: Thread?

    private struct PendingKeyEvent: Sendable {
        let keyCode: UInt16
        let characters: String
        let isCommandOrControl: Bool
        let shortcutCategory: String?
        let isPasteShortcut: Bool
        let isSecure: Bool
        let at: Double
    }

    private let tapStateLock = NSLock()
    nonisolated(unsafe) private var _captureUtterancesFlag = false
    nonisolated(unsafe) private var _captureRhythmFlag = false
    nonisolated(unsafe) private var _hasPasteObserversFlag = false
    nonisolated(unsafe) private var _pendingClicks = 0
    nonisolated(unsafe) private var _pendingScrolls = 0
    nonisolated(unsafe) private var _pendingEarliestAt = 0.0
    nonisolated(unsafe) private var _pendingKeys: [PendingKeyEvent] = []
    nonisolated(unsafe) private var _keyDrainScheduled = false

    // 输入法状态缓存（监听系统切换通知，避免每次按键调用 TISCopyCurrentKeyboardInputSource）
    private var cachedIMEActive = false
    nonisolated(unsafe) private var imeObserver: NSObjectProtocol?

    // 中文 IME AX 上屏差量追踪（完全在后台低优串行队列异步防抖采样，绝不阻塞主线程或 IME 上屏）
    private let axSampleQueue = DispatchQueue(label: "com.kojyufu.mokuku.input-ax-sample", qos: .utility)
    private var pendingAXSampleWork: DispatchWorkItem?
    private var axSampleInFlight = false
    private var lastAXElementKey: String = ""
    private var lastAXText: String = ""
    private var lastNonASCIIKeyAt: Double = 0

    init(frontAppContextProvider: (@MainActor () -> (bundle: String, name: String, title: String)?)? = nil) {
        self.frontAppContextProvider = frontAppContextProvider
        if !Self.disableSystemHooksForTesting {
            cachedIMEActive = Self.isLikelyIMEActive()
            installIMEObserver()
        }
    }

    deinit {
        if let imeObserver {
            DistributedNotificationCenter.default().removeObserver(imeObserver)
        }
        stopTapUnlockedFromDeinit()
    }

    var isTapRunning: Bool {
        tapLifecycleLock.lock()
        defer { tapLifecycleLock.unlock() }
        return eventTap != nil
    }
    var activeLeaseCount: Int { leases.count }

    func setUtteranceObserver(id: String, handler: (@MainActor (CommittedUtterance) -> Void)?) {
        if let handler { utteranceObservers[id] = handler }
        else { utteranceObservers.removeValue(forKey: id) }
    }

    func setRhythmObserver(id: String, handler: (@MainActor (InputRhythmSummary) -> Void)?) {
        if let handler { rhythmObservers[id] = handler }
        else { rhythmObservers.removeValue(forKey: id) }
    }

    func setPasteShortcutObserver(id: String, handler: (@MainActor (PasteShortcutEvent) -> Void)?) {
        if let handler { pasteObservers[id] = handler }
        else { pasteObservers.removeValue(forKey: id) }
        tapStateLock.lock()
        _hasPasteObserversFlag = !pasteObservers.isEmpty
        tapStateLock.unlock()
    }

    func acquire(consumerID: String, captureUtterances: Bool, captureRhythm: Bool) {
        if !captureUtterances && !captureRhythm {
            release(consumerID: consumerID)
            return
        }
        leases[consumerID] = Lease(captureUtterances: captureUtterances, captureRhythm: captureRhythm)
        if !Self.disableSystemHooksForTesting {
            cachedIMEActive = Self.isLikelyIMEActive()
            installIMEObserver()
        }
        syncTapState()
    }

    func release(consumerID: String) {
        leases.removeValue(forKey: consumerID)
        syncTapState()
    }

    func shutdown() {
        let now = ProcessInfo.processInfo.systemUptime
        cancelPendingAXSample()
        drainPendingPointerDeltas()
        flushBuffers(at: now, force: true)
        leases.removeAll()
        utteranceObservers.removeAll()
        rhythmObservers.removeAll()
        pasteObservers.removeAll()
        tapStateLock.lock()
        _captureUtterancesFlag = false
        _captureRhythmFlag = false
        _hasPasteObserversFlag = false
        tapStateLock.unlock()
        removeIMEObserver()
        stopTap()
        stopFlushTimer()
    }

    private func installIMEObserver() {
        guard imeObserver == nil else { return }
        imeObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !Self.disableSystemHooksForTesting else { return }
                self.cachedIMEActive = Self.isLikelyIMEActive()
            }
        }
    }

    private func removeIMEObserver() {
        if let imeObserver {
            DistributedNotificationCenter.default().removeObserver(imeObserver)
            self.imeObserver = nil
        }
    }

    private func cancelPendingAXSample() {
        pendingAXSampleWork?.cancel()
        pendingAXSampleWork = nil
    }

    private func drainPendingPointerDeltas() {
        tapStateLock.lock()
        let clicks = _pendingClicks
        let scrolls = _pendingScrolls
        let earliest = _pendingEarliestAt
        _pendingClicks = 0
        _pendingScrolls = 0
        _pendingEarliestAt = 0
        tapStateLock.unlock()
        if clicks > 0 || scrolls > 0 {
            rhythmBucket.mergePointerDeltas(
                clicks: clicks,
                scrolls: scrolls,
                pointerDistancePx: 0,
                earliestAt: earliest
            )
        }
    }

    private func drainPendingKeys() {
        tapStateLock.lock()
        let batch = _pendingKeys
        _pendingKeys.removeAll(keepingCapacity: true)
        _keyDrainScheduled = false
        tapStateLock.unlock()
        guard !batch.isEmpty else { return }
        for item in batch {
            handleKeyInput(
                keyCode: item.keyCode,
                characters: item.characters,
                isCommandOrControl: item.isCommandOrControl,
                shortcutCategory: item.shortcutCategory,
                isPasteShortcut: item.isPasteShortcut,
                isSecure: item.isSecure,
                at: item.at
            )
        }
    }

    private func syncTapState() {
        let wantUtterances = leases.values.contains { $0.captureUtterances }
        let wantRhythm = leases.values.contains { $0.captureRhythm }

        tapStateLock.lock()
        _captureUtterancesFlag = wantUtterances
        _captureRhythmFlag = wantRhythm
        tapStateLock.unlock()

        if leases.isEmpty {
            let now = ProcessInfo.processInfo.systemUptime
            cancelPendingAXSample()
            drainPendingPointerDeltas()
            flushBuffers(at: now, force: true)
            stopTap()
            stopFlushTimer()
            return
        }

        startFlushTimerIfNeeded()
        guard !Self.disableSystemHooksForTesting, Self.hasListenEventAccess else {
            stopTap()
            return
        }
        if !isTapRunning {
            startTap()
        }
    }

    private func startFlushTimerIfNeeded() {
        guard flushTimer == nil else { return }
        let t = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.periodicFlush()
            }
        }
        t.tolerance = 0.25
        RunLoop.main.add(t, forMode: .common)
        flushTimer = t
    }

    private func stopFlushTimer() {
        flushTimer?.invalidate()
        flushTimer = nil
    }

    private func periodicFlush() {
        let now = ProcessInfo.processInfo.systemUptime
        drainPendingKeys()
        drainPendingPointerDeltas()
        if _shouldCaptureUtterances && lastNonASCIIKeyAt > 0 && (now - lastNonASCIIKeyAt) >= 2.5
            && Self.secondsSinceLastKeystroke(now: now) >= 2.5 {
            lastNonASCIIKeyAt = 0
            triggerAsyncAXTextSample(at: now)
        }
        flushBuffers(at: now, force: false)
    }

    private var _shouldCaptureUtterances: Bool {
        tapStateLock.lock()
        defer { tapStateLock.unlock() }
        return _captureUtterancesFlag
    }

    private func flushBuffers(at now: Double, force: Bool) {
        drainPendingKeys()
        drainPendingPointerDeltas()
        if let utterance = utteranceBuffer.flushIfIdle(at: now, force: force) {
            emitUtterance(utterance)
        }
        if let rhythm = rhythmBucket.flush(at: now, minWindowSeconds: 30.0, force: force) {
            emitRhythm(rhythm)
        }
    }

    private func startTap() {
        stopTap()
        final class StartBox: @unchecked Sendable { var started = false }
        let box = StartBox()
        let semaphore = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            guard let self else {
                semaphore.signal()
                return
            }
            // 移除 mouseMoved 监听，消除每秒 ~120 次 WindowServer Mach IPC 唤醒；保留击键、点击与滚轮节奏。
            let mask: CGEventMask =
                (1 << CGEventType.keyDown.rawValue) |
                (1 << CGEventType.leftMouseDown.rawValue) |
                (1 << CGEventType.rightMouseDown.rawValue) |
                (1 << CGEventType.scrollWheel.rawValue)

            let refcon = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
            guard let tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .tailAppendEventTap,
                options: .listenOnly,
                eventsOfInterest: mask,
                callback: { _, type, event, refcon in
                    guard let refcon else { return Unmanaged.passUnretained(event) }
                    let service = Unmanaged<InputSensorService>.fromOpaque(refcon).takeUnretainedValue()
                    service.handleRawCGEvent(type: type, event: event)
                    return Unmanaged.passUnretained(event)
                },
                userInfo: refcon
            ) else {
                semaphore.signal()
                return
            }

            let rl = CFRunLoopGetCurrent()
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            self.tapLifecycleLock.lock()
            self.eventTap = tap
            self.runLoopSource = source
            self.tapRunLoop = rl
            self.tapLifecycleLock.unlock()

            CFRunLoopAddSource(rl, source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            box.started = true
            semaphore.signal()

            CFRunLoopRun()

            self.tapLifecycleLock.lock()
            let matchesCurrent = (self.eventTap === tap)
            if matchesCurrent {
                self.eventTap = nil
                self.runLoopSource = nil
                self.tapRunLoop = nil
                self.tapThread = nil
            }
            self.tapLifecycleLock.unlock()
            if let source, let rl {
                CFRunLoopRemoveSource(rl, source, .commonModes)
            }
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        thread.name = "com.kojyufu.mokuku.input-sensor-tap"
        thread.qualityOfService = .utility
        tapLifecycleLock.lock()
        tapThread = thread
        tapLifecycleLock.unlock()
        thread.start()
        _ = semaphore.wait(timeout: .now() + 1.0)
        if !box.started {
            tapLifecycleLock.lock()
            if tapThread === thread { tapThread = nil }
            tapLifecycleLock.unlock()
        }
    }

    private func stopTap() {
        cancelPendingAXSample()
        stopTapUnlockedFromDeinit()
    }

    nonisolated private func stopTapUnlockedFromDeinit() {
        tapLifecycleLock.lock()
        let tap = eventTap
        let src = runLoopSource
        let rl = tapRunLoop
        eventTap = nil
        runLoopSource = nil
        tapRunLoop = nil
        tapThread = nil
        tapLifecycleLock.unlock()

        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let src, let rl {
            CFRunLoopRemoveSource(rl, src, .commonModes)
        }
        if let tap {
            CFMachPortInvalidate(tap)
        }
        if let rl {
            CFRunLoopStop(rl)
        }
    }

    nonisolated private func handleRawCGEvent(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            tapLifecycleLock.lock()
            let tap = eventTap
            tapLifecycleLock.unlock()
            if let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        switch type {
        case .leftMouseDown, .rightMouseDown:
            tapStateLock.lock()
            if _captureRhythmFlag {
                if _pendingEarliestAt <= 0 { _pendingEarliestAt = now }
                _pendingClicks += 1
            }
            tapStateLock.unlock()

        case .scrollWheel:
            tapStateLock.lock()
            if _captureRhythmFlag {
                if _pendingEarliestAt <= 0 { _pendingEarliestAt = now }
                _pendingScrolls += 1
            }
            tapStateLock.unlock()

        case .keyDown:
            Self.markKeystroke(at: now)
            tapStateLock.lock()
            let interested = _captureUtterancesFlag || _captureRhythmFlag || _hasPasteObserversFlag
            tapStateLock.unlock()
            guard interested else { return }

            // 首要隐私闸门：密码框 / Secure Event Input 开启时，绝不读取键码或 Unicode 字符！
            if IsSecureEventInputEnabled() {
                enqueueKeyEvent(PendingKeyEvent(
                    keyCode: 0,
                    characters: "",
                    isCommandOrControl: false,
                    shortcutCategory: nil,
                    isPasteShortcut: false,
                    isSecure: true,
                    at: now
                ), immediate: false)
                return
            }

            let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            let flags = event.flags
            let hasCmd = flags.contains(.maskCommand)
            let hasCtrl = flags.contains(.maskControl)
            let hasOption = flags.contains(.maskAlternate)
            let isCmdOrCtrl = hasCmd || hasCtrl

            var chars = ""
            if !isCmdOrCtrl {
                var length = 0
                var buf = [UniChar](repeating: 0, count: 8)
                event.keyboardGetUnicodeString(maxStringLength: 8, actualStringLength: &length, unicodeString: &buf)
                if length > 0 {
                    chars = String(utf16CodeUnits: buf, count: length)
                }
            }

            let category = Self.shortcutCategory(keyCode: keyCode, hasCmd: hasCmd, hasCtrl: hasCtrl, hasOption: hasOption)
            let isPaste = (keyCode == 9 && hasCmd && !hasCtrl && !hasOption)

            enqueueKeyEvent(PendingKeyEvent(
                keyCode: keyCode,
                characters: chars,
                isCommandOrControl: isCmdOrCtrl,
                shortcutCategory: category,
                isPasteShortcut: isPaste,
                isSecure: false,
                at: now
            ), immediate: isPaste)

        default:
            break
        }
    }

    nonisolated private func enqueueKeyEvent(_ event: PendingKeyEvent, immediate: Bool) {
        tapStateLock.lock()
        _pendingKeys.append(event)
        let shouldSchedule = !_keyDrainScheduled || immediate
        if shouldSchedule { _keyDrainScheduled = true }
        tapStateLock.unlock()
        guard shouldSchedule else { return }
        if immediate {
            DispatchQueue.main.async { [weak self] in
                self?.drainPendingKeys()
            }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                self?.drainPendingKeys()
            }
        }
    }

    private func handleKeyInput(
        keyCode: UInt16,
        characters: String,
        isCommandOrControl: Bool,
        shortcutCategory: String?,
        isPasteShortcut: Bool,
        isSecure: Bool,
        at now: Double,
        overrideApp: (bundle: String, name: String, title: String)? = nil
    ) {
        let wantRhythm = leases.values.contains { $0.captureRhythm }
        let wantUtterances = leases.values.contains { $0.captureUtterances }

        if isSecure {
            if wantRhythm {
                rhythmBucket.recordKey(keyCode: 0, isBackspace: false, shortcutCategory: nil, isSecure: true, at: now)
            }
            if wantUtterances {
                utteranceBuffer.onSecureInputActivated()
            }
            return
        }

        if wantRhythm {
            rhythmBucket.recordKey(
                keyCode: keyCode,
                isBackspace: keyCode == 51,
                shortcutCategory: shortcutCategory,
                isSecure: false,
                at: now
            )
        }

        let appInfo = overrideApp ?? currentFrontAppContext()
        if isPasteShortcut {
            emitPaste(PasteShortcutEvent(
                timestamp: Date(),
                appBundle: appInfo.bundle,
                appName: appInfo.name,
                windowTitle: appInfo.title
            ))
        }

        if wantUtterances {
            if let committed = utteranceBuffer.appendKey(
                characters: characters,
                keyCode: keyCode,
                isCommandOrControl: isCommandOrControl,
                appBundle: appInfo.bundle,
                appName: appInfo.name,
                windowTitle: appInfo.title,
                at: now
            ) {
                emitUtterance(committed)
            }

            // 连续打字途中绝不发跨进程 kAXValueAttribute IPC：
            // 任意新按键取消待发采样；仅在回车停打 1.5s 后或彻底停顿 2.5s（periodicFlush）才异步采样。
            if !Self.disableSystemHooksForTesting && !isCommandOrControl && cachedIMEActive {
                lastNonASCIIKeyAt = now
                cancelPendingAXSample()
                if keyCode == 36 || keyCode == 76 {
                    scheduleAsyncAXTextSample(delay: 1.5)
                }
            }
        }
    }

    private func scheduleAsyncAXTextSample(delay: Double) {
        pendingAXSampleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.pendingAXSampleWork = nil
                let now = ProcessInfo.processInfo.systemUptime
                guard Self.secondsSinceLastKeystroke(now: now) >= 1.5 else { return }
                self.triggerAsyncAXTextSample(at: now)
            }
        }
        pendingAXSampleWork = work
        axSampleQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func triggerAsyncAXTextSample(at now: Double) {
        guard !axSampleInFlight, !Self.disableSystemHooksForTesting else { return }
        guard Self.secondsSinceLastKeystroke(now: now) >= 1.5 else { return }
        guard AXIsProcessTrusted(), !IsSecureEventInputEnabled() else { return }
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return
        }
        let targetPID = front.processIdentifier
        let appBundle = front.bundleIdentifier ?? ""
        let appName = front.localizedName ?? ""
        axSampleInFlight = true

        axSampleQueue.async { [weak self] in
            enum SampleOutcome: Sendable {
                case skip
                case password
                case text(elementKey: String, value: String, windowTitle: String)
            }

            let outcome: SampleOutcome = {
                guard !IsSecureEventInputEnabled() else { return .skip }
                let appEl = AXUIElementCreateApplication(targetPID)
                AXUIElementSetMessagingTimeout(appEl, 0.03)
                var focusedRef: CFTypeRef?
                guard AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
                      let focusedRef else {
                    return .skip
                }
                let el = focusedRef as! AXUIElement
                AXUIElementSetMessagingTimeout(el, 0.03)

                // 单次批量 IPC 读取 6 个属性，替代原来的 6 次逐项跨进程调用。
                let attrs = [
                    kAXRoleAttribute,
                    kAXSubroleAttribute,
                    kAXTitleAttribute,
                    kAXDescriptionAttribute,
                    "AXPlaceholderValue",
                    kAXValueAttribute
                ] as CFArray
                var valuesRef: CFArray?
                guard AXUIElementCopyMultipleAttributeValues(el, attrs, [], &valuesRef) == .success,
                      let values = valuesRef as? [AnyObject],
                      values.count == 6 else {
                    return .skip
                }
                func str(_ idx: Int) -> String? {
                    values[idx] as? String
                }
                let role = str(0)
                let subrole = str(1)
                let title = str(2)
                let desc = str(3)
                let placeholder = str(4)

                if SecretRedactor.isLikelyPasswordContext(role: role, subrole: subrole, title: title, description: desc, placeholder: placeholder) {
                    return .password
                }

                guard let value = str(5), value.count <= 4000 else {
                    return .skip
                }
                let elementKey = "\(targetPID):\(role ?? ""):\(title ?? ""):\(placeholder ?? "")"
                let windowTitle = Self.axWindowTitle(appEl) ?? ""
                return .text(elementKey: elementKey, value: value, windowTitle: windowTitle)
            }()

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.axSampleInFlight = false
                switch outcome {
                case .skip:
                    break
                case .password:
                    self.utteranceBuffer.onSecureInputActivated()
                    self.lastAXElementKey = ""
                    self.lastAXText = ""
                case let .text(elementKey, value, windowTitle):
                    if elementKey != self.lastAXElementKey {
                        self.lastAXElementKey = elementKey
                        self.lastAXText = value
                        return
                    }
                    guard let delta = UtteranceBuffer.extractCommittedDelta(previous: self.lastAXText, current: value) else {
                        self.lastAXText = value
                        return
                    }
                    self.lastAXText = value
                    let hasCJK = delta.unicodeScalars.contains { $0.value > 0x7F }
                    guard hasCJK else { return }
                    if let utterance = self.utteranceBuffer.ingestAXCommittedText(
                        delta,
                        appBundle: appBundle,
                        appName: appName,
                        windowTitle: windowTitle,
                        at: now
                    ) {
                        self.emitUtterance(utterance)
                    }
                }
            }
        }
    }

    /// 零同步 AX IPC 获取前台上下文：优先读取宿主 `WorkspaceSensorService` 缓存，其次退回 `NSWorkspace` 基础信息。
    private func currentFrontAppContext() -> (bundle: String, name: String, title: String) {
        if Self.disableSystemHooksForTesting {
            return ("", "", "")
        }
        if let provided = frontAppContextProvider?() {
            return provided
        }
        guard let front = NSWorkspace.shared.frontmostApplication else { return ("", "", "") }
        return (front.bundleIdentifier ?? "", front.localizedName ?? "", "")
    }

    private func emitUtterance(_ utterance: CommittedUtterance) {
        let keys = utteranceObservers.keys.sorted()
        for key in keys { utteranceObservers[key]?(utterance) }
    }

    private func emitRhythm(_ summary: InputRhythmSummary) {
        let keys = rhythmObservers.keys.sorted()
        for key in keys { rhythmObservers[key]?(summary) }
    }

    private func emitPaste(_ event: PasteShortcutEvent) {
        let keys = pasteObservers.keys.sorted()
        for key in keys { pasteObservers[key]?(event) }
    }

    nonisolated private static func shortcutCategory(keyCode: UInt16, hasCmd: Bool, hasCtrl: Bool, hasOption: Bool) -> String? {
        guard hasCmd || hasCtrl else { return nil }
        if hasCmd && !hasCtrl && !hasOption {
            switch keyCode {
            case 8: return "copy"
            case 9: return "paste"
            case 6: return "undo"
            case 1: return "save"
            case 3: return "find"
            case 48: return "switch"
            default: return "other"
            }
        }
        if keyCode == 48 && (hasOption || hasCmd) {
            return "switch"
        }
        return "other"
    }

    private static func isLikelyIMEActive() -> Bool {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let ptr = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else {
            return false
        }
        let id = Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
        let lower = id.lowercased()
        return lower.contains("pinyin") || lower.contains("chinese") || lower.contains("inputmethod") ||
            lower.contains("rime") || lower.contains("squirrel") || lower.contains("sogou") ||
            lower.contains("wetype") || lower.contains("kotoeri") || lower.contains("hangul")
    }

    nonisolated private static func axString(_ element: AXUIElement, _ attribute: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success,
              let value = ref as? String else {
            return nil
        }
        return value
    }

    nonisolated private static func axWindowTitle(_ appEl: AXUIElement) -> String? {
        var winRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
              let winRef else {
            return nil
        }
        return axString(winRef as! AXUIElement, kAXTitleAttribute)
    }

    // MARK: - 离线确定性自检

    static func check() -> Bool {
        let prev = disableSystemHooksForTesting
        disableSystemHooksForTesting = true
        defer { disableSystemHooksForTesting = prev }

        let svc = InputSensorService()
        var utterances: [CommittedUtterance] = []
        var rhythms: [InputRhythmSummary] = []
        var pastes: [PasteShortcutEvent] = []

        svc.setUtteranceObserver(id: "t") { utterances.append($0) }
        svc.setRhythmObserver(id: "t") { rhythms.append($0) }
        svc.setPasteShortcutObserver(id: "t") { pastes.append($0) }
        svc.acquire(consumerID: "t", captureUtterances: true, captureRhythm: true)
        guard svc.activeLeaseCount == 1 else { return false }

        let app = ("com.apple.Terminal", "Terminal", "shell")
        svc.handleKeyInput(keyCode: 4, characters: "hi", isCommandOrControl: false, shortcutCategory: nil, isPasteShortcut: false, isSecure: false, at: 1.0, overrideApp: app)
        svc.handleKeyInput(keyCode: 36, characters: "\r", isCommandOrControl: false, shortcutCategory: nil, isPasteShortcut: false, isSecure: false, at: 1.2, overrideApp: app)
        svc.handleKeyInput(keyCode: 4, characters: "secret", isCommandOrControl: false, shortcutCategory: nil, isPasteShortcut: false, isSecure: false, at: 2.0, overrideApp: app)
        svc.handleKeyInput(keyCode: 0, characters: "", isCommandOrControl: false, shortcutCategory: nil, isPasteShortcut: false, isSecure: true, at: 2.2, overrideApp: app)
        svc.handleKeyInput(keyCode: 9, characters: "", isCommandOrControl: true, shortcutCategory: "paste", isPasteShortcut: true, isSecure: false, at: 2.5, overrideApp: app)

        svc.shutdown()
        guard utterances.count == 1,
              utterances[0].text == "hi",
              pastes.count == 1,
              pastes[0].appName == "Terminal",
              rhythms.count == 1,
              rhythms[0].secureBlockedEvents == 1,
              rhythms[0].shortcutBreakdown["paste"] == 1,
              svc.activeLeaseCount == 0 else {
            return false
        }
        return true
    }
}
