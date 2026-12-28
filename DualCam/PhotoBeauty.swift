import CoreImage
import CoreVideo
import ImageIO
import UniformTypeIdentifiers

enum BeautyProblem: Error {
    case noFace
    case unreadable
    case cannotSave
}

/// Một hình tĩnh đọc từ file ảnh (hoặc một khung của video), điểm ảnh nằm đúng chiều như trong file.
struct StillPicture {
    let picture: CGImage
    let orientation: CGImagePropertyOrientation
    let space: CGColorSpace

    /// Hình đã đứng thẳng, gốc ở (0, 0).
    var upright: CIImage { CIImage(cgImage: picture).oriented(orientation) }

    init?(_ picture: CGImage, orientation: CGImagePropertyOrientation = .up) {
        // Ảnh xám, ảnh bảng màu, ảnh in CMYK: đổi sang màu thường trước.
        if let space = picture.colorSpace, space.model == .rgb {
            self.picture = picture
            self.space = space
        } else {
            let space = CGColorSpace(name: CGColorSpace.sRGB)!
            guard let context = CGContext(data: nil, width: picture.width, height: picture.height, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            context.draw(picture, in: CGRect(x: 0, y: 0, width: picture.width, height: picture.height))
            guard let converted = context.makeImage() else { return nil }
            self.picture = converted
            self.space = space
        }
        self.orientation = orientation
    }

    /// `maxSide`: chỉ cần bản nhỏ để xem thử (điểm ảnh); nil = đủ điểm ảnh.
    init?(file: CGImageSource, maxSide: Int? = nil) {
        let index = CGImageSourceGetPrimaryImageIndex(file)
        let info = CGImageSourceCopyPropertiesAtIndex(file, index, nil) as? [CFString: Any]
        let turned = (info?[kCGImagePropertyOrientation] as? NSNumber).flatMap { CGImagePropertyOrientation(rawValue: $0.uint32Value) }
        let found: CGImage?
        if let maxSide {
            found = CGImageSourceCreateThumbnailAtIndex(file, index, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: false,
                kCGImageSourceThumbnailMaxPixelSize: maxSide
            ] as CFDictionary)
        } else {
            found = CGImageSourceCreateImageAtIndex(file, index, nil)
        }
        guard let found else { return nil }
        self.init(found, orientation: turned ?? .up)
    }
}

extension CGImagePropertyOrientation {
    /// Chiều đưa hình đã đứng thẳng về lại như trong file.
    var inverse: CGImagePropertyOrientation {
        switch self {
        case .left: return .right
        case .right: return .left
        default: return self
        }
    }
}

/// Làm đẹp một ảnh có sẵn (chụp bằng DualCam, hoặc lấy từ Thư viện) rồi ghi thành ảnh mới; ảnh gốc giữ nguyên.
/// Đủ mọi điểm ảnh. Điểm ảnh ghi ra nằm đúng chiều và đúng hệ màu của file gốc, nên giờ chụp, nơi chụp, ống kính và phần
/// sáng HDR chép thẳng sang vẫn khớp.
final class PhotoBeautifier {
    private typealias Layer = (type: CFString, info: [CFString: Any])

    private let queue = DispatchQueue(label: "dualcam.beautify.photo", qos: .userInitiated)
    private let context = FrameProcessor.makeContext()
    private let find: ((CGImage) -> DetectedFace?)?

    init(find: ((CGImage) -> DetectedFace?)? = FaceFinder.stand) {
        self.find = find
    }

