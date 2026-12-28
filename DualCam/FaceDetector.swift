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
    /// Khuôn mặt to nhất: mặt duy nhất được tìm mắt, môi và làm đẹp.
    var isMain = false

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
    /// Bài tự đo máy: đám đông giả thay cho các mặt tìm được. Vision vẫn chạy đủ các bước để máy chịu tải như thật.
    let simulated = Locked<(() -> [DetectedFace])?>(nil)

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
        latest.set(found)
    }

    /// Khuôn mặt sẽ được làm đẹp trong một ảnh đã chụp, hoặc trong từng khung của một phim (gọi lần lượt để bám theo
    /// cùng một mặt). Không dùng chung với `submit`.
    func mainFace(in image: CGImage) -> DetectedFace? {
        let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
        return run(handler, landmarks: true)?.first(where: \.isMain)
    }

    /// Tìm mọi khuôn mặt; mắt và môi chỉ tìm cho khuôn mặt được làm đẹp. nil khi Vision báo lỗi.
    private func run(_ handler: VNImageRequestHandler, landmarks: Bool) -> [DetectedFace]? {
        do {
            try handler.perform([rectanglesRequest])
        } catch {
            return nil
        }
        if let crowd = simulated.get() { return follow(crowd(), handler, landmarks: landmarks) }
        var observations = (rectanglesRequest.results ?? []).filter { $0.confidence >= minimumConfidence }

        let main = tracker.mainIndex(in: observations.map(\.boundingBox))
        if landmarks, let main {
            landmarksRequest.inputFaceObservations = [observations[main]]
            if (try? handler.perform([landmarksRequest])) != nil, let detailed = landmarksRequest.results?.first {
                observations[main] = detailed
            }
        }
        var found = observations.map(DetectedFace.init(observation:))
        if let main { found[main].isMain = true }
        return tracker.update(with: found)
    }

    private func follow(_ crowd: [DetectedFace], _ handler: VNImageRequestHandler, landmarks: Bool) -> [DetectedFace] {
        var found = crowd
        if let main = tracker.mainIndex(in: found.map(\.boundingBox)) {
            if landmarks {
                landmarksRequest.inputFaceObservations = [VNFaceObservation(boundingBox: found[main].boundingBox)]
                try? handler.perform([landmarksRequest])
            }
            found[main].isMain = true
        }
        return tracker.update(with: found)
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
    /// Mặt khác phải to hơn mặt đang chọn bấy nhiêu lần (diện tích) thì mới đổi, để làm đẹp không nhảy qua lại giữa
    /// hai người đứng gần bằng nhau.
    var switchRatio: CGFloat = 1.3
    private var tracks: [Track] = []
    private var nextID = 1

    /// Trong các khung mặt vừa tìm được, mặt nào được làm đẹp: mặt to nhất, ưu tiên mặt đang chọn. nil khi không có
    /// mặt nào, hoặc mặt đang chọn chỉ vừa mất dấu (còn giữ chỗ cho nó vài khung).
    func mainIndex(in boxes: [CGRect]) -> Int? {
        func area(_ index: Int) -> CGFloat { boxes[index].width * boxes[index].height }
        guard let largest = boxes.indices.max(by: { area($0) < area($1) }) else { return nil }
        guard let current = tracks.first(where: \.face.isMain)?.face.boundingBox else { return largest }
        let scores = boxes.map { Self.matchScore(current, $0) }
        guard let same = boxes.indices.max(by: { scores[$0] < scores[$1] }), scores[same] > 0.05 else { return nil }
        return area(largest) > area(same) * switchRatio ? largest : same
    }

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

        // Đã chọn mặt khác thì mặt cũ đang giữ chỗ thôi không được làm đẹp nữa.
        if let main = updated.firstIndex(where: { $0.face.isMain && !$0.face.isHeld }) {
            for index in updated.indices where index != main { updated[index].face.isMain = false }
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
