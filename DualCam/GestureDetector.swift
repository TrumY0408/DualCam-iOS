import CoreImage
import CoreVideo
import QuartzCore
import Vision

/// Chụp / quay bằng cử chỉ, không cần chạm máy:
/// - cười: chụp ảnh,
/// - giơ bàn tay mở (5 ngón duỗi, hướng lên): bắt đầu / dừng quay.
/// Mỗi camera đang hiện được kiểm tra ~5 lần mỗi giây trên hàng đợi riêng. Phải thấy cử chỉ vài lần
/// liên tiếp mới kích hoạt (tránh nhầm), và phải hạ tay / thôi cười rồi mới kích hoạt lại được.
final class GestureDetector {
    enum Event {
        case smile
        case palm
    }

    struct Options {
        var smile = false
        var palm = false
        var any: Bool { smile || palm }
    }

    let options = Locked(Options())
    /// Gọi trên hàng đợi nền khi nhận ra một cử chỉ.
    var onEvent: ((Event) -> Void)?

    private let queue = DispatchQueue(label: "dualcam.gesture", qos: .userInitiated)
    private let busy = Locked(false)
    private let lastSubmit = Locked<[CameraSide: CFTimeInterval]>([:])
    private let interval: CFTimeInterval = 0.2

    // Chỉ dùng trên `queue`.
    private let handRequest: VNDetectHumanHandPoseRequest = {
        let request = VNDetectHumanHandPoseRequest()
        request.maximumHandCount = 2
        return request
    }()
    private lazy var smileDetector: CIDetector? = CIDetector(
        ofType: CIDetectorTypeFace,
        context: nil,
        options: [CIDetectorAccuracy: CIDetectorAccuracyLow]
    )
    private var palmTriggers: [CameraSide: Trigger] = [:]
    private var smileTriggers: [CameraSide: Trigger] = [:]
    private var cooldownUntil: CFTimeInterval = 0

    /// Gửi một khung hình (gọi từ hàng đợi camera). Tự bỏ bớt để chỉ phân tích ~5 lần/giây mỗi camera.
    func submit(_ pixelBuffer: CVPixelBuffer, side: CameraSide) {
        let current = options.get()
        guard current.any else { return }
        let now = CACurrentMediaTime()
        let step = interval
        var due = false
        lastSubmit.mutate { last in
            if now - (last[side] ?? 0) >= step {
                last[side] = now
                due = true
            }
        }
        guard due else { return }
        var shouldRun = false
        busy.mutate { isBusy in
            if !isBusy {
                isBusy = true
                shouldRun = true
            }
        }
        guard shouldRun else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.analyze(pixelBuffer, side: side, options: current)
            self.busy.set(false)
        }
    }

    private func analyze(_ pixelBuffer: CVPixelBuffer, side: CameraSide, options: Options) {
        let now = CACurrentMediaTime()
        if options.palm {
            let seen = detectOpenPalm(in: pixelBuffer)
            var trigger = palmTriggers[side] ?? Trigger()
            let fired = trigger.feed(seen, needed: 3)
            palmTriggers[side] = trigger
            if fired, now >= cooldownUntil {
                cooldownUntil = now + 2
                onEvent?(.palm)
                return
            }
        }
        if options.smile {
            let seen = detectSmile(in: pixelBuffer)
            var trigger = smileTriggers[side] ?? Trigger()
            let fired = trigger.feed(seen, needed: 2)
            smileTriggers[side] = trigger
            if fired, now >= cooldownUntil {
                cooldownUntil = now + 2
                onEvent?(.smile)
            }
        }
    }

    // MARK: - Bàn tay mở

    private func detectOpenPalm(in pixelBuffer: CVPixelBuffer) -> Bool {
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
        guard (try? handler.perform([handRequest])) != nil, let hands = handRequest.results else { return false }
        return hands.contains { Self.isOpenPalm($0) }
    }

    /// Bốn ngón duỗi thẳng (đầu ngón xa cổ tay hơn khớp giữa), hướng lên trên, ngón cái mở ra.
    private static func isOpenPalm(_ hand: VNHumanHandPoseObservation) -> Bool {
        guard let points = try? hand.recognizedPoints(.all) else { return false }
        func point(_ name: VNHumanHandPoseObservation.JointName) -> CGPoint? {
            guard let p = points[name], p.confidence > 0.3 else { return nil }
            return p.location
        }
        guard let wrist = point(.wrist) else { return false }
        func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }

        let fingers: [(tip: VNHumanHandPoseObservation.JointName, pip: VNHumanHandPoseObservation.JointName)] = [
            (.indexTip, .indexPIP), (.middleTip, .middlePIP), (.ringTip, .ringPIP), (.littleTip, .littlePIP)
        ]
        var extended = 0
        var pointingUp = 0
        var span: CGFloat = 0
        for finger in fingers {
            guard let tip = point(finger.tip), let pip = point(finger.pip) else { continue }
            let tipDistance = distance(tip, wrist)
            if tipDistance > distance(pip, wrist) * 1.2 { extended += 1 }
            // Toạ độ Vision: gốc dưới-trái, y lớn = cao hơn trong ảnh.
            if tip.y > wrist.y { pointingUp += 1 }
            span = max(span, tipDistance)
        }
        var thumbOpen = true
        if let thumbTip = point(.thumbTip), let thumbIP = point(.thumbIP) {
            thumbOpen = distance(thumbTip, wrist) > distance(thumbIP, wrist)
        }
        return extended >= 4 && pointingUp >= 3 && thumbOpen && span > 0.06
    }

    // MARK: - Nụ cười

    private func detectSmile(in pixelBuffer: CVPixelBuffer) -> Bool {
        guard let detector = smileDetector else { return false }
        // Nửa độ phân giải là đủ để nhận ra nụ cười, nhanh hơn nhiều.
        let image = CIImage(cvPixelBuffer: pixelBuffer)
            .transformed(by: CGAffineTransform(scaleX: 0.5, y: 0.5))
        let features = detector.features(in: image, options: [
            CIDetectorSmile: true,
            CIDetectorImageOrientation: 1
        ])
        return features.contains { ($0 as? CIFaceFeature)?.hasSmile == true }
    }
}

/// Đếm số lần thấy cử chỉ liên tiếp. Kích hoạt một lần khi đủ số lần; phải "thả" (không thấy
/// 2 lần liên tiếp) rồi mới kích hoạt lại được.
private struct Trigger {
    var streak = 0
    var misses = 0
    var released = true

    mutating func feed(_ seen: Bool, needed: Int) -> Bool {
        if seen {
            misses = 0
            streak += 1
            if released && streak >= needed {
                released = false
                return true
            }
        } else {
            streak = 0
            misses += 1
            if misses >= 2 { released = true }
        }
        return false
    }
}
