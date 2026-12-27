import AppKit
import ApplicationServices
import CoreGraphics
import CryptoKit
import Foundation
import PostureCore

/// 本地剪贴板历史监听器与持久化存储，订阅宿主共享 `ClipboardSensorService`。
@MainActor
final class ClipboardMonitor: ObservableObject {
    @Published private(set) var entries: [ClipboardEntry] = []
    @Published private(set) var diskUsageBytes: Int64 = 0

    let storageDirectory: URL
    private var blobsDirectory: URL { storageDirectory.appendingPathComponent("blobs", isDirectory: true) }
    private var historyURL: URL { storageDirectory.appendingPathComponent("history.json") }

    private let settings: ClipboardSettings
    private let clipboardService: ClipboardSensorService
    private weak var chronicleBus: ChronicleBus?
    private var store: ClipboardHistoryStore
    private var imageCache = NSCache<NSString, NSImage>()
    private var isStarted = false

    init(
        settings: ClipboardSettings,
        storageDirectory: URL,
        clipboardService: ClipboardSensorService,
        chronicleBus: ChronicleBus? = nil
    ) {
        self.settings = settings
        self.storageDirectory = storageDirectory
        self.clipboardService = clipboardService
        self.chronicleBus = chronicleBus
        self.store = ClipboardHistoryStore(maxItems: settings.maxItems)
        self.imageCache.countLimit = 48
        loadFromDisk()
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        clipboardService.setObserver(id: ClipboardExtension.id) { [weak self] event in
            self?.handleSensorEvent(event)
        }
        clipboardService.acquire(consumerID: ClipboardExtension.id)
    }

    func stop() {
        guard isStarted else { return }
        isStarted = false
        clipboardService.setObserver(id: ClipboardExtension.id, handler: nil)
        clipboardService.release(consumerID: ClipboardExtension.id)
    }

    func applySettings() {
        let orphans = store.updateLimit(settings.maxItems)
        if !orphans.isEmpty {
            deleteBlobs(orphans)
            entries = store.entries
            saveToDisk()
        }
    }

    func filtered(query: String) -> [ClipboardEntry] {
        store.filtered(query: query)
    }

    func togglePin(id: UUID) {
        store.togglePin(id: id)
        entries = store.entries
        saveToDisk()
    }

    func delete(id: UUID) {
        if let blob = store.delete(id: id) {
            deleteBlobs([blob])
        }
        entries = store.entries
        saveToDisk()
    }

    func clear(keepPinned: Bool) {
        let orphans = store.clear(keepPinned: keepPinned)
        deleteBlobs(orphans)
        imageCache.removeAllObjects()
        entries = store.entries
        saveToDisk()
    }

    func blobURL(for fileName: String) -> URL {
        blobsDirectory.appendingPathComponent(fileName)
    }

    func loadImage(for entry: ClipboardEntry) -> NSImage? {
        guard let fileName = entry.imageFileName else { return nil }
        if let cached = imageCache.object(forKey: fileName as NSString) {
            return cached
        }
        let url = blobURL(for: fileName)
        guard let img = NSImage(contentsOf: url) else { return nil }
        imageCache.setObject(img, forKey: fileName as NSString)
        return img
    }

