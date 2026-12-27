import Foundation

/// 采用 AX / Quartz 左上角坐标系的矩形（主屏顶边 `y = 0`，向下递增）。
public struct ScreenRect: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var minX: Double { x }
    public var minY: Double { y }
    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
    public var midX: Double { x + width * 0.5 }
    public var midY: Double { y + height * 0.5 }

    public func intersectionArea(with other: ScreenRect) -> Double {
        let ix = max(0, min(maxX, other.maxX) - max(minX, other.minX))
        let iy = max(0, min(maxY, other.maxY) - max(minY, other.minY))
        return ix * iy
    }

    public func approximatelyEquals(_ other: ScreenRect, tolerance: Double) -> Bool {
        abs(x - other.x) <= tolerance
            && abs(y - other.y) <= tolerance
            && abs(width - other.width) <= tolerance
            && abs(height - other.height) <= tolerance
    }

    public static func appKitToAX(x: Double, y: Double, width: Double, height: Double, primaryHeight: Double) -> ScreenRect {
        ScreenRect(x: x, y: primaryHeight - (y + height), width: width, height: height)
    }

    public static func axToAppKit(_ rect: ScreenRect, primaryHeight: Double) -> (x: Double, y: Double, width: Double, height: Double) {
        (x: rect.x, y: primaryHeight - (rect.y + rect.height), width: rect.width, height: rect.height)
    }
}

/// 显示器几何信息（均已换算为 AX / Quartz 左上角坐标系）。
public struct DisplayGeometry: Equatable, Sendable {
    public var id: String
    public var name: String
    public var frame: ScreenRect
    public var visibleFrame: ScreenRect

    public init(id: String, name: String, frame: ScreenRect, visibleFrame: ScreenRect) {
        self.id = id
        self.name = name
        self.frame = frame
        self.visibleFrame = visibleFrame
    }
}

/// 窗口缩放与跨屏操作类型。
public enum WindowTileAction: String, Codable, CaseIterable, Sendable {
    case leftCycle
    case rightCycle
    case maximize
    case reasonableSize
    case center
    case nextDisplay
    case previousDisplay
    case undo
}

public struct WindowTileResult: Equatable, Sendable {
    public var frame: ScreenRect
    public var label: String

    public init(frame: ScreenRect, label: String) {
        self.frame = frame
        self.label = label
    }
}

/// 纯函数窗口排版与跨屏计算引擎。
public enum WindowTilingMath {
    public static let cycleFractions: [Double] = [0.5, 2.0 / 3.0, 1.0 / 3.0]
    public static let cycleLabels: [String] = ["1/2", "2/3", "1/3"]
    public static let matchTolerance: Double = 14.0

    public static func sortedDisplays(_ displays: [DisplayGeometry]) -> [DisplayGeometry] {
        displays.sorted {
            if abs($0.frame.x - $1.frame.x) > 1 { return $0.frame.x < $1.frame.x }
            if abs($0.frame.y - $1.frame.y) > 1 { return $0.frame.y < $1.frame.y }
            return $0.id < $1.id
        }
    }

    public static func displayContaining(_ window: ScreenRect, in displays: [DisplayGeometry]) -> DisplayGeometry? {
        guard !displays.isEmpty else { return nil }
        let sorted = displays
        if let best = sorted.max(by: {
            let a = window.intersectionArea(with: $0.frame)
            let b = window.intersectionArea(with: $1.frame)
            return a < b
        }), window.intersectionArea(with: best.frame) > 0 {
            return best
        }
        return sorted.min { a, b in
            let da = hypot(window.midX - a.frame.midX, window.midY - a.frame.midY)
            let db = hypot(window.midX - b.frame.midX, window.midY - b.frame.midY)
            return da < db
        }
    }

