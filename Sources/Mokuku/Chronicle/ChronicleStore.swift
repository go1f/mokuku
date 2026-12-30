import Darwin
import Foundation
import PostureCore
import SQLite3

private let chronicleSQLiteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

// MARK: - 数据模型（全部遵循 Codable, Equatable, Sendable）

struct ChronicleEventRow: Codable, Equatable, Identifiable, Sendable {
    let id: Int64
    let ts: Double
    let day: String
    let domain: String
    let kind: String
    let appBundle: String
    let appName: String
    let title: String
    let bodyText: String
    let durationSeconds: Double
    let metadataJSON: String
}

struct ChronicleKeyframeRow: Codable, Equatable, Identifiable, Sendable {
    let id: Int64
    let ts: Double
    let day: String
    let triggerKind: String
    let relPath: String
    let width: Int
    let height: Int
    let byteSize: Int
    let activeApp: String
    let activeTitle: String
    let metadataJSON: String
}

struct ChronicleStats: Codable, Equatable, Sendable {
    let databasePath: String
    let databaseBytes: Int64
    let keyframesDirBytes: Int64
    let totalEvents: Int
    let totalKeyframes: Int
    let eventsByDomain: [String: Int]
    let daysCovered: [String]

    static let empty = ChronicleStats(
        databasePath: "",
        databaseBytes: 0,
        keyframesDirBytes: 0,
        totalEvents: 0,
        totalKeyframes: 0,
        eventsByDomain: [:],
        daysCovered: []
    )
}

enum ChronicleExportFormat: String, Sendable {
    case jsonl
    case markdown
}

// MARK: - 纯本地 SQLite3 + FTS5 静默 AI 记忆底座

