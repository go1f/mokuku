import Foundation
import PostureCore

/// L5 外部产出只读采集器（后台 `.utility` 串行队列）：
/// - 只读扫描常见开发目录下的 Git 提交（仅在 `.git/logs/HEAD` `mtime` 变动时执行 2s 超时 `git log`）；
/// - 只读扫描本地 AI 会话元信息（`~/.dsh/`、`~/.gemini/antigravity/brain/`），严格跳过密钥/附件目录；
/// - 所有标题与摘要统一经过 `SecretRedactor.redact` 脱敏后再写入 `ChronicleStore`。
final class ExternalOutputCollector: @unchecked Sendable {
    nonisolated(unsafe) static var disableSystemHooksForTesting = false

    private static let maxRepos = 40
    private static let maxCommitsPerRepo = 15
    private static let gitTimeoutSeconds: TimeInterval = 2.0
    private static let sensitiveNameFragments = [
        "credential", "secret", "token", "key", "auth", "env", "attachment", "cookie", "password", "keychain"
    ]
    private static let excludedSessionDirNames: Set<String> = [
        "cache", "caches", "storage", "storages", "tempmediastorage",
        "logs", "log", "tmp", "temp", "blobs", "backup", "backups",
        "integrations", "kuku-tools", "kuku-topic-index",
        "plugins", "skills", "bin", "lib", "node_modules", "models", "state", "config"
    ]

    private let queue = DispatchQueue(label: "com.kojyufu.mokuku.chronicle.l5", qos: .utility)
    private let lock = NSLock()
    private var lastHeadMtimeByRepo: [String: Date] = [:]
    private var seenKeys: Set<String> = []
    private var inFlight = false

    func seedSeenKeys(_ keys: Set<String>) {
        lock.lock()
        seenKeys.formUnion(keys)
        lock.unlock()
    }

    func collectRecent(
        repoRoots: [URL]? = nil,
        aiRoots: [(source: String, url: URL)]? = nil,
        since: Date = Date().addingTimeInterval(-86_400),
        completion: @escaping @Sendable ([ChronicleIncomingEvent]) -> Void
    ) {
        guard !Self.disableSystemHooksForTesting else {
            completion([])
            return
        }
        lock.lock()
        if inFlight {
            lock.unlock()
            completion([])
            return
        }
        inFlight = true
        lock.unlock()

        queue.async { [weak self] in
            defer {
                self?.lock.lock()
                self?.inFlight = false
                self?.lock.unlock()
            }
            guard let self else {
                completion([])
                return
            }
            let home = FileManager.default.homeDirectoryForCurrentUser
            let effectiveRepoRoots = repoRoots ?? [
                home.appendingPathComponent("OiOiOi", isDirectory: true),
                home.appendingPathComponent("Projects", isDirectory: true),
                home.appendingPathComponent("Workspace", isDirectory: true),
                home.appendingPathComponent("Code", isDirectory: true),
                home.appendingPathComponent("Developer", isDirectory: true)
            ]
            let effectiveAIRoots = aiRoots ?? [
                ("dsh", home.appendingPathComponent(".dsh", isDirectory: true)),
                ("antigravity", home.appendingPathComponent(".gemini/antigravity/brain", isDirectory: true))
            ]

            var events: [ChronicleIncomingEvent] = []
            events.append(contentsOf: self.scanGitRepos(roots: effectiveRepoRoots, since: since))
            events.append(contentsOf: self.scanAISessions(roots: effectiveAIRoots, since: since))
            completion(events)
        }
    }

    private func scanGitRepos(roots: [URL], since: Date) -> [ChronicleIncomingEvent] {
        let fm = FileManager.default
        var repos: [URL] = []
        var visited = Set<String>()

        func addIfRepo(_ url: URL) {
            guard repos.count < Self.maxRepos else { return }
            let path = url.standardizedFileURL.path
            guard visited.insert(path).inserted else { return }
            let gitDir = url.appendingPathComponent(".git")
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: gitDir.path, isDirectory: &isDir) {
                repos.append(url)
            }
        }

