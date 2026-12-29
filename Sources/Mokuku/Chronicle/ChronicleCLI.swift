import Foundation

/// 无 GUI 毫秒级只读 CLI 出口：通过 `Mokuku --chronicle <subcommand>` 或 `mokuku-chronicle <subcommand>` 调用。
enum ChronicleCLI {
    static func run(_ rawArgs: [String]) -> Never {
        let args = Array(rawArgs.drop(while: { $0 != "--chronicle" }).dropFirst())
        let command = args.first ?? "help"
        let rest = Array(args.dropFirst())

        if command == "help" || command == "--help" || command == "-h" {
            printHelp()
            exit(0)
        }

        let dbPath = optionValue("--db", in: rest)
        let dbURL = dbPath.map { URL(fileURLWithPath: $0) }
        let days = optionValue("--days", in: rest).flatMap(Int.init) ?? 7
        let limit = optionValue("--limit", in: rest).flatMap(Int.init) ?? 100
        let date = optionValue("--date", in: rest)
        let domain = optionValue("--domain", in: rest)
        let formatRaw = optionValue("--format", in: rest) ?? "jsonl"
        let format = ChronicleExportFormat(rawValue: formatRaw.lowercased()) ?? .jsonl

        let semaphore = DispatchSemaphore(value: 0)
        var output = ""
        var exitCode: Int32 = 0

        Task {
            let store = ChronicleStore(databaseURL: dbURL, readOnly: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]

            switch command {
            case "stats":
                let stats = await store.stats(days: days)
                output = (try? encoder.encode(stats)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"

            case "timeline":
                let rows = await store.timeline(date: date, domain: domain, limit: limit)
                output = (try? encoder.encode(rows)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"

            case "query":
                let needle = positionalArg(in: rest) ?? ""
                let rows = await store.search(query: needle, days: days, limit: limit)
                output = (try? encoder.encode(rows)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"

            case "keyframes":
                let rows = await store.listKeyframes(date: date, limit: limit)
                output = (try? encoder.encode(rows)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"

            case "export":
                output = await store.export(days: days, format: format)

            case "digest":
                let targetDay = date ?? ChronicleStore.dayKey(for: Date())
                let markdown = await store.renderDailyDigest(day: targetDay)
                if rawArgs.contains("--json") {
                    struct DigestReport: Encodable {
                        let day: String
                        let bytes: Int
                        let markdown: String
                    }
                    let report = DigestReport(day: targetDay, bytes: markdown.utf8.count, markdown: markdown)
                    output = (try? encoder.encode(report)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                } else {
                    output = markdown
                }

            case "usage":
                let cumulative = UsageTracker.loadCounts()
                let recentEvents = await store.timeline(domain: "ui_usage", limit: max(100, min(2000, limit)))
                let cutoff = Date().timeIntervalSince1970 - Double(max(1, days)) * 86_400.0
                var recentCounts: [String: Int] = [:]
                for row in recentEvents where row.ts >= cutoff {
                    recentCounts[row.kind, default: 0] += 1
                }
                struct RecentItem: Encodable { let action: String; let count: Int }
                struct UsageReport: Encodable {
                    let days: Int
                    let totalCumulative: Int
                    let cumulative: [UsageTracker.Entry]
                    let recentByAction: [RecentItem]
                }
                let report = UsageReport(
                    days: days,
                    totalCumulative: cumulative.reduce(0) { $0 + $1.count },
                    cumulative: cumulative,
                    recentByAction: recentCounts
                        .map { RecentItem(action: $0.key, count: $0.value) }
                        .sorted { $0.count != $1.count ? $0.count > $1.count : $0.action < $1.action }
                )
                output = (try? encoder.encode(report)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"

            default:
                output = "Unknown command: \(command). Run 'mokuku-chronicle help'."
                exitCode = 1
            }
            semaphore.signal()
        }

        semaphore.wait()
        if exitCode == 0 {
            print(output)
        } else {
            fputs(output + "\n", stderr)
        }
        exit(exitCode)
    }

    private static func optionValue(_ flag: String, in args: [String]) -> String? {
        guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
        return args[idx + 1]
    }

    private static func positionalArg(in args: [String]) -> String? {
        var skipNext = false
        for arg in args {
            if skipNext { skipNext = false; continue }
            if ["--db", "--days", "--limit", "--date", "--domain", "--format"].contains(arg) {
                skipNext = true
                continue
            }
            if arg.hasPrefix("--") { continue }
            return arg
        }
        return nil
    }

    private static func printHelp() {
        print("""
        mokuku-chronicle — Read-only AI query interface for Mokuku Chronicle (0o600 local SQLite + FTS5)

        Commands:
          stats [--days N] [--db PATH] [--json]
          timeline [--date YYYY-MM-DD] [--domain body|attention|input|output|lifecycle|ui_usage|custom] [--limit N] [--db PATH] [--json]
          query <text> [--days N] [--limit N] [--db PATH] [--json]
          keyframes [--date YYYY-MM-DD] [--limit N] [--db PATH] [--json]
          digest [--date YYYY-MM-DD] [--db PATH] [--json]
          export [--days N] [--format jsonl|markdown] [--db PATH]
          usage [--days N] [--db PATH] [--json]
          help
        """)
    }
}
