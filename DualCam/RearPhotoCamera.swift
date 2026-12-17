import AVFoundation

/// Ba ống kính sau khi chụp ảnh.
enum RearLens: String {
    case wide       // góc siêu rộng, 0,5x
    case main       // ống chính, 1x
    case tele       // tele, 5x

    /// Ống kính cho mức zoom. Đang kéo dở thì chỉ đổi khi ra ngoài tầm ống chính (dưới 1x); lên tele hay về lại
    /// ống chính thì chờ nhấc tay (`settled`), để hình không khựng giữa lúc kéo.
    static func pick(for zoom: CGFloat, current: RearLens?, settled: Bool, teleZoom: CGFloat?, hasWide: Bool) -> RearLens {
        let wanted: RearLens
        if hasWide, zoom < 0.95 {
            wanted = .wide
        } else if let teleZoom, zoom >= teleZoom - 0.05 {
            wanted = .tele
        } else {
            wanted = .main
        }
        guard let current, !settled, wanted != .wide else { return wanted }
        return current
    }
}

/// Cỡ ảnh cho một lần chụp, theo cách của app Camera.
enum RearPhotoSize {
    static func pixels(_ size: CMVideoDimensions) -> Int { Int(size.width) * Int(size.height) }

    static func megapixels(_ size: CMVideoDimensions) -> Int {
        Int(Double(pixels(size)) / 1_000_000)       // 48,8 triệu vẫn gọi là 48 MP
    }

    /// - `lensZoom`: đã phóng to thêm bao nhiêu lần so với ống kính đang dùng.
    /// - `largest`: người dùng chọn 48 MP (chỉ có khi không phóng to).
    static func pick(from sizes: [CMVideoDimensions], lens: RearLens, lensZoom: CGFloat, largest: Bool) -> CMVideoDimensions? {
        let limit: Int
        if lens == .tele || lensZoom >= 1.95 {
            // Ống tele chỉ có 12 MP. Từ 2x, ống chính chỉ còn dùng 12 triệu điểm ảnh ở giữa cảm biến.
            limit = 13_000_000
        } else if largest, lensZoom < 1.05 {
            limit = 50_000_000
        } else {
            limit = 25_000_000
        }
        return sizes.filter { pixels($0) <= limit }.max { pixels($0) < pixels($1) }
            ?? sizes.min { pixels($0) < pixels($1) }
    }

    /// Cỡ phải xin iOS để có ảnh cỡ `target`. `plain`: ảnh để nguyên như iOS chụp ra. Có làm đẹp hoặc lọc màu thì
    /// không dùng được loại 24 MP (iOS chỉ xử lý xong nó trong Thư viện Ảnh): chụp 48 MP, sửa rồi thu về cỡ cần.
    static func request(for target: CMVideoDimensions, from sizes: [CMVideoDimensions], plain: Bool) -> CMVideoDimensions {
        guard !plain, pixels(target) > 13_000_000 else { return target }
        return sizes.filter { pixels($0) <= 50_000_000 }.max { pixels($0) < pixels($1) } ?? target
    }
}

/// Một tấm ảnh camera sau, đúng như iOS chụp ra.
struct RearPhoto {
    let data: Data
    /// Bản tạm: iOS xử lý nốt thành ảnh 24 MP sau khi đưa vào Thư viện Ảnh, như app Camera.
    let isProxy: Bool
    /// Phải xoay thêm bao nhiêu độ để ảnh đứng thẳng (0 khi file đã ghi sẵn chiều).
    let turn: Int
    /// Số điểm ảnh của ảnh sẽ lưu (ảnh phải sửa được chụp lớn hơn rồi mới thu về).
    let pixels: Int
}

/// Chụp ảnh bằng 3 camera sau như app Camera. Phiên camera riêng, không kèm camera trước và micro: iOS chỉ cho
/// ảnh 24 và 48 MP ở phiên thường với chế độ `.photo`, và chỉ khi mở thẳng từng ống kính (camera "ảo" 3 ống chỉ
/// ra 12 MP). Mọi hàm gọi trên `sessionQueue` của MultiCamCapture.
final class RearPhotoCamera {
    private struct Camera {
        let device: AVCaptureDevice
        let input: AVCaptureDeviceInput
        /// Zoom hiển thị = videoZoomFactor x hệ số này.
        let multiplier: CGFloat
        /// Zoom hiển thị lúc ống kính này chưa phóng to.
        let baseZoom: CGFloat
    }

