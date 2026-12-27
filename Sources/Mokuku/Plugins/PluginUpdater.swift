import CryptoKit
import Foundation
import PostureCore

/// 单插件独立热更新器：
/// - 允许外部 `*.mokukuplugin` 通过自身 `updateFeedURL` 或共享 `extensions.json` 独立发布与原地热更新；
/// - 无需 Mokuku 主程序发版或重启：下载 → SHA256 校验 → 隔离解压 → 清单与路径安全核验 → 原子替换 + 回滚保护 → 热重载。
@MainActor
final class PluginUpdater: ObservableObject {
    struct AvailablePluginUpdate: Identifiable, Equatable, Sendable {
        var id: String { pluginID }
        let pluginID: String
        let version: String
        let title: String
        let detail: String
        let symbol: String
        let downloadURL: String?
        let sha256: String?
        let notes: String
        let isBuiltInOnly: Bool
    }

    struct RemoteFeedPayload: Decodable, Sendable {
        let version: String
        let downloadURL: String
        let sha256: String
        let notes: String?
    }

    enum UpdatePhase: Equatable, Sendable {
        case idle
        case checking
        case downloading
        case installing
        case succeeded(String)
        case failed(String)
    }

    nonisolated static let maxArchiveBytes = 50 * 1024 * 1024

    @Published private(set) var availableUpdates: [String: AvailablePluginUpdate] = [:]
    @Published private(set) var downloadablePlugins: [AvailablePluginUpdate] = []
    @Published private(set) var phaseByPlugin: [String: UpdatePhase] = [:]
    @Published private(set) var checking: Bool = false
    @Published private(set) var lastCheckedNotice: String = ""

    private let fetchData: @Sendable (URL) async throws -> Data

