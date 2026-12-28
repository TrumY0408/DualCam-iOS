import AVFoundation
import CoreImage
import ImageIO
import Metal

/// Các file của một lần quay: video ghép, và (nếu bật "Lưu riêng") video riêng từng camera.
struct RecordedFiles {
    var main: URL?
    var back: URL?
    var front: URL?
    /// Vì sao không có video ghép (khi `main` nil).
    var problem: String?
}

/// Trái tim của app: nhận khung hình 2 camera, nhận diện mặt, làm đẹp, lọc màu, ghép khung,
/// rồi đẩy ra màn hình xem trước, video đang quay và ảnh chụp.
///
/// Tối ưu cho 60 fps:
/// - mỗi frame chỉ dựng khung ghép MỘT LẦN; xem trước, video và ảnh đều dùng lại buffer đó,
/// - camera ở ô nhỏ được thu nhỏ trước khi làm đẹp; camera sau lấy hình lớn hơn Full HD cũng được thu về
///   Full HD ngay từ đầu (chất lượng cao), nên nét hơn mà các bước sau không nặng thêm,
/// - hàng đợi camera (`queue`) chỉ nhận khung rồi trả về ngay, nhờ vậy camera không bị rớt hình;
///   dựng hình nằm ở `renderQueue`; chờ GPU xong, ghi video và hiện hình nằm ở `outputQueue`.
///   Tối đa 3 khung xử lý cùng lúc, quá thì bỏ khung để không trễ dần,
/// - lưu riêng: camera nào không cần làm đẹp / lọc màu thì ghi thẳng khung gốc, không dựng lại,
/// - quay 4K (chỉ camera sau): file ghi khung đủ điểm ảnh, khung Full HD chỉ để xem.
final class FrameProcessor {
    let settings = Locked(RenderSettings())
    /// Tỉ lệ rộng / cao (dọc) của hình từng camera gửi tới: camera trước ở ô nhỏ chạy 4:3, khác khung 9:16.
    let cameraAspects = Locked<[CameraSide: CGFloat]>([:])
    let backFaces = FaceDetector(label: "back")
    let frontFaces = FaceDetector(label: "front")
    let gestures = GestureDetector()

    /// Gọi vài lần mỗi giây với (số mặt cam sau, số mặt cam trước).
    var onFaceCount: ((Int, Int) -> Void)?
    /// Gọi ~4 lần mỗi giây: điểm cần lấy nét (khuôn mặt lớn nhất, toạ độ ảnh dọc gốc trên-trái)
    /// của từng camera đang hiện; nil khi camera đó không còn thấy mặt.
    var onFaceFocus: ((CameraSide, CGPoint?) -> Void)?
    /// Máy chỉ chạy 1 camera mỗi lần: dựng khung theo camera nào đang gửi hình.
    /// Đặt một lần trước khi camera chạy.
    var singleCameraMode = false

    let stats = FrameStats()
    /// Khác nil khi đang tự đo kiểu concert.
    private let stress = Locked<StressScene?>(nil)

    private let ciContext: CIContext
    private let preview: PreviewRenderer
    private let queue: DispatchQueue
    private let renderQueue = DispatchQueue(label: "dualcam.render", qos: .userInteractive)
    private let outputQueue = DispatchQueue(label: "dualcam.output", qos: .userInteractive)
    private let compositor = FrameCompositor()
    private let beauty = BeautyFilter()
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private let canvasRect = CGRect(origin: .zero, size: Canvas.size)
    private static let fourKSize = CGSize(width: Canvas.size.width * 2, height: Canvas.size.height * 2)

    // Chỉ truy cập trên `queue`.
    private var latestFront: CVPixelBuffer?
    private var latestFrontTime = CMTime.invalid

    // Chỉ truy cập trên `renderQueue`.
    private var lastFrontSaved = CMTime.invalid
    /// Khung camera trước đã dựng gần nhất khi lưu riêng (camera trước chạy chậm hơn camera sau).
    private var lastFrontImage: CIImage?
    /// Đang ghi thêm file riêng từng camera.
    private var separateActive = false
    /// Đang quay 4K bằng riêng camera sau.
    private var fourKActive = false
    private var photoRequest: ((Data?) -> Void)?
    private var framePool: CVPixelBufferPool?
    private var backPool: CVPixelBufferPool?
    private var frontPool: CVPixelBufferPool?
    private var fourKPool: CVPixelBufferPool?
    private var frameCounter = 0
    private var lastAspects: [CameraSide: CGFloat] = [:]
    private var lastMarks = FaceMarks()

