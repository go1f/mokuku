import AppKit
import ApplicationServices
import Foundation

struct WorkspaceObservation: Equatable, Sendable {
    let signal: ContextSignal
    let enrichment: SignalEnrichment
}

/// 宿主共享前台窗口感知层：多插件共用同一份 `AXObserver` 后台线程，绝不重复探测。
@MainActor
final class WorkspaceSensorService: ObservableObject {
    @Published private(set) var lastObservation: WorkspaceObservation?
    @Published private(set) var isRunning: Bool = false

    private let eventSource = ContextEventSource()
    private var leases: [String: Bool] = [:] // consumerID -> titlesEnabled
    private var observers: [String: @MainActor (WorkspaceObservation) -> Void] = [:]
    private var activationObserver: NSObjectProtocol?
    private var lastFrontPID: pid_t = 0
    private var currentTitlesEnabled = false

    func setObserver(id: String, handler: (@MainActor (WorkspaceObservation) -> Void)?) {
        if let handler {
            observers[id] = handler
        } else {
            observers.removeValue(forKey: id)
        }
    }

    func acquire(consumerID: String, titlesEnabled: Bool) {
        leases[consumerID] = titlesEnabled
        reconcile()
    }

    func update(consumerID: String, titlesEnabled: Bool) {
        guard leases[consumerID] != nil else { return }
        leases[consumerID] = titlesEnabled
        reconcile()
    }

    func release(consumerID: String) {
        guard leases.removeValue(forKey: consumerID) != nil else { return }
        reconcile()
    }

    func sampleNow(trigger: ContextSignal.Trigger = .heartbeat) {
        guard isRunning else { return }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownBundle = Bundle.main.bundleIdentifier
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ownPID,
              !(ownBundle != nil && front.bundleIdentifier == ownBundle),
              front.activationPolicy == .regular,
              let appName = front.localizedName else {
            return
        }
        let pid = front.processIdentifier
        if pid != lastFrontPID {
            lastFrontPID = pid
            eventSource.setTargetApp(pid: pid, bundleID: front.bundleIdentifier, appName: appName)
        }
        eventSource.sampleNow(pid: pid, bundleID: front.bundleIdentifier, appName: appName, trigger: trigger)
    }

    func currentFrontPID() -> pid_t { lastFrontPID }

    func shutdown() {
        leases.removeAll()
        observers.removeAll()
        stopInternal()
    }

    func simulate(_ signal: ContextSignal) {
        handleIncoming(signal)
    }

    private func reconcile() {
        if leases.isEmpty {
            stopInternal()
            return
        }
        let wantTitles = leases.values.contains(true)
        if !isRunning {
            isRunning = true
            currentTitlesEnabled = wantTitles
            installActivationObserver()
            eventSource.start(titlesEnabled: wantTitles) { [weak self] signal in
                Task { @MainActor [weak self] in
                    self?.handleIncoming(signal)
                }
            }
            sampleNow(trigger: .activation)
        } else if wantTitles != currentTitlesEnabled {
            currentTitlesEnabled = wantTitles
            eventSource.setTitlesEnabled(wantTitles)
            sampleNow(trigger: .activation)
        }
    }

    private func stopInternal() {
        guard isRunning else { return }
        isRunning = false
        currentTitlesEnabled = false
        lastFrontPID = 0
        if let activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activationObserver)
            self.activationObserver = nil
        }
        eventSource.stop()
    }

    private func installActivationObserver() {
        guard activationObserver == nil else { return }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.sampleNow(trigger: .activation)
            }
        }
    }

    private func handleIncoming(_ signal: ContextSignal) {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownBundle = Bundle.main.bundleIdentifier
        if signal.pid == ownPID || (ownBundle != nil && signal.bundleID == ownBundle) {
            return
        }
        let enrichment = InterruptionAndFeishuAnalyzer.analyze(
            bundleID: signal.bundleID,
            appName: signal.appName,
            windowTitle: signal.windowTitle,
            section: signal.section,
            documentHint: signal.documentHint,
            webHostHint: signal.webHostHint,
            clues: signal.clues
        )
        let obs = WorkspaceObservation(signal: signal, enrichment: enrichment)
        lastObservation = obs
        let keys = observers.keys.sorted()
        for key in keys {
            observers[key]?(obs)
        }
    }

    static func check() -> Bool {
        let service = WorkspaceSensorService()
        var received: [WorkspaceObservation] = []
        service.setObserver(id: "t") { received.append($0) }
        let sig = ContextSignal(
            timestamp: 10,
            pid: 99999,
            bundleID: "com.electron.lark",
            appName: "飞书",
            windowTitle: "(5) 飞书",
            section: "消息",
            clues: ["全部", "产品评审群", "搜索"],
            trigger: .activation
        )
        service.simulate(sig)
        guard received.count == 1,
              received[0].enrichment.feishuScene == .chat,
              received[0].enrichment.cleanSubject == "产品评审群" else {
            return false
        }
        service.shutdown()
        return true
    }
}
