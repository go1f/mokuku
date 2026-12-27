import AppKit
import Foundation
import PostureCore
import SwiftUI

/// 运行时即插即用外部插件加载器：
/// 扫描 `~/Library/Application Support/Mokuku/Plugins/*.mokukuplugin/manifest.json`，
/// 无需重编译 Mokuku 主程序即可热发现、启停、执行菜单/快捷键脚本或托管 NDJSON 守护进程。
@MainActor
enum ExternalPluginLoader {
    static var testPluginsDirectory: URL?

    static var defaultDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base
            .appendingPathComponent("Mokuku", isDirectory: true)
            .appendingPathComponent("Plugins", isDirectory: true)
    }

    struct Manifest: Decodable, Sendable {
        struct MenuItemSpec: Decodable, Sendable {
            let title: String
            let command: String
            let args: [String]?
            let showBubble: Bool?
        }

        struct HotkeyActionSpec: Decodable, Sendable {
            let id: String
            let label: String
            let command: String
            let args: [String]?
            let showBubble: Bool?
        }

        struct DaemonSpec: Decodable, Sendable {
            let command: String
            let args: [String]?
        }

        let apiVersion: Int
        let id: String
        let version: String?
        let title: String
        let detail: String?
        let symbol: String?
        let updateFeedURL: String?
        let menuItems: [MenuItemSpec]?
        let hotkeys: [HotkeyActionSpec]?
        let daemon: DaemonSpec?
    }

    struct PayloadEnvelope: Decodable, Sendable {
        struct ChroniclePayload: Decodable, Sendable {
            let domain: String
            let kind: String
            let title: String?
            let bodyText: String?
            let durationSeconds: Double?
        }
        let bubble: String?
        let chronicle: ChroniclePayload?
    }

    private static let validIDRegex = try! NSRegularExpression(pattern: #"^[a-z0-9][a-z0-9._-]{0,63}$"#)

    static func isValidPluginID(_ id: String) -> Bool {
        let range = NSRange(id.startIndex..<id.endIndex, in: id)
        return validIDRegex.firstMatch(in: id, options: [], range: range) != nil
    }

    static func resolveExecutable(command: String, inside pluginDir: URL) -> URL? {
        guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let base = pluginDir.standardizedFileURL.resolvingSymlinksInPath()
        if command.hasPrefix("/") {
            // 允许明确绝对路径（如 /bin/sh、/usr/bin/python3）执行参数脚本；拒绝带 .. 逃逸。
            guard !command.contains("/../") else { return nil }
            let url = URL(fileURLWithPath: command)
            return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
        }
        // 相对路径必须严格落在该插件目录内部，防目录穿越攻击。
        let candidate = base.appendingPathComponent(command).standardizedFileURL.resolvingSymlinksInPath()
        let basePath = base.path.hasSuffix("/") ? base.path : base.path + "/"
        guard candidate.path.hasPrefix(basePath),
              FileManager.default.isExecutableFile(atPath: candidate.path) else {
            return nil
        }
        return candidate
    }

    static func discover(in overrideDirectory: URL? = nil) -> [ExtensionRegistration] {
        let dir = overrideDirectory ?? testPluginsDirectory ?? defaultDirectory
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var registrations: [ExtensionRegistration] = []
        var seen = Set<String>()
        for bundleURL in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard bundleURL.pathExtension == "mokukuplugin" else { continue }
            let manifestURL = bundleURL.appendingPathComponent("manifest.json")
            guard let data = try? Data(contentsOf: manifestURL),
                  data.count <= 256 * 1024,
                  let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
                  manifest.apiVersion == 1,
                  isValidPluginID(manifest.id),
                  seen.insert(manifest.id).inserted else {
                continue
            }

            let resolvedDir = bundleURL.standardizedFileURL.resolvingSymlinksInPath()
            let reg = ExtensionRegistration(
                id: manifest.id,
                title: manifest.title,
                detail: manifest.detail ?? "本地即插即用插件（\(bundleURL.lastPathComponent)）",
                symbol: (manifest.symbol?.isEmpty == false) ? manifest.symbol! : "puzzlepiece.extension",
                builtIn: false,
                isExternal: true,
                sourcePath: resolvedDir.path,
                version: manifest.version ?? "1.0.0",
                updateFeedURL: manifest.updateFeedURL
            ) { context in
                let runner = ExternalPluginRunner(manifest: manifest, pluginDir: resolvedDir, context: context)
                runner.start()
                return ActiveExtension(
                    configuration: { AnyView(ExternalPluginInfoView(manifest: manifest, directory: resolvedDir)) },
                    makeMenu: { runner.rebuildMenu() },
                    stop: { runner.stop() }
                )
            }
            registrations.append(reg)
        }
        return registrations
    }

    // MARK: - 离线确定性自检

    static func check() async throws -> Bool {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("mokuku-ext-check-\(UUID().uuidString)", isDirectory: true)
        let pluginDir = tempRoot.appendingPathComponent("sample.mokukuplugin", isDirectory: true)
        defer { try? fm.removeItem(at: tempRoot) }
        try fm.createDirectory(at: pluginDir, withIntermediateDirectories: true)

        // 1. 拒绝目录穿越相对路径
        guard resolveExecutable(command: "../../bin/sh", inside: pluginDir) == nil else {
            return false
        }

        // 2. 创建合法最小脚本插件并验证发现、执行、气泡与 Chronicle 事件派发
        let scriptURL = pluginDir.appendingPathComponent("run.sh")
        let scriptBody = """
        #!/bin/sh
        echo '{"bubble":"plugin-ok","chronicle":{"domain":"custom","kind":"ping","title":"hello-from-plugin"}}'
        """
        try scriptBody.data(using: .utf8)!.write(to: scriptURL)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        let manifestJSON = """
        {
          "apiVersion": 1,
          "id": "sample.external",
          "title": "示例外部插件",
          "detail": "测试本地即插即用清单",
          "symbol": "bolt.fill",
          "menuItems": [
            { "title": "发送测试事件", "command": "run.sh", "showBubble": true }
          ]
        }
        """
        try manifestJSON.data(using: .utf8)!.write(to: pluginDir.appendingPathComponent("manifest.json"))

        let found = discover(in: tempRoot)
        guard found.count == 1, found[0].id == "sample.external", found[0].isExternal else {
            return false
        }

        final class SinkRecorder: @unchecked Sendable {
            var bubbles: [BubbleSnapshot] = []
            var events: [ChronicleIncomingEvent] = []
        }
        let recorder = SinkRecorder()
        let services = HostServices(observeSystem: false)
        services.chronicleBus.setSink(id: "ext-check") { recorder.events.append($0) }

        let renderer = ReminderPanelController(router: DisplayRouter(), presentsOnScreen: false, hosted: true)
        defer { renderer.shutdown() }
        let hub = BubbleHub(renderer: renderer)
        let ctx = ExtensionContext(
            companion: nil,
            bubbles: hub.open("sample.external"),
            openSettings: {},
            restoringAtLaunch: false,
            services: services
        )

        let active = found[0].activate(ctx)
        defer { active.stop(); services.shutdown() }
        guard let menu = active.makeMenu?(), let item = menu.items.first, let action = item.action, let target = item.target else {
            return false
        }
        _ = (target as AnyObject).perform(action, with: item)
        for _ in 0..<25 {
            let activeIDs = renderer.snapshot["activeAlertIDs"] as? [String] ?? []
            if !recorder.events.isEmpty && !activeIDs.isEmpty { break }
            try await Task.sleep(for: .milliseconds(80))
        }
        let activeIDs = renderer.snapshot["activeAlertIDs"] as? [String] ?? []
        guard recorder.events.first?.title == "hello-from-plugin",
              recorder.events.first?.domain == "custom",
              activeIDs.contains("sample.external/sample.external") else {
            return false
        }
        return true
    }
}

