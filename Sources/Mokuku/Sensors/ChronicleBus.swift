import Foundation

/// 统一跨插件记忆事件：任意插件只需向宿主 `ChronicleBus` 发射结构化事件，由「录己」统一落盘。
struct ChronicleIncomingEvent: Equatable, Sendable {
    let timestamp: Date
    let domain: String
    let kind: String
    let appBundle: String
    let appName: String
    let title: String
    let bodyText: String
    let durationSeconds: Double
    let metadataJSON: String

    init(
        timestamp: Date = Date(),
        domain: String,
        kind: String,
        appBundle: String = "",
        appName: String = "",
        title: String = "",
        bodyText: String = "",
        durationSeconds: Double = 0,
        metadataJSON: String = "{}"
    ) {
        self.timestamp = timestamp
        self.domain = domain
        self.kind = kind
        self.appBundle = appBundle
        self.appName = appName
        self.title = title
        self.bodyText = bodyText
        self.durationSeconds = max(0, durationSeconds)
        self.metadataJSON = metadataJSON
    }
}

@MainActor
final class ChronicleBus {
    private var sinks: [String: @MainActor (ChronicleIncomingEvent) -> Void] = [:]

    func setSink(id: String, handler: (@MainActor (ChronicleIncomingEvent) -> Void)?) {
        if let handler {
            sinks[id] = handler
        } else {
            sinks.removeValue(forKey: id)
        }
    }

    func emit(_ event: ChronicleIncomingEvent) {
        guard !sinks.isEmpty else { return }
        let keys = sinks.keys.sorted()
        for key in keys {
            sinks[key]?(event)
        }
    }

    func shutdown() {
        sinks.removeAll()
    }
}