actor ChronicleStore {
    let databaseURL: URL
    let blobsDirectoryURL: URL
    private let readOnly: Bool
    private var db: OpaquePointer?

    static func defaultBaseDirectory() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Mokuku", isDirectory: true)
    }

    static func defaultDatabaseURL() -> URL {
        defaultBaseDirectory().appendingPathComponent("chronicle.db", isDirectory: false)
    }

    static func defaultBlobsDirectoryURL() -> URL {
        defaultBaseDirectory().appendingPathComponent("chronicle-blobs", isDirectory: true)
    }

    init(
        databaseURL: URL? = nil,
        blobsDirectoryURL: URL? = nil,
        readOnly: Bool = false
    ) {
        let resolvedDB = databaseURL ?? Self.defaultDatabaseURL()
        self.databaseURL = resolvedDB
        if let blobsDirectoryURL {
            self.blobsDirectoryURL = blobsDirectoryURL
        } else {
            self.blobsDirectoryURL = resolvedDB.deletingLastPathComponent()
                .appendingPathComponent("chronicle-blobs", isDirectory: true)
        }
        self.readOnly = readOnly
        if !readOnly {
            self.db = Self.openWritable(url: resolvedDB)
        } else if FileManager.default.fileExists(atPath: resolvedDB.path) {
            self.db = Self.openReadOnly(url: resolvedDB)
        }
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    static func dayKey(for date: Date) -> String {
        let cal = Calendar(identifier: .gregorian)
        let c = cal.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 2026, c.month ?? 1, c.day ?? 1)
    }

    // MARK: - 写入

    @discardableResult
    func recordEvent(_ event: ChronicleIncomingEvent) -> Int64? {
        guard !readOnly, let db else { return nil }
        if event.domain == "attention" {
            guard !ContextEventSource.isSensitiveText(event.title),
                  !ContextEventSource.isSensitiveText(event.bodyText) else {
                return nil
            }
        }
        let redactedTitle = SecretRedactor.redact(event.title).text
        let redactedBody = SecretRedactor.redact(event.bodyText).text

        let ts = event.timestamp.timeIntervalSince1970
        let day = Self.dayKey(for: event.timestamp)
        let sql = """
        INSERT INTO events (ts, day, domain, kind, app_bundle, app_name, title, body_text, duration_s, meta_json)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_double(stmt, 1, ts)
        Self.bindText(stmt, 2, day)
        Self.bindText(stmt, 3, String(event.domain.prefix(32)))
        Self.bindText(stmt, 4, String(event.kind.prefix(48)))
        Self.bindText(stmt, 5, String(event.appBundle.prefix(128)))
        Self.bindText(stmt, 6, String(event.appName.prefix(64)))
        Self.bindText(stmt, 7, String(redactedTitle.prefix(256)))
        Self.bindText(stmt, 8, String(redactedBody.prefix(2048)))
        sqlite3_bind_double(stmt, 9, max(0, event.durationSeconds))
        Self.bindText(stmt, 10, String(event.metadataJSON.prefix(4096)))

        guard sqlite3_step(stmt) == SQLITE_DONE else { return nil }
        return sqlite3_last_insert_rowid(db)
    }

    @discardableResult
    func recordKeyframe(
        data: Data,
        ext: String,
        width: Int,
        height: Int,
        triggerKind: String,
        activeApp: String = "",
        activeTitle: String = "",
        metadataJSON: String = "{}",
        timestamp: Date = Date()
    ) -> ChronicleKeyframeRow? {
        guard !readOnly, let db, !data.isEmpty else { return nil }
        let safeExt = (ext.lowercased() == "heic" || ext.lowercased() == "jpg" || ext.lowercased() == "png")
            ? ext.lowercased() : "heic"
        let safeTitle = ContextEventSource.isSensitiveText(activeTitle) ? "" : String(activeTitle.prefix(200))
        let day = Self.dayKey(for: timestamp)
        let ms = Int64((timestamp.timeIntervalSince1970 * 1000.0).rounded())
        let cleanTrigger = triggerKind
            .replacingOccurrences(of: "[^a-zA-Z0-9_-]", with: "_", options: .regularExpression)
            .prefix(24)
        let filename = "kf-\(ms)-\(cleanTrigger).\(safeExt)"
        let relPath = "\(day)/\(filename)"

        let dayDir = blobsDirectoryURL.appendingPathComponent(day, isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: dayDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blobsDirectoryURL.path)
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dayDir.path)
            let fileURL = dayDir.appendingPathComponent(filename, isDirectory: false)
            try Self.writeFileAtomically(data, to: fileURL)
        } catch {
            return nil
        }

        let sql = """
        INSERT INTO keyframes (ts, day, trigger_kind, rel_path, width, height, byte_size, active_app, active_title, meta_json)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }

        let ts = timestamp.timeIntervalSince1970
        sqlite3_bind_double(stmt, 1, ts)
        Self.bindText(stmt, 2, day)
        Self.bindText(stmt, 3, String(triggerKind.prefix(48)))
        Self.bindText(stmt, 4, relPath)
        sqlite3_bind_int(stmt, 5, Int32(width))
        sqlite3_bind_int(stmt, 6, Int32(height))
        sqlite3_bind_int(stmt, 7, Int32(data.count))
        Self.bindText(stmt, 8, String(activeApp.prefix(64)))
        Self.bindText(stmt, 9, safeTitle)
        Self.bindText(stmt, 10, String(metadataJSON.prefix(4096)))

        guard sqlite3_step(stmt) == SQLITE_DONE else { return nil }
        let rowID = sqlite3_last_insert_rowid(db)
        return ChronicleKeyframeRow(
            id: rowID,
            ts: ts,
            day: day,
            triggerKind: triggerKind,
            relPath: relPath,
            width: width,
            height: height,
            byteSize: data.count,
            activeApp: activeApp,
            activeTitle: safeTitle,
            metadataJSON: metadataJSON
        )
    }

    // MARK: - 查询

    func stats(days: Int = 30) -> ChronicleStats {
        let dbBytes = Self.fileSize(databaseURL)
        let blobBytes = Self.directorySize(blobsDirectoryURL)
        guard let db else {
            return ChronicleStats(
                databasePath: databaseURL.path,
                databaseBytes: dbBytes,
                keyframesDirBytes: blobBytes,
                totalEvents: 0,
                totalKeyframes: 0,
                eventsByDomain: [:],
                daysCovered: []
            )
        }

        let cutoff = Self.cutoffTimestamp(days: days)
        var totalEvents = 0
        var byDomain: [String: Int] = [:]
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT domain, COUNT(*) FROM events WHERE ts >= ? GROUP BY domain;", -1, &stmt, nil) == SQLITE_OK, let stmt {
            sqlite3_bind_double(stmt, 1, cutoff)
            while sqlite3_step(stmt) == SQLITE_ROW {
                let d = Self.columnText(stmt, 0)
                let c = Int(sqlite3_column_int(stmt, 1))
                byDomain[d] = c
                totalEvents += c
            }
            sqlite3_finalize(stmt)
        }

        var totalKeyframes = 0
        var kfStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM keyframes WHERE ts >= ?;", -1, &kfStmt, nil) == SQLITE_OK, let kfStmt {
            sqlite3_bind_double(kfStmt, 1, cutoff)
            if sqlite3_step(kfStmt) == SQLITE_ROW {
                totalKeyframes = Int(sqlite3_column_int(kfStmt, 0))
            }
            sqlite3_finalize(kfStmt)
        }

        var covered: [String] = []
        var dayStmt: OpaquePointer?
        if sqlite3_prepare_v2(
            db,
            "SELECT day FROM events WHERE ts >= ? UNION SELECT day FROM keyframes WHERE ts >= ? ORDER BY day DESC LIMIT 90;",
            -1,
            &dayStmt,
            nil
        ) == SQLITE_OK, let dayStmt {
            sqlite3_bind_double(dayStmt, 1, cutoff)
            sqlite3_bind_double(dayStmt, 2, cutoff)
            while sqlite3_step(dayStmt) == SQLITE_ROW {
                covered.append(Self.columnText(dayStmt, 0))
            }
            sqlite3_finalize(dayStmt)
        }

        return ChronicleStats(
            databasePath: databaseURL.path,
            databaseBytes: dbBytes,
            keyframesDirBytes: blobBytes,
            totalEvents: totalEvents,
            totalKeyframes: totalKeyframes,
            eventsByDomain: byDomain,
            daysCovered: covered
        )
    }

    func timeline(date: String? = nil, domain: String? = nil, limit: Int = 200) -> [ChronicleEventRow] {
        guard let db else { return [] }
        let safeLimit = max(1, min(2000, limit))
        var clauses: [String] = []
        var binds: [String] = []
        if let date, !date.trimmingCharacters(in: .whitespaces).isEmpty {
            clauses.append("day = ?")
            binds.append(date.trimmingCharacters(in: .whitespaces))
        }
        if let domain, !domain.trimmingCharacters(in: .whitespaces).isEmpty {
            clauses.append("domain = ?")
            binds.append(domain.trimmingCharacters(in: .whitespaces))
        }
        let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
        let sql = """
        SELECT id, ts, day, domain, kind, app_bundle, app_name, title, body_text, duration_s, meta_json
        FROM events
        \(whereSQL)
        ORDER BY ts DESC
        LIMIT ?;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        for (idx, val) in binds.enumerated() {
            Self.bindText(stmt, Int32(idx + 1), val)
        }
        sqlite3_bind_int(stmt, Int32(binds.count + 1), Int32(safeLimit))

        var out: [ChronicleEventRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(Self.decodeEventRow(stmt))
        }
        return out
    }

    func search(query: String, days: Int = 30, limit: Int = 50) -> [ChronicleEventRow] {
        guard let db else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return timeline(limit: limit) }
        let cutoff = Self.cutoffTimestamp(days: days)
        let safeLimit = max(1, min(500, limit))

        // 先尝试 FTS5 匹配（仅对不含特殊运算符的 ASCII/词组查询）；无结果时安全回退子串 LIKE（保障中文短词 100% 可搜）。
        let ftsRows = searchFTS5(db: db, query: trimmed, cutoff: cutoff, limit: safeLimit)
        if !ftsRows.isEmpty {
            return ftsRows
        }
        return searchLike(db: db, query: trimmed, cutoff: cutoff, limit: safeLimit)
    }

    private func searchFTS5(db: OpaquePointer, query: String, cutoff: Double, limit: Int) -> [ChronicleEventRow] {
        let escaped = "\"" + query.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        let sql = """
        SELECT e.id, e.ts, e.day, e.domain, e.kind, e.app_bundle, e.app_name, e.title, e.body_text, e.duration_s, e.meta_json
        FROM events_fts f
        JOIN events e ON e.id = f.rowid
        WHERE events_fts MATCH ? AND e.ts >= ?
        ORDER BY e.ts DESC
        LIMIT ?;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, escaped)
        sqlite3_bind_double(stmt, 2, cutoff)
        sqlite3_bind_int(stmt, 3, Int32(limit))
        var rows: [ChronicleEventRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            rows.append(Self.decodeEventRow(stmt))
        }
        return rows
    }

    private func searchLike(db: OpaquePointer, query: String, cutoff: Double, limit: Int) -> [ChronicleEventRow] {
        let pattern = "%\(query)%"
        let sql = """
        SELECT id, ts, day, domain, kind, app_bundle, app_name, title, body_text, duration_s, meta_json
        FROM events
        WHERE ts >= ? AND (title LIKE ? OR body_text LIKE ? OR app_name LIKE ? OR kind LIKE ?)
        ORDER BY ts DESC
        LIMIT ?;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, cutoff)
        for i in 2...5 {
            Self.bindText(stmt, Int32(i), pattern)
        }
        sqlite3_bind_int(stmt, 6, Int32(limit))
        var rows: [ChronicleEventRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            rows.append(Self.decodeEventRow(stmt))
        }
        return rows
    }

    func listKeyframes(date: String? = nil, limit: Int = 100) -> [ChronicleKeyframeRow] {
        guard let db else { return [] }
        let safeLimit = max(1, min(1000, limit))
        let hasDate = (date?.trimmingCharacters(in: .whitespaces).isEmpty == false)
        let sql = """
        SELECT id, ts, day, trigger_kind, rel_path, width, height, byte_size, active_app, active_title, meta_json
        FROM keyframes
        \(hasDate ? "WHERE day = ?" : "")
        ORDER BY ts DESC
        LIMIT ?;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        if hasDate, let date {
            Self.bindText(stmt, 1, date.trimmingCharacters(in: .whitespaces))
            sqlite3_bind_int(stmt, 2, Int32(safeLimit))
        } else {
            sqlite3_bind_int(stmt, 1, Int32(safeLimit))
        }
        var out: [ChronicleKeyframeRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(ChronicleKeyframeRow(
                id: sqlite3_column_int64(stmt, 0),
                ts: sqlite3_column_double(stmt, 1),
                day: Self.columnText(stmt, 2),
                triggerKind: Self.columnText(stmt, 3),
                relPath: Self.columnText(stmt, 4),
                width: Int(sqlite3_column_int(stmt, 5)),
                height: Int(sqlite3_column_int(stmt, 6)),
                byteSize: Int(sqlite3_column_int(stmt, 7)),
                activeApp: Self.columnText(stmt, 8),
                activeTitle: Self.columnText(stmt, 9),
                metadataJSON: Self.columnText(stmt, 10)
            ))
        }
        return out
    }

    func export(days: Int = 7, format: ChronicleExportFormat = .jsonl) -> String {
        guard let db else { return "" }
        let cutoff = Self.cutoffTimestamp(days: days)
        let sql = """
        SELECT id, ts, day, domain, kind, app_bundle, app_name, title, body_text, duration_s, meta_json
        FROM events
        WHERE ts >= ?
        ORDER BY ts ASC
        LIMIT 5000;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return "" }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, cutoff)
        var rows: [ChronicleEventRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            rows.append(Self.decodeEventRow(stmt))
        }

        switch format {
        case .jsonl:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return rows.compactMap { row in
                (try? encoder.encode(row)).flatMap { String(data: $0, encoding: .utf8) }
            }.joined(separator: "\n")

        case .markdown:
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime]
            var grouped: [String: [ChronicleEventRow]] = [:]
            for r in rows { grouped[r.day, default: []].append(r) }
            var lines: [String] = ["# Mokuku Chronicle Export (\(days)d)", ""]
            for day in grouped.keys.sorted(by: >) {
                lines.append("## \(day)")
                for r in grouped[day] ?? [] {
                    let t = iso.string(from: Date(timeIntervalSince1970: r.ts))
                    let dur = r.durationSeconds > 0 ? " (\(Int(r.durationSeconds.rounded()))s)" : ""
                    let detail = [r.appName, r.title, r.bodyText].filter { !$0.isEmpty }.joined(separator: " · ")
                    lines.append("- `\(t)` **[\(r.domain)/\(r.kind)]** \(detail)\(dur)")
                }
                lines.append("")
            }
            return lines.joined(separator: "\n")
        }
    }

    // MARK: - 维护与清理

    @discardableResult
    func pruneOldKeyframes(retentionDays: Int, now: Date = Date()) -> Int {
        guard !readOnly, let db else { return 0 }
        let safeDays = max(1, retentionDays)
        let cutoff = now.timeIntervalSince1970 - Double(safeDays) * 86_400.0
        var relPaths: [String] = []
        var selectStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT rel_path FROM keyframes WHERE ts < ?;", -1, &selectStmt, nil) == SQLITE_OK, let selectStmt {
            sqlite3_bind_double(selectStmt, 1, cutoff)
            while sqlite3_step(selectStmt) == SQLITE_ROW {
                relPaths.append(Self.columnText(selectStmt, 0))
            }
            sqlite3_finalize(selectStmt)
        }
        guard !relPaths.isEmpty else { return 0 }
        let fm = FileManager.default
        for rel in relPaths {
            let fileURL = blobsDirectoryURL.appendingPathComponent(rel)
            try? fm.removeItem(at: fileURL)
        }
        var delStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM keyframes WHERE ts < ?;", -1, &delStmt, nil) == SQLITE_OK, let delStmt {
            sqlite3_bind_double(delStmt, 1, cutoff)
            _ = sqlite3_step(delStmt)
            sqlite3_finalize(delStmt)
        }
        return relPaths.count
    }

    func clearDay(_ day: String) {
        guard !readOnly, let db else { return }
        let cleanDay = day.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanDay.isEmpty else { return }
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM events WHERE day = ?;", -1, &stmt, nil) == SQLITE_OK, let stmt {
            Self.bindText(stmt, 1, cleanDay)
            _ = sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }
        if sqlite3_prepare_v2(db, "DELETE FROM keyframes WHERE day = ?;", -1, &stmt, nil) == SQLITE_OK, let stmt {
            Self.bindText(stmt, 1, cleanDay)
            _ = sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }
        try? FileManager.default.removeItem(at: blobsDirectoryURL.appendingPathComponent(cleanDay, isDirectory: true))
    }

    func clearAll() {
        guard !readOnly, let db else { return }
        sqlite3_exec(db, "DELETE FROM events; DELETE FROM keyframes; VACUUM;", nil, nil, nil)
        try? FileManager.default.removeItem(at: blobsDirectoryURL)
    }

    // MARK: - V2.6 L5 去重与每日 ~2KB 切片蒸馏

    func existingOutputKeys(since: Double) -> Set<String> {
        guard let db else { return [] }
        var keys: Set<String> = []
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT meta_json FROM events WHERE domain = 'output' AND ts >= ?;", -1, &stmt, nil) == SQLITE_OK, let stmt {
            sqlite3_bind_double(stmt, 1, since)
            while sqlite3_step(stmt) == SQLITE_ROW {
                let raw = Self.columnText(stmt, 0)
                if let data = raw.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let key = obj["key"] as? String, !key.isEmpty {
                    keys.insert(key)
                }
            }
            sqlite3_finalize(stmt)
        }
        return keys
    }

    func buildDailyDigestInput(day: String) -> ChronicleDigestInput {
        guard let db else { return ChronicleDigestInput(day: day) }

        var totalEvents = 0
        var postureSamples = 0
        var seatedSum = 0.0
        var strainSec = 0.0
        var rolls: [Double] = []
        var shoulders: [Double] = []
        var keystrokes = 0
        var backspaces = 0
        var clicks = 0
        var scrolls = 0
        var secureBlocked = 0
        var utteranceCount = 0
        var clipboardCount = 0
        var highlights: [String] = []
        var seenHighlights: Set<String> = []
        var appStats: [String: (seconds: Double, count: Int)] = [:]
        var commits: [ChronicleDigestInput.GitCommitItem] = []
        var sessions: [ChronicleDigestInput.AISessionItem] = []
        var seenCommits: Set<String> = []
        var seenSessions: Set<String> = []

        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(
            db,
            "SELECT domain, kind, app_name, title, body_text, duration_s, meta_json FROM events WHERE day = ? ORDER BY ts DESC;",
            -1,
            &stmt,
            nil
        ) == SQLITE_OK, let stmt {
            Self.bindText(stmt, 1, day)
            while sqlite3_step(stmt) == SQLITE_ROW {
                totalEvents += 1
                let domain = Self.columnText(stmt, 0)
                let kind = Self.columnText(stmt, 1)
                let appName = Self.columnText(stmt, 2)
                let title = Self.columnText(stmt, 3)
                let bodyText = Self.columnText(stmt, 4)
                let duration = sqlite3_column_double(stmt, 5)
                let metaRaw = Self.columnText(stmt, 6)
                let meta = metaRaw.data(using: .utf8)
                    .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }

                switch domain {
                case "body":
                    if kind == "body_state" {
                        postureSamples += 1
                        let legacy = ChronicleDigestBuilder.parseLegacyBodyMetrics(from: bodyText)
                        if let v = (meta?["seatedRatio"] as? NSNumber)?.doubleValue { seatedSum += v }
                        if let v = (meta?["strainSeconds"] as? NSNumber)?.doubleValue ?? legacy.strainSeconds { strainSec += v }
                        if let v = (meta?["rollMedianDeg"] as? NSNumber)?.doubleValue ?? legacy.roll { rolls.append(v) }
                        if let v = (meta?["shoulderMedianDeg"] as? NSNumber)?.doubleValue ?? legacy.shoulder { shoulders.append(v) }
                    }
                case "attention":
                    let cleanApp = appName.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleanApp.isEmpty {
                        var cur = appStats[cleanApp] ?? (0, 0)
                        cur.seconds += max(0, duration)
                        cur.count += 1
                        appStats[cleanApp] = cur
                    }
                case "input":
                    if kind == "rhythm" || kind == "rhythm_30s" {
                        keystrokes += (meta?["keystrokes"] as? NSNumber)?.intValue ?? 0
                        backspaces += (meta?["backspaces"] as? NSNumber)?.intValue ?? 0
                        clicks += (meta?["mouseClicks"] as? NSNumber)?.intValue ?? 0
                        scrolls += (meta?["scrollEvents"] as? NSNumber)?.intValue ?? 0
                        secureBlocked += (meta?["secureBlockedEvents"] as? NSNumber)?.intValue ?? 0
                    } else if kind == "utterance" {
                        utteranceCount += 1
                        let candidate = (bodyText.isEmpty ? title : bodyText)
                            .replacingOccurrences(of: "\n", with: " ")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        if highlights.count < 6 && ChronicleDigestBuilder.isMeaningfulHighlight(candidate) {
                            let short = String(candidate.prefix(48))
                            if seenHighlights.insert(short.lowercased()).inserted {
                                highlights.append(short)
                            }
                        }
                    } else if kind.hasPrefix("clipboard") {
                        clipboardCount += 1
                        let isTextClip = kind == "clipboard_text" || (kind == "clipboard_copy" && title == "剪贴板文本")
                        if isTextClip && highlights.count < 6 {
                            let candidate = (bodyText.isEmpty ? title : bodyText)
                                .replacingOccurrences(of: "\n", with: " ")
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                            if ChronicleDigestBuilder.isMeaningfulHighlight(candidate) {
                                let short = String(candidate.prefix(48))
                                if seenHighlights.insert(short.lowercased()).inserted {
                                    highlights.append(short)
                                }
                            }
                        }
                    }
                case "output":
                    if kind == "git_commit" {
                        let repo = (meta?["repo"] as? String) ?? (bodyText.isEmpty ? appName : bodyText)
                        let hash = (meta?["hash"] as? String) ?? ""
                        let dedupKey = hash.isEmpty ? title.lowercased() : hash.lowercased()
                        if seenCommits.insert(dedupKey).inserted {
                            commits.append(.init(repo: repo, subject: title, shortHash: hash))
                        }
                    } else if kind == "ai_session" {
                        guard !ChronicleDigestBuilder.isNoiseAISessionTitle(title) else { continue }
                        let src = (meta?["source"] as? String) ?? appName
                        let dedupKey = "\(src.lowercased())|\(title.lowercased())"
                        if seenSessions.insert(dedupKey).inserted {
                            sessions.append(.init(source: src, title: title))
                        }
                    }
                default:
                    break
                }
            }
            sqlite3_finalize(stmt)
        }

        var totalKeyframes = 0
        var kfStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM keyframes WHERE day = ?;", -1, &kfStmt, nil) == SQLITE_OK, let kfStmt {
            Self.bindText(kfStmt, 1, day)
            if sqlite3_step(kfStmt) == SQLITE_ROW {
                totalKeyframes = Int(sqlite3_column_int(kfStmt, 0))
            }
            sqlite3_finalize(kfStmt)
        }

        let topApps = appStats
            .map { ChronicleDigestInput.AppDuration(appName: $0.key, minutes: $0.value.seconds / 60.0, eventCount: $0.value.count) }
            .sorted { a, b in
                if abs(a.minutes - b.minutes) > 0.1 { return a.minutes > b.minutes }
                return a.eventCount > b.eventCount
            }

        func median(_ values: [Double]) -> Double? {
            guard !values.isEmpty else { return nil }
            let sorted = values.sorted()
            let mid = sorted.count / 2
            return sorted.count.isMultiple(of: 2) ? (sorted[mid - 1] + sorted[mid]) * 0.5 : sorted[mid]
        }

        return ChronicleDigestInput(
            day: day,
            totalEvents: totalEvents,
            totalKeyframes: totalKeyframes,
            postureSamples: postureSamples,
            seatedRatio: postureSamples > 0 ? seatedSum / Double(postureSamples) : nil,
            strainMinutes: strainSec / 60.0,
            medianHeadRollDeg: median(rolls),
            medianShoulderTiltDeg: median(shoulders),
            keystrokes: keystrokes,
            backspaces: backspaces,
            mouseClicks: clicks,
            scrollEvents: scrolls,
            secureBlockedEvents: secureBlocked,
            utteranceCount: utteranceCount,
            clipboardCount: clipboardCount,
            highlights: highlights,
            topApps: Array(topApps.prefix(12)),
            gitCommits: Array(commits.prefix(20)),
            aiSessions: Array(sessions.prefix(12))
        )
    }

    func renderDailyDigest(day: String) -> String {
        ChronicleDigestBuilder.buildMarkdown(buildDailyDigestInput(day: day), maxBytes: 2400)
    }

    @discardableResult
    func writeDailyDigest(day: String, to directory: URL? = nil) -> URL? {
        guard !readOnly else { return nil }
        let dir = directory ?? databaseURL.deletingLastPathComponent()
            .appendingPathComponent("chronicle-digests", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let md = renderDailyDigest(day: day)
            let data = Data(md.utf8)
            let fileURL = dir.appendingPathComponent("\(day).md", isDirectory: false)
            try Self.writeFileAtomically(data, to: fileURL)
            // 同步更新固定路径 latest.md，方便本地 AI Agent 直接消费最新一日切片
            let latestURL = dir.appendingPathComponent("latest.md", isDirectory: false)
            try Self.writeFileAtomically(data, to: latestURL)
            return fileURL
        } catch {
            return nil
        }
    }

    // MARK: - SQLite 底层助手

    private static func openWritable(url: URL) -> OpaquePointer? {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close(handle) }
            return nil
        }
        sqlite3_busy_timeout(db, 5000)

        let schema = """
        PRAGMA journal_mode = WAL;
        PRAGMA synchronous = NORMAL;
        CREATE TABLE IF NOT EXISTS events (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            ts REAL NOT NULL,
            day TEXT NOT NULL,
            domain TEXT NOT NULL,
            kind TEXT NOT NULL,
            app_bundle TEXT NOT NULL DEFAULT '',
            app_name TEXT NOT NULL DEFAULT '',
            title TEXT NOT NULL DEFAULT '',
            body_text TEXT NOT NULL DEFAULT '',
            duration_s REAL NOT NULL DEFAULT 0,
            meta_json TEXT NOT NULL DEFAULT '{}'
        );
        CREATE INDEX IF NOT EXISTS idx_events_day_domain_ts ON events(day, domain, ts DESC);
        CREATE INDEX IF NOT EXISTS idx_events_ts ON events(ts DESC);

        CREATE VIRTUAL TABLE IF NOT EXISTS events_fts USING fts5(
            title, body_text, app_name, kind,
            content='events', content_rowid='id'
        );
        CREATE TRIGGER IF NOT EXISTS events_ai AFTER INSERT ON events BEGIN
            INSERT INTO events_fts(rowid, title, body_text, app_name, kind)
            VALUES (new.id, new.title, new.body_text, new.app_name, new.kind);
        END;
        CREATE TRIGGER IF NOT EXISTS events_ad AFTER DELETE ON events BEGIN
            INSERT INTO events_fts(events_fts, rowid, title, body_text, app_name, kind)
            VALUES('delete', old.id, old.title, old.body_text, old.app_name, old.kind);
        END;

        CREATE TABLE IF NOT EXISTS keyframes (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            ts REAL NOT NULL,
            day TEXT NOT NULL,
            trigger_kind TEXT NOT NULL,
            rel_path TEXT NOT NULL,
            width INTEGER NOT NULL,
            height INTEGER NOT NULL,
            byte_size INTEGER NOT NULL,
            active_app TEXT NOT NULL DEFAULT '',
            active_title TEXT NOT NULL DEFAULT '',
            meta_json TEXT NOT NULL DEFAULT '{}'
        );
        CREATE INDEX IF NOT EXISTS idx_keyframes_day_ts ON keyframes(day, ts DESC);
        """
        sqlite3_exec(db, schema, nil, nil, nil)
        Self.restrictPermissions(url)
        return db
    }

    private static func openReadOnly(url: URL) -> OpaquePointer? {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close(handle) }
            return nil
        }
        sqlite3_busy_timeout(db, 3000)
        return db
    }

    private static func restrictPermissions(_ url: URL) {
        let fm = FileManager.default
        for suffix in ["", "-wal", "-shm"] {
            let path = url.path + suffix
            if fm.fileExists(atPath: path) {
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
            }
        }
    }

    private static func writeFileAtomically(_ data: Data, to url: URL) throws {
        let tmpURL = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        let fd = open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw NSError(domain: "ChronicleStore", code: 1) }
        var ok = false
        defer { if !ok { unlink(tmpURL.path) } }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        guard Darwin.rename(tmpURL.path, url.path) == 0 else { throw NSError(domain: "ChronicleStore", code: 2) }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        ok = true
    }

    private static func bindText(_ stmt: OpaquePointer, _ index: Int32, _ value: String) {
        sqlite3_bind_text(stmt, index, value, -1, chronicleSQLiteTransient)
    }

    private static func columnText(_ stmt: OpaquePointer, _ index: Int32) -> String {
        guard let ptr = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: ptr)
    }

    private static func decodeEventRow(_ stmt: OpaquePointer) -> ChronicleEventRow {
        ChronicleEventRow(
            id: sqlite3_column_int64(stmt, 0),
            ts: sqlite3_column_double(stmt, 1),
            day: columnText(stmt, 2),
            domain: columnText(stmt, 3),
            kind: columnText(stmt, 4),
            appBundle: columnText(stmt, 5),
            appName: columnText(stmt, 6),
            title: columnText(stmt, 7),
            bodyText: columnText(stmt, 8),
            durationSeconds: sqlite3_column_double(stmt, 9),
            metadataJSON: columnText(stmt, 10)
        )
    }

    private static func cutoffTimestamp(days: Int) -> Double {
        let safeDays = max(1, days)
        return Date().timeIntervalSince1970 - Double(safeDays) * 86_400.0
    }

    private static func fileSize(_ url: URL) -> Int64 {
        let fm = FileManager.default
        var total: Int64 = 0
        for suffix in ["", "-wal", "-shm"] {
            if let attrs = try? fm.attributesOfItem(atPath: url.path + suffix),
               let size = attrs[.size] as? NSNumber {
                total += size.int64Value
            }
        }
        return total
    }

    private static func directorySize(_ url: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    // MARK: - 离线确定性自检

    static func check() async -> Bool {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("mokuku-chronicle-check-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempDir) }
        let dbURL = tempDir.appendingPathComponent("chronicle.db")
        let blobsURL = tempDir.appendingPathComponent("chronicle-blobs", isDirectory: true)
        let store = ChronicleStore(databaseURL: dbURL, blobsDirectoryURL: blobsURL)
        let now = Date()

        // 1. 文件权限 0o600
        guard let attrs = try? fm.attributesOfItem(atPath: dbURL.path),
              let mode = attrs[.posixPermissions] as? NSNumber,
              (mode.intValue & 0o777) == 0o600 else {
            return false
        }

        // 2. 写入多域事件并验证敏感词拒收
        let id1 = await store.recordEvent(ChronicleIncomingEvent(
            timestamp: now.addingTimeInterval(-60),
            domain: "body",
            kind: "body_state",
            appBundle: "com.kojyufu.mokuku",
            appName: "Mokuku",
            title: "seated_roll_ok",
            bodyText: "roll=+1.2° luma=0.58",
            durationSeconds: 30
        ))
        let id2 = await store.recordEvent(ChronicleIncomingEvent(
            timestamp: now,
            domain: "attention",
            kind: "task_entered",
            appBundle: "com.apple.dt.Xcode",
            appName: "Xcode",
            title: "重构 ChronicleStore SQLite 引擎",
            bodyText: "mokuku-chronicle",
            durationSeconds: 120
        ))
        let sensitive = await store.recordEvent(ChronicleIncomingEvent(
            timestamp: now,
            domain: "attention",
            kind: "task_entered",
            appName: "Chrome",
            title: "Enter Password"
        ))
        // V2.5.0 L3 input 域写入 + 纵深 API Key 脱敏检查
        let inputID = await store.recordEvent(ChronicleIncomingEvent(
            timestamp: now,
            domain: "input",
            kind: "utterance",
            appBundle: "com.apple.Terminal",
            appName: "Terminal",
            title: "文本输入",
            bodyText: "配置 sk-proj-1234567890abcdefghijklmnop 并提交版本",
            durationSeconds: 3.2
        ))
        let ocrID = await store.recordEvent(ChronicleIncomingEvent(
            timestamp: now,
            domain: "input",
            kind: "clipboard_image_ocr",
            appName: "Preview",
            title: "截图 OCR",
            bodyText: "架构评审结论"
        ))
        guard id1 != nil, id2 != nil, sensitive == nil, inputID != nil, ocrID != nil else { return false }

        // 3. FTS5 英文 + 中文 LIKE 检索 + 脱敏校验
        let enHits = await store.search(query: "ChronicleStore", days: 7, limit: 10)
        let zhHits = await store.search(query: "引擎", days: 7, limit: 10)
        let ocrHits = await store.search(query: "架构评审", days: 7, limit: 10)
        let inputTimeline = await store.timeline(domain: "input", limit: 10)
        guard enHits.count == 1, zhHits.count == 1, ocrHits.count == 1,
              inputTimeline.contains(where: { $0.bodyText.contains("[REDACTED:API_KEY]") && !$0.bodyText.contains("sk-proj-1234567890") }) else {
            return false
        }

        // 4. 关键帧原子写入（0o600）与过期清理
        let fakeImg = Data(repeating: 0xAB, count: 128)
        let kfOld = await store.recordKeyframe(
            data: fakeImg, ext: "heic", width: 640, height: 360, triggerKind: "baseline_5m",
            timestamp: now.addingTimeInterval(-40 * 86_400)
        )
        let kfNew = await store.recordKeyframe(
            data: fakeImg, ext: "heic", width: 640, height: 360, triggerKind: "return_to_desk",
            activeApp: "Xcode", activeTitle: "重构中", timestamp: now
        )
        guard let kfOld, let kfNew else { return false }
        let newPath = blobsURL.appendingPathComponent(kfNew.relPath).path
        guard let kfAttrs = try? fm.attributesOfItem(atPath: newPath),
              let kfMode = kfAttrs[.posixPermissions] as? NSNumber,
              (kfMode.intValue & 0o777) == 0o600 else {
            return false
        }
        let pruned = await store.pruneOldKeyframes(retentionDays: 30, now: now)
        guard pruned == 1,
              !fm.fileExists(atPath: blobsURL.appendingPathComponent(kfOld.relPath).path),
              await store.listKeyframes().count == 1 else {
            return false
        }

        // 5. 只读实例查询与 JSONL/Markdown 导出
        let reader = ChronicleStore(databaseURL: dbURL, blobsDirectoryURL: blobsURL, readOnly: true)
        let st = await reader.stats(days: 7)
        guard st.totalEvents == 4,
              st.totalKeyframes == 1,
              st.eventsByDomain["body"] == 1,
              st.eventsByDomain["attention"] == 1,
              st.eventsByDomain["input"] == 2 else {
            return false
        }
        let jsonl = await reader.export(days: 7, format: .jsonl)
        let md = await reader.export(days: 7, format: .markdown)
        guard jsonl.components(separatedBy: "\n").count == 4,
              md.contains("# Mokuku Chronicle Export"),
              md.contains("ChronicleStore") else {
            return false
        }

        // 5.5 V2.6/V2.7 L5 去重键 + 每日 ~2KB Markdown 切片（含 rhythm_30s、历史 bodyText 回退、clipboard_copy 与拼音碎片过滤）
        let today = ChronicleStore.dayKey(for: now)
        let outID = await store.recordEvent(ChronicleIncomingEvent(
            timestamp: now,
            domain: "output",
            kind: "git_commit",
            appBundle: "com.apple.git",
            appName: "mokuku",
            title: "feat: ship v2.6 daily digest",
            bodyText: "mokuku",
            metadataJSON: "{\"key\":\"git:abc123\",\"hash\":\"abc1234567\",\"repo\":\"mokuku\"}"
        ))
        _ = await store.recordEvent(ChronicleIncomingEvent(
            timestamp: now,
            domain: "input",
            kind: "rhythm_30s",
            appName: "Mokuku",
            title: "keys=42 bs=3 clicks=5",
            metadataJSON: "{\"keystrokes\":42,\"backspaces\":3,\"mouseClicks\":5,\"scrollEvents\":2,\"secureBlockedEvents\":1}"
        ))
        _ = await store.recordEvent(ChronicleIncomingEvent(
            timestamp: now,
            domain: "body",
            kind: "body_state",
            appName: "Mokuku",
            title: "在座生理切片",
            bodyText: "seated=1.00 roll=-2.5° shoulder=+1.4° strain=30s",
            metadataJSON: "{\"samples\":6,\"seatedRatio\":1.0}"
        ))
        _ = await store.recordEvent(ChronicleIncomingEvent(
            timestamp: now,
            domain: "input",
            kind: "utterance",
            appName: "Antigravity",
            title: "文本输入",
            bodyText: "fansikan"
        ))
        _ = await store.recordEvent(ChronicleIncomingEvent(
            timestamp: now,
            domain: "input",
            kind: "utterance",
            appName: "Antigravity",
            title: "文本输入",
            bodyText: "把用户shu'j"
        ))
        _ = await store.recordEvent(ChronicleIncomingEvent(
            timestamp: now,
            domain: "output",
            kind: "ai_session",
            appName: "dsh",
            title: "dsh 会话 · cache"
        ))
        _ = await store.recordEvent(ChronicleIncomingEvent(
            timestamp: now,
            domain: "output",
            kind: "ai_session",
            appName: "antigravity",
            title: "antigravity 会话 · tempmediaStorage"
        ))
        _ = await store.recordEvent(ChronicleIncomingEvent(
            timestamp: now,
            domain: "input",
            kind: "clipboard_copy",
            appName: "Xcode",
            title: "剪贴板文本",
            bodyText: "自适应视觉变频调度器验证完成"
        ))
        guard outID != nil else { return false }
        let seenOut = await store.existingOutputKeys(since: now.timeIntervalSince1970 - 3600)
        guard seenOut.contains("git:abc123") else { return false }
        let digestDir = tempDir.appendingPathComponent("digests", isDirectory: true)
        let expectedRollMed = String(format: "%+.1f°", (1.2 - 2.5) * 0.5)
        guard let digestURL = await store.writeDailyDigest(day: today, to: digestDir),
              let digestText = try? String(contentsOf: digestURL, encoding: .utf8),
              let latestText = try? String(contentsOf: digestDir.appendingPathComponent("latest.md"), encoding: .utf8),
              digestText == latestText,
              digestText.contains("feat: ship v2.6 daily digest"),
              digestText.contains("击键: 42"),
              digestText.contains(expectedRollMed),
              digestText.contains("+1.4°"),
              digestText.contains("0.5 分钟"),
              digestText.contains("自适应视觉变频调度器验证完成"),
              !digestText.contains("fansikan"),
              !digestText.contains("把用户shu'j"),
              !digestText.contains("cache"),
              !digestText.contains("tempmediaStorage"),
              digestText.utf8.count <= 2400,
              let dAttrs = try? fm.attributesOfItem(atPath: digestURL.path),
              let dMode = dAttrs[.posixPermissions] as? NSNumber,
              (dMode.intValue & 0o777) == 0o600 else {
            return false
        }

        // 6. clearAll 彻底清空
        await store.clearAll()
        let cleared = await store.stats(days: 7)
        guard cleared.totalEvents == 0, cleared.totalKeyframes == 0 else { return false }

        return true
    }
}