    /// 将条目写回系统剪贴板，并在需要时切回原应用模拟 `⌘V`。
    func paste(entry: ClipboardEntry, targetApp: NSRunningApplication?, autoPaste: Bool) {
        let pb = NSPasteboard.general
        pb.clearContents()

        var wrote = false
        switch entry.kind {
        case .text:
            if let text = entry.text {
                wrote = pb.setString(text, forType: .string)
            }
        case .image:
            if let fileName = entry.imageFileName {
                let url = blobURL(for: fileName)
                if let pngData = try? Data(contentsOf: url) {
                    wrote = pb.setData(pngData, forType: .png)
                    if let nsImage = NSImage(data: pngData), let tiff = nsImage.tiffRepresentation {
                        pb.setData(tiff, forType: .tiff)
                    }
                }
            }
        case .files:
            let urls = (entry.filePaths ?? []).map { URL(fileURLWithPath: $0) as NSURL }
            if !urls.isEmpty {
                wrote = pb.writeObjects(urls)
            }
        }

        // 通知共享服务更新 changeCount，避免紧接着被轮询重复采集。
        clipboardService.markInternalWrite()

        guard wrote else {
            QuickToastHUDController.shared.show(text: "写入剪贴板失败（原文件可能已丢失）", symbol: "exclamationmark.triangle")
            return
        }

        store.markUsed(id: entry.id, at: Date())
        entries = store.entries
        saveToDisk()

        chronicleBus?.emit(ChronicleIncomingEvent(
            domain: "input",
            kind: "clipboard_paste",
            appBundle: targetApp?.bundleIdentifier ?? "",
            appName: targetApp?.localizedName ?? "",
            title: "从历史粘贴",
            metadataJSON: "{\"hash\":\"\(entry.contentHash)\",\"kind\":\"\(entry.kind.rawValue)\"}"
        ))

        if let targetApp, !targetApp.isTerminated {
            targetApp.activate()
        }

        if autoPaste && !ClipboardExtension.disableSystemHooksForTesting {
            if AXIsProcessTrusted() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                    Self.sendCommandV()
                }
            } else {
                QuickToastHUDController.shared.show(text: "已写入剪贴板（授予辅助功能可自动粘贴）", symbol: "doc.on.clipboard")
            }
        } else {
            QuickToastHUDController.shared.show(text: "已复制到剪贴板", symbol: "doc.on.clipboard")
        }
    }

    // MARK: - 采集逻辑（复用宿主 ClipboardSensorService）

    private func handleSensorEvent(_ event: ClipboardSensorEvent) {
        if settings.skipConcealedEntries && (event.isConcealed || event.isTransient) {
            return
        }

        switch event.kind {
        case .files:
            guard let paths = event.filePaths, !paths.isEmpty else { return }
            let entry = ClipboardEntry(
                createdAt: event.timestamp,
                kind: .files,
                contentHash: event.contentHash,
                filePaths: paths,
                byteSize: event.byteSize,
                sourceAppName: event.sourceAppName,
                sourceBundleID: event.sourceBundleID
            )
            commit(entry)

        case .image:
            guard let pngData = event.pngData, !pngData.isEmpty else { return }
            let fileName = "\(event.contentHash).png"
            let dest = blobURL(for: fileName)
            do {
                try FileManager.default.createDirectory(
                    at: blobsDirectory,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                if !FileManager.default.fileExists(atPath: dest.path) {
                    try pngData.write(to: dest, options: .atomic)
                    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dest.path)
                }
            } catch {
                return
            }
            let entry = ClipboardEntry(
                createdAt: event.timestamp,
                kind: .image,
                contentHash: event.contentHash,
                imageFileName: fileName,
                imageWidth: event.imageWidth,
                imageHeight: event.imageHeight,
                byteSize: event.byteSize,
                sourceAppName: event.sourceAppName,
                sourceBundleID: event.sourceBundleID
            )
            commit(entry)

        case .text:
            guard let text = event.text, !text.isEmpty else { return }
            let entry = ClipboardEntry(
                createdAt: event.timestamp,
                kind: .text,
                contentHash: event.contentHash,
                text: text,
                byteSize: event.byteSize,
                sourceAppName: event.sourceAppName,
                sourceBundleID: event.sourceBundleID
            )
            commit(entry)
        }
    }

    private func commit(_ entry: ClipboardEntry) {
        let orphans = store.upsert(entry)
        if !orphans.isEmpty {
            deleteBlobs(orphans)
        }
        entries = store.entries
        saveToDisk()
    }

    private static func sendCommandV() {
        let source = CGEventSource(stateID: .hidSystemState)
        let vKey: CGKeyCode = 9
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: false) else {
            return
        }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    // MARK: - 磁盘持久化

    private func loadFromDisk() {
        try? FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: historyURL),
           let decoded = try? ClipboardHistoryStore.decode(data, maxItems: settings.maxItems) {
            store = decoded
            entries = store.entries
        }
        recomputeDiskUsage()
    }

    private func saveToDisk() {
        do {
            try FileManager.default.createDirectory(
                at: storageDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let data = try store.encode()
            try data.write(to: historyURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: historyURL.path)
        } catch {
            // 写入失败保持内存可用
        }
        recomputeDiskUsage()
    }

    private func deleteBlobs(_ fileNames: [String]) {
        let fm = FileManager.default
        for name in fileNames {
            imageCache.removeObject(forKey: name as NSString)
            try? fm.removeItem(at: blobsDirectory.appendingPathComponent(name))
        }
    }

    private func recomputeDiskUsage() {
        let fm = FileManager.default
        var total: Int64 = 0
        if let attrs = try? fm.attributesOfItem(atPath: historyURL.path),
           let size = attrs[.size] as? NSNumber {
            total += size.int64Value
        }
        if let files = try? fm.contentsOfDirectory(at: blobsDirectory, includingPropertiesForKeys: [.fileSizeKey]) {
            for url in files {
                if let val = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                    total += Int64(val)
                }
            }
        }
        diskUsageBytes = total
    }
}
