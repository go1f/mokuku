import Foundation

/// 速度自适应 1€ 滤波器：静止时强抑抖动，大幅运动时自动拉高截止频率保持低延迟。
public struct OneEuroFilter: Sendable, Equatable {
    public let minCutoff: Double
    public let beta: Double
    public let dCutoff: Double
    public let period: Double?
    public let maxGapSeconds: Double

    private var lastTimestamp: Double?
    private var previousValue: Double?
    private var previousDerivative: Double = 0

    public init(
        minCutoff: Double = 1.0,
        beta: Double = 0.08,
        dCutoff: Double = 1.0,
        period: Double? = nil,
        maxGapSeconds: Double = 1.5
    ) {
        self.minCutoff = max(0.01, minCutoff)
        self.beta = max(0, beta)
        self.dCutoff = max(0.01, dCutoff)
        self.period = period
        self.maxGapSeconds = max(0.1, maxGapSeconds)
    }

    public mutating func reset() {
        lastTimestamp = nil
        previousValue = nil
        previousDerivative = 0
    }

    public mutating func filter(_ value: Double, at timestamp: Double) -> Double {
        guard value.isFinite, timestamp.isFinite else { return value }
        guard let prevTime = lastTimestamp, let prevVal = previousValue else {
            lastTimestamp = timestamp
            previousValue = wrapped(value)
            previousDerivative = 0
            return previousValue!
        }

        let dt = timestamp - prevTime
        if dt <= 0 || dt > maxGapSeconds {
            lastTimestamp = timestamp
            previousValue = wrapped(value)
            previousDerivative = 0
            return previousValue!
        }

        let delta = period.map { Geometry.wrapDegrees(value - prevVal, period: $0) } ?? (value - prevVal)
        let rawDerivative = delta / dt
        let ad = Self.alpha(cutoff: dCutoff, dt: dt)
        let edx = ad * rawDerivative + (1.0 - ad) * previousDerivative

        let cutoff = minCutoff + beta * abs(edx)
        let ax = Self.alpha(cutoff: cutoff, dt: dt)
        let filtered = wrapped(prevVal + ax * delta)

        lastTimestamp = timestamp
        previousValue = filtered
        previousDerivative = edx
        return filtered
    }

    private func wrapped(_ value: Double) -> Double {
        period.map { Geometry.wrapDegrees(value, period: $0) } ?? value
    }

    private static func alpha(cutoff: Double, dt: Double) -> Double {
        let tau = 1.0 / (2.0 * .pi * max(0.01, cutoff))
        return 1.0 / (1.0 + tau / dt)
    }
}

/// 头部（roll / yaw / pitch）与肩线角的四通道独立 1€ 平滑器。
public struct PoseSignalSmoother: Sendable {
    private var rollFilter = OneEuroFilter(minCutoff: 1.0, beta: 0.08, dCutoff: 1.0, period: 360)
    private var yawFilter = OneEuroFilter(minCutoff: 1.2, beta: 0.06, dCutoff: 1.0, period: 360)
    private var pitchFilter = OneEuroFilter(minCutoff: 1.2, beta: 0.06, dCutoff: 1.0, period: 360)
    private var shoulderFilter = OneEuroFilter(minCutoff: 0.8, beta: 0.05, dCutoff: 1.0, period: 180)

    public init() {}

    public mutating func reset() {
        rollFilter.reset()
        yawFilter.reset()
        pitchFilter.reset()
        shoulderFilter.reset()
    }

    public mutating func smoothFace(
        roll: Double?,
        yaw: Double?,
        pitch: Double?,
        at timestamp: Double
    ) -> (roll: Double?, yaw: Double?, pitch: Double?) {
        let smoothedRoll: Double?
        if let roll {
            smoothedRoll = rollFilter.filter(roll, at: timestamp)
        } else {
            rollFilter.reset()
            smoothedRoll = nil
        }

        let smoothedYaw: Double?
        if let yaw {
            smoothedYaw = yawFilter.filter(yaw, at: timestamp)
        } else {
            yawFilter.reset()
            smoothedYaw = nil
        }

        let smoothedPitch: Double?
        if let pitch {
            smoothedPitch = pitchFilter.filter(pitch, at: timestamp)
        } else {
            pitchFilter.reset()
            smoothedPitch = nil
        }

        return (smoothedRoll, smoothedYaw, smoothedPitch)
    }

    public mutating func smoothShoulder(_ angle: Double?, at timestamp: Double) -> Double? {
        guard let angle else {
            shoulderFilter.reset()
            return nil
        }
        return shoulderFilter.filter(angle, at: timestamp)
    }
}
