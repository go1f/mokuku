import AppKit
import ApplicationServices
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
/// - 使用 `.listenOnly` + `.tailAppendEventTap`，不阻塞、不改写系统事件，与 `OptionTabEventTap`（`.defaultTap` + `.headInsertEventTap`）完全兼容；
/// - 严格遵循隐私默认：`IsSecureEventInputEnabled()` 开启时绝不读取键码/字符，仅递增 `secureBlockedEvents` 计数；
/// - 支持英文直录 + 中文 IME（AX 焦点文本框差量）组句，以及 30 秒输入节奏聚合。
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

    @discardableResult
    static func requestListenEventAccess() -> Bool {
        CGRequestListenEventAccess()
    }

    static func openInputMonitoringSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
    }

    private var leases: [String: Lease] = [:]
    private var utteranceObservers: [String: @MainActor (CommittedUtterance) -> Void] = [:]
    private var rhythmObservers: [String: @MainActor (InputRhythmSummary) -> Void] = [:]
    private var pasteObservers: [String: @MainActor (PasteShortcutEvent) -> Void] = [:]

    private var utteranceBuffer = UtteranceBuffer(flushIdleSeconds: 4.0, maxCharacters: 1024)
    private var rhythmBucket = InputRhythmBucket()
    private var flushTimer: Timer?

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private let tapStateLock = NSLock()
    private var _lastPointerSampleAt: Double = 0
    private var _lastPointerLocation: CGPoint?
    private var _captureUtterancesFlag = false
    private var _captureRhythmFlag = false

    // 中文 IME AX 上屏差量追踪（仅在非密码框 + 非 Secure Input + 已授权辅助功能时读取）
    private var lastAXElementKey: String = ""
    private var lastAXText: String = ""
    private var lastNonASCIIKeyAt: Double = 0

    var isTapRunning: Bool { eventTap != nil }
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
    }

    func acquire(consumerID: String, captureUtterances: Bool, captureRhythm: Bool) {
        if !captureUtterances && !captureRhythm {
            release(consumerID: consumerID)
            return
        }
        leases[consumerID] = Lease(captureUtterances: captureUtterances, captureRhythm: captureRhythm)
        syncTapState()
    }

    func release(consumerID: String) {
        leases.removeValue(forKey: consumerID)
        syncTapState()
    }

    func shutdown() {
        let now = ProcessInfo.processInfo.systemUptime
        flushBuffers(at: now, force: true)
        leases.removeAll()
        utteranceObservers.removeAll()
        rhythmObservers.removeAll()
        pasteObservers.removeAll()
        stopTap()
        stopFlushTimer()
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
        if eventTap == nil {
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
        if _shouldCaptureUtterances && lastNonASCIIKeyAt > 0 && (now - lastNonASCIIKeyAt) >= 3.5 {
            lastNonASCIIKeyAt = 0
            sampleFocusedAXTextIfSafe(at: now)
        }
        flushBuffers(at: now, force: false)
    }

    private var _shouldCaptureUtterances: Bool {
        tapStateLock.lock()
        defer { tapStateLock.unlock() }
        return _captureUtterancesFlag
    }

    private func flushBuffers(at now: Double, force: Bool) {
        if let utterance = utteranceBuffer.flushIfIdle(at: now, force: force) {
            emitUtterance(utterance)
        }
        if let rhythm = rhythmBucket.flush(at: now, minWindowSeconds: 30.0, force: force) {
            emitRhythm(rhythm)
        }
    }

    private func startTap() {
        stopTap()
        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.scrollWheel.rawValue) |
            (1 << CGEventType.mouseMoved.rawValue)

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
            return
        }
        eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    private func stopTap() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let src = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
        }
        eventTap = nil
        runLoopSource = nil
    }

    private func handleRawCGEvent(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        switch type {
        case .leftMouseDown, .rightMouseDown:
            Task { @MainActor [weak self] in
                self?.rhythmBucket.recordMouseClick(at: now)
            }

        case .scrollWheel:
            Task { @MainActor [weak self] in
                self?.rhythmBucket.recordScroll(at: now)
            }

        case .mouseMoved:
            let loc = event.location
            var dx = 0.0
            var dy = 0.0
            var shouldEmit = false
            tapStateLock.lock()
            if (now - _lastPointerSampleAt) >= 0.10 {
                _lastPointerSampleAt = now
                if let prev = _lastPointerLocation {
                    dx = Double(loc.x - prev.x)
                    dy = Double(loc.y - prev.y)
                    shouldEmit = (dx != 0 || dy != 0)
                }
                _lastPointerLocation = loc
            }
            tapStateLock.unlock()
            if shouldEmit {
                Task { @MainActor [weak self] in
                    self?.rhythmBucket.recordPointerMove(dx: dx, dy: dy, at: now)
                }
            }

        case .keyDown:
            // 首要隐私闸门：密码框 / Secure Event Input 开启时，绝不读取键码或 Unicode 字符！
            if IsSecureEventInputEnabled() {
                Task { @MainActor [weak self] in
                    self?.handleKeyInput(
                        keyCode: 0,
                        characters: "",
                        isCommandOrControl: false,
                        shortcutCategory: nil,
                        isPasteShortcut: false,
                        isSecure: true,
                        at: now
                    )
                }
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

            Task { @MainActor [weak self] in
                self?.handleKeyInput(
                    keyCode: keyCode,
                    characters: chars,
                    isCommandOrControl: isCmdOrCtrl,
                    shortcutCategory: category,
                    isPasteShortcut: isPaste,
                    isSecure: false,
                    at: now
                )
            }

        default:
            break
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

            // 若当前为非 ASCII/中文输入法，在 Space / Return 时读取安全的 AX 焦点文本框差量
            if !Self.disableSystemHooksForTesting && !isCommandOrControl && Self.isLikelyIMEActive() {
                lastNonASCIIKeyAt = now
                if keyCode == 49 || keyCode == 36 || keyCode == 76 {
                    sampleFocusedAXTextIfSafe(at: now)
                }
            }
        }
    }

    private func sampleFocusedAXTextIfSafe(at now: Double) {
        guard AXIsProcessTrusted(), !IsSecureEventInputEnabled() else { return }
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return
        }
        let appEl = AXUIElementCreateApplication(front.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 0.12)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focusedRef else {
            return
        }
        let el = focusedRef as! AXUIElement
        let role = Self.axString(el, kAXRoleAttribute)
        let subrole = Self.axString(el, kAXSubroleAttribute)
        let title = Self.axString(el, kAXTitleAttribute)
        let desc = Self.axString(el, kAXDescriptionAttribute)
        let placeholder = Self.axString(el, "AXPlaceholderValue")

        if SecretRedactor.isLikelyPasswordContext(role: role, subrole: subrole, title: title, description: desc, placeholder: placeholder) {
            utteranceBuffer.onSecureInputActivated()
            lastAXElementKey = ""
            lastAXText = ""
            return
        }

        guard let value = Self.axString(el, kAXValueAttribute), value.count <= 4000 else { return }
        let elementKey = "\(front.processIdentifier):\(role ?? ""):\(title ?? ""):\(placeholder ?? "")"
        if elementKey != lastAXElementKey {
            lastAXElementKey = elementKey
            lastAXText = value
            return
        }
        guard let delta = UtteranceBuffer.extractCommittedDelta(previous: lastAXText, current: value) else {
            lastAXText = value
            return
        }
        lastAXText = value
        let hasCJK = delta.unicodeScalars.contains { $0.value > 0x7F }
        guard hasCJK else { return }

        let appBundle = front.bundleIdentifier ?? ""
        let appName = front.localizedName ?? ""
        let windowTitle = Self.axWindowTitle(appEl) ?? ""
        if let utterance = utteranceBuffer.ingestAXCommittedText(
            delta,
            appBundle: appBundle,
            appName: appName,
            windowTitle: windowTitle,
            at: now
        ) {
            emitUtterance(utterance)
        }
    }

    private func currentFrontAppContext() -> (bundle: String, name: String, title: String) {
        if Self.disableSystemHooksForTesting {
            return ("", "", "")
        }
        guard let front = NSWorkspace.shared.frontmostApplication else { return ("", "", "") }
        let bundle = front.bundleIdentifier ?? ""
        let name = front.localizedName ?? ""
        let title: String
        if AXIsProcessTrusted() {
            let appEl = AXUIElementCreateApplication(front.processIdentifier)
            AXUIElementSetMessagingTimeout(appEl, 0.08)
            title = Self.axWindowTitle(appEl) ?? ""
        } else {
            title = ""
        }
        return (bundle, name, title)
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

    private static func shortcutCategory(keyCode: UInt16, hasCmd: Bool, hasCtrl: Bool, hasOption: Bool) -> String? {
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

    private static func axString(_ element: AXUIElement, _ attribute: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success,
              let value = ref as? String else {
            return nil
        }
        return value
    }

    private static func axWindowTitle(_ appEl: AXUIElement) -> String? {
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