    // Chỉ truy cập trên `outputQueue`.
    private var recorder: MovieRecorder?
    private var backRecorder: MovieRecorder?
    private var frontRecorder: MovieRecorder?

    /// Mức nóng của máy: 1 = bình thường, lớn hơn = nhận diện mặt thưa đi bấy nhiêu lần.
    private let detectionSlowdown = Locked(1.0)
    /// Số khung đang xử lý.
    let inFlight = Locked(0)
    private let maxInFlight = 3

    /// Bộ dựng hình dùng GPU. Không đổi không gian màu: xử lý thẳng màu camera, bớt hai lần quy đổi
    /// cho mỗi điểm ảnh.
    static func makeContext() -> CIContext {
        let options: [CIContextOption: Any] = [.cacheIntermediates: false, .workingColorSpace: NSNull()]
        guard let device = MTLCreateSystemDefaultDevice() else { return CIContext(options: options) }
        return CIContext(mtlDevice: device, options: options)
    }

    init(ciContext: CIContext, preview: PreviewRenderer, queue: DispatchQueue) {
        self.ciContext = ciContext
        self.preview = preview
        self.queue = queue
    }

    // MARK: - Đầu vào từ camera

    /// Thay hình và khuôn mặt của hai camera bằng cảnh giả (bài tự đo kiểu concert); nil = trở lại hình thật.
    func setStress(_ scene: StressScene?) {
        stress.set(scene)
        for (side, detector) in [(CameraSide.back, backFaces), (CameraSide.front, frontFaces)] {
            detector.simulated.set(scene.map { scene in { scene.faces(side) } })
        }
    }

    func handleVideo(_ sampleBuffer: CMSampleBuffer, side: CameraSide) {
        guard let camera = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pixelBuffer = stress.get()?.frame(like: camera, side: side) ?? camera
        let s = settings.get()
        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let visible = Self.isVisible(side, s)
        if visible { gestures.submit(pixelBuffer, side: side) }
        // Đang làm đẹp ở khung lớn: nhận diện ~30 lần/giây để bám sát mặt. Còn lại (ô nhỏ, hoặc chỉ để vẽ
        // khung và lấy nét) ~15 lần/giây. Máy ấm lên thì thưa dần. Không ai dùng tới thì không chạy.
        let isLarge = s.layout == .split || (side == .back) == s.backIsMain
        let interval = (isLarge && s.beauty(for: side).isActive ? 0.03 : 0.06) * detectionSlowdown.get()
        let wantsFaces = visible && Self.needsFaces(side, s)
        switch side {
        case .front:
            if wantsFaces { frontFaces.submit(pixelBuffer, interval: interval) }
            if singleCameraMode {
                // Bỏ khung của camera vừa tắt (lúc đang đổi camera) để không chèn khung đen.
                if visible {
                    render(back: nil, front: pixelBuffer, frontTime: time, time: time, settings: s)
                }
            } else {
                latestFront = pixelBuffer
                latestFrontTime = time
            }
        case .back:
            // Cam sau làm "nhịp": mỗi khung cam sau tạo ra một khung ghép.
            if wantsFaces { backFaces.submit(pixelBuffer, interval: interval) }
            if !singleCameraMode || visible {
                render(back: pixelBuffer,
                       front: singleCameraMode ? nil : latestFront,
                       frontTime: latestFrontTime,
                       time: time,
                       settings: s)
            }
        }
    }

    func handleAudio(_ sampleBuffer: CMSampleBuffer) {
        outputQueue.async {
            self.recorder?.appendAudio(sampleBuffer)
            self.backRecorder?.appendAudio(sampleBuffer)
            self.frontRecorder?.appendAudio(sampleBuffer)
        }
    }

    /// Camera có đang hiện trên khung không (tắt quay kép thì chỉ camera chính hiện).
    private static func isVisible(_ side: CameraSide, _ s: RenderSettings) -> Bool {
        s.dualCapture || (side == .back) == s.backIsMain
    }

