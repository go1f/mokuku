import AVFoundation
import CoreGraphics
import Foundation
import PostureCore

/// 视觉传感器消费者租约：多插件共享唯一一份 `AVCaptureSession` 与 CV 推理管线。
struct VisionConsumerRequest: Equatable, Sendable {
    var id: String
    var backend: BodyBackend
    var tuning: MonitorTuning
    var needsHands: Bool
    var needsOral: Bool
    var needsPreviewImage: Bool
    var needsFaceLandmarks: Bool
    var allowPermissionPrompt: Bool
    var forceHighCadence: Bool

    init(
        id: String,
        backend: BodyBackend = PoseWorker.isAvailable ? .mediaPipe : .appleVision,
        tuning: MonitorTuning = MonitorTuning(),
        needsHands: Bool = false,
        needsOral: Bool = false,
        needsPreviewImage: Bool = false,
        needsFaceLandmarks: Bool = false,
        allowPermissionPrompt: Bool = true,
        forceHighCadence: Bool = false
    ) {
        self.id = id
        self.backend = backend
        self.tuning = tuning.normalized
        self.needsHands = needsHands
        self.needsOral = needsOral
        self.needsPreviewImage = needsPreviewImage
        self.needsFaceLandmarks = needsFaceLandmarks
        self.allowPermissionPrompt = allowPermissionPrompt
        self.forceHighCadence = forceHighCadence
    }
}

struct MergedVisionConfig: Equatable, Sendable {
    let backend: BodyBackend
    let tuning: MonitorTuning
    let needsHands: Bool
    let needsOral: Bool
    let needsPreviewImage: Bool
    let needsFaceLandmarks: Bool
    let allowPermissionPrompt: Bool
    let forceHighCadence: Bool
}

@MainActor
final class VisionSensorService: ObservableObject {
    @Published private(set) var status: CameraStatus = .idle
    @Published private(set) var activeConsumerCount: Int = 0

    private let camera = CameraController()
    private var leases: [String: VisionConsumerRequest] = [:]
    private var statusObservers: [String: @MainActor (CameraStatus) -> Void] = [:]
    private var frameObservers: [String: @MainActor (AnalysisPacket) -> Void] = [:]
    private var firstVideoObservers: [String: @MainActor (Double) -> Void] = [:]
    private var runningBackend: BodyBackend?
    private var cameraRunning = false

    var previewSession: AVCaptureSession { camera.previewSession }
    var sessionQueue: DispatchQueue { camera.sessionQueue }
    var bodyUsesGPU: Bool { camera.bodyUsesGPU }
    var isRunning: Bool { cameraRunning }

    init() {
        camera.onStatus = { [weak self] next in
            guard let self else { return }
            self.status = next
            self.cameraRunning = next.isActive
            let keys = self.statusObservers.keys.sorted()
            for key in keys {
                self.statusObservers[key]?(next)
            }
        }
        camera.onFrame = { [weak self] packet in
            guard let self else { return }
            let keys = self.frameObservers.keys.sorted()
            for key in keys {
                self.frameObservers[key]?(packet)
            }
        }
        camera.onFirstVideoFrame = { [weak self] seconds in
            guard let self else { return }
            let keys = self.firstVideoObservers.keys.sorted()
            for key in keys {
                self.firstVideoObservers[key]?(seconds)
            }
        }
    }

    func setStatusObserver(id: String, handler: (@MainActor (CameraStatus) -> Void)?) {
        if let handler { statusObservers[id] = handler } else { statusObservers.removeValue(forKey: id) }
    }

    func setFrameObserver(id: String, handler: (@MainActor (AnalysisPacket) -> Void)?) {
        if let handler { frameObservers[id] = handler } else { frameObservers.removeValue(forKey: id) }
    }

    func setFirstVideoObserver(id: String, handler: (@MainActor (Double) -> Void)?) {
        if let handler { firstVideoObservers[id] = handler } else { firstVideoObservers.removeValue(forKey: id) }
    }

    func acquire(request: VisionConsumerRequest) {
        leases[request.id] = request
        reconcile(reason: "已启动共享摄像头采集。")
    }

    func update(request: VisionConsumerRequest) {
        guard leases[request.id] != nil else { return }
        leases[request.id] = request
        reconcile(reason: "已更新共享摄像头配置。")
    }

    func release(consumerID: String, reason: String = "已停止采集并清除预览画面。") {
        guard leases.removeValue(forKey: consumerID) != nil else { return }
        reconcile(reason: reason)
    }

