import Darwin
import Foundation

/// 纯本地交互入口埋点器（0o600，零上传、零 PII）：
/// - 统计真实用户高频/零使用的菜单、按钮、快捷键与设置入口；
/// - 同步写入 `usage-counts.json`（累计计数）与 `ChronicleBus`（`domain = "ui_usage"` 时序流），
///   可用 `mokuku-chronicle usage --json` 一键盘点并淘汰无人使用的冗余交互。
@MainActor
final class UsageTracker {
    nonisolated(unsafe) static var testStorageURL: URL?

    struct Entry: Codable, Equatable, Sendable {
        let action: String
        let surface: String
        var count: Int
        let firstUsedAt: Double
        var lastUsedAt: Double
    }

    struct Snapshot: Codable, Equatable, Sendable {
        var schema: Int
        var updatedAt: Double
        var entries: [String: Entry]

        static let empty = Snapshot(schema: 1, updatedAt: 0, entries: [:])
    }

    nonisolated static var defaultStorageURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Mokuku", isDirectory: true)
            .appendingPathComponent("usage-counts.json", isDirectory: false)
    }

    private let storageURL: URL
    private weak var chronicleBus: ChronicleBus?
    private var snapshot: Snapshot
    private var dirty = false
    private var flushTask: Task<Void, Never>?

    init(storageURL: URL? = nil, chronicleBus: ChronicleBus? = nil) {
        self.storageURL = storageURL ?? Self.testStorageURL ?? Self.defaultStorageURL
        self.chronicleBus = chronicleBus
        self.snapshot = Self.loadSnapshot(from: self.storageURL)
    }

    func track(_ action: String, surface: String, detail: String = "") {
        let now = Date().timeIntervalSince1970
        let cleanAction = String(action.prefix(80))
        let cleanSurface = String(surface.prefix(40))
        guard !cleanAction.isEmpty else { return }

        if var existing = snapshot.entries[cleanAction] {
            existing.count += 1
            existing.lastUsedAt = now
            snapshot.entries[cleanAction] = existing
        } else {
            snapshot.entries[cleanAction] = Entry(
                action: cleanAction,
                surface: cleanSurface,
                count: 1,
                firstUsedAt: now,
                lastUsedAt: now
            )
        }
        snapshot.updatedAt = now
        dirty = true
        scheduleFlush()

        chronicleBus?.emit(ChronicleIncomingEvent(
            domain: "ui_usage",
            kind: cleanAction,
            appBundle: "com.kojyufu.mokuku",
            appName: "Mokuku",
            title: cleanSurface,
            bodyText: String(detail.prefix(120))
        ))
    }

    func flush() {
        flushTask?.cancel()
        flushTask = nil
        guard dirty else { return }
        dirty = false
        Self.writeSnapshot(snapshot, to: storageURL)
    }

    func shutdown() {
        flush()
    }

    nonisolated static func loadCounts(from url: URL? = nil) -> [Entry] {
        let target = url ?? testStorageURL ?? defaultStorageURL
        let snap = loadSnapshot(from: target)
        return snap.entries.values.sorted { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            return lhs.lastUsedAt > rhs.lastUsedAt
        }
    }

    private func scheduleFlush() {
        guard flushTask == nil else { return }
        flushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    nonisolated private static func loadSnapshot(from url: URL) -> Snapshot {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(Snapshot.self, from: data),
              decoded.schema == 1 else {
            return .empty
        }
        return decoded
    }

    private static func writeSnapshot(_ snapshot: Snapshot, to url: URL) {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(snapshot) else { return }
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { return }
        var ok = false
        defer { if !ok { unlink(tmp.path) } }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
            guard Darwin.rename(tmp.path, url.path) == 0 else { return }
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            ok = true
        } catch {
            return
        }
    }

    // MARK: - 离线确定性自检

    static func check() -> Bool {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("mokuku-usage-check-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("usage-counts.json")

        let bus = ChronicleBus()
        var busEvents: [ChronicleIncomingEvent] = []
        bus.setSink(id: "usage-check") { busEvents.append($0) }

        let tracker = UsageTracker(storageURL: fileURL, chronicleBus: bus)
        tracker.track("switcher.quick_tap", surface: "switcher")
        tracker.track("switcher.quick_tap", surface: "switcher")
        tracker.track("cat.right_click.settings", surface: "companion")
        tracker.shutdown()

        guard let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
              let mode = attrs[.posixPermissions] as? NSNumber,
              (mode.intValue & 0o777) == 0o600 else {
            return false
        }
        let entries = loadCounts(from: fileURL)
        guard entries.count == 2,
              entries[0].action == "switcher.quick_tap",
              entries[0].count == 2,
              entries[1].action == "cat.right_click.settings",
              entries[1].count == 1,
              busEvents.count == 3,
              busEvents.allSatisfy({ $0.domain == "ui_usage" }) else {
            return false
        }
        return true
    }
}