    private static func needsFaces(_ side: CameraSide, _ s: RenderSettings) -> Bool {
        s.beauty(for: side).isActive || s.showFaceBoxes || s.faceFocus
    }

    // MARK: - Ghép và xuất khung

    private func render(back backBuffer: CVPixelBuffer?, front frontBuffer: CVPixelBuffer?,
                        frontTime: CMTime, time: CMTime, settings s: RenderSettings) {
        guard takeSlot() else {
            stats.skipped()
            return
        }
        renderQueue.async {
            self.renderFrame(back: backBuffer, front: frontBuffer, frontTime: frontTime, time: time, settings: s)
        }
    }

    /// Dựng một khung (trên `renderQueue`). Phải trả lại chỗ bằng `freeSlot` ở mọi nhánh.
    private func renderFrame(back backBuffer: CVPixelBuffer?, front frontBuffer: CVPixelBuffer?,
                             frontTime: CMTime, time: CMTime, settings s: RenderSettings) {
        let started = CFAbsoluteTimeGetCurrent()
        let backBeauty = s.beauty(for: .back), frontBeauty = s.beauty(for: .front)
        backFaces.wantsLandmarks.set(backBeauty.isActive)
        frontFaces.wantsLandmarks.set(frontBeauty.isActive)
        for (side, buffer) in [(CameraSide.back, backBuffer), (CameraSide.front, frontBuffer)] {
            guard let buffer else { continue }
            let aspect = CGFloat(CVPixelBufferGetWidth(buffer)) / CGFloat(max(1, CVPixelBufferGetHeight(buffer)))
            if lastAspects[side] != aspect {
                lastAspects[side] = aspect
                cameraAspects.mutate { $0[side] = aspect }
            }
        }

        let showBack = Self.isVisible(.back, s)
        let showFront = Self.isVisible(.front, s)
        let backFaceList: [DetectedFace] = showBack && Self.needsFaces(.back, s) ? backFaces.faces : []
        let frontFaceList: [DetectedFace] = showFront && Self.needsFaces(.front, s) ? frontFaces.faces : []

        var back: CIImage?
        var front: CIImage?
        if separateActive {
            // Lưu riêng: mỗi camera thành một khung đủ 1080x1920, ghi file, rồi dùng lại cho khung ghép.
            // Hai camera dựng cùng lúc; mỗi khung camera trước chỉ dựng và ghi một lần.
            let frontIsNew = frontTime.isValid
                && (!lastFrontSaved.isValid || CMTimeCompare(frontTime, lastFrontSaved) > 0)
            var backFile: CameraFrame?
            if showBack, let backBuffer {
                backFile = cameraFrame(backBuffer, side: .back, faces: backFaceList, beauty: backBeauty,
                                       filter: s.colorFilter, pool: &backPool)
            }
            var frontFile: CameraFrame?
            if showFront, frontIsNew, let frontBuffer {
                frontFile = cameraFrame(frontBuffer, side: .front, faces: frontFaceList, beauty: frontBeauty,
                                        filter: s.colorFilter, pool: &frontPool)
            }
            if let backFile, backFile.wait() {
                outputQueue.async { self.backRecorder?.appendPixelBuffer(backFile.buffer, at: time) }
                back = CIImage(cvPixelBuffer: backFile.buffer)
            } else if showBack {
                back = backBuffer.map { CIImage(cvPixelBuffer: $0) }
            }
            if let frontFile, frontFile.wait() {
                outputQueue.async { self.frontRecorder?.appendPixelBuffer(frontFile.buffer, at: frontTime) }
                lastFrontSaved = frontTime
                lastFrontImage = CIImage(cvPixelBuffer: frontFile.buffer)
            }
            if showFront { front = lastFrontImage ?? frontBuffer.map { CIImage(cvPixelBuffer: $0) } }
        } else {
            if showBack, let backBuffer {
                back = process(cameraImage(backBuffer, side: .back, settings: s), faces: backFaceList,
                               beauty: backBeauty, filter: s.colorFilter)
            }
            if showFront, let frontBuffer {
                front = process(cameraImage(frontBuffer, side: .front, settings: s), faces: frontFaceList,
                                beauty: frontBeauty, filter: s.colorFilter)
            }
        }

        // Quay 4K (hoặc chụp một tấm khi đang xem 4K): thêm một khung đủ điểm ảnh. GPU dựng song song với khung xem.
        let large: CameraFrame?
        if showBack, !showFront, s.shape == .video, let backBuffer,
           fourKActive || (photoRequest != nil && Self.matches(backBuffer, size: Self.fourKSize)) {
            large = cameraFrame(backBuffer, side: .back, faces: backFaceList, beauty: backBeauty,
                                filter: s.colorFilter, size: Self.fourKSize, pool: &fourKPool)
        } else {
            large = nil
        }

        // Dựng khung ghép một lần duy nhất; GPU làm việc trong lúc khung kế tiếp được chuẩn bị.
        let composite = compositor.compose(back: back, front: front, settings: s)
        guard let frame = makeBuffer(pool: &framePool, minimumCount: 8),
              let task = startRender(composite, to: frame) else {
            freeSlot()
            return
        }
        // Chế độ ẢNH: camera gửi màu rộng P3, phải ghi đúng tên thì màn hình mới hiện đúng màu.
        if s.shape == .photo, let source = backBuffer ?? frontBuffer,
           let primaries = CVBufferCopyAttachment(source, kCVImageBufferColorPrimariesKey, nil) {
            CVBufferSetAttachment(frame, kCVImageBufferColorPrimariesKey, primaries, .shouldPropagate)
        }
        let prepared = CFAbsoluteTimeGetCurrent()
        let photo = photoRequest
        photoRequest = nil

        outputQueue.async {
            let finished = (try? task.waitUntilCompleted()) != nil
            // Khung để ghi và để chụp: khung 4K nếu có, không thì khung ghép.
            let picture: CVPixelBuffer?
            if let large { picture = large.wait() ? large.buffer : nil } else { picture = finished ? frame : nil }
            // Giữ khung camera tới khi GPU đọc xong, tránh bị camera ghi đè giữa chừng.
            withExtendedLifetime((backBuffer, frontBuffer)) {}
            self.freeSlot()
            if let picture, self.recorder?.appendPixelBuffer(picture, at: time) == false { self.stats.unsaved() }
            guard finished, let picture else {
                photo?(nil)
                return
            }
            self.preview.enqueue(frame, at: time)
            self.stats.rendered(prepare: prepared - started,
                                total: CFAbsoluteTimeGetCurrent() - started,
                                recording: self.recorder != nil)
            if let photo { self.encodePhoto(picture, shape: s.shape, completion: photo) }
        }

        // Khung khuôn mặt: chỉ báo giao diện khi có thay đổi.
        var marks = FaceMarks()
        if s.showFaceBoxes {
            var extents: [CameraSide: CGRect] = [:]
            if let back { extents[.back] = back.extent }
            if let front { extents[.front] = front.extent }
            marks = compositor.faceMarks(faces: [.back: backFaceList, .front: frontFaceList],
                                         extents: extents, settings: s)
        }
        if marks != lastMarks {
            lastMarks = marks
            let preview = self.preview
            DispatchQueue.main.async { preview.show(marks) }
        }

        frameCounter += 1
        if frameCounter % 10 == 0 {
            onFaceCount?(backFaceList.count, frontFaceList.count)
        }
        if frameCounter % 60 == 0 {
            switch ProcessInfo.processInfo.thermalState {
            case .nominal: detectionSlowdown.set(1)
            case .fair: detectionSlowdown.set(1.5)
            default: detectionSlowdown.set(2.5)
            }
        }
        // Lấy nét + đo sáng theo khuôn mặt (~4 lần mỗi giây).
        if s.faceFocus, frameCounter % 15 == 0 {
            if showBack { onFaceFocus?(.back, Self.focusPoint(backFaceList)) }
            if showFront { onFaceFocus?(.front, Self.focusPoint(frontFaceList)) }
        }
    }

