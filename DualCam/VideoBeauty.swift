import AVFoundation
import CoreImage
import ImageIO
import UIKit
import Vision

/// Làm đẹp và lọc màu từng khung của một phim đã quay xong, lần lượt từ đầu tới cuối.
final class BeautyPainter {
    var params: BeautyParams
    /// Khuôn mặt đang được làm đẹp.
    private(set) var face: DetectedFace?
    /// Số khung đã làm đẹp.
    private(set) var touched = 0

    private let context: CIContext
    private let filter: ColorFilter
    private let areas: [BeautyArea]
    private let interval: Double
    private let detail: CGFloat
    private let natural: Bool
    private let deep: Bool
    private let find: ((CGImage) -> DetectedFace?)?
    private let beauty = BeautyFilter()
    private var detector = FaceDetector(label: "movie")
    private var lastSearch = -Double.infinity
    private var lastArea = BeautyArea.full

    // Kiểu tự nhiên.
    private var tone: SkinTone?
    private var skin: SkinTables?
    private var looks: [FacePath.Look] = []
    private var path: FacePath?

    /// `natural`: kiểu nhẹ tay cho video làm đẹp sau khi quay; false = cùng kiểu với ảnh (phim của Live Photo).
    /// `areas`: khuôn mặt nằm ở vùng nào trên hình (rỗng = cả hình). `interval`: bao nhiêu giây phim thì tìm mặt một lần.
    /// `detail`: tìm mặt trên hình thu nhỏ, cạnh dài bấy nhiêu điểm ảnh.
    /// `deep`: phim HDR.
    /// `find`: thay cho Vision trong bài kiểm thử, vì máy giả lập không nhận ra mặt.
    init(context: CIContext, params: BeautyParams, filter: ColorFilter = .original, natural: Bool = true, deep: Bool = false,
         areas: [BeautyArea] = [], interval: Double, detail: CGFloat = 1280, find: ((CGImage) -> DetectedFace?)? = nil) {
        self.natural = natural
        self.deep = deep
        self.detail = detail
        self.context = context
        self.params = params
        self.filter = filter
        self.areas = areas
        self.interval = interval
        self.find = find
    }

    /// Lượt đầu của một phim: chỉ tìm mặt và đo màu da, gọi lần lượt từng khung. Xong thì gọi `settle` rồi mới `paint`.
    func look(_ image: CIImage, at seconds: Double) {
        let area = BeautyArea.rect(in: areas, at: seconds)
        guard follow(Self.part(of: image, area), area, at: seconds) else { return }
        // Mặt vừa mất dấu mà bộ bám còn giữ chỗ thì đứng yên một chỗ: bỏ, để `FacePath` nối theo đường mặt đi thật.
        if let face, !face.isHeld, let tone { looks.append(FacePath.Look(time: seconds, area: area.size, face: face, tone: tone)) }
    }

    /// Cả phim không thấy mặt nào thì trả về false.
    func settle() -> Bool {
        path = FacePath(looks)
        looks = []
        return path?.isEmpty == false
    }

    func paint(_ image: CIImage, at seconds: Double) -> CIImage {
        guard params.isActive else { return ColorFilterRenderer.apply(filter, to: image) }
        let area = BeautyArea.rect(in: areas, at: seconds)
        let part = Self.part(of: image, area)
        var level = 1.0
        if let path {
            let spot = path.spot(at: seconds, area: area.size)
            face = spot?.face
            tone = spot?.tone
            level = spot?.level ?? 0
        } else {
            _ = follow(part, area, at: seconds)
        }
        if face != nil { touched += 1 }
        let edited = natural ? retouch(part, level: level) : beauty.apply(to: part, face: face, params: params)
        return ColorFilterRenderer.apply(filter, to: part.extent == image.extent ? edited : edited.composited(over: image))
    }

    private func retouch(_ part: CIImage, level: Double) -> CIImage {
        guard let face, let tone, level > 0 else { return part }
        // Bảng màu chỉ dựng lại khi màu đổi. Bước đổi phải nhỏ hơn một mức sáng của màn hình, không thì da nháy nhẹ.
        let tables: SkinTables
        if let skin, skin.tone.distance(to: tone) < 0.003 { tables = skin } else { tables = SkinTables(tone, deep: deep) }
        skin = tables
        return beauty.retouch(part, face: face, skin: tables, params: params.scaled(by: level))
    }

    /// Tìm mặt nếu đã tới lượt. Trả về false khi chưa tới.
    private func follow(_ part: CIImage, _ area: CGRect, at seconds: Double) -> Bool {
        if area.size != lastArea.size {
            // Vừa đổi camera hay đổi kiểu ghép: mặt cũ không còn đúng chỗ. Chỉ kéo ô nhỏ thì mặt đi theo ô, vẫn bám tiếp.
            detector = FaceDetector(label: "movie")
            lastSearch = -.infinity
        }
        lastArea = area
        guard seconds - lastSearch >= interval || seconds < lastSearch else { return false }
        face = search(part)
        lastSearch = seconds
        return true
    }

