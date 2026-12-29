import Foundation

public struct AnalysisScheduler: Sendable {
    public let interval: Double
    private var deadline: Double?
    public init(hertz: Double = 6) { interval = 1 / hertz }
    public mutating func reset() { deadline = nil }
    public mutating func shouldProcess(at timestamp: Double) -> Bool {
        guard timestamp.isFinite else { return false }
        guard let due = deadline else { deadline = timestamp + interval; return true }
        guard timestamp + 0.000001 >= due else { return false }
        // Preserve phase when sampling 15 FPS at 6 Hz, rather than drifting to 5 Hz.
        deadline = timestamp - due > interval ? timestamp + interval : due + interval
        return true
    }
}

public enum VisionCadenceTier: String, Equatable, Sendable {
    case away
    case calm
    case active
}

public struct VisionCadenceRates: Equatable, Sendable {
    public let tier: VisionCadenceTier
    public let faceHertz: Double
    public let bodyHertz: Double
    public let allowAuxiliaryDetectors: Bool

    public init(tier: VisionCadenceTier, faceHertz: Double, bodyHertz: Double, allowAuxiliaryDetectors: Bool) {
        self.tier = tier
        self.faceHertz = faceHertz
        self.bodyHertz = bodyHertz
        self.allowAuxiliaryDetectors = allowAuxiliaryDetectors
    }
}

/// 三态自适应视觉变频调度器：离座降频停跑身体/手部，静坐良好姿态降频省电，运动/偏离瞬间满血响应。
public struct AdaptiveVisionCadence: Sendable, Equatable {
    public let awayGraceSeconds: Double
    public let activeHoldSeconds: Double

    public private(set) var tier: VisionCadenceTier = .active
    private var awaySince: Double?
    private var activeHoldUntil: Double = -.infinity

    public init(awayGraceSeconds: Double = 3.0, activeHoldSeconds: Double = 3.0) {
        self.awayGraceSeconds = max(0.5, awayGraceSeconds)
        self.activeHoldSeconds = max(0.5, activeHoldSeconds)
    }

    public mutating func reset() {
        tier = .active
        awaySince = nil
        activeHoldUntil = -.infinity
    }

    public mutating func evaluate(
        baseFaceHertz: Double,
        baseBodyHertz: Double,
        forceActive: Bool,
        oralEnabled: Bool,
        faceDetected: Bool,
        motionOrDeviation: Bool,
        at timestamp: Double
    ) -> VisionCadenceRates {
        let safeFace = max(0.5, baseFaceHertz)
        let safeBody = max(0.0, baseBodyHertz)

        if forceActive {
            awaySince = nil
            activeHoldUntil = timestamp + activeHoldSeconds
            tier = .active
            return VisionCadenceRates(
                tier: .active,
                faceHertz: safeFace,
                bodyHertz: safeBody,
                allowAuxiliaryDetectors: true
            )
        }

        if !faceDetected {
            if awaySince == nil { awaySince = timestamp }
            if let since = awaySince, timestamp - since + 0.000001 >= awayGraceSeconds {
                tier = .away
                return VisionCadenceRates(
                    tier: .away,
                    faceHertz: min(safeFace, 1.0),
                    bodyHertz: 0.0,
                    allowAuxiliaryDetectors: false
                )
            }
            return rates(for: tier, baseFace: safeFace, baseBody: safeBody, oralEnabled: oralEnabled)
        }

        let wasAway = (tier == .away)
        awaySince = nil
        if motionOrDeviation || wasAway {
            activeHoldUntil = timestamp + activeHoldSeconds
            tier = .active
        } else if timestamp < activeHoldUntil {
            tier = .active
        } else {
            tier = .calm
        }
        return rates(for: tier, baseFace: safeFace, baseBody: safeBody, oralEnabled: oralEnabled)
    }

    private func rates(
        for tier: VisionCadenceTier,
        baseFace: Double,
        baseBody: Double,
        oralEnabled: Bool
    ) -> VisionCadenceRates {
        switch tier {
        case .away:
            return VisionCadenceRates(
                tier: .away,
                faceHertz: min(baseFace, 1.0),
                bodyHertz: 0.0,
                allowAuxiliaryDetectors: false
            )
        case .calm:
            let calmFaceFloor = oralEnabled ? 3.0 : 2.0
            let calmFace = min(baseFace, max(calmFaceFloor, baseFace / 3.0))
            let calmBody = baseBody > 0 ? min(baseBody, max(1.25, baseBody * 0.45)) : 0.0
            return VisionCadenceRates(
                tier: .calm,
                faceHertz: calmFace,
                bodyHertz: calmBody,
                allowAuxiliaryDetectors: true
            )
        case .active:
            return VisionCadenceRates(
                tier: .active,
                faceHertz: baseFace,
                bodyHertz: baseBody,
                allowAuxiliaryDetectors: true
            )
        }
    }
}