    let session = AVCaptureSession()
    private let preview: AVCaptureVideoDataOutput
    private let output = AVCapturePhotoOutput()
    private let cameras: [RearLens: Camera]
    private let teleZoom: CGFloat?
    private(set) var lens: RearLens = .main

    /// `preview` phải được đặt sẵn nơi nhận khung hình. `wideZoom`, `teleZoom`: mức zoom hiển thị của hai ống phụ.
    init?(preview: AVCaptureVideoDataOutput, wideZoom: CGFloat, teleZoom: CGFloat?) {
        func open(_ type: AVCaptureDevice.DeviceType, multiplier: CGFloat, baseZoom: CGFloat) -> Camera? {
            guard let device = AVCaptureDevice.default(type, for: .video, position: .back),
                  let input = try? AVCaptureDeviceInput(device: device) else { return nil }
            return Camera(device: device, input: input, multiplier: multiplier, baseZoom: baseZoom)
        }
        var found: [RearLens: Camera] = [:]
        found[.main] = open(.builtInWideAngleCamera, multiplier: 1, baseZoom: 1)
        guard found[.main] != nil else { return nil }
        if wideZoom < 0.95 { found[.wide] = open(.builtInUltraWideCamera, multiplier: wideZoom, baseZoom: wideZoom) }
        // Tele mở qua cặp ống chính + tele: vật ở quá gần hoặc trời tối thì iOS tự lấy ống chính thay, như app Camera.
        if let teleZoom { found[.tele] = open(.builtInDualCamera, multiplier: 1, baseZoom: teleZoom) }
        cameras = found
        self.teleZoom = found[.tele] == nil ? nil : teleZoom
        self.preview = preview
    }

    var device: AVCaptureDevice? { cameras[lens]?.device }
    var multiplier: CGFloat { cameras[lens]?.multiplier ?? 1 }

    /// Ống kính nên dùng cho mức zoom này.
    func wanted(for zoom: CGFloat, settled: Bool) -> RearLens {
        RearLens.pick(for: zoom, current: session.inputs.isEmpty ? nil : lens, settled: settled,
                      teleZoom: teleZoom, hasWide: cameras[.wide] != nil)
    }

    /// Mở một ống kính. Không được thì mở lại ống đang dùng và trả về false.
    func open(_ target: RearLens) -> Bool {
        let previous = session.inputs.isEmpty ? nil : lens
        if attach(target) { return true }
        Log.camera.error("khong mo duoc ong kinh \(target.rawValue, privacy: .public)")
        if let previous, previous != target { _ = attach(previous) }
        return false
    }

    func close() {
        session.beginConfiguration()
        for input in session.inputs { session.removeInput(input) }
        session.commitConfiguration()
    }

    private func attach(_ target: RearLens) -> Bool {
        guard let camera = cameras[target] else { return false }
        session.beginConfiguration()
        for input in session.inputs { session.removeInput(input) }
        if session.sessionPreset != .photo, session.canSetSessionPreset(.photo) { session.sessionPreset = .photo }
        var attached = session.canAddInput(camera.input)
        if attached { session.addInput(camera.input) }
        for item in [preview, output] as [AVCaptureOutput] where attached && !session.outputs.contains(item) {
            attached = session.canAddOutput(item)
            if attached { session.addOutput(item) }
        }
        // Khung xem trước luôn dựng dọc; chiều của ảnh đặt riêng lúc chụp.
        for connection in [preview.connection(with: .video), output.connection(with: .video)].compactMap({ $0 })
        where connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90
        }
        session.commitConfiguration()
        guard attached, output.connection(with: .video) != nil else { return false }
        lens = target

