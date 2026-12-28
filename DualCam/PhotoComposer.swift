import CoreImage
import ImageIO
import Metal

/// Ảnh gốc của từng camera trong một lần bấm chụp (file HEIC hoặc JPEG do iOS xử lý xong).
struct CameraPhotos {
    var back: Data?
    var front: Data?
    /// Phải xoay thêm bao nhiêu độ theo chiều kim đồng hồ để ảnh đứng thẳng (0 = đang cầm dọc).
    var turn = 0
    var frontMirrored = true
    /// Ảnh của từng camera lớn hơn cỡ này thì thu về trước khi sửa (nil = giữ nguyên).
    var maxPixels: Int?
    /// Mã ghép với phim, khi ảnh là một nửa của Live Photo.
    var livePair: String?
}

/// Ghép ảnh gốc của hai camera thành một ảnh 4:3 đủ điểm ảnh, lưu như app Camera: HEIC, màu Display P3, kèm
/// phần sáng HDR (từ iOS 18) và thông tin chụp (ống kính, ISO, tốc độ).
///
/// Vị trí ô nhỏ / chia đôi tính bằng đúng `FrameCompositor` của màn hình xem trước, chỉ phóng to lên theo
/// cỡ ảnh của camera chính.
final class PhotoComposer {
    private struct Layer {
        var image: CIImage
        /// Bản có phần sáng HDR; nil khi ảnh không có, hoặc đã làm đẹp / lọc màu.
        var hdr: CIImage?
        let properties: [String: Any]
    }

    /// Làm lần lượt từng ảnh, để bấm liên tục cũng không tràn bộ nhớ.
    private let queue = DispatchQueue(label: "dualcam.photo", qos: .userInitiated)
    private let compositor = FrameCompositor()
    private let beauty = BeautyFilter()
    private let outputSpace = CGColorSpace(name: CGColorSpace.displayP3)!
    private let context = PhotoComposer.makeContext()

