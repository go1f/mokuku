import Foundation
import CoreGraphics

public enum PetPlacement {
    public static let companionSize = CGSize(width: 104 * 0.6, height: 174 * 0.6)
    public static func headCenter(in cat: CGRect) -> CGPoint {
        CGPoint(x: cat.midX, y: cat.minY + cat.height * 0.68)
    }
    /// Tail stays within its own small window; its centre ray targets the head.
    public static func tailTip(body: CGRect, bounds: CGRect, target: CGPoint) -> CGPoint {
        let dx = target.x-body.midX, dy = target.y-body.midY
        let distance = hypot(dx,dy)
        guard distance > 0.001 else { return CGPoint(x: body.midX,y: bounds.minY+2) }
        let ux = dx/distance, uy = dy/distance
        let tx = abs(ux) < 0.0001 ? CGFloat.infinity : (bounds.width/2-2)/abs(ux)
        let ty = abs(uy) < 0.0001 ? CGFloat.infinity : (bounds.height/2-2)/abs(uy)
        let length = min(tx,ty)
        return CGPoint(x: body.midX+ux*length,y: body.midY+uy*length)
    }
    public static func clamp(_ rect: CGRect, to area: CGRect) -> CGRect {
        CGRect(x: min(max(rect.minX,area.minX), max(area.minX,area.maxX-rect.width)),
            y: min(max(rect.minY,area.minY),max(area.minY,area.maxY-rect.height)), width: rect.width,height:rect.height)
    }
    /// Stable seeded choices distribute speech on all sides. Greedy collision scoring
    /// keeps bubbles near the cat while preferring readable, non-overlapping positions.
    public static func bubbles(around cat: CGRect, sizes: [CGSize], in area: CGRect, seed: Int, preferred: [CGRect?] = []) -> [CGRect] {
        var result: [CGRect] = []
        let head = headCenter(in: cat)
        let reserved = preferred.compactMap { $0 }.filter { area.contains($0) }
        for (index,size) in sizes.enumerated() {
            if index < preferred.count, let fixed = preferred[index], area.contains(fixed) { result.append(fixed); continue }
            var candidates = (0..<24).map { offset -> CGRect in
                let step = (offset + seed + index*5)%24
                let angle = Double(step)*Double.pi/12
                let dx = cos(angle)*(cat.width/2+size.width/2+12)
                let dy = sin(angle)*(cat.height/2+size.height/2+12)
                return clamp(CGRect(x:cat.midX+dx-size.width/2,y:cat.midY+dy-size.height/2,width:size.width,height:size.height),to:area)
            }
            // Place additional speech beside the head before considering farther rows.
            for x in [cat.maxX+10,cat.minX-size.width-10] {
                for dy in [-size.height*0.25,0,size.height*0.25] {
                    candidates.append(clamp(CGRect(x:x,y:head.y-size.height/2+dy,width:size.width,height:size.height),to:area))
                }
            }
            for slot in -4...4 {
                candidates.append(clamp(CGRect(x:head.x-size.width/2+Double(slot)*(size.width+8),y:cat.maxY+10,width:size.width,height:size.height),to:area))
                for x in [cat.maxX+10,cat.minX-size.width-10] {
                    candidates.append(clamp(CGRect(x:x,y:cat.midY-size.height/2+Double(slot)*(size.height+8),width:size.width,height:size.height),to:area))
                }
                for y in [cat.maxY+10,cat.minY-size.height-10] {
                    candidates.append(clamp(CGRect(x:cat.midX-size.width/2+Double(slot)*(size.width+8),y:y,width:size.width,height:size.height),to:area))
                }
            }
            func overlap(_ a: CGRect,_ b: CGRect) -> Double { let i = a.intersection(b); return i.isNull ? 0 : i.width*i.height }
            func cost(_ frame: CGRect) -> Double {
                let collisions = overlap(frame,cat)*10000 + result.reduce(0) { $0+overlap(frame.insetBy(dx:-4,dy:-4),$1)*10000 } + reserved.reduce(0) { $0+overlap(frame.insetBy(dx:-4,dy:-4),$1)*10000 }
                let distance = hypot(frame.midX-head.x,frame.midY-head.y)
                // Only the first bubble prefers the upper centre. Applying this penalty
                // to every bubble pushes later messages into distant rows above it.
                let upperPreference = index == 0 ? max(0,cat.maxY+10-frame.minY)*1.5 : max(0,head.y-frame.midY)*0.25
                return collisions + distance + upperPreference + abs(frame.midX-head.x)*0.15 + 8*sin(frame.midX*0.13+frame.midY*0.07+Double(seed))
            }
            if let best = candidates.min(by: { cost($0) < cost($1) }) { result.append(best) }
        }
        return result
    }
}

public struct ConnectedDisplayDescriptor: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var isBuiltIn: Bool

    public init(id: String, name: String, isBuiltIn: Bool) {
        self.id = id
        self.name = name
        self.isBuiltIn = isBuiltIn
    }
}

public struct StoredPetPlacement: Codable, Equatable, Sendable {
    public var screenID: String
    public var screenName: String
    public var x: Double
    public var y: Double
    public var edge: String?
    public var updatedAt: Double

    public init(screenID: String, screenName: String, x: Double, y: Double, edge: String?, updatedAt: Double) {
        self.screenID = screenID
        self.screenName = screenName
        self.x = min(1, max(0, x))
        self.y = min(1, max(0, y))
        self.edge = edge
        self.updatedAt = updatedAt
    }
}

/// 按显示器拓扑与屏幕身份分别记忆小灰猫位置，避免外接屏断开后在内置屏上的调整覆盖双屏/外接屏记忆。
public struct PetDisplayPlacementStore: Codable, Equatable, Sendable {
    private static let maxEntries = 32