    private func takeSlot() -> Bool {
        var granted = false
        inFlight.mutate { count in
            if count < maxInFlight {
                count += 1
                granted = true
            }
        }
        return granted
    }

    private func freeSlot() {
        inFlight.mutate { $0 -= 1 }
    }

    /// Giao việc dựng hình cho GPU rồi trả về ngay (không chờ xong).
    private func startRender(_ image: CIImage, to buffer: CVPixelBuffer) -> CIRenderTask? {
        let destination = CIRenderDestination(pixelBuffer: buffer)
        // Giữ nguyên màu của camera, không đổi không gian màu.
        destination.colorSpace = nil
        let area = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        return try? ciContext.startTask(toRender: image.cropped(to: area), to: destination)
    }

    /// Lưu thẳng khung đang xem thành ảnh: dùng khi chụp trong lúc quay, hoặc khi camera không chụp được ảnh thật.
    private func encodePhoto(_ frame: CVPixelBuffer, shape: FrameShape, completion: @escaping (Data?) -> Void) {
        let context = ciContext
        let wide = CVBufferCopyAttachment(frame, kCVImageBufferColorPrimariesKey, nil)
            .map { CFEqual($0, kCVImageBufferColorPrimaries_P3_D65) } ?? false
        let space = wide ? CGColorSpace(name: CGColorSpace.displayP3)! : colorSpace
        DispatchQueue.global(qos: .userInitiated).async {
            let options: [CIImageRepresentationOption: Any] = [
                CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.95
            ]
            let zoom = CGFloat(CVPixelBufferGetWidth(frame)) / Canvas.size.width
            let picture = CIImage(cvPixelBuffer: frame)
                .cropped(to: shape.rect.applying(CGAffineTransform(scaleX: zoom, y: zoom)))
            completion(context.jpegRepresentation(of: picture, colorSpace: space, options: options))
        }
    }

