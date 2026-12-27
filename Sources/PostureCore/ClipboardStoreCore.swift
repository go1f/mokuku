import Foundation

public enum ClipboardEntryKind: String, Codable, Equatable, Sendable {
    case text
    case image
    case files
}

public struct ClipboardEntry: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var createdAt: Date
    public var lastUsedAt: Date
    public var kind: ClipboardEntryKind
    public var contentHash: String
    public var text: String?
    public var filePaths: [String]?
    public var imageFileName: String?
    public var imageWidth: Int?
    public var imageHeight: Int?
    public var byteSize: Int
    public var sourceAppName: String?
    public var sourceBundleID: String?
    public var pinned: Bool

    public init(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        lastUsedAt: Date? = nil,
        kind: ClipboardEntryKind,
        contentHash: String,
        text: String? = nil,
        filePaths: [String]? = nil,
        imageFileName: String? = nil,
        imageWidth: Int? = nil,
        imageHeight: Int? = nil,
        byteSize: Int = 0,
        sourceAppName: String? = nil,
        sourceBundleID: String? = nil,
        pinned: Bool = false
    ) {
        self.id = id
        self.createdAt = createdAt
        self.lastUsedAt = lastUsedAt ?? createdAt
        self.kind = kind
        self.contentHash = contentHash
        self.text = text
        self.filePaths = filePaths
        self.imageFileName = imageFileName
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.byteSize = byteSize
        self.sourceAppName = sourceAppName
        self.sourceBundleID = sourceBundleID
        self.pinned = pinned
    }

    public var summaryTitle: String {
        switch kind {
        case .text:
            let raw = (text ?? "")
                .replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\t", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if raw.isEmpty { return "（空白文本）" }
            if raw.count > 80 {
                return String(raw.prefix(80)) + "…"
            }
            return raw
        case .image:
            if let w = imageWidth, let h = imageHeight, w > 0, h > 0 {
                return "图片 \(w)×\(h)"
            }
            return "图片"
        case .files:
            let paths = filePaths ?? []
            guard let first = paths.first else { return "文件" }
            let name = URL(fileURLWithPath: first).lastPathComponent
            if paths.count == 1 { return name }
            return "\(name) 等 \(paths.count) 项"
        }
    }
}

/// 纯逻辑剪贴板历史管理器：去重、置顶保护、上限淘汰、搜索与 JSON 编解码。
public struct ClipboardHistoryStore: Sendable {
    public private(set) var entries: [ClipboardEntry]
    public private(set) var maxItems: Int

    public init(entries: [ClipboardEntry] = [], maxItems: Int = 200) {
        self.maxItems = max(10, maxItems)
        self.entries = entries
        sortEntries()
    }

    /// 插入或更新条目，返回需要由外部从磁盘删除的孤立图片文件名。
    @discardableResult
    public mutating func upsert(_ entry: ClipboardEntry) -> [String] {
        var orphanBlobs: [String] = []
        if let idx = entries.firstIndex(where: { $0.contentHash == entry.contentHash }) {
            var existing = entries.remove(at: idx)
            existing.lastUsedAt = max(existing.lastUsedAt, entry.lastUsedAt)
            if let sourceApp = entry.sourceAppName, !sourceApp.isEmpty {
                existing.sourceAppName = sourceApp
            }
            if let bundleID = entry.sourceBundleID, !bundleID.isEmpty {
                existing.sourceBundleID = bundleID
            }
            // 若新写入带了另一张临时图片文件名，保留既有 blob 并通知删除新文件。
            if let newFile = entry.imageFileName, let oldFile = existing.imageFileName, newFile != oldFile {
                orphanBlobs.append(newFile)
            } else if existing.imageFileName == nil, let newFile = entry.imageFileName {
                existing.imageFileName = newFile
            }
            entries.insert(existing, at: 0)
        } else {
            entries.insert(entry, at: 0)
        }
        sortEntries()
        orphanBlobs.append(contentsOf: pruneOverLimit())
        return orphanBlobs
    }

    public mutating func togglePin(id: UUID) {
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[idx].pinned.toggle()
        sortEntries()
    }

    public mutating func markUsed(id: UUID, at date: Date = Date()) {
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[idx].lastUsedAt = date
        sortEntries()
    }

    @discardableResult
    public mutating func delete(id: UUID) -> String? {
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return nil }
        let removed = entries.remove(at: idx)
        return removed.imageFileName
    }

    @discardableResult
    public mutating func clear(keepPinned: Bool) -> [String] {
        let removed = entries.filter { keepPinned ? !$0.pinned : true }
        entries = keepPinned ? entries.filter(\.pinned) : []
        return removed.compactMap(\.imageFileName)
    }

    @discardableResult
    public mutating func updateLimit(_ limit: Int) -> [String] {
        maxItems = max(10, limit)
        return pruneOverLimit()
    }

    public func filtered(query: String) -> [ClipboardEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return entries }
        let tokens = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty else { return entries }

        return entries.filter { entry in
            let kindText: String
            switch entry.kind {
            case .text: kindText = "文本 text"
            case .image: kindText = "图片 image png"
            case .files: kindText = "文件 file"
            }
            let body = [
                entry.text ?? "",
                (entry.filePaths ?? []).joined(separator: " "),
                entry.sourceAppName ?? "",
                kindText
            ].joined(separator: " ").lowercased()
            return tokens.allSatisfy { body.contains($0) }
        }
    }

    private mutating func sortEntries() {
        entries.sort { a, b in
            if a.pinned != b.pinned { return a.pinned && !b.pinned }
            if a.lastUsedAt != b.lastUsedAt { return a.lastUsedAt > b.lastUsedAt }
            return a.createdAt > b.createdAt
        }
    }

    private mutating func pruneOverLimit() -> [String] {
        guard entries.count > maxItems else { return [] }
        var orphanBlobs: [String] = []
        // 从末尾淘汰最旧的非置顶条目；置顶条目永久保留。
        var idx = entries.count - 1
        while entries.count > maxItems && idx >= 0 {
            if !entries[idx].pinned {
                let removed = entries.remove(at: idx)
                if let fileName = removed.imageFileName {
                    orphanBlobs.append(fileName)
                }
            }
            idx -= 1
        }
        return orphanBlobs
    }

    private struct Archive: Codable {
        var schemaVersion: Int
        var entries: [ClipboardEntry]
    }

    public func encode() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(Archive(schemaVersion: 1, entries: entries))
    }

    public static func decode(_ data: Data, maxItems: Int = 200) throws -> ClipboardHistoryStore {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let archive = try decoder.decode(Archive.self, from: data)
        return ClipboardHistoryStore(entries: archive.entries, maxItems: maxItems)
    }
}