    init(fetchData: (@Sendable (URL) async throws -> Data)? = nil) {
        self.fetchData = fetchData ?? { url in
            var request = URLRequest(url: url, timeoutInterval: 20)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw URLError(.badServerResponse)
            }
            guard data.count <= Self.maxArchiveBytes else {
                throw PluginUpdateError.archiveTooLarge
            }
            return data
        }
    }

    enum PluginUpdateError: LocalizedError {
        case invalidURL
        case invalidSHA256
        case archiveTooLarge
        case shaMismatch
        case extractionFailed
        case invalidPackage
        case swapFailed

        var errorDescription: String? {
            switch self {
            case .invalidURL: return "插件下载地址无效"
            case .invalidSHA256: return "插件校验码格式无效"
            case .archiveTooLarge: return "插件压缩包超出 50MB 限制"
            case .shaMismatch: return "SHA256 校验未通过，已放弃更新"
            case .extractionFailed: return "解压插件包失败"
            case .invalidPackage: return "插件清单或脚本路径不符合安全规范"
            case .swapFailed: return "替换本地插件目录失败，已回滚原版本"
            }
        }
    }

    static func isAllowedURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else { return false }
        if scheme == "https" { return true }
        if scheme == "http" && (host == "127.0.0.1" || host == "localhost") { return true }
        return false
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func checkForUpdates(
        registrations: [ExtensionRegistration],
        catalogEntries: [ExtensionCatalog.Entry]
    ) async {
        checking = true
        defer { checking = false }

        var updates: [String: AvailablePluginUpdate] = [:]
        var remoteOnly: [AvailablePluginUpdate] = []
        let localByID = Dictionary(uniqueKeysWithValues: registrations.map { ($0.id, $0) })

        // 1. 检查共享目录 extensions.json 中的版本与独立插件包
        for entry in catalogEntries where entry.apiVersion == 1 {
            guard let remoteVersion = entry.version, !remoteVersion.isEmpty else { continue }
            if let local = localByID[entry.id] {
                guard PluginVersionCompare.isNewer(remoteVersion, than: local.version) else { continue }
                let hasPackage = (entry.downloadURL?.isEmpty == false) && (entry.sha256?.count == 64)
                updates[entry.id] = AvailablePluginUpdate(
                    pluginID: entry.id,
                    version: remoteVersion,
                    title: entry.title ?? local.title,
                    detail: entry.detail ?? local.detail,
                    symbol: entry.symbol ?? local.symbol,
                    downloadURL: hasPackage ? entry.downloadURL : nil,
                    sha256: hasPackage ? entry.sha256 : nil,
                    notes: entry.notes ?? "",
                    isBuiltInOnly: local.builtIn && !hasPackage
                )
            } else if entry.builtIn != true,
                      let downloadURL = entry.downloadURL, !downloadURL.isEmpty,
                      let sha = entry.sha256, sha.count == 64 {
                remoteOnly.append(AvailablePluginUpdate(
                    pluginID: entry.id,
                    version: remoteVersion,
                    title: entry.title ?? entry.id,
                    detail: entry.detail ?? "远端可下载即插即用插件",
                    symbol: entry.symbol ?? "puzzlepiece.extension",
                    downloadURL: downloadURL,
                    sha256: sha,
                    notes: entry.notes ?? "",
                    isBuiltInOnly: false
                ))
            }
        }

        // 2. 并行拉取各外部插件自己的 updateFeedURL（无需等待 Mokuku 主线发版）
        let externalWithFeed = registrations.filter { $0.isExternal && ($0.updateFeedURL?.isEmpty == false) }
        for reg in externalWithFeed {
            guard let feedString = reg.updateFeedURL,
                  let feedURL = URL(string: feedString),
                  Self.isAllowedURL(feedURL) else {
                continue
            }
            do {
                let data = try await fetchData(feedURL)
                let feed = try JSONDecoder().decode(RemoteFeedPayload.self, from: data)
                guard feed.sha256.count == 64,
                      PluginVersionCompare.isNewer(feed.version, than: reg.version) else {
                    continue
                }
                updates[reg.id] = AvailablePluginUpdate(
                    pluginID: reg.id,
                    version: feed.version,
                    title: reg.title,
                    detail: reg.detail,
                    symbol: reg.symbol,
                    downloadURL: feed.downloadURL,
                    sha256: feed.sha256.lowercased(),
                    notes: feed.notes ?? "",
                    isBuiltInOnly: false
                )
            } catch {
                continue
            }
        }

        availableUpdates = updates
        downloadablePlugins = remoteOnly.sorted { $0.title < $1.title }
        if updates.isEmpty && remoteOnly.isEmpty {
            lastCheckedNotice = "所有插件均为最新版本"
        } else {
            lastCheckedNotice = "发现 \(updates.count) 项可更新、\(remoteOnly.count) 项可安装插件"
        }
    }

    @discardableResult
    func installOrUpdate(
        _ update: AvailablePluginUpdate,
        manager: ExtensionManager,
        pluginsDirectory: URL? = nil
    ) async -> Bool {
        let id = update.pluginID
        guard let urlString = update.downloadURL,
              let url = URL(string: urlString),
              Self.isAllowedURL(url) else {
            phaseByPlugin[id] = .failed(PluginUpdateError.invalidURL.localizedDescription)
            return false
        }
        guard let expectedSHA = update.sha256?.lowercased(),
              expectedSHA.count == 64,
              expectedSHA.range(of: #"^[a-f0-9]{64}$"#, options: .regularExpression) != nil else {
            phaseByPlugin[id] = .failed(PluginUpdateError.invalidSHA256.localizedDescription)
            return false
        }

        let fm = FileManager.default
        let targetRoot = pluginsDirectory ?? ExternalPluginLoader.testPluginsDirectory ?? ExternalPluginLoader.defaultDirectory
        let tempWork = fm.temporaryDirectory.appendingPathComponent("mokuku-plugin-update-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempWork) }

        phaseByPlugin[id] = .downloading
        let archiveData: Data
        do {
            archiveData = try await fetchData(url)
            guard archiveData.count <= Self.maxArchiveBytes else {
                throw PluginUpdateError.archiveTooLarge
            }
            guard Self.sha256Hex(archiveData) == expectedSHA else {
                throw PluginUpdateError.shaMismatch
            }
        } catch {
            phaseByPlugin[id] = .failed(error.localizedDescription)
            return false
        }

        phaseByPlugin[id] = .installing
        do {
            try fm.createDirectory(at: tempWork, withIntermediateDirectories: true)
            let zipURL = tempWork.appendingPathComponent("plugin.zip")
            let extractDir = tempWork.appendingPathComponent("extract", isDirectory: true)
            try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
            try archiveData.write(to: zipURL, options: .atomic)

            guard Self.runDittoExtract(zipURL: zipURL, to: extractDir) else {
                throw PluginUpdateError.extractionFailed
            }

            guard let extractedBundle = Self.findValidPluginBundle(in: extractDir, expectedID: id) else {
                throw PluginUpdateError.invalidPackage
            }

            try fm.createDirectory(at: targetRoot, withIntermediateDirectories: true)
            let destination = targetRoot.appendingPathComponent("\(id).mokukuplugin", isDirectory: true)
            let backup = tempWork.appendingPathComponent("backup.mokukuplugin", isDirectory: true)

            let wasEnabled = manager.installed[id] == true
            if wasEnabled {
                manager.setEnabled(false, for: id)
            }

            let hadPrevious = fm.fileExists(atPath: destination.path)
            if hadPrevious {
                try fm.moveItem(at: destination, to: backup)
            }
            do {
                try fm.moveItem(at: extractedBundle, to: destination)
            } catch {
                if hadPrevious {
                    try? fm.moveItem(at: backup, to: destination)
                }
                throw PluginUpdateError.swapFailed
            }

            manager.reloadExternalPlugins(in: targetRoot)
            manager.installAndEnable(id)
            availableUpdates.removeValue(forKey: id)
            downloadablePlugins.removeAll { $0.pluginID == id }
            phaseByPlugin[id] = .succeeded("已更新至 v\(update.version)")
            return true
        } catch {
            phaseByPlugin[id] = .failed(error.localizedDescription)
            return false
        }
    }

    private static func findValidPluginBundle(in root: URL, expectedID: String) -> URL? {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
            return nil
        }
        for child in children where child.pathExtension == "mokukuplugin" {
            let manifestURL = child.appendingPathComponent("manifest.json")
            guard let data = try? Data(contentsOf: manifestURL),
                  let manifest = try? JSONDecoder().decode(ExternalPluginLoader.Manifest.self, from: data),
                  manifest.apiVersion == 1,
                  manifest.id == expectedID,
                  ExternalPluginLoader.isValidPluginID(manifest.id) else {
                continue
            }
            // 核验全部声明命令路径合法不越界
            for item in manifest.menuItems ?? [] {
                if ExternalPluginLoader.resolveExecutable(command: item.command, inside: child) == nil {
                    return nil
                }
            }
            return child
        }
        return nil
    }

    private static func runDittoExtract(zipURL: URL, to destination: URL) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = ["-xk", zipURL.path, destination.path]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus == 0
        } catch {
            return false
        }
    }

    private static func runDittoArchive(directory: URL, to zipURL: URL) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = ["-ck", "--keepParent", directory.path, zipURL.path]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus == 0
        } catch {
            return false
        }
    }

    // MARK: - 离线确定性热更新自检（真实 ZIP 打包 + SHA256 篡改拒收 + v1.0.0 → v1.1.0 原地热更）

    static func check() async throws -> Bool {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("mokuku-plugin-updater-check-\(UUID().uuidString)", isDirectory: true)
        let pluginsDir = tempRoot.appendingPathComponent("Plugins", isDirectory: true)
        let buildDir = tempRoot.appendingPathComponent("build", isDirectory: true)
        defer { try? fm.removeItem(at: tempRoot) }
        try fm.createDirectory(at: pluginsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: buildDir, withIntermediateDirectories: true)

        func makeBundle(in parent: URL, version: String, outputText: String) throws -> URL {
            let bundle = parent.appendingPathComponent("demo.hot.mokukuplugin", isDirectory: true)
            try fm.createDirectory(at: bundle, withIntermediateDirectories: true)
            let script = bundle.appendingPathComponent("run.sh")
            try "#!/bin/sh\necho '{\"bubble\":\"\(outputText)\"}'\n".data(using: .utf8)!.write(to: script)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
            let manifest = """
            {
              "apiVersion": 1,
              "id": "demo.hot",
              "version": "\(version)",
              "title": "热更测试插件",
              "updateFeedURL": "http://127.0.0.1:9999/demo-feed.json",
              "menuItems": [{ "title": "跑一下", "command": "run.sh", "showBubble": true }]
            }
            """
            try manifest.data(using: .utf8)!.write(to: bundle.appendingPathComponent("manifest.json"))
            return bundle
        }

        // 1. 安装 v1.0.0
        _ = try makeBundle(in: pluginsDir, version: "1.0.0", outputText: "v1")
        // 2. 打包 v1.1.0 ZIP
        let v2Bundle = try makeBundle(in: buildDir, version: "1.1.0", outputText: "v2")
        let v2Zip = tempRoot.appendingPathComponent("demo-1.1.0.zip")
        guard runDittoArchive(directory: v2Bundle, to: v2Zip) else { return false }
        let v2Data = try Data(contentsOf: v2Zip)
        let v2SHA = sha256Hex(v2Data)

        let feedJSON = """
        {"version":"1.1.0","downloadURL":"http://127.0.0.1:9999/demo-1.1.0.zip","sha256":"\(v2SHA)","notes":"bugfix"}
        """.data(using: .utf8)!

        let suite = "mokuku.hotupdate.check." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let renderer = ReminderPanelController(router: DisplayRouter(), presentsOnScreen: false, hosted: true)
        defer { renderer.shutdown() }
        let manager = ExtensionManager(
            registrations: ExternalPluginLoader.discover(in: pluginsDir),
            defaults: defaults,
            bubbles: BubbleHub(renderer: renderer)
        )
        manager.installAndEnable("demo.hot")
        guard manager.allRegistrations.first(where: { $0.id == "demo.hot" })?.version == "1.0.0" else {
            return false
        }

        let updater = PluginUpdater { url in
            if url.lastPathComponent == "demo-feed.json" { return feedJSON }
            return v2Data
        }
        await updater.checkForUpdates(registrations: manager.allRegistrations, catalogEntries: [])
        guard let foundUpdate = updater.availableUpdates["demo.hot"],
              foundUpdate.version == "1.1.0" else {
            return false
        }

        // 3. 验证篡改 SHA256 被拒绝
        let tampered = AvailablePluginUpdate(
            pluginID: "demo.hot", version: "1.1.0", title: "x", detail: "", symbol: "bolt",
            downloadURL: foundUpdate.downloadURL, sha256: String(repeating: "0", count: 64), notes: "", isBuiltInOnly: false
        )
        let rejected = await updater.installOrUpdate(tampered, manager: manager, pluginsDirectory: pluginsDir)
        guard !rejected else { return false }

        // 4. 正确 SHA256 原地热更成功且直接生效
        let ok = await updater.installOrUpdate(foundUpdate, manager: manager, pluginsDirectory: pluginsDir)
        guard ok,
              manager.allRegistrations.first(where: { $0.id == "demo.hot" })?.version == "1.1.0",
              manager.active["demo.hot"] != nil else {
            return false
        }
        manager.shutdown()
        return true
    }
}