    public var schemaVersion: Int = 1
    public var byTopology: [String: StoredPetPlacement] = [:]
    public var byScreenID: [String: StoredPetPlacement] = [:]
    public var byExternalName: [String: StoredPetPlacement] = [:]

    public init() {}

    public static func topologyKey(for displays: [ConnectedDisplayDescriptor]) -> String {
        displays.map(\.id).sorted().joined(separator: ",")
    }

    @discardableResult
    public mutating func seedLegacyIfNeeded(
        screenID: String?,
        x: Double?,
        y: Double?,
        edge: String?,
        connected: [ConnectedDisplayDescriptor],
        now: Double
    ) -> Bool {
        guard byTopology.isEmpty && byScreenID.isEmpty,
              let screenID, !screenID.isEmpty else {
            return false
        }
        let matched = connected.first(where: { $0.id == screenID })
        let placement = StoredPetPlacement(
            screenID: screenID,
            screenName: matched?.name ?? "",
            x: x ?? 0.85,
            y: y ?? 0.18,
            edge: edge,
            updatedAt: now
        )
        byScreenID[screenID] = placement
        if let matched {
            let topo = Self.topologyKey(for: connected)
            if !topo.isEmpty { byTopology[topo] = placement }
            if !matched.isBuiltIn && !matched.name.isEmpty {
                byExternalName[matched.name] = placement
            }
        }
        return true
    }

    public mutating func save(
        _ placement: StoredPetPlacement,
        isBuiltIn: Bool,
        connected: [ConnectedDisplayDescriptor]
    ) {
        let topo = Self.topologyKey(for: connected)
        if !topo.isEmpty {
            byTopology[topo] = placement
            Self.trim(&byTopology, maxCount: Self.maxEntries)
        }
        if !placement.screenID.isEmpty {
            byScreenID[placement.screenID] = placement
            Self.trim(&byScreenID, maxCount: Self.maxEntries)
        }
        if !isBuiltIn && !placement.screenName.isEmpty {
            byExternalName[placement.screenName] = placement
            Self.trim(&byExternalName, maxCount: Self.maxEntries)
        }
    }

    public func resolve(
        connected: [ConnectedDisplayDescriptor],
        preferredFallbackID: String?,
        legacyScreenID: String?,
        legacyX: Double?,
        legacyY: Double?,
        legacyEdge: String?
    ) -> (display: ConnectedDisplayDescriptor, x: Double, y: Double, edge: String?)? {
        guard !connected.isEmpty else { return nil }
        let topo = Self.topologyKey(for: connected)

        // 1. 精确命中当前连接屏幕拓扑（如「内置 + 公司外接屏」或「仅内置」）
        if let exact = byTopology[topo] {
            if let screen = connected.first(where: { $0.id == exact.screenID }) {
                return (screen, exact.x, exact.y, exact.edge)
            }
            if !exact.screenName.isEmpty,
               let screen = connected.first(where: { !$0.isBuiltIn && $0.name == exact.screenName }) {
                return (screen, exact.x, exact.y, exact.edge)
            }
        }

        // 2. 多屏模式下兼容换扩展坞/换端口导致硬件哈希变化：按外接屏名称回退匹配历史拓扑
        if connected.count > 1 {
            let externalByName = Dictionary(
                connected.filter { !$0.isBuiltIn && !$0.name.isEmpty }.map { ($0.name, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            let topoMatch = byTopology.values
                .filter { !$0.screenName.isEmpty && externalByName[$0.screenName] != nil }
                .max(by: { $0.updatedAt < $1.updatedAt })
            if let topoMatch, let screen = externalByName[topoMatch.screenName] {
                return (screen, topoMatch.x, topoMatch.y, topoMatch.edge)
            }
        }

        // 3. 当前已连接外接屏的单屏历史记录（取最近更新的一条，兼容旧版单屏迁移后接回外接屏）
        let externalCandidates: [(ConnectedDisplayDescriptor, StoredPetPlacement)] = connected
            .filter { !$0.isBuiltIn }
            .compactMap { desc in
                if let byID = byScreenID[desc.id] { return (desc, byID) }
                if !desc.name.isEmpty, let byName = byExternalName[desc.name] { return (desc, byName) }
                return nil
            }
        if let bestExt = externalCandidates.max(by: { $0.1.updatedAt < $1.1.updatedAt }) {
            return (bestExt.0, bestExt.1.x, bestExt.1.y, bestExt.1.edge)
        }

        // 4. 当前已连接内置屏的单屏历史记录
        if let builtIn = connected.first(where: { $0.isBuiltIn }),
           let stored = byScreenID[builtIn.id] {
            return (builtIn, stored.x, stored.y, stored.edge)
        }

        // 5. 兼容旧版全局键
        if let legacyScreenID,
           let legacyDisplay = connected.first(where: { $0.id == legacyScreenID }) {
            return (legacyDisplay, legacyX ?? 0.85, legacyY ?? 0.18, legacyEdge)
        }

        // 6. 最终回退主屏或首屏
        let fallback = preferredFallbackID.flatMap { id in connected.first(where: { $0.id == id }) } ?? connected[0]
        return (fallback, legacyX ?? 0.85, legacyY ?? 0.18, legacyEdge)
    }

    private static func trim(_ dict: inout [String: StoredPetPlacement], maxCount: Int) {
        guard dict.count > maxCount else { return }
        let keysToDrop = dict.sorted { $0.value.updatedAt < $1.value.updatedAt }
            .prefix(dict.count - maxCount)
            .map(\.key)
        for key in keysToDrop { dict.removeValue(forKey: key) }
    }
}