    /// Tính trên màu P3 đã nén gamma, như luồng video, để làm đẹp và bộ lọc ra cùng một kiểu. Số thực 16 bit
    /// và không gian "extended" giữ được phần sáng hơn trắng.
    private static func makeContext() -> CIContext {
        let options: [CIContextOption: Any] = [
            .cacheIntermediates: false,
            .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedDisplayP3)!,
            .workingFormat: CIFormat.RGBAh
        ]
        guard let device = MTLCreateSystemDefaultDevice() else { return CIContext(options: options) }
        return CIContext(mtlDevice: device, options: options)
    }

    /// Trả về nil nếu thiếu ảnh của một camera đang hiện hoặc không đọc được ảnh.
    func compose(_ photos: CameraPhotos, settings: RenderSettings, completion: @escaping (Data?) -> Void) {
        queue.async {
            let started = CFAbsoluteTimeGetCurrent()
            let data = autoreleasepool { self.make(photos, settings: settings) }
            Log.camera.notice("ghep anh: \(data?.count ?? 0) byte, \(Int((CFAbsoluteTimeGetCurrent() - started) * 1000)) ms")
            completion(data)
        }
    }

    private func make(_ photos: CameraPhotos, settings s: RenderSettings) -> Data? {
        let mainSide: CameraSide = s.backIsMain ? .back : .front
        let sideways = photos.turn == 90 || photos.turn == 270
        var layers: [CameraSide: Layer] = [:]
        let sources: [(CameraSide, Data?)] = [(.back, photos.back), (.front, photos.front)]
        for (side, data) in sources where s.dualCapture || side == mainSide {
            // Cầm ngang mà không lật gương thì ảnh camera trước ngược đầu so với camera sau.
            let upsideDown = side == .front && sideways && !photos.frontMirrored
            guard let data, let layer = load(data, side: side, upsideDown: upsideDown, maxPixels: photos.maxPixels, settings: s) else { return nil }
            layers[side] = layer
        }
        guard let main = layers[mainSide] else { return nil }

        // Ảnh ghép to bằng đúng ảnh của camera chính.
        let shown = compositor.displayScale(of: mainSide, extent: main.image.extent, settings: s)
        guard shown > 0 else { return nil }
        let zoom = 1 / shown

        func composed(_ pick: (Layer) -> CIImage) -> CIImage {
            func fitted(_ side: CameraSide) -> CIImage? {
                guard let image = layers[side].map(pick) else { return nil }
                // Ô nhỏ: thu về đúng cỡ trước, lấy đủ mọi điểm ảnh, để không bị răng cưa.
                let scale = compositor.displayScale(of: side, extent: image.extent, settings: s) * zoom
                return scale < 0.75 ? FrameProcessor.shrink(image, by: scale, best: true) : image
            }
            let canvas = compositor.compose(back: fitted(.back), front: fitted(.front), settings: s, zoom: zoom)
            // Làm tròn từng số, không dùng `integral`: sai số nhỏ của phép nhân làm ảnh thừa ra một hàng điểm ảnh.
            let shape = s.shape.rect
            let area = CGRect(x: (shape.minX * zoom).rounded(), y: (shape.minY * zoom).rounded(),
                              width: (shape.width * zoom).rounded(), height: (shape.height * zoom).rounded())
            let cut = canvas.cropped(to: area)
                .transformed(by: CGAffineTransform(translationX: -area.minX, y: -area.minY))
            return Self.turned(cut, by: photos.turn)
        }

        let hasHDR = layers.values.contains { $0.hdr != nil }
        return encode(composed { $0.image },
                      hdr: hasHDR ? composed { $0.hdr ?? $0.image } : nil,
                      properties: Self.metadata(from: main.properties, livePair: photos.livePair))
    }

    /// Đọc ảnh, làm đẹp và lọc màu như trên màn hình.
    private func load(_ data: Data, side: CameraSide, upsideDown: Bool, maxPixels: Int?,
                      settings s: RenderSettings) -> Layer? {
        guard var image = CIImage(data: data, options: [.applyOrientationProperty: true]),
              image.extent.width > 0, image.extent.height > 0 else { return nil }
        var hdr: CIImage?
        if #available(iOS 18.0, *),
           let bright = CIImage(data: data, options: [.applyOrientationProperty: true, .expandToHDR: true]),
           bright.contentHeadroom > 1.05, bright.extent == image.extent {
            hdr = bright
        }
        let properties = image.properties
        let pixels = image.extent.width * image.extent.height
        if let maxPixels, pixels > CGFloat(maxPixels) * 1.02 {
            let scale = (CGFloat(maxPixels) / pixels).squareRoot()
            image = FrameProcessor.shrink(image, by: scale, best: true)
            hdr = hdr.map { FrameProcessor.shrink($0, by: scale, best: true) }
        }

        let params = s.beauty(for: side)
        let face = params.isActive ? mainFace(in: image) : nil
        var result = ColorFilterRenderer.apply(s.colorFilter, to: beauty.apply(to: image, face: face, params: params))
        if face != nil || s.colorFilter != .original { hdr = nil }
        if upsideDown {
            result = result.oriented(.down)
            hdr = hdr?.oriented(.down)
        }
        return Layer(image: result, hdr: hdr, properties: properties)
    }

    /// Tìm mặt ngay trên ảnh vừa chụp: khớp hơn là dùng vị trí mặt của màn hình xem trước.
    private func mainFace(in image: CIImage) -> DetectedFace? {
        let scale = min(1, 1600 / max(image.extent.width, image.extent.height))
        let small = scale < 1 ? FrameProcessor.shrink(image, by: scale, best: false) : image
        guard let picture = context.createCGImage(small, from: small.extent) else { return nil }
        return FaceDetector(label: "photo").mainFace(in: picture)
    }

    static func turned(_ image: CIImage, by degrees: Int) -> CIImage {
        switch degrees {
        case 90: return image.oriented(.right)
        case 180: return image.oriented(.down)
        case 270: return image.oriented(.left)
        default: return image
        }
    }

    private func encode(_ image: CIImage, hdr: CIImage?, properties: [String: Any]) -> Data? {
        let tagged = image.settingProperties(properties)
        let options: [CIImageRepresentationOption: Any] = [
            CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.92
        ]
        if #available(iOS 18.0, *), let hdr {
            var bright = options
            bright[.hdrImage] = hdr
            if let data = context.heifRepresentation(of: tagged, format: .RGBA8, colorSpace: outputSpace, options: bright) {
                return data
            }
            Log.camera.error("khong ghi duoc phan sang HDR, luu anh thuong")
        }
        return context.heifRepresentation(of: tagged, format: .RGBA8, colorSpace: outputSpace, options: options)
            ?? context.jpegRepresentation(of: tagged, colorSpace: outputSpace, options: options)
    }

    /// Giữ thông tin chụp của camera chính (máy, ống kính, ISO, tốc độ, giờ chụp); bỏ phần chỉ đúng với ảnh gốc
    /// (kích thước, chiều xoay, dữ liệu riêng của Apple).
    private static func metadata(from properties: [String: Any], livePair: String?) -> [String: Any] {
        var result: [String: Any] = [kCGImagePropertyOrientation as String: 1]
        if let livePair {
            result[kCGImagePropertyMakerAppleDictionary as String] = [LivePhotoPair.makerKey: livePair]
        }
        if var exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any] {
            exif[kCGImagePropertyExifPixelXDimension as String] = nil
            exif[kCGImagePropertyExifPixelYDimension as String] = nil
            result[kCGImagePropertyExifDictionary as String] = exif
        }
        if var tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
            tiff[kCGImagePropertyTIFFOrientation as String] = 1
            result[kCGImagePropertyTIFFDictionary as String] = tiff
        }
        return result
    }
}