    func render(_ photo: URL, params: BeautyParams) async throws -> URL {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
            queue.async {
                continuation.resume(with: Result { try autoreleasepool { try self.make(photo, params: params) } })
            }
        }
    }

    private func make(_ photo: URL, params: BeautyParams) throws -> URL {
        let started = Date()
        guard let file = CGImageSourceCreateWithURL(photo as CFURL, nil), let still = StillPicture(file: file) else {
            throw BeautyProblem.unreadable
        }
        let painter = BeautyPainter(context: context, params: params, interval: .infinity, detail: 1920, find: find)
        let edited = painter.paint(still.upright, at: 0)
        guard let face = painter.face else { throw BeautyProblem.noFace }
        let area = CGRect(x: 0, y: 0, width: still.picture.width, height: still.picture.height)
        guard let result = context.createCGImage(edited.oriented(still.orientation.inverse), from: area,
                                                 format: still.picture.bitsPerComponent > 8 ? .RGBA16 : .RGBA8,
                                                 colorSpace: still.space) else { throw BeautyProblem.cannotSave }

        let index = CGImageSourceGetPrimaryImageIndex(file)
        let details = Self.details(of: file, index, orientation: still.orientation)
        var glow = Self.gainMap(of: file, index)
        if let info = glow?.info { glow?.info = reshaped(info, as: still, face: face, params: params) }
        // Phần sáng HDR không ghi được thì lưu ảnh thường; máy không nén được HEIC thì dùng JPEG.
        let ways: [(UTType, Layer?)] = [(.heic, glow), (.heic, nil), (.jpeg, nil)]
        for (type, extra) in ways {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("DualCam-dep-\(UUID().uuidString)").appendingPathExtension(type == .heic ? "heic" : "jpg")
            if let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) {
                CGImageDestinationAddImage(destination, result, details as CFDictionary)
                if let extra { CGImageDestinationAddAuxiliaryDataInfo(destination, extra.type, extra.info as CFDictionary) }
                if CGImageDestinationFinalize(destination) {
                    Log.save.notice("lam dep anh: \(result.width)x\(result.height) hdr=\(extra != nil) \(Int(Date().timeIntervalSince(started) * 1000)) ms")
                    return url
                }
            }
            try? FileManager.default.removeItem(at: url)
        }
        throw BeautyProblem.cannotSave
    }

    /// Thông tin chụp của ảnh gốc. Bỏ mã ghép Live Photo: ảnh mới không có phim đi kèm.
    private static func details(of file: CGImageSource, _ index: Int, orientation: CGImagePropertyOrientation) -> [CFString: Any] {
        var info = CGImageSourceCopyPropertiesAtIndex(file, index, nil) as? [CFString: Any] ?? [:]
        if var maker = info[kCGImagePropertyMakerAppleDictionary] as? [String: Any] {
            maker[LivePhotoPair.makerKey] = nil
            info[kCGImagePropertyMakerAppleDictionary] = maker
        }
        info[kCGImagePropertyOrientation] = orientation.rawValue
        info[kCGImageDestinationLossyCompressionQuality] = 0.92
        return info
    }

    // MARK: - Phần sáng HDR

    /// Lớp cho biết chỗ nào sáng hơn trắng trên màn hình HDR. Mất nó thì ảnh mới trông tối hơn ảnh gốc.
    private static func gainMap(of file: CGImageSource, _ index: Int) -> Layer? {
        var types = [kCGImageAuxiliaryDataTypeHDRGainMap]
        if #available(iOS 18.0, *) { types.append(kCGImageAuxiliaryDataTypeISOGainMap) }
        for type in types {
            if let info = CGImageSourceCopyAuxiliaryDataInfoAtIndex(file, index, type) as? [CFString: Any] { return (type, info) }
        }
        return nil
    }

    /// Thon mặt, to mắt làm hình dời đi vài điểm ảnh: nắn lớp HDR theo, để không có viền sáng lệch quanh mặt.
    private func reshaped(_ info: [CFString: Any], as still: StillPicture, face: DetectedFace, params: BeautyParams) -> [CFString: Any] {
        guard params.slimming > 0.001 || params.eyes > 0.001,
              let data = info[kCGImageAuxiliaryDataInfoData] as? Data,
              let shape = info[kCGImageAuxiliaryDataInfoDataDescription] as? [CFString: Any],
              (shape[kCGImagePropertyPixelFormat] as? NSNumber)?.uint32Value == kCVPixelFormatType_OneComponent8,
              let width = (shape[kCGImagePropertyWidth] as? NSNumber)?.intValue,
              let height = (shape[kCGImagePropertyHeight] as? NSNumber)?.intValue,
              let row = (shape[kCGImagePropertyBytesPerRow] as? NSNumber)?.intValue,
              width > 0, height > 0, row >= width, data.count >= row * height else { return info }
        let layer = CIImage(bitmapData: data, bytesPerRow: row, size: CGSize(width: width, height: height), format: .R8, colorSpace: nil)
        let moved = BeautyFilter().reshaped(layer.oriented(still.orientation), face: face, params: params).oriented(still.orientation.inverse)
        var bytes = data
        bytes.withUnsafeMutableBytes { memory in
            guard let start = memory.baseAddress else { return }
            context.render(moved, toBitmap: start, rowBytes: row, bounds: CGRect(x: 0, y: 0, width: width, height: height),
                           format: .R8, colorSpace: nil)
        }
        var result = info
        result[kCGImageAuxiliaryDataInfoData] = bytes
        return result
    }
}
