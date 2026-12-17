import CoreGraphics
import CoreVideo
import ImageIO
import QuartzCore
import Vision

/// Một khuôn mặt đã nhận diện. Toạ độ chuẩn hoá 0...1, gốc dưới-trái (giống Vision và Core Image).
struct DetectedFace {
    var id: Int = 0
    var boundingBox: CGRect
    var confidence: Float
    var leftEye: CGRect?
    var rightEye: CGRect?
    var leftBrow: CGRect?
    var rightBrow: CGRect?
    var lips: CGRect?
    /// Viền trong của môi (khoảng miệng mở, để làm trắng răng).
    var innerLips: CGRect?
    /// true khi khung hình gần nhất không thấy mặt này nhưng vẫn giữ lại vài frame cho khỏi nhấp nháy.
    var isHeld = false

    init(observation: VNFaceObservation) {
        boundingBox = observation.boundingBox
        confidence = observation.confidence
        if let landmarks = observation.landmarks {
            leftEye = Self.bounds(of: landmarks.leftEye)
            rightEye = Self.bounds(of: landmarks.rightEye)
            leftBrow = Self.bounds(of: landmarks.leftEyebrow)
            rightBrow = Self.bounds(of: landmarks.rightEyebrow)
            lips = Self.bounds(of: landmarks.outerLips)
            innerLips = Self.bounds(of: landmarks.innerLips)
        }
    }