    func captureKeyframe(
        maxWidth: Int = 640,
        quality: CGFloat = 0.72,
        completion: @escaping @Sendable (Data?, Int, Int, String) -> Void
    ) {
        camera.captureKeyframeData(maxWidth: maxWidth, quality: quality, completion: completion)
    }

    func shutdown() {
        leases.removeAll()
        activeConsumerCount = 0
        runningBackend = nil
        cameraRunning = false
        statusObservers.removeAll()
        frameObservers.removeAll()
        firstVideoObservers.removeAll()
        camera.shutdown()
    }

    static func merge(_ requests: [VisionConsumerRequest]) -> MergedVisionConfig? {
        guard !requests.isEmpty else { return nil }
        let backend: BodyBackend = requests.contains(where: { $0.backend == .mediaPipe }) ? .mediaPipe : .appleVision
        var mergedTuning = requests[0].tuning.normalized
        for req in requests.dropFirst() {
            let t = req.tuning.normalized
            mergedTuning.faceHertz = max(mergedTuning.faceHertz, t.faceHertz)
            mergedTuning.bodyHertz = max(mergedTuning.bodyHertz, t.bodyHertz)
            if t.computePreference != .automatic {
                mergedTuning.computePreference = t.computePreference
            }
        }
        return MergedVisionConfig(
            backend: backend,
            tuning: mergedTuning.normalized,
            needsHands: requests.contains(where: \.needsHands),
            needsOral: requests.contains(where: \.needsOral),
            needsPreviewImage: requests.contains(where: \.needsPreviewImage),
            needsFaceLandmarks: requests.contains(where: \.needsFaceLandmarks),
            allowPermissionPrompt: requests.contains(where: \.allowPermissionPrompt),
            forceHighCadence: requests.contains(where: \.forceHighCadence)
        )
    }

    private func reconcile(reason: String) {
        activeConsumerCount = leases.count
        guard let merged = Self.merge(Array(leases.values)) else {
            if cameraRunning || status.isActive {
                runningBackend = nil
                cameraRunning = false
                camera.stop(reason: reason)
            }
            return
        }

        // 若所有消费者均为后台静默订阅（例如录己后台模式），未授权前绝不主动弹权限窗。
        if !merged.allowPermissionPrompt && AVCaptureDevice.authorizationStatus(for: .video) != .authorized {
            return
        }

        camera.configureAnalysis(
            tuning: merged.tuning,
            hands: merged.needsHands,
            oral: merged.needsOral,
            forceHighCadence: merged.forceHighCadence
        )
        camera.setRendering(image: merged.needsPreviewImage, faceLandmarks: merged.needsFaceLandmarks)

        if !cameraRunning || runningBackend != merged.backend {
            runningBackend = merged.backend
            cameraRunning = true
            camera.start(backend: merged.backend)
        }
    }

    static func check() -> Bool {
        var quiet = MonitorTuning()
        quiet.faceHertz = 3
        quiet.bodyHertz = 2
        var active = MonitorTuning()
        active.faceHertz = 6
        active.bodyHertz = 4

        let c1 = VisionConsumerRequest(
            id: "chronicle",
            backend: .appleVision,
            tuning: quiet,
            needsHands: false,
            needsOral: false,
            needsPreviewImage: false,
            needsFaceLandmarks: false,
            allowPermissionPrompt: false
        )
        let c2 = VisionConsumerRequest(
            id: "posture",
            backend: .mediaPipe,
            tuning: active,
            needsHands: true,
            needsOral: true,
            needsPreviewImage: true,
            needsFaceLandmarks: true,
            allowPermissionPrompt: true
        )
        guard let merged = merge([c1, c2]),
              merged.backend == .mediaPipe,
              merged.tuning.faceHertz == 6,
              merged.tuning.bodyHertz == 4,
              merged.needsHands,
              merged.needsOral,
              merged.needsPreviewImage,
              merged.needsFaceLandmarks,
              merged.allowPermissionPrompt else {
            return false
        }
        guard merge([]) == nil else { return false }

        // 验证 HEIC/JPEG 关键帧编码器缩放与非空输出
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: 1280, height: 720, bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return false }
        ctx.setFillColor(red: 0.25, green: 0.35, blue: 0.45, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: 1280, height: 720))
        guard let sampleImg = ctx.makeImage(),
              let encoded = CameraController.encodeKeyframe(from: sampleImg, maxWidth: 640, quality: 0.72),
              encoded.width == 640,
              encoded.height == 360,
              !encoded.data.isEmpty,
              ["heic", "jpg"].contains(encoded.ext) else {
            return false
        }
        return true
    }
}