    private static func part(of image: CIImage, _ area: CGRect) -> CIImage {
        let region = Self.region(area, in: image.extent)
        return region == image.extent ? image : image.cropped(to: region)
    }

    private func search(_ part: CIImage) -> DetectedFace? {
        let e = part.extent
        let moved = part.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
        let scale = min(1, detail / max(e.width, e.height))
        let small = scale < 1 ? FrameProcessor.shrink(moved, by: scale, best: false) : moved
        guard let picture = context.createCGImage(small, from: small.extent) else { return nil }
        let found = find.map { $0(picture) } ?? detector.mainFace(in: picture)
        if natural { tone = found.flatMap { SkinTone(picture: picture, face: $0) } }
        return found
    }

    /// Vùng làm việc tính bằng điểm ảnh; mép chẵn để bước thu nhỏ một nửa khi làm mịn không bị lệch.
    static func region(_ area: CGRect, in extent: CGRect) -> CGRect {
        guard area != BeautyArea.full else { return extent }
        func even(_ value: CGFloat) -> CGFloat { (value / 2).rounded() * 2 }
        let left = even(area.minX * extent.width), right = even(area.maxX * extent.width)
        let bottom = even(area.minY * extent.height), top = even(area.maxY * extent.height)
        let region = CGRect(x: extent.minX + left, y: extent.minY + bottom, width: right - left, height: top - bottom)
            .intersection(extent)
        return region.isNull || region.width < 2 || region.height < 2 ? extent : region
    }
}

/// Làm đẹp một video đã quay, ghi thành file mới; file gốc giữ nguyên. Lúc quay app không làm đẹp để khỏi khựng hình, nên
/// phần nặng này để lại làm sau.
final class VideoBeautifier {
    private let queue = DispatchQueue(label: "dualcam.beautify", qos: .userInitiated)
    private let context = FrameProcessor.makeContext()
    private let find: ((CGImage) -> DetectedFace?)?
    /// Lượt tìm mặt chiếm chừng bấy nhiêu phần thời gian.
    private static let lookShare = 0.3

    init(find: ((CGImage) -> DetectedFace?)? = FaceFinder.stand) {
        self.find = find
    }

    /// Huỷ `Task` đang gọi thì dừng và xoá file dở. `progress`: 0...1, gọi từ hàng đợi khác, mỗi lần thêm một phần trăm.
    func render(_ video: URL, areas: [BeautyArea], params: BeautyParams,
                progress: @escaping (Double) -> Void = { _ in }) async throws -> URL {
        let started = Date()
        let source = try await MovieRewriter.open(video)
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("DualCam-dep-\(UUID().uuidString)").appendingPathExtension("mov")
        let painter = BeautyPainter(context: context, params: params, deep: source.isDeep, areas: areas, interval: 0.03, find: find)
        let rewriter = MovieRewriter(context: context)
        let cancelled = Locked(false), shown = Locked(-1)
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    queue.async {
                        /// Hai lượt chung một thanh tiến độ.
                        func report(_ value: Double) {
                            let percent = Int(value * 100)
                            guard percent != shown.get() else { return }
                            shown.set(percent)
                            progress(value)
                        }
                        let first = Self.lookShare
                        continuation.resume(with: Result {
                            try rewriter.scan(source, isCancelled: { cancelled.get() }, progress: { report($0 * first) },
                                              visit: { painter.look($0, at: $1) })
                            guard painter.settle() else { throw BeautyProblem.noFace }
                            try rewriter.write(source, to: output, isCancelled: { cancelled.get() },
                                               progress: { report(first + $0 * (1 - first)) }, paint: { painter.paint($0, at: $1) })
                        })
                    }
                }
            } onCancel: {
                cancelled.set(true)
            }
        } catch {
            Log.save.error("lam dep video hong: \(String(describing: error), privacy: .public)")
            throw error
        }
        Log.save.notice("lam dep video: \(Int(source.size.width))x\(Int(source.size.height)) dai \(source.duration.seconds) giay, mat \(Date().timeIntervalSince(started)) giay, \(painter.touched) khung co mat")
        return output
    }
}

