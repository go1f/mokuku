import AppKit
import ApplicationServices
import CoreGraphics
import CryptoKit
import Foundation
import PostureCore

/// 本地剪贴板历史监听器与持久化存储。
/// 按用户明确要求不做敏感剪贴板过滤或密码脱敏。
@MainActor
final class ClipboardMonitor: ObservableObject {
    @Published private(set) var entries: [ClipboardEntry] = []
    @Published private(set) var diskUsageBytes: Int64 = 0

    let storageDirectory: URL
    private var blobsDirectory: URL { storageDirectory.appendingPathComponent("blobs", isDirectory: true) }
    private var historyURL: URL { storageDirectory.appendingPathComponent("history.json") }

    private let settings: ClipboardSettings
    private var store: ClipboardHistoryStore
    private var timer: Timer?
    private var lastChangeCount: Int
    private var imageCache = NSCache<NSString, NSImage>()
    private var isStarted = false

    init(settings: ClipboardSettings, storageDirectory: URL) {
        self.settings = settings
        self.storageDirectory = storageDirectory
        self.store = ClipboardHistoryStore(maxItems: settings.maxItems)
        self.lastChangeCount = NSPasteboard.general.changeCount
        self.imageCache.countLimit = 48
        loadFromDisk()
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        lastChangeCount = NSPasteboard.general.changeCount
        guard !ClipboardExtension.disableSystemHooksForTesting else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.pollPasteboard()
            }
        }
    }

    func stop() {
        isStarted = false
        timer?.invalidate()
        timer = nil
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

        // 记录自己写入后的 changeCount，避免紧接着被轮询重复采集。
        lastChangeCount = pb.changeCount

        guard wrote else {
            QuickToastHUDController.shared.show(text: "写入剪贴板失败（原文件可能已丢失）", symbol: "exclamationmark.triangle")
            return
        }

        store.markUsed(id: entry.id, at: Date())
        entries = store.entries
        saveToDisk()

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

    // MARK: - 采集逻辑

    private func pollPasteboard() {
        let pb = NSPasteboard.general
        let currentCount = pb.changeCount
        guard currentCount != lastChangeCount else { return }
        lastChangeCount = currentCount

        let frontApp = NSWorkspace.shared.frontmostApplication
        let sourceName = frontApp?.localizedName
        let sourceBundle = frontApp?.bundleIdentifier
        // 不采集 Mokuku 自身窗口的临时复制行为若需要仍可采集，这里保持全量采集。

        // 1. 优先文件引用（兼容 Finder / 微信图片文件粘贴）。
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            let paths = urls.map(\.path)
            let joined = paths.joined(separator: "\n")
            let hash = Self.sha256Hex(Data(("files:" + joined).utf8))
            let totalBytes = paths.reduce(0) { acc, path in
                let attrs = try? FileManager.default.attributesOfItem(atPath: path)
                return acc + ((attrs?[.size] as? NSNumber)?.intValue ?? 0)
            }
            let entry = ClipboardEntry(
                kind: .files,
                contentHash: hash,
                filePaths: paths,
                byteSize: totalBytes,
                sourceAppName: sourceName,
                sourceBundleID: sourceBundle
            )
            commit(entry)
            return
        }

        // 2. 图片数据（PNG 或 TIFF 转 PNG）。
        if let pngData = extractPNGData(from: pb) {
            let hash = Self.sha256Hex(pngData)
            let fileName = "\(hash).png"
            let size = pixelSize(of: pngData)
            let dest = blobURL(for: fileName)
            do {
                try FileManager.default.createDirectory(at: blobsDirectory, withIntermediateDirectories: true)
                if !FileManager.default.fileExists(atPath: dest.path) {
                    try pngData.write(to: dest, options: .atomic)
                }
            } catch {
                return
            }
            let entry = ClipboardEntry(
                kind: .image,
                contentHash: hash,
                imageFileName: fileName,
                imageWidth: size?.width,
                imageHeight: size?.height,
                byteSize: pngData.count,
                sourceAppName: sourceName,
                sourceBundleID: sourceBundle
            )
            commit(entry)
            return
        }

        // 3. 纯文本。
        if let text = pb.string(forType: .string), !text.isEmpty {
            let data = Data(text.utf8)
            let hash = Self.sha256Hex(data)
            let entry = ClipboardEntry(
                kind: .text,
                contentHash: hash,
                text: text,
                byteSize: data.count,
                sourceAppName: sourceName,
                sourceBundleID: sourceBundle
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

    private func extractPNGData(from pb: NSPasteboard) -> Data? {
        if let png = pb.data(forType: .png), !png.isEmpty {
            return png
        }
        if let tiff = pb.data(forType: .tiff), !tiff.isEmpty,
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            return png
        }
        return nil
    }

    private func pixelSize(of pngData: Data) -> (width: Int, height: Int)? {
        guard let rep = NSBitmapImageRep(data: pngData) else { return nil }
        return (width: rep.pixelsWide, height: rep.pixelsHigh)
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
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
            try FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
            let data = try store.encode()
            try data.write(to: historyURL, options: .atomic)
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
