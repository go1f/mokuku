import Foundation
import AVFoundation
import CoreGraphics
import CoreVideo
import Vision
import PostureCore

@MainActor
enum DiagnosticsChecks {
    static func settings() {
        let suite = "mokuku.settings-check.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var settings = MonitorSettings.load(defaults: defaults)
        precondition(!settings.mirrored && settings.sensitivity == .balanced && settings.companionDoubleClickOpensPreview)
        let presets: [(PostureSensitivity, Double, Double, Double)] = [
            (.high, 3, 2, 6), (.balanced, 5, 3, 8), (.relaxed, 10, 5, 10)
        ]
        settings.pipPlacement = FloatingWindowPlacement(displayID: "external",
            frame: CGRect(x: -800, y: 250, width: 440, height: 340),
            visibleFrame: CGRect(x: -1440, y: 0, width: 1440, height: 900), contentWidth: 440)
        for (index, preset) in presets.enumerated() {
            let (sensitivity, delay, head, shoulder) = preset
            settings.sensitivity = sensitivity
            settings.mirrored = index.isMultiple(of: 2)
            settings.companionDoubleClickOpensPreview = !settings.mirrored
            settings.showsPreviewLandmarks = index != 1
            settings.save(defaults: defaults)
            let restored = MonitorSettings.load(defaults: defaults)
            precondition(restored == settings && restored.sensitivity == sensitivity)
            precondition(restored.tuning.sustainedSeconds == delay && restored.tuning.headEnterDegrees == head
                         && restored.tuning.shoulderEnterDegrees == shoulder)
        }
        print("PASS settings: sensitivity presets, preview and double-click preferences, PiP placement")
    }
    static func pipeline() {
        do {
            var source: CVPixelBuffer?
            let attributes: [CFString: Any] = [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]]
            precondition(CVPixelBufferCreate(kCFAllocatorDefault, 1280, 720, kCVPixelFormatType_32BGRA,
                                            attributes as CFDictionary, &source) == kCVReturnSuccess)
            guard let source else { fatalError("buffer") }
            CVPixelBufferLockBaseAddress(source, [])
            let bytes = CVPixelBufferGetBaseAddress(source)!.assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(source)
            for y in 0..<720 { for x in 0..<1280 {
                let p = y * stride + x * 4
                bytes[p] = y < 360 ? 0 : 255; bytes[p+1] = 0; bytes[p+2] = y < 360 ? 255 : 0; bytes[p+3] = 255
            } }
            CVPixelBufferUnlockBaseAddress(source, [])
            let camera = CameraController()
            let resized = try camera.reducedBodyBuffer(source)
            precondition(CVPixelBufferGetWidth(resized) == 640 && CVPixelBufferGetHeight(resized) == 360)
            CVPixelBufferLockBaseAddress(resized, .readOnly)
            let reduced = CVPixelBufferGetBaseAddress(resized)!.assumingMemoryBound(to: UInt8.self)
            let reducedStride = CVPixelBufferGetBytesPerRow(resized)
            precondition(reduced[20 * reducedStride + 20 * 4 + 2] > 240)
            precondition(reduced[340 * reducedStride + 20 * 4] > 240)
            CVPixelBufferUnlockBaseAddress(resized, .readOnly)
            camera.shutdown()
            let blankAttributes: [CFString: Any] = [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]]
            var blank: CVPixelBuffer?
            precondition(CVPixelBufferCreate(kCFAllocatorDefault, 640, 360, kCVPixelFormatType_32BGRA,
                                            blankAttributes as CFDictionary, &blank) == kCVReturnSuccess)
            let image = blank!
            CVPixelBufferLockBaseAddress(image, [])
            memset(CVPixelBufferGetBaseAddress(image), 0, CVPixelBufferGetBytesPerRow(image) * 360)
            CVPixelBufferUnlockBaseAddress(image, [])
            var timings: [String: Double] = [:]
            for preference in ComputePreference.allCases {
                let requests: [VNRequest] = [VNDetectFaceRectanglesRequest(), VNDetectFaceLandmarksRequest(), VNDetectHumanHandPoseRequest()]
                VisionCompute.configure(requests, preference: preference)
                let begin = ProcessInfo.processInfo.systemUptime
                try VNImageRequestHandler(cvPixelBuffer: image, orientation: .up).perform(requests)
                timings[preference.rawValue] = (ProcessInfo.processInfo.systemUptime - begin) * 1000
            }
            let report: [String: Any] = ["passed": true, "input": "synthetic color buffer + blank frames; no camera",
                "bodyBuffer": "640x360, BGRA orientation preserved", "computeCapabilities": VisionCompute.report(),
                "syntheticInferenceMilliseconds": timings]
            print(String(data: try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]), encoding: .utf8)!)
            exit(0)
        } catch { fputs("Pipeline check failed: \(error)\n", stderr); exit(1) }
    }
    static func oralStore() {
        let signature = "synthetic-demo"
        func feed(_ store: OralSampleStore, _ times: [Double], valid: Bool = true, scenario: DemoScenario = .clear) {
            for time in times {
                var observation = DemoFrame.packet(scenario: scenario, timestamp: time).observation
                if !valid { observation.faceCount = 0; observation.faceConfidence = 0 }
                store.consume(observation, metrics: QualityGate.evaluate(observation))
            }
        }
        let continuous = OralSampleStore(persistent: false)
        continuous.begin(context: .upperMonitor, signature: signature, action: nil, label: "natural", at: 0)
        feed(continuous, (0...17).map { Double($0) / 6 })
        precondition(continuous.tick(at: 3))
        precondition(continuous.library(context: .upperMonitor, signature: signature)?.hasNeutralReference == true)
        let interrupted = OralSampleStore(persistent: false)
        interrupted.begin(context: .upperMonitor, signature: signature, action: nil, label: "natural", at: 0)
        feed(interrupted, (0...7).map { Double($0) / 6 })
        feed(interrupted, [1.3], valid: false)
        feed(interrupted, (0...8).map { 1.5 + Double($0) / 6 })
        precondition(interrupted.tick(at: 3))
        precondition(interrupted.libraries.isEmpty)
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("mokuku-store-check-" + UUID().uuidString)
        do {
            try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: temporary) }
            let url = temporary.appendingPathComponent("oral-examples-v1.json")
            let store = OralSampleStore(persistent: true, archiveURL: url)
            store.begin(context: .upperMonitor, signature: signature, action: nil, label: "natural", at: 0)
            feed(store, (0...17).map { Double($0) / 6 }); precondition(store.tick(at: 3))
            let lipSample = DemoFrame.packet(scenario: .lipChange, timestamp: 4).observation.oral!.features
            let neutralSnapshot = store.preparedLibrary(context: .upperMonitor, signature: signature)
            precondition(neutralSnapshot?.reference != nil && neutralSnapshot?.match(lipSample) == nil)
            store.begin(context: .upperMonitor, signature: signature, action: .lowerLip, label: "synthetic lower lip", at: 4)
            feed(store, (0...17).map { 4 + Double($0) / 6 }, scenario: .lipChange)
            precondition(store.tick(at: 7))
            precondition(store.library(context: .upperMonitor, signature: signature)?.sampleCount(for: .lowerLip) ?? 0 >= 6)
            precondition(FileManager.default.fileExists(atPath: url.path))
            let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
            precondition(permissions?.intValue == 0o600)
            let copy = OralSampleStore(persistent: true, archiveURL: url)
            precondition(copy.libraries == store.libraries)
            let recorded = store.preparedLibrary(context: .upperMonitor, signature: signature)?.match(lipSample)
            precondition(recorded?.action == .lowerLip)
            precondition(copy.preparedLibrary(context: .upperMonitor, signature: signature)?.match(lipSample) == recorded)
            precondition(copy.preparedLibrary(context: .upperMonitor, signature: "different-camera") == nil)
            copy.remove(context: .upperMonitor)
            precondition(copy.preparedLibrary(context: .upperMonitor, signature: signature) == nil)
            let blocker = temporary.appendingPathComponent("not-a-directory")
            try Data().write(to: blocker)
            let unavailable = OralSampleStore(persistent: true, archiveURL: blocker.appendingPathComponent("samples.json"))
            unavailable.begin(context: .upperMonitor, signature: signature, action: nil, label: "natural", at: 0)
            feed(unavailable, (0...17).map { Double($0) / 6 }); precondition(unavailable.tick(at: 3))
            precondition(unavailable.libraries.isEmpty && unavailable.message.hasPrefix("保存示范失败"))
            print("{\"passed\":true,\"input\":\"synthetic observations; no camera or personal data\",\"checks\":[\"continuous coverage\",\"interrupted segments rejected\",\"private persistence roundtrip\",\"storage failure rolls back\"]}")
            exit(0)
        } catch { fputs("Oral store check failed: \(error)\n", stderr); exit(1) }
    }

    /// 对比原生 Apple Vision 2D / 底部留白 2D / 3D 与可选 MediaPipe 肩点检出率与延迟（绝不保存图像）。
    static func visionBodyProbe(args: [String]) {
        let synthetic = args.contains("--synthetic")
        let withMediaPipe = !synthetic && args.contains("--with-mediapipe") && PoseWorker.isAvailable
        let targetFrames = synthetic ? 3 : 24

        struct FrameProbeResult {
            var vision2DDetected = false
            var vision2DAngle: Double?
            var vision2DMs = 0.0
            var paddedDetected = false
            var paddedAngle: Double?
            var paddedMs = 0.0
            var vision3DDetected = false
            var vision3DAngle: Double?
            var vision3DMs = 0.0
            var mpDetected = false
            var mpAngle: Double?
            var mpMs = 0.0
        }

        func makeBottomPaddedBuffer(from source: CVPixelBuffer, padRatio: Double = 0.5) -> CVPixelBuffer? {
            let srcW = CVPixelBufferGetWidth(source)
            let srcH = CVPixelBufferGetHeight(source)
            let dstH = Int((Double(srcH) * (1.0 + padRatio)).rounded())
            guard srcW > 0, srcH > 0, dstH > srcH else { return nil }
            var out: CVPixelBuffer?
            let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:]]
            guard CVPixelBufferCreate(kCFAllocatorDefault, srcW, dstH, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &out) == kCVReturnSuccess,
                  let out else { return nil }
            CVPixelBufferLockBaseAddress(source, .readOnly)
            CVPixelBufferLockBaseAddress(out, [])
            defer {
                CVPixelBufferUnlockBaseAddress(out, [])
                CVPixelBufferUnlockBaseAddress(source, .readOnly)
            }
            guard let srcBase = CVPixelBufferGetBaseAddress(source),
                  let dstBase = CVPixelBufferGetBaseAddress(out) else { return nil }
            let srcStride = CVPixelBufferGetBytesPerRow(source)
            let dstStride = CVPixelBufferGetBytesPerRow(out)
            let copyBytes = min(srcStride, dstStride)
            // 填充中灰底色（下方留白区域），并将原图拷到顶部（Vision 视角上方为人物头肩）
            memset(dstBase, 128, dstStride * dstH)
            let srcPtr = srcBase.assumingMemoryBound(to: UInt8.self)
            let dstPtr = dstBase.assumingMemoryBound(to: UInt8.self)
            for y in 0..<srcH {
                memcpy(dstPtr.advanced(by: y * dstStride), srcPtr.advanced(by: y * srcStride), copyBytes)
            }
            return out
        }

        func pixelAngle2D(left: VNRecognizedPoint, right: VNRecognizedPoint, width: Double, height: Double) -> Double {
            let dx = (Double(right.location.x) - Double(left.location.x)) * width
            let dy = (Double(right.location.y) - Double(left.location.y)) * height
            return atan2(dy, dx) * 180.0 / .pi
        }

        let req2D = VNDetectHumanBodyPoseRequest()
        let req2DPad = VNDetectHumanBodyPoseRequest()
        let req3D = VNDetectHumanBodyPose3DRequest()
        var worker: PoseWorker?
        if withMediaPipe {
            let w = try? PoseWorker(useGPU: true)
            if let w, (try? w.start()) != nil {
                worker = w
            } else {
                w?.cancel()
            }
        }
        defer { worker?.cancel() }

        func probeFrame(_ buffer: CVPixelBuffer, timestamp: Double) -> FrameProbeResult {
            var res = FrameProbeResult()
            let w = Double(CVPixelBufferGetWidth(buffer))
            let h = Double(CVPixelBufferGetHeight(buffer))

            let t0 = ProcessInfo.processInfo.systemUptime
            try? VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up).perform([req2D])
            res.vision2DMs = (ProcessInfo.processInfo.systemUptime - t0) * 1000
            if let body = req2D.results?.first,
               let ls = try? body.recognizedPoint(.leftShoulder),
               let rs = try? body.recognizedPoint(.rightShoulder),
               ls.confidence >= 0.25, rs.confidence >= 0.25 {
                res.vision2DDetected = true
                res.vision2DAngle = Geometry.wrapDegrees(pixelAngle2D(left: ls, right: rs, width: w, height: h), period: 180)
            }

            if let padded = makeBottomPaddedBuffer(from: buffer, padRatio: 0.5) {
                let pw = Double(CVPixelBufferGetWidth(padded))
                let ph = Double(CVPixelBufferGetHeight(padded))
                let t1 = ProcessInfo.processInfo.systemUptime
                try? VNImageRequestHandler(cvPixelBuffer: padded, orientation: .up).perform([req2DPad])
                res.paddedMs = (ProcessInfo.processInfo.systemUptime - t1) * 1000
                if let body = req2DPad.results?.first,
                   let ls = try? body.recognizedPoint(.leftShoulder),
                   let rs = try? body.recognizedPoint(.rightShoulder),
                   ls.confidence >= 0.25, rs.confidence >= 0.25 {
                    res.paddedDetected = true
                    res.paddedAngle = Geometry.wrapDegrees(pixelAngle2D(left: ls, right: rs, width: pw, height: ph), period: 180)
                }
            }

            let t2 = ProcessInfo.processInfo.systemUptime
            try? VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up).perform([req3D])
            res.vision3DMs = (ProcessInfo.processInfo.systemUptime - t2) * 1000
            if let body3 = req3D.results?.first,
               let ls = try? body3.recognizedPoint(.leftShoulder),
               let rs = try? body3.recognizedPoint(.rightShoulder) {
                // 3D 关节存在位置矩阵即视为检出，按 xy 平面估算肩线倾斜角
                let dx = Double(rs.position.columns.3.x - ls.position.columns.3.x)
                let dy = Double(rs.position.columns.3.y - ls.position.columns.3.y)
                if dx.isFinite && dy.isFinite && (abs(dx) > 0.01 || abs(dy) > 0.01) {
                    res.vision3DDetected = true
                    res.vision3DAngle = Geometry.wrapDegrees(atan2(dy, dx) * 180.0 / .pi, period: 180)
                }
            }

            if let worker {
                let t3 = ProcessInfo.processInfo.systemUptime
                if let poses = try? worker.detect(buffer, timestamp: timestamp),
                   poses.count == 1 {
                    let joints = PoseAdapter.joints(from: poses[0])
                    if let ls = joints[.leftShoulder], let rs = joints[.rightShoulder],
                       ls.confidence >= 0.4, rs.confidence >= 0.4 {
                        res.mpDetected = true
                        let dx = (rs.location.x - ls.location.x) * w
                        let dy = (rs.location.y - ls.location.y) * h
                        res.mpAngle = Geometry.wrapDegrees(atan2(dy, dx) * 180.0 / .pi, period: 180)
                    }
                }
                res.mpMs = (ProcessInfo.processInfo.systemUptime - t3) * 1000
            }

            return res
        }

        func p95(_ values: [Double]) -> Double {
            guard !values.isEmpty else { return 0 }
            let sorted = values.sorted()
            return (sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.95))] * 100).rounded() / 100
        }

        func median(_ values: [Double]) -> Double? {
            guard !values.isEmpty else { return nil }
            let sorted = values.sorted()
            let mid = sorted.count / 2
            return sorted.count.isMultiple(of: 2) ? (sorted[mid - 1] + sorted[mid]) * 0.5 : sorted[mid]
        }

        var results: [FrameProbeResult] = []
        if synthetic {
            var blank: CVPixelBuffer?
            let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:]]
            guard CVPixelBufferCreate(kCFAllocatorDefault, 1280, 720, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &blank) == kCVReturnSuccess,
                  let blank else {
                fputs("Failed to allocate synthetic buffer\n", stderr); exit(1)
            }
            CVPixelBufferLockBaseAddress(blank, [])
            memset(CVPixelBufferGetBaseAddress(blank), 96, CVPixelBufferGetBytesPerRow(blank) * 720)
            CVPixelBufferUnlockBaseAddress(blank, [])
            for i in 0..<targetFrames {
                results.append(probeFrame(blank, timestamp: Double(i) / 6.0))
            }
        } else {
            guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
                let err = ["passed": false, "reason": "camera_not_authorized_no_prompt"] as [String: Any]
                if let d = try? JSONSerialization.data(withJSONObject: err, options: [.sortedKeys]),
                   let s = String(data: d, encoding: .utf8) { print(s) }
                exit(0)
            }
            let cameras = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera],
                                                           mediaType: .video, position: .unspecified).devices
            guard let device = cameras.first(where: { $0.isConnected && !$0.isSuspended }) else {
                let err = ["passed": false, "reason": "no_builtin_camera"] as [String: Any]
                if let d = try? JSONSerialization.data(withJSONObject: err, options: [.sortedKeys]),
                   let s = String(data: d, encoding: .utf8) { print(s) }
                exit(0)
            }

            final class ProbeDelegate: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
                let sem = DispatchSemaphore(value: 0)
                let targetCount: Int
                let probe: (CVPixelBuffer, Double) -> FrameProbeResult
                var lastSampleAt = 0.0
                var collected: [FrameProbeResult] = []
                var done = false

                init(targetCount: Int, probe: @escaping (CVPixelBuffer, Double) -> FrameProbeResult) {
                    self.targetCount = targetCount
                    self.probe = probe
                }

                func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
                    guard !done, let buf = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
                    let now = ProcessInfo.processInfo.systemUptime
                    guard now - lastSampleAt >= 1.0 / 6.0 else { return }
                    lastSampleAt = now
                    collected.append(probe(buf, now))
                    if collected.count >= targetCount {
                        done = true
                        sem.signal()
                    }
                }
            }

            let session = AVCaptureSession()
            session.sessionPreset = .hd1280x720
            guard let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else {
                fputs("Unable to open camera input\n", stderr); exit(1)
            }
            session.addInput(input)
            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            let q = DispatchQueue(label: "mokuku.vision.body.probe")
            let delegate = ProbeDelegate(targetCount: targetFrames, probe: probeFrame)
            output.setSampleBufferDelegate(delegate, queue: q)
            guard session.canAddOutput(output) else {
                fputs("Unable to add camera output\n", stderr); exit(1)
            }
            session.addOutput(output)
            session.startRunning()
            _ = delegate.sem.wait(timeout: .now() + 12.0)
            session.stopRunning()
            results = delegate.collected
        }

        let total = max(1, results.count)
        func summarize(detected: [Bool], ms: [Double], angles: [Double?], mpAngles: [Double?]) -> [String: Any] {
            let detCount = detected.filter { $0 }.count
            var diffs: [Double] = []
            for (a, m) in zip(angles, mpAngles) {
                if let a, let m {
                    diffs.append(abs(Geometry.wrapDegrees(a - m, period: 180)))
                }
            }
            var dict: [String: Any] = [
                "detectedFrames": detCount,
                "detectionRate": ((Double(detCount) / Double(total)) * 1000).rounded() / 1000,
                "p95Ms": p95(ms)
            ]
            if let med = median(diffs) {
                dict["medianAbsDiffVsMediaPipeDeg"] = (med * 100).rounded() / 100
            }
            return dict
        }

        let mpAngles = results.map(\.mpAngle)
        var pipelines: [String: Any] = [
            "vision2D": summarize(detected: results.map(\.vision2DDetected), ms: results.map(\.vision2DMs), angles: results.map(\.vision2DAngle), mpAngles: mpAngles),
            "vision2DPadded": summarize(detected: results.map(\.paddedDetected), ms: results.map(\.paddedMs), angles: results.map(\.paddedAngle), mpAngles: mpAngles),
            "vision3D": summarize(detected: results.map(\.vision3DDetected), ms: results.map(\.vision3DMs), angles: results.map(\.vision3DAngle), mpAngles: mpAngles)
        ]
        if worker != nil {
            pipelines["mediaPipe"] = summarize(detected: results.map(\.mpDetected), ms: results.map(\.mpMs), angles: mpAngles, mpAngles: mpAngles.map { _ in nil })
        }

        let report: [String: Any] = [
            "passed": !results.isEmpty,
            "mode": synthetic ? "synthetic" : "live-no-image-saved",
            "frames": results.count,
            "pipelines": pipelines
        ]
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            print(text)
        }
        exit(results.isEmpty ? 1 : 0)
    }
}