    public static func targetFrame(for action: WindowTileAction, current: ScreenRect, displays: [DisplayGeometry]) -> WindowTileResult? {
        guard let source = displayContaining(current, in: displays) else { return nil }
        let visible = source.visibleFrame

        switch action {
        case .undo:
            return nil

        case .leftCycle:
            let nextIndex = nextCycleIndex(current: current, visible: visible, side: .left)
            let frac = cycleFractions[nextIndex]
            let w = (visible.width * frac).rounded()
            let rect = ScreenRect(x: visible.x.rounded(), y: visible.y.rounded(), width: w, height: visible.height.rounded())
            return WindowTileResult(frame: rect, label: "左 \(cycleLabels[nextIndex])")

        case .rightCycle:
            let nextIndex = nextCycleIndex(current: current, visible: visible, side: .right)
            let frac = cycleFractions[nextIndex]
            let w = (visible.width * frac).rounded()
            let x = (visible.maxX - w).rounded()
            let rect = ScreenRect(x: x, y: visible.y.rounded(), width: w, height: visible.height.rounded())
            return WindowTileResult(frame: rect, label: "右 \(cycleLabels[nextIndex])")

        case .maximize:
            let rect = ScreenRect(
                x: visible.x.rounded(),
                y: visible.y.rounded(),
                width: visible.width.rounded(),
                height: visible.height.rounded()
            )
            return WindowTileResult(frame: rect, label: "最大化")

        case .reasonableSize:
            let targetW = min(max(visible.width * 0.72, 900), min(1360, visible.width)).rounded()
            let targetH = min(max(visible.height * 0.84, 620), min(920, visible.height)).rounded()
            let x = (visible.x + (visible.width - targetW) * 0.5).rounded()
            let y = (visible.y + (visible.height - targetH) * 0.5).rounded()
            return WindowTileResult(frame: ScreenRect(x: x, y: y, width: targetW, height: targetH), label: "合理大小")

        case .center:
            let w = min(current.width, visible.width).rounded()
            let h = min(current.height, visible.height).rounded()
            let x = (visible.x + (visible.width - w) * 0.5).rounded()
            let y = (visible.y + (visible.height - h) * 0.5).rounded()
            return WindowTileResult(frame: ScreenRect(x: x, y: y, width: w, height: h), label: "居中")

        case .nextDisplay, .previousDisplay:
            let ordered = sortedDisplays(displays)
            guard ordered.count >= 2,
                  let idx = ordered.firstIndex(where: { $0.id == source.id }) else { return nil }
            let delta = action == .nextDisplay ? 1 : -1
            let targetIndex = (idx + delta + ordered.count) % ordered.count
            let target = ordered[targetIndex]
            let dest = target.visibleFrame

            // 接近最大化时，跨屏后直接铺满目标屏可用区。
            if current.approximatelyEquals(visible, tolerance: matchTolerance) {
                let rect = ScreenRect(
                    x: dest.x.rounded(),
                    y: dest.y.rounded(),
                    width: dest.width.rounded(),
                    height: dest.height.rounded()
                )
                return WindowTileResult(frame: rect, label: "移至 \(target.name)")
            }

            let srcW = max(1, visible.width)
            let srcH = max(1, visible.height)
            let relW = max(0.15, min(1.0, current.width / srcW))
            let relH = max(0.15, min(1.0, current.height / srcH))
            let targetW = min(dest.width, (dest.width * relW).rounded())
            let targetH = min(dest.height, (dest.height * relH).rounded())

            let slackSrcX = visible.width - current.width
            let slackSrcY = visible.height - current.height
            let normX = slackSrcX > 1 ? max(0, min(1, (current.x - visible.x) / slackSrcX)) : 0.5
            let normY = slackSrcY > 1 ? max(0, min(1, (current.y - visible.y) / slackSrcY)) : 0.5

            let rawX = dest.x + (dest.width - targetW) * normX
            let rawY = dest.y + (dest.height - targetH) * normY
            let clampedX = max(dest.x, min(dest.maxX - targetW, rawX)).rounded()
            let clampedY = max(dest.y, min(dest.maxY - targetH, rawY)).rounded()

            return WindowTileResult(
                frame: ScreenRect(x: clampedX, y: clampedY, width: targetW, height: targetH),
                label: "移至 \(target.name)"
            )
        }
    }

    private enum Side { case left, right }

    private static func nextCycleIndex(current: ScreenRect, visible: ScreenRect, side: Side) -> Int {
        for (index, frac) in cycleFractions.enumerated() {
            let w = (visible.width * frac).rounded()
            let x = side == .left ? visible.x.rounded() : (visible.maxX - w).rounded()
            let candidate = ScreenRect(x: x, y: visible.y.rounded(), width: w, height: visible.height.rounded())
            if current.approximatelyEquals(candidate, tolerance: matchTolerance) {
                return (index + 1) % cycleFractions.count
            }
        }
        return 0
    }
}

/// 每个窗口独立的历史布局撤销栈（每窗最多 10 层，自动去重）。
public struct WindowUndoHistory: Sendable {
    public let maxDepth: Int
    private var stacks: [String: [ScreenRect]] = [:]

    public init(maxDepth: Int = 10) {
        self.maxDepth = max(1, maxDepth)
    }

    public mutating func record(windowKey: String, frame: ScreenRect, dedupTolerance: Double = 4.0) {
        var stack = stacks[windowKey] ?? []
        if let last = stack.last, last.approximatelyEquals(frame, tolerance: dedupTolerance) {
            return
        }
        stack.append(frame)
        if stack.count > maxDepth {
            stack.removeFirst(stack.count - maxDepth)
        }
        stacks[windowKey] = stack
    }

    public mutating func pop(windowKey: String) -> ScreenRect? {
        guard var stack = stacks[windowKey], !stack.isEmpty else { return nil }
        let frame = stack.removeLast()
        if stack.isEmpty {
            stacks.removeValue(forKey: windowKey)
        } else {
            stacks[windowKey] = stack
        }
        return frame
    }

    public mutating func clear() {
        stacks.removeAll()
    }

    public func depth(for windowKey: String) -> Int {
        stacks[windowKey]?.count ?? 0
    }
}