        for root in roots {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else { continue }
            addIfRepo(root)
            guard let level1 = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for child in level1.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                guard repos.count < Self.maxRepos else { break }
                guard (try? child.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { continue }
                addIfRepo(child)
                guard let level2 = try? fm.contentsOfDirectory(
                    at: child,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles]
                ) else { continue }
                for grand in level2.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                    guard repos.count < Self.maxRepos else { break }
                    guard (try? grand.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { continue }
                    addIfRepo(grand)
                }
            }
        }

        let sinceUnix = Int64(max(0, since.timeIntervalSince1970))
        var results: [ChronicleIncomingEvent] = []
        for repo in repos {
            let repoPath = repo.path
            let headLog = repo.appendingPathComponent(".git/logs/HEAD")
            guard let attrs = try? fm.attributesOfItem(atPath: headLog.path),
                  let mtime = attrs[.modificationDate] as? Date else {
                continue
            }
            lock.lock()
            let prevMtime = lastHeadMtimeByRepo[repoPath]
            lock.unlock()
            if let prevMtime, mtime <= prevMtime {
                continue
            }

            guard let output = Self.runGitLog(repoPath: repoPath, sinceUnix: sinceUnix) else {
                continue
            }
            lock.lock()
            lastHeadMtimeByRepo[repoPath] = mtime
            lock.unlock()

            let repoName = repo.lastPathComponent
            for line in output.split(separator: "\n", omittingEmptySubsequences: true) {
                let parts = line.split(separator: "\u{1F}", maxSplits: 2, omittingEmptySubsequences: false)
                guard parts.count == 3 else { continue }
                let hash = String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
                let tsVal = Double(String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)) ?? Date().timeIntervalSince1970
                let rawSubject = String(parts[2]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !hash.isEmpty else { continue }

                let dedupKey = "git:\(hash)"
                if !markSeen(dedupKey) { continue }

                let redactedSubject = SecretRedactor.redact(rawSubject).text
                let shortHash = String(hash.prefix(10))
                results.append(ChronicleIncomingEvent(
                    timestamp: Date(timeIntervalSince1970: tsVal),
                    domain: "output",
                    kind: "git_commit",
                    appBundle: "com.apple.git",
                    appName: repoName,
                    title: String(redactedSubject.prefix(200)),
                    bodyText: repoName,
                    metadataJSON: "{\"key\":\"\(dedupKey)\",\"hash\":\"\(shortHash)\",\"repo\":\"\(Self.escapeJSON(repoName))\"}"
                ))
            }
        }
        return results
    }

    private func scanAISessions(roots: [(source: String, url: URL)], since: Date) -> [ChronicleIncomingEvent] {
        let fm = FileManager.default
        var results: [ChronicleIncomingEvent] = []
        for (source, root) in roots {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else { continue }
            guard let items = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for item in items.prefix(80) {
                let name = item.lastPathComponent
                let lower = name.lowercased()
                if Self.sensitiveNameFragments.contains(where: { lower.contains($0) }) ||
                   Self.excludedSessionDirNames.contains(lower) ||
                   lower.hasPrefix("temp") || lower.hasPrefix("cache") {
                    continue
                }
                guard let vals = try? item.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey]),
                      let mtime = vals.contentModificationDate,
                      mtime >= since else {
                    continue
                }
                let isDirectory = vals.isDirectory == true
                guard isDirectory || lower.hasSuffix(".md") || lower.hasSuffix(".json") || lower.hasSuffix(".jsonl") else {
                    continue
                }
                let minuteBucket = Int64(mtime.timeIntervalSince1970 / 60.0)
                let dedupKey = "ai:\(source):\(name):\(minuteBucket)"
                if !markSeen(dedupKey) { continue }

                let safeLabel = SecretRedactor.redact("\(source) 会话 · \(name.prefix(48))").text
                results.append(ChronicleIncomingEvent(
                    timestamp: mtime,
                    domain: "output",
                    kind: "ai_session",
                    appBundle: "local.ai.\(source)",
                    appName: source,
                    title: safeLabel,
                    bodyText: "",
                    metadataJSON: "{\"key\":\"\(Self.escapeJSON(dedupKey))\",\"source\":\"\(Self.escapeJSON(source))\"}"
                ))
            }
        }
        return results
    }

    private func markSeen(_ key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if seenKeys.count > 2000 {
            seenKeys.removeAll(keepingCapacity: true)
        }
        return seenKeys.insert(key).inserted
    }

    private static func runGitLog(repoPath: String, sinceUnix: Int64) -> String? {
        let gitURL = URL(fileURLWithPath: "/usr/bin/git")
        guard FileManager.default.isExecutableFile(atPath: gitURL.path) else { return nil }

        let process = Process()
        process.executableURL = gitURL
        process.arguments = [
            "-C", repoPath,
            "log",
            "--since=@\(sinceUnix)",
            "--max-count=\(maxCommitsPerRepo)",
            "--no-merges",
            "--format=%H%x1f%ct%x1f%s"
        ]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        let sem = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in sem.signal() }
        do {
            try process.run()
        } catch {
            return nil
        }

        if sem.wait(timeout: .now() + gitTimeoutSeconds) == .timedOut {
            process.terminate()
            return nil
        }
        guard process.terminationStatus == 0 else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)
    }

    private static func escapeJSON(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }

    /// 离线确定性自检：临时 Git 仓库 + 模拟 AI 会话目录（跳过敏感文件并脱敏 commit message）。
    static func check() -> Bool {
        let prev = disableSystemHooksForTesting
        disableSystemHooksForTesting = false
        defer { disableSystemHooksForTesting = prev }

        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("mokuku-l5-check-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let repoDir = tempRoot.appendingPathComponent("sample-repo", isDirectory: true)
        let aiDir = tempRoot.appendingPathComponent("ai-brain", isDirectory: true)
        do {
            try fm.createDirectory(at: repoDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: aiDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: aiDir.appendingPathComponent("session-alpha", isDirectory: true), withIntermediateDirectories: true)
            try fm.createDirectory(at: aiDir.appendingPathComponent("attachments", isDirectory: true), withIntermediateDirectories: true)
            try fm.createDirectory(at: aiDir.appendingPathComponent("cache", isDirectory: true), withIntermediateDirectories: true)
            try fm.createDirectory(at: aiDir.appendingPathComponent("storages", isDirectory: true), withIntermediateDirectories: true)
            try fm.createDirectory(at: aiDir.appendingPathComponent("tempmediaStorage", isDirectory: true), withIntermediateDirectories: true)
            try Data("topsecret".utf8).write(to: aiDir.appendingPathComponent("auth-token.json"))

            func runGit(_ args: [String]) throws {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
                p.arguments = ["-C", repoDir.path] + args
                p.standardOutput = FileHandle.nullDevice
                p.standardError = FileHandle.nullDevice
                try p.run()
                p.waitUntilExit()
                guard p.terminationStatus == 0 else { throw NSError(domain: "git", code: Int(p.terminationStatus)) }
            }

            try runGit(["init"])
            try runGit(["config", "user.name", "Test"])
            try runGit(["config", "user.email", "test@example.com"])
            try Data("hello\n".utf8).write(to: repoDir.appendingPathComponent("README.md"))
            try runGit(["add", "README.md"])
            try runGit(["commit", "-m", "feat: add digest sk-proj-1234567890abcdefghijklmnop"])
        } catch {
            return false
        }

        let collector = ExternalOutputCollector()
        let sem = DispatchSemaphore(value: 0)
        final class ResultBox: @unchecked Sendable { var events: [ChronicleIncomingEvent] = [] }
        let box = ResultBox()

        collector.collectRecent(
            repoRoots: [tempRoot],
            aiRoots: [("dsh", aiDir)],
            since: Date().addingTimeInterval(-3600)
        ) { events in
            box.events = events
            sem.signal()
        }
        guard sem.wait(timeout: .now() + 8.0) == .success else { return false }

        let commits = box.events.filter { $0.kind == "git_commit" }
        let sessions = box.events.filter { $0.kind == "ai_session" }
        guard commits.count == 1,
              commits[0].title.contains("feat: add digest"),
              !commits[0].title.contains("sk-proj-1234567890"),
              sessions.count == 1,
              sessions[0].title.contains("session-alpha"),
              !sessions.contains(where: {
                  $0.title.contains("attachments") || $0.title.contains("auth-token") ||
                  $0.title.contains("cache") || $0.title.contains("storages") || $0.title.contains("tempmediaStorage")
              }) else {
            return false
        }

        // 第二次扫描无变化时应零重复
        let sem2 = DispatchSemaphore(value: 0)
        collector.collectRecent(
            repoRoots: [tempRoot],
            aiRoots: [("dsh", aiDir)],
            since: Date().addingTimeInterval(-3600)
        ) { events in
            box.events = events
            sem2.signal()
        }
        guard sem2.wait(timeout: .now() + 5.0) == .success else { return false }
        return box.events.isEmpty
    }
}