    /// Khung bao của một vùng mốc (mắt, môi...) theo toạ độ ảnh chuẩn hoá.
    private static func bounds(of region: VNFaceLandmarkRegion2D?) -> CGRect? {
        guard let region, region.pointCount > 0 else { return nil }
        let points = region.pointsInImage(imageSize: CGSize(width: 1, height: 1))
        guard let first = points.first else { return nil }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for p in points {
            minX = min(minX, p.x); maxX = max(maxX, p.x)
            minY = min(minY, p.y); maxY = max(maxY, p.y)
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}

/// Nhận diện khuôn mặt "siêu nhạy" cho một camera:
/// - Vision revision 3 (bắt được mặt nhỏ, nghiêng, xoay),
/// - chạy ~30 lần/giây cho camera chính, ~15 lần/giây cho ô nhỏ (đủ bám mặt mà máy không nóng),
/// - ngưỡng tin cậy thấp,
/// - bám theo từng khuôn mặt giữa các frame và làm mượt để khung không giật.
final class FaceDetector {
    /// Ngưỡng tin cậy tối thiểu. Thấp = nhạy hơn.
    var minimumConfidence: Float = 0.25
    let wantsLandmarks = Locked<Bool>(true)

    private let queue: DispatchQueue
    private let tracker = FaceTracker()
    private let latest = Locked<[DetectedFace]>([])
    private let busy = Locked<Bool>(false)
    private var lastRun: CFTimeInterval = 0
    private let rectanglesRequest: VNDetectFaceRectanglesRequest
    private let landmarksRequest: VNDetectFaceLandmarksRequest

    init(label: String) {
        queue = DispatchQueue(label: "dualcam.face.\(label)", qos: .userInitiated)
        rectanglesRequest = VNDetectFaceRectanglesRequest()
        rectanglesRequest.revision = VNDetectFaceRectanglesRequestRevision3
        landmarksRequest = VNDetectFaceLandmarksRequest()
        landmarksRequest.revision = VNDetectFaceLandmarksRequestRevision3
    }

    /// Các khuôn mặt mới nhất (đọc được từ mọi luồng).
    var faces: [DetectedFace] { latest.get() }

    /// Gửi một khung hình. Nếu khung trước chưa xử lý xong thì bỏ qua khung này để luôn bám sát hiện tại.
    /// `interval`: khoảng cách tối thiểu giữa hai lần nhận diện (giây). Gọi từ một hàng đợi duy nhất.
    func submit(_ pixelBuffer: CVPixelBuffer, interval: CFTimeInterval) {
        let now = CACurrentMediaTime()
        guard now - lastRun >= interval else { return }
        var shouldRun = false
        busy.mutate { isBusy in
            if !isBusy {
                isBusy = true
                shouldRun = true
            }
        }
        guard shouldRun else { return }
        lastRun = now
        queue.async { [weak self] in
            guard let self else { return }
            self.detect(in: pixelBuffer)
            self.busy.set(false)
        }
    }

    private func detect(in pixelBuffer: CVPixelBuffer) {
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
        guard let found = run(handler, landmarks: wantsLandmarks.get()) else { return }
        latest.set(tracker.update(with: found))
    }

    /// Tìm mặt trong một ảnh đứng riêng (ảnh vừa chụp), không bám theo khung trước.
    static func faces(in image: CGImage) -> [DetectedFace] {
        let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
        return FaceDetector(label: "photo").run(handler, landmarks: true) ?? []
    }

    /// nil khi Vision báo lỗi.
    private func run(_ handler: VNImageRequestHandler, landmarks: Bool) -> [DetectedFace]? {
        do {
            try handler.perform([rectanglesRequest])
        } catch {
            return nil
        }
        var observations = (rectanglesRequest.results ?? []).filter { $0.confidence >= minimumConfidence }

        if landmarks, !observations.isEmpty {
            landmarksRequest.inputFaceObservations = observations
            if (try? handler.perform([landmarksRequest])) != nil,
               let withLandmarks = landmarksRequest.results,
               !withLandmarks.isEmpty {
                observations = withLandmarks
            }
        }
        return observations.map(DetectedFace.init(observation:))
    }
}

/// Ghép khuôn mặt giữa các frame và làm mượt vị trí.
/// Di chuyển nhanh -> bám theo ngay; đứng yên -> lọc rung.
final class FaceTracker {
    private struct Track {
        var face: DetectedFace
        var missed: Int
    }

    /// Số frame giữ lại một khuôn mặt vừa mất dấu (chống nhấp nháy).
    var maxMissedFrames = 6
    private var tracks: [Track] = []
    private var nextID = 1

    func update(with detections: [DetectedFace]) -> [DetectedFace] {
        var remaining = detections
        var updated: [Track] = []

        for var track in tracks {
            var bestIndex: Int?
            var bestScore: CGFloat = 0
            for (index, candidate) in remaining.enumerated() {
                let score = Self.matchScore(track.face.boundingBox, candidate.boundingBox)
                if score > bestScore {
                    bestScore = score
                    bestIndex = index
                }
            }
            if let index = bestIndex, bestScore > 0.05 {
                let candidate = remaining.remove(at: index)
                track.face = Self.smooth(previous: track.face, next: candidate)
                track.missed = 0
                updated.append(track)
            } else if track.missed < maxMissedFrames {
                track.missed += 1
                track.face.isHeld = true
                updated.append(track)
            }
        }

        for var face in remaining {
            face.id = nextID
            nextID += 1
            updated.append(Track(face: face, missed: 0))
        }

        tracks = updated
        return updated.map(\.face)
    }

    private static func matchScore(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let overlap = a.intersection(b)
        if !overlap.isNull, overlap.width > 0, overlap.height > 0 {
            let intersection = overlap.width * overlap.height
            let union = a.width * a.height + b.width * b.height - intersection
            return union > 0 ? intersection / union : 0
        }
        // Không chồng nhau nhưng tâm còn gần (di chuyển rất nhanh) vẫn coi là cùng một người.
        let distance = hypot(a.midX - b.midX, a.midY - b.midY)
        let size = max(a.width, a.height, b.width, b.height)
        return distance < size ? 0.06 : 0
    }

    private static func smooth(previous: DetectedFace, next: DetectedFace) -> DetectedFace {
        let a = previous.boundingBox
        let b = next.boundingBox
        let size = max(a.width, a.height, 0.0001)
        let motion = hypot(b.midX - a.midX, b.midY - a.midY) / size + abs(b.width - a.width) / size
        let alpha = min(1, 0.45 + motion * 3)

        var result = next
        result.id = previous.id
        result.isHeld = false
        result.boundingBox = lerp(a, b, alpha)
        result.leftEye = lerpOptional(previous.leftEye, next.leftEye, alpha)
        result.rightEye = lerpOptional(previous.rightEye, next.rightEye, alpha)
        result.leftBrow = lerpOptional(previous.leftBrow, next.leftBrow, alpha)
        result.rightBrow = lerpOptional(previous.rightBrow, next.rightBrow, alpha)
        result.lips = lerpOptional(previous.lips, next.lips, alpha)
        result.innerLips = lerpOptional(previous.innerLips, next.innerLips, alpha)
        return result
    }

    private static func lerp(_ a: CGRect, _ b: CGRect, _ t: CGFloat) -> CGRect {
        CGRect(x: a.minX + (b.minX - a.minX) * t,
               y: a.minY + (b.minY - a.minY) * t,
               width: a.width + (b.width - a.width) * t,
               height: a.height + (b.height - a.height) * t)
    }

    private static func lerpOptional(_ a: CGRect?, _ b: CGRect?, _ t: CGFloat) -> CGRect? {
        guard let b else { return nil }
        guard let a else { return b }
        return lerp(a, b, t)
    }
}