@MainActor
private final class ExternalPluginRunner: NSObject {
    private let manifest: ExternalPluginLoader.Manifest
    private let pluginDir: URL
    private let context: ExtensionContext
    private var menu: NSMenu
    private var daemonProcess: Process?
    private var runningTasks: [Task<Void, Never>] = []

    init(manifest: ExternalPluginLoader.Manifest, pluginDir: URL, context: ExtensionContext) {
        self.manifest = manifest
        self.pluginDir = pluginDir
        self.context = context
        self.menu = NSMenu(title: manifest.title)
        super.init()
    }

    func start() {
        guard let daemon = manifest.daemon,
              let execURL = ExternalPluginLoader.resolveExecutable(command: daemon.command, inside: pluginDir) else {
            return
        }
        let proc = Process()
        proc.executableURL = execURL
        proc.arguments = daemon.args ?? []
        proc.currentDirectoryURL = pluginDir
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice

        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            let lines = text.split(whereSeparator: \.isNewline).map(String.init)
            Task { @MainActor [weak self] in
                for line in lines {
                    self?.handleOutputLine(line, defaultShowBubble: false)
                }
            }
        }
        do {
            try proc.run()
            daemonProcess = proc
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
        }
    }

    func stop() {
        for task in runningTasks { task.cancel() }
        runningTasks.removeAll()
        if let proc = daemonProcess {
            if proc.isRunning { proc.terminate() }
            if let pipe = proc.standardOutput as? Pipe {
                pipe.fileHandleForReading.readabilityHandler = nil
            }
            daemonProcess = nil
        }
        context.hotkeys.unregisterAll(owner: manifest.id)
    }

    func rebuildMenu() -> NSMenu {
        menu.removeAllItems()
        let items = manifest.menuItems ?? []
        for (idx, spec) in items.enumerated() {
            let row = menu.addItem(withTitle: spec.title, action: #selector(triggerMenuItem(_:)), keyEquivalent: "")
            row.target = self
            row.tag = idx
        }
        if !items.isEmpty { menu.addItem(.separator()) }
        let settingsRow = menu.addItem(withTitle: "插件信息…", action: #selector(openInfo), keyEquivalent: "")
        settingsRow.target = self
        return menu
    }

    @objc private func triggerMenuItem(_ sender: NSMenuItem) {
        let items = manifest.menuItems ?? []
        guard sender.tag >= 0, sender.tag < items.count else { return }
        let spec = items[sender.tag]
        executeCommand(spec.command, args: spec.args ?? [], defaultShowBubble: spec.showBubble ?? true)
    }

    @objc private func openInfo() {
        context.openSettings()
    }

    private func executeCommand(_ command: String, args: [String], defaultShowBubble: Bool) {
        guard let execURL = ExternalPluginLoader.resolveExecutable(command: command, inside: pluginDir) else {
            context.bubbles.publish(BubbleSnapshot(
                alerts: [BubbleMessage(id: "err", title: manifest.title, message: "插件脚本不可执行或路径越界", seconds: 4, recovering: false)],
                ongoingIDs: ["err"],
                enabled: true
            ))
            return
        }
        let dir = pluginDir
        let task = Task.detached(priority: .utility) { [weak self] in
            let proc = Process()
            proc.executableURL = execURL
            proc.arguments = args
            proc.currentDirectoryURL = dir
            let outPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
                let deadline = Date().addingTimeInterval(15)
                while proc.isRunning && Date() < deadline {
                    if Task.isCancelled { proc.terminate(); return }
                    try? await Task.sleep(for: .milliseconds(50))
                }
                if proc.isRunning { proc.terminate(); return }
                let data = outPipe.fileHandleForReading.readDataToEndOfFile()
                guard let text = String(data: data, encoding: .utf8) else { return }
                let lines = text.split(whereSeparator: \.isNewline).map(String.init)
                await MainActor.run { [weak self] in
                    for line in lines {
                        self?.handleOutputLine(line, defaultShowBubble: defaultShowBubble)
                    }
                }
            } catch {
                return
            }
        }
        runningTasks.append(task)
        if runningTasks.count > 16 { runningTasks.removeFirst(runningTasks.count - 16) }
    }

    private func handleOutputLine(_ rawLine: String, defaultShowBubble: Bool) {
        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return }
        if line.hasPrefix("{"), let data = line.data(using: .utf8),
           let env = try? JSONDecoder().decode(ExternalPluginLoader.PayloadEnvelope.self, from: data) {
            if let ch = env.chronicle {
                context.chronicleBus.emit(ChronicleIncomingEvent(
                    domain: ch.domain,
                    kind: ch.kind,
                    appBundle: manifest.id,
                    appName: manifest.title,
                    title: ch.title ?? "",
                    bodyText: ch.bodyText ?? "",
                    durationSeconds: ch.durationSeconds ?? 0
                ))
            }
            if let bubbleText = env.bubble, !bubbleText.isEmpty {
                let msg = BubbleMessage(id: manifest.id, title: "", message: String(bubbleText.prefix(120)), seconds: 5, recovering: false)
                context.bubbles.publish(BubbleSnapshot(alerts: [msg], ongoingIDs: [msg.id], enabled: true))
            }
            return
        }
        if defaultShowBubble {
            let msg = BubbleMessage(id: manifest.id, title: "", message: String(line.prefix(120)), seconds: 5, recovering: false)
            context.bubbles.publish(BubbleSnapshot(alerts: [msg], ongoingIDs: [msg.id], enabled: true))
        }
    }
}

private struct ExternalPluginInfoView: View {
    let manifest: ExternalPluginLoader.Manifest
    let directory: URL

    var body: some View {
        SettingsForm {
            Section(manifest.title) {
                if let detail = manifest.detail, !detail.isEmpty {
                    Text(detail).foregroundStyle(.secondary)
                }
                LabeledContent("插件 ID") { Text(manifest.id).font(.system(.caption, design: .monospaced)) }
                LabeledContent("API 版本") { Text("v\(manifest.apiVersion)") }
                LabeledContent("目录") {
                    Text(directory.path)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
                Button("在访达中显示") {
                    NSWorkspace.shared.activateFileViewerSelecting([directory])
                }
            }
            if let menuItems = manifest.menuItems, !menuItems.isEmpty {
                Section("菜单动作") {
                    ForEach(Array(menuItems.enumerated()), id: \.offset) { _, item in
                        LabeledContent(item.title) {
                            Text(item.command)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }
}