    /// Ảnh gốc của một camera; nếu nó chỉ hiện nhỏ trên khung thì thu nhỏ trước khi xử lý.
    private func cameraImage(_ buffer: CVPixelBuffer, side: CameraSide, settings s: RenderSettings) -> CIImage {
        let image = CIImage(cvPixelBuffer: buffer)
        let e = image.extent
        let scale = compositor.displayScale(of: side, extent: e, settings: s)
        let isLarge = e.width * scale >= canvasRect.width * 0.9
        let sized = scale > 0 && scale < (isLarge ? 0.99 : 0.75) ? Self.shrink(image, by: scale, best: isLarge) : image
        return isLarge && side == .back ? Self.sharpen(sized, oversampled: scale < 0.99) : sized
    }

    /// `best`: lấy đủ mọi điểm ảnh gốc khi thu nhỏ (cho khung lớn); ô nhỏ thì cách nhanh là đủ.
    static func shrink(_ image: CIImage, by scale: CGFloat, best: Bool) -> CIImage {
        let e = image.extent
        return image
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale), highQualityDownsample: best)
            .cropped(to: CGRect(x: 0, y: 0, width: (e.width * scale).rounded(), height: (e.height * scale).rounded()))
    }

    /// Tăng nét nhẹ phần sáng tối, như app Camera. Chạy trước bước làm đẹp để da vẫn mịn khi bật. Hình thu
    /// nhỏ từ khung lớn vốn đã nét nên chỉ cần ít.
    private static func sharpen(_ image: CIImage, oversampled: Bool) -> CIImage {
        image.clampedToExtent()
            .applyingFilter("CISharpenLuminance", parameters: [
                kCIInputRadiusKey: 1.2,
                kCIInputSharpnessKey: oversampled ? 0.3 : 0.5
            ])
            .cropped(to: image.extent)
    }

    private func process(_ image: CIImage, faces: [DetectedFace], beauty params: BeautyParams,
                         filter: ColorFilter) -> CIImage {
        let beautified = beauty.apply(to: image, face: faces.first(where: \.isMain), params: params)
        return ColorFilterRenderer.apply(filter, to: beautified)
    }

    /// Điểm lấy nét: vùng mắt của khuôn mặt lớn nhất (ảnh dọc, gốc trên-trái).
    private static func focusPoint(_ faces: [DetectedFace]) -> CGPoint? {
        guard let face = faces.max(by: {
            $0.boundingBox.width * $0.boundingBox.height < $1.boundingBox.width * $1.boundingBox.height
        }) else { return nil }
        let box = face.boundingBox
        return CGPoint(x: box.midX, y: 1 - (box.minY + box.height * 0.6))
    }

    /// Khung của một camera để ghi file riêng. `task` nil = khung gốc của camera, không phải chờ GPU.
    private struct CameraFrame {
        let buffer: CVPixelBuffer
        let task: CIRenderTask?

        func wait() -> Bool {
            guard let task else { return true }
            return (try? task.waitUntilCompleted()) != nil
        }
    }

    /// Camera trước, hoặc camera sau quay 4K, mà không có mặt để làm đẹp và không lọc màu: dùng luôn khung gốc của
    /// camera. Ngược lại dựng khung đã xử lý, cùng kiểu điểm ảnh với camera để file không bị đổi kiểu giữa chừng.
    private func cameraFrame(_ buffer: CVPixelBuffer, side: CameraSide, faces: [DetectedFace], beauty params: BeautyParams,
                             filter: ColorFilter, size: CGSize = Canvas.size, pool: inout CVPixelBufferPool?) -> CameraFrame? {
        let sharpens = side == .back && size == Canvas.size
        if !sharpens, filter == .original, faces.isEmpty || !params.isActive, Self.matches(buffer, size: size) {
            return CameraFrame(buffer: buffer, task: nil)
        }
        var source = CIImage(cvPixelBuffer: buffer)
        let scale = max(size.width / source.extent.width, size.height / source.extent.height)
        if scale < 0.99 { source = Self.shrink(source, by: scale, best: true) }
        if sharpens { source = Self.sharpen(source, oversampled: scale < 0.99) }
        let image = process(source, faces: faces, beauty: params, filter: filter)
        return renderCamera(image, size: size, pool: &pool)
    }

    /// Khung gốc có đúng kích thước, kiểu điểm ảnh và hệ màu của file sẽ ghi không.
    private static func matches(_ buffer: CVPixelBuffer, size: CGSize) -> Bool {
        guard CVPixelBufferGetPixelFormatType(buffer) == MovieRecorder.cameraPixelFormat,
              CVPixelBufferGetWidth(buffer) == Int(size.width),
              CVPixelBufferGetHeight(buffer) == Int(size.height),
              let primaries = CVBufferCopyAttachment(buffer, kCVImageBufferColorPrimariesKey, nil) else { return false }
        return CFEqual(primaries, kCVImageBufferColorPrimaries_ITU_R_709_2)
    }

    /// Dựng ảnh một camera (đã làm đẹp) vào buffer để ghi file.
    private func renderCamera(_ image: CIImage, size: CGSize, pool: inout CVPixelBufferPool?) -> CameraFrame? {
        let e = image.extent
        guard e.width > 0, e.height > 0, let buffer = makeBuffer(pool: &pool, minimumCount: 6, size: size) else { return nil }
        // Camera chạy 720p thì phóng lên cho đầy khung.
        let s = max(size.width / e.width, size.height / e.height)
        let fitted = image.transformed(by: CGAffineTransform(a: s, b: 0, c: 0, d: s,
                                                             tx: size.width / 2 - e.midX * s,
                                                             ty: size.height / 2 - e.midY * s))
        return startRender(fitted, to: buffer).map { CameraFrame(buffer: buffer, task: $0) }
    }

    /// Buffer dùng lại liên tục (IOSurface, GPU ghi trực tiếp, bộ mã hoá đọc trực tiếp); mỗi `pool` chỉ dùng cho một
    /// cỡ. Cùng kiểu điểm ảnh với camera: nhẹ hơn BGRA ~60% bộ nhớ, và bộ mã hoá khỏi phải đổi kiểu lần nữa.
    private func makeBuffer(pool: inout CVPixelBufferPool?, minimumCount: Int, size: CGSize = Canvas.size) -> CVPixelBuffer? {
        if pool == nil {
            let bufferAttributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: MovieRecorder.cameraPixelFormat,
                kCVPixelBufferWidthKey as String: Int(size.width),
                kCVPixelBufferHeightKey as String: Int(size.height),
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
            ]
            let poolAttributes: [String: Any] = [
                kCVPixelBufferPoolMinimumBufferCountKey as String: minimumCount
            ]
            var created: CVPixelBufferPool?
            CVPixelBufferPoolCreate(kCFAllocatorDefault,
                                    poolAttributes as CFDictionary,
                                    bufferAttributes as CFDictionary,
                                    &created)
            pool = created
        }
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
        if let buffer {
            // Cùng hệ màu với camera (BT.709): màn hình, video và ảnh hiện giống nhau.
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        }
        return buffer
    }

    // MARK: - Chụp ảnh / quay video (gọi từ giao diện)

    /// Chụp khung ghép kế tiếp của luồng video, trả về dữ liệu JPEG. Ảnh đủ điểm ảnh: xem `PhotoComposer`.
    func capturePhoto(completion: @escaping (Data?) -> Void) {
        renderQueue.async {
            self.photoRequest = completion
        }
    }

    /// Bắt đầu quay. `separate` = ghi thêm 2 file riêng cho camera sau và camera trước. `fourK` = ghi 4K, chỉ khi đang
    /// hiện riêng camera sau.
    func startRecording(audioSettings: [String: Any]?, fps: Int, separate: Bool, frontFPS: Int, fourK: Bool = false,
                        completion: @escaping (Error?) -> Void) {
        outputQueue.async {
            do {
                // 4K: mức nén ngang app Camera (khoảng 400 MB mỗi phút ở 60 hình/giây).
                self.recorder = try MovieRecorder.open(size: fourK ? Self.fourKSize : Canvas.size, fps: fps,
                                                       audioSettings: audioSettings,
                                                       bitRate: fourK ? (fps > 30 ? 55_000_000 : 30_000_000) : nil)
                self.renderQueue.async { self.fourKActive = fourK }
                if separate {
                    // File riêng không được thì vẫn quay video ghép bình thường.
                    self.backRecorder = try? MovieRecorder.open(size: Canvas.size, fps: fps, audioSettings: audioSettings,
                                                                bitRate: fps > 30 ? 16_000_000 : 10_000_000,
                                                                pixelFormat: MovieRecorder.cameraPixelFormat)
                    self.frontRecorder = try? MovieRecorder.open(size: Canvas.size, fps: frontFPS, audioSettings: audioSettings,
                                                                 bitRate: frontFPS > 30 ? 16_000_000 : 10_000_000,
                                                                 pixelFormat: MovieRecorder.cameraPixelFormat)
                    let ready = self.backRecorder != nil || self.frontRecorder != nil
                    self.renderQueue.async {
                        self.lastFrontSaved = .invalid
                        self.lastFrontImage = nil
                        self.separateActive = ready
                    }
                }
                completion(nil)
            } catch {
                self.recorder = nil
                self.backRecorder = nil
                self.frontRecorder = nil
                completion(error)
            }
        }
    }

    func pauseRecording() {
        outputQueue.async {
            self.recorder?.pause()
            self.backRecorder?.pause()
            self.frontRecorder?.pause()
        }
    }

    func resumeRecording() {
        outputQueue.async {
            self.recorder?.resume()
            self.backRecorder?.resume()
            self.frontRecorder?.resume()
        }
    }

    /// Dừng quay, trả về các file video tạm (nil nếu file đó lỗi).
    func stopRecording(completion: @escaping (RecordedFiles) -> Void) {
        outputQueue.async {
            guard let main = self.recorder else {
                completion(RecordedFiles(problem: "chưa bắt đầu ghi"))
                return
            }
            let back = self.backRecorder
            let front = self.frontRecorder
            self.recorder = nil
            self.backRecorder = nil
            self.frontRecorder = nil
            self.renderQueue.async {
                self.separateActive = false
                self.lastFrontImage = nil
                self.fourKActive = false
                self.fourKPool = nil
            }

            let result = Locked(RecordedFiles())
            let group = DispatchGroup()
            group.enter()
            main.finish { url, problem in
                result.mutate {
                    $0.main = url
                    $0.problem = problem
                }
                group.leave()
            }
            if let back {
                group.enter()
                back.finish { url, _ in
                    result.mutate { $0.back = url }
                    group.leave()
                }
            }
            if let front {
                group.enter()
                front.finish { url, _ in
                    result.mutate { $0.front = url }
                    group.leave()
                }
            }
            group.notify(queue: .global(qos: .userInitiated)) {
                completion(result.get())
            }
        }
    }
}