        // Định dạng của camera chỉ chắc chắn sau khi lưu cấu hình; đặt cỡ ảnh không hợp là app văng.
        session.beginConfiguration()
        output.maxPhotoQualityPrioritization = .quality
        if let size = photoSize(zoom: camera.baseZoom, largest: true) { output.maxPhotoDimensions = size }
        output.isZeroShutterLagEnabled = output.isZeroShutterLagSupported
        output.isResponsiveCaptureEnabled = output.isResponsiveCaptureSupported
        output.isAutoDeferredPhotoDeliveryEnabled = output.isAutoDeferredPhotoDeliverySupported
        session.commitConfiguration()
        logCamera(camera)
        return true
    }

    private func logCamera(_ camera: Camera) {
        let format = camera.device.activeFormat
        let video = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        let sizes = format.supportedMaxPhotoDimensions.map { "\($0.width)x\($0.height)" }.joined(separator: ",")
        Log.camera.notice("anh cam sau \(self.lens.rawValue, privacy: .public): preset=\(self.session.sessionPreset.rawValue, privacy: .public) xem \(video.width)x\(video.height) anh \(sizes, privacy: .public) lon nhat=\(self.output.maxPhotoDimensions.width) mau=\(camera.device.activeColorSpace.rawValue) tre khong=\(self.output.isZeroShutterLagEnabled) chup lien=\(self.output.isResponsiveCaptureEnabled) xu ly sau=\(self.output.isAutoDeferredPhotoDeliveryEnabled) den=\(self.output.supportedFlashModes.count)")
    }

    /// Cỡ ảnh sẽ lưu ở mức zoom này.
    func photoSize(zoom: CGFloat, largest: Bool) -> CMVideoDimensions? {
        guard let camera = cameras[lens] else { return nil }
        return RearPhotoSize.pick(from: camera.device.activeFormat.supportedMaxPhotoDimensions, lens: lens,
                                  lensZoom: zoom / camera.baseZoom, largest: largest)
    }

    /// Chụp một tấm. `angle`: chiều đang cầm máy. Trả về nil nếu camera chưa sẵn sàng.
    func capture(zoom: CGFloat, largest: Bool, plain: Bool, flash: AVCaptureDevice.FlashMode, angle: CGFloat,
                 completion: @escaping (Int64, RearPhoto?) -> Void) -> PhotoShot? {
        guard session.isRunning, let connection = output.connection(with: .video), connection.isActive, connection.isEnabled,
              let camera = cameras[lens], let target = photoSize(zoom: zoom, largest: largest) else { return nil }
        let size = RearPhotoSize.request(for: target, from: camera.device.activeFormat.supportedMaxPhotoDimensions, plain: plain)
        // Ảnh để nguyên: ghi chiều cầm máy thẳng vào file. Ảnh còn phải làm đẹp: giữ chiều dọc, xoay sau khi xong.
        let wanted = plain && connection.isVideoRotationAngleSupported(angle) ? angle : 90
        if connection.isVideoRotationAngleSupported(wanted) { connection.videoRotationAngle = wanted }
        let turn = ((Int((angle - wanted).rounded())) % 360 + 360) % 360

        let settings = output.availablePhotoCodecTypes.contains(.hevc)
            ? AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
            : AVCapturePhotoSettings()
        settings.maxPhotoDimensions = RearPhotoSize.pixels(size) <= RearPhotoSize.pixels(output.maxPhotoDimensions)
            ? size : output.maxPhotoDimensions
        // 24 MP chỉ có ở mức kỹ nhất. Ảnh còn phải sửa thì lấy mức vừa, để iOS đưa ngay bản hoàn chỉnh.
        settings.photoQualityPrioritization = plain ? output.maxPhotoQualityPrioritization : .balanced
        if flash != .off, output.supportedFlashModes.contains(flash) { settings.flashMode = flash }

        let id = settings.uniqueID
        let shot = PhotoShot(id: id, name: "sau \(lens.rawValue)") { data, isProxy in
            completion(id, data.map { RearPhoto(data: $0, isProxy: isProxy, turn: turn, pixels: RearPhotoSize.pixels(target)) })
        }
        output.capturePhoto(with: settings, delegate: shot)
        return shot
    }
}

/// Nhận ảnh của một camera cho một lần chụp. iOS luôn gọi `didFinishCaptureFor` sau cùng, kể cả khi lỗi.
final class PhotoShot: NSObject, AVCapturePhotoCaptureDelegate {
    let id: Int64
    private let name: String
    private let done: (Data?, Bool) -> Void
    private var data: Data?
    private var isProxy = false

    init(id: Int64, name: String, done: @escaping (Data?, Bool) -> Void) {
        self.id = id
        self.name = name
        self.done = done
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        guard error == nil, let final = photo.fileDataRepresentation() else { return }
        data = final
        isProxy = false
    }

    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishCapturingDeferredPhotoProxy deferredPhotoProxy: AVCaptureDeferredPhotoProxy?,
                     error: Error?) {
        guard error == nil, data == nil, let proxy = deferredPhotoProxy?.fileDataRepresentation() else { return }
        data = proxy
        isProxy = true
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        let size = resolvedSettings.photoDimensions
        let later = resolvedSettings.deferredPhotoProxyDimensions
        Log.camera.notice("da chup \(self.name, privacy: .public): \(size.width)x\(size.height) ban tam=\(self.isProxy) \(later.width)x\(later.height) \(self.data?.count ?? 0) byte den=\(resolvedSettings.isFlashEnabled) loi=\(String(describing: error), privacy: .public)")
        done(data, isProxy)
    }
}