/// Xem thử làm đẹp trên một ảnh, hoặc một khung của video. Video quay kép chỉ hiện phần được làm đẹp (ô camera trước),
/// cho dễ thấy.
actor BeautyPreview {
    struct Shot {
        let original: UIImage
        let edited: UIImage
        let hasFace: Bool
        /// Chỉ là một phần của khung hình.
        let isPart: Bool
        /// Khuôn mặt nhỏ so với hình: nên cho xem gần.
        let canZoom: Bool
    }

    private lazy var context = FrameProcessor.makeContext()
    private let kind: CaptureItem.Kind
    private let find: ((CGImage) -> DetectedFace?)?
    private var painter: BeautyPainter?
    private var frame: StillPicture?
    private var seconds: Double = 0

    init(kind: CaptureItem.Kind = .video, find: ((CGImage) -> DetectedFace?)? = FaceFinder.stand) {
        self.kind = kind
        self.find = find
    }

    /// Giây đầu tiên thấy khuôn mặt trong vài chỗ rải đều; không thấy thì trả về đầu video.
    func firstFace(in video: URL, duration: Double, areas: [BeautyArea]) async -> Double {
        for part in [0, 0.2, 0.4, 0.6, 0.8] where !Task.isCancelled {
            if await open(video, at: duration * part, areas: areas), painter?.face != nil { return duration * part }
        }
        return 0
    }

    /// `close`: chỉ lấy quanh khuôn mặt (khi `canZoom`). nil khi không đọc được khung này, hoặc đã có lệnh khác thay.
    func shot(of file: URL, at seconds: Double, areas: [BeautyArea], params: BeautyParams, close: Bool = false) async -> Shot? {
        if frame == nil || seconds != self.seconds {
            guard await open(file, at: seconds, areas: areas) else { return nil }
        }
        guard !Task.isCancelled, let painter, let frame else { return nil }
        painter.params = params
        let image = frame.upright
        let region = BeautyPainter.region(BeautyArea.rect(in: areas, at: seconds), in: image.extent)
        var near = region
        if let box = painter.face?.boundingBox {
            let face = CGRect(x: region.minX + box.minX * region.width, y: region.minY + box.minY * region.height,
                              width: box.width * region.width, height: box.height * region.height)
            near = face.insetBy(dx: -face.width * 0.7, dy: -face.height * 0.7).intersection(region).integral.intersection(region)
        }
        let canZoom = near.width > 1 && near.height > 1 && near.width < region.width * 0.65
        let shown = close && canZoom ? near : region
        // Không đổi không gian màu, chỉ ghi lại đúng tên hệ màu của khung gốc để hai bản trông cùng một màu.
        func picture(_ image: CIImage) -> UIImage? {
            context.createCGImage(image, from: shown, format: .RGBA8, colorSpace: frame.space).map { UIImage(cgImage: $0) }
        }
        guard let original = picture(image), let edited = picture(painter.paint(image, at: seconds)) else { return nil }
        return Shot(original: original, edited: edited, hasFace: painter.face != nil, isPart: region != image.extent, canZoom: canZoom)
    }

    private func open(_ file: URL, at seconds: Double, areas: [BeautyArea]) async -> Bool {
        guard let found = await read(file, at: seconds), !Task.isCancelled else { return false }
        let painter = BeautyPainter(context: context, params: .standard, areas: areas, interval: .infinity,
                                    detail: kind == .photo ? 1920 : 1280, find: find)
        _ = painter.paint(found.upright, at: seconds)
        self.painter = painter
        frame = found
        self.seconds = seconds
        return true
    }

    private func read(_ file: URL, at seconds: Double) async -> StillPicture? {
        switch kind {
        case .photo:
            return CGImageSourceCreateWithURL(file as CFURL, nil).flatMap { StillPicture(file: $0, maxSide: 2400) }
        case .video:
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: file))
            generator.appliesPreferredTrackTransform = true
            // Video lấy từ Thư viện có khi quay ngang.
            generator.maximumSize = CGSize(width: Canvas.size.height, height: Canvas.size.height)
            // Tiếng có khi dài hơn hình: quanh giây đó không còn khung nào thì lấy khung gần nhất.
            for slack in [CMTime(value: 1, timescale: 10), .positiveInfinity] where !Task.isCancelled {
                generator.requestedTimeToleranceBefore = slack
                generator.requestedTimeToleranceAfter = slack
                if let found = try? await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image {
                    return StillPicture(found)
                }
            }
            return nil
        }
    }
}

/// Máy giả lập không nhận ra mặt, nên bài kiểm thử giao diện coi như có một mặt ở giữa hình. App thật luôn dùng Vision.
enum FaceFinder {
    static var stand: ((CGImage) -> DetectedFace?)? {
        #if DEBUG
        guard ProcessInfo.processInfo.arguments.contains("-video-mau") else { return nil }
        return { _ in DetectedFace(observation: VNFaceObservation(boundingBox: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5))) }
        #else
        return nil
        #endif
    }
}
