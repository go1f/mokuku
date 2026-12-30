import Foundation
import PostureCore

final class AdaptiveVisionChecks {
    func testOneEuroFilterSmoothingAndResponsiveness() {
        var filter = OneEuroFilter(minCutoff: 1.0, beta: 0.08, dCutoff: 1.0, period: 360)
        // 1. 静止 ±0.5° 高频抖动应明显衰减
        var rawDeviations: [Double] = []
        var smoothDeviations: [Double] = []
        for i in 0..<24 {
            let t = Double(i) / 6.0
            let raw = (i.isMultiple(of: 2) ? 0.5 : -0.5)
            let out = filter.filter(raw, at: t)
            if i >= 4 {
                rawDeviations.append(abs(raw))
                smoothDeviations.append(abs(out))
            }
        }
        let rawMean = rawDeviations.reduce(0, +) / Double(rawDeviations.count)
        let smoothMean = smoothDeviations.reduce(0, +) / Double(smoothDeviations.count)
        expectLessThan(smoothMean, rawMean * 0.6)

        // 2. 15° 阶跃真实歪头应在 0.5s 内迅速收敛
        var stepOut = 0.0
        for i in 1...3 {
            stepOut = filter.filter(15.0, at: 4.0 + Double(i) / 6.0)
        }
        expectTrue(stepOut > 12.5)
    }

    func testOneEuroFilterWrapGapAndNaN() {
        var filter = OneEuroFilter(minCutoff: 1.0, beta: 0.08, dCutoff: 1.0, period: 360, maxGapSeconds: 1.5)
        expectEqual(filter.filter(179.0, at: 0.0), 179.0, accuracy: 0.001)
        let wrapped = filter.filter(-179.0, at: 0.2)
        expectTrue(abs(Geometry.wrapDegrees(wrapped - 179.0, period: 360)) <= 2.5)

        // NaN 不污染状态
        let nanVal = filter.filter(.nan, at: 0.4)
        expectTrue(nanVal.isNaN)
        let afterNaN = filter.filter(-179.0, at: 0.5)
        expectTrue(afterNaN.isFinite)

        // 超过 maxGapSeconds 自动重置到新值
        expectEqual(filter.filter(12.0, at: 3.0), 12.0, accuracy: 0.001)
    }

    func testPoseSignalSmootherNilResetsChannelOnly() {
        var smoother = PoseSignalSmoother()
        let first = smoother.smoothFace(roll: 10.0, yaw: 5.0, pitch: -4.0, at: 0.0)
        expectEqual(first.roll ?? 0, 10.0, accuracy: 0.001)
        // yaw 缺失后恢复，应直接重置到新 yaw，而 roll 仍保持平滑连续
        let missing = smoother.smoothFace(roll: 10.2, yaw: nil, pitch: -4.0, at: 0.2)
        expectNil(missing.yaw)
        let resumed = smoother.smoothFace(roll: 10.4, yaw: -8.0, pitch: -4.0, at: 0.4)
        expectEqual(resumed.yaw ?? 0, -8.0, accuracy: 0.001)
        expectTrue((resumed.roll ?? 0) > 10.0 && (resumed.roll ?? 0) < 10.45)
    }

    func testAdaptiveVisionCadenceTransitions() {
        var cadence = AdaptiveVisionCadence(awayGraceSeconds: 3.0, activeHoldSeconds: 3.0)

        // 强制高频模式永远维持 .active
        let forced = cadence.evaluate(
            baseFaceHertz: 6, baseBodyHertz: 3, forceActive: true,
            oralEnabled: false, faceDetected: false, motionOrDeviation: false, at: 0
        )
        expectEqual(forced.tier, .active)
        expectEqual(forced.faceHertz, 6, accuracy: 0.001)
        expectEqual(forced.bodyHertz, 3, accuracy: 0.001)
        expectTrue(forced.allowAuxiliaryDetectors)

        // 无人脸不足 3s 不降档，>= 3s 进入 .away 并停跑身体/辅助检测
        let awayPending = cadence.evaluate(
            baseFaceHertz: 6, baseBodyHertz: 3, forceActive: false,
            oralEnabled: false, faceDetected: false, motionOrDeviation: false, at: 1.0
        )
        expectEqual(awayPending.tier, .active)
        let awayStillPending = cadence.evaluate(
            baseFaceHertz: 6, baseBodyHertz: 3, forceActive: false,
            oralEnabled: false, faceDetected: false, motionOrDeviation: false, at: 3.5
        )
        expectEqual(awayStillPending.tier, .active)
        let awayNow = cadence.evaluate(
            baseFaceHertz: 6, baseBodyHertz: 3, forceActive: false,
            oralEnabled: false, faceDetected: false, motionOrDeviation: false, at: 4.1
        )
        expectEqual(awayNow.tier, .away)
        expectEqual(awayNow.faceHertz, 1.0, accuracy: 0.001)
        expectEqual(awayNow.bodyHertz, 0.0, accuracy: 0.001)
        expectFalse(awayNow.allowAuxiliaryDetectors)

        // 归来立刻回到 .active 并保持 3s
        let returned = cadence.evaluate(
            baseFaceHertz: 6, baseBodyHertz: 3, forceActive: false,
            oralEnabled: false, faceDetected: true, motionOrDeviation: false, at: 10.0
        )
        expectEqual(returned.tier, .active)
        let holding = cadence.evaluate(
            baseFaceHertz: 6, baseBodyHertz: 3, forceActive: false,
            oralEnabled: false, faceDetected: true, motionOrDeviation: false, at: 12.0
        )
        expectEqual(holding.tier, .active)

        // 静坐超过 3s 进入 .calm（无口部 2 Hz，开口部 3 Hz）
        let calm = cadence.evaluate(
            baseFaceHertz: 6, baseBodyHertz: 3, forceActive: false,
            oralEnabled: false, faceDetected: true, motionOrDeviation: false, at: 13.5
        )
        expectEqual(calm.tier, .calm)
        expectEqual(calm.faceHertz, 2.0, accuracy: 0.001)
        expectEqual(calm.bodyHertz, 1.35, accuracy: 0.001)

        let calmOral = cadence.evaluate(
            baseFaceHertz: 6, baseBodyHertz: 3, forceActive: false,
            oralEnabled: true, faceDetected: true, motionOrDeviation: false, at: 14.0
        )
        expectEqual(calmOral.tier, .calm)
        expectEqual(calmOral.faceHertz, 3.0, accuracy: 0.001)

        // .calm 下一旦出现运动/偏离瞬间升回 .active
        let wake = cadence.evaluate(
            baseFaceHertz: 6, baseBodyHertz: 3, forceActive: false,
            oralEnabled: false, faceDetected: true, motionOrDeviation: true, at: 15.0
        )
        expectEqual(wake.tier, .active)
        expectEqual(wake.faceHertz, 6.0, accuracy: 0.001)
    }

    func testDigestHighlightAndLegacyBodyParsing() {
        expectFalse(ChronicleDigestBuilder.isMeaningfulHighlight("yiqi"))
        expectFalse(ChronicleDigestBuilder.isMeaningfulHighlight("fansikan"))
        expectFalse(ChronicleDigestBuilder.isMeaningfulHighlight("hi zuo ok"))
        expectFalse(ChronicleDigestBuilder.isMeaningfulHighlight("又是he"))
        expectFalse(ChronicleDigestBuilder.isMeaningfulHighlight("左侧的o'p"))
        expectFalse(ChronicleDigestBuilder.isMeaningfulHighlight("把用户shu'j"))
        expectFalse(ChronicleDigestBuilder.isMeaningfulHighlight("为什么b"))
        expectFalse(ChronicleDigestBuilder.isMeaningfulHighlight("这是he"))
        expectFalse(ChronicleDigestBuilder.isMeaningfulHighlight("https://github.com/go1f/mokuku"))
        expectFalse(ChronicleDigestBuilder.isMeaningfulHighlight("/Users/demo/secret.txt"))
        expectFalse(ChronicleDigestBuilder.isMeaningfulHighlight("123456"))

        expectTrue(ChronicleDigestBuilder.isMeaningfulHighlight("何意味？"))
        expectTrue(ChronicleDigestBuilder.isMeaningfulHighlight("Mokuku V2.7"))
        expectTrue(ChronicleDigestBuilder.isMeaningfulHighlight("检查自适应变频调度"))
        expectTrue(ChronicleDigestBuilder.isMeaningfulHighlight("AdaptiveVisionCadence"))
        expectTrue(ChronicleDigestBuilder.isMeaningfulHighlight("ship v270 dmg release now"))

        expectTrue(ChronicleDigestBuilder.isNoiseAISessionTitle("antigravity 会话 · tempmediaStorage"))
        expectTrue(ChronicleDigestBuilder.isNoiseAISessionTitle("dsh 会话 · cache"))
        expectTrue(ChronicleDigestBuilder.isNoiseAISessionTitle("dsh 会话 · storages"))
        expectFalse(ChronicleDigestBuilder.isNoiseAISessionTitle("antigravity 会话 · bc056cd3-28ac-41e0"))

        let parsed = ChronicleDigestBuilder.parseLegacyBodyMetrics(from: "seated=1.00 roll=-2.1° shoulder=+0.8° luma=0.45 strain=15s")
        expectEqual(parsed.roll ?? 99, -2.1, accuracy: 0.01)
        expectEqual(parsed.shoulder ?? 99, 0.8, accuracy: 0.01)
        expectEqual(parsed.strainSeconds ?? -1, 15.0, accuracy: 0.01)

        let partial = ChronicleDigestBuilder.parseLegacyBodyMetrics(from: "seated=0.50 roll=+3.4°")
        expectEqual(partial.roll ?? 99, 3.4, accuracy: 0.01)
        expectNil(partial.shoulder)
        expectNil(partial.strainSeconds)
    }
}
