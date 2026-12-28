import CoreImage
import CoreImage.CIFilterBuiltins

/// Làm đẹp một khuôn mặt (mặt to nhất, xem `DetectedFace.isMain`):
/// - làm mịn da và làm sáng da chỉ trong vùng da mặt: mặt nạ hình elip theo khuôn mặt, khoét
///   mắt / lông mày / môi để giữ nét; làm mờ ở nửa độ phân giải rồi trộn có "giữ cạnh": chỗ chênh lệch
///   lớn (viền mũi, tóc, kính) giữ nguyên, chỗ chênh lệch nhỏ (lỗ chân lông, mụn, vết thâm) được làm mịn,
/// - trắng răng: chỉ làm trắng phần sáng bên trong miệng khi miệng mở,
/// - thon mặt và to mắt: bóp nhẹ vùng cằm / hai má, phóng nhẹ quanh mắt.
/// Các phép tính chạy thẳng trên màu của camera (gamma), không đổi qua lại không gian màu tuyến tính.
///
/// Chuỗi bộ lọc luôn cùng một cấu trúc, dù mặt thiếu mắt, mày hay môi: cấu trúc đổi thì Core Image phải biên dịch lại
/// ngay lúc dựng khung, hình đứng một nhịp. Tới bản 2.4 mỗi khuôn mặt nối thêm một chuỗi riêng, quay giữa đám đông
/// bị giật.
final class BeautyFilter {

    func apply(to image: CIImage, face: DetectedFace?, params: BeautyParams) -> CIImage {
        let extent = image.extent
        guard let face, extent.width > 0, extent.height > 0, params.isActive else { return image }
        let smoothing = params.smoothing
        let brightening = params.brightening

        let shape = FaceShape(face: face, extent: extent)
        // Chỉ xử lý trong vùng quanh khuôn mặt để tiết kiệm GPU.
        let region = shape.bounds
            .insetBy(dx: -32, dy: -32)
            .intersection(extent)
            .integral
        guard !region.isNull, region.width > 1, region.height > 1 else { return image }

        let faceMask = Self.ellipse(center: shape.center, radii: shape.radii, angle: shape.angle,
                                    inside: .white, outside: .black, softness: 0.35)
        var result = image

        if smoothing > 0.001 {
            let skinMask = Self.multiply(faceMask, Self.featureHoles(shape))

            let scale: CGFloat = 0.5
            let down = CGAffineTransform(scaleX: scale, y: scale)
            let up = CGAffineTransform(scaleX: 1 / scale, y: 1 / scale)
            let small = image.transformed(by: down)
            let sigma = max(1.0, Double(shape.box.width * scale) * (0.010 + 0.035 * smoothing))
            let blurredSmall = small.clampedToExtent()
                .applyingGaussianBlur(sigma: sigma)
                .cropped(to: small.extent)

            // Trọng số giữ cạnh: 1 ở vùng phẳng, về 0 ở cạnh mạnh.
            let k = 9.0 - 5.0 * smoothing
            let edgeWeightSmall = blurredSmall
                .applyingFilter("CIDifferenceBlendMode", parameters: [kCIInputBackgroundImageKey: small])
                .applyingFilter("CIMaximumComponent")
                .applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: CGFloat(-k), y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: CGFloat(-k), z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: CGFloat(-k), w: 0),
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputBiasVector": CIVector(x: 1, y: 1, z: 1, w: 1)
                ])
                .applyingFilter("CIColorClamp")
                .applyingGaussianBlur(sigma: 1.5)

            let blurred = blurredSmall.transformed(by: up).cropped(to: extent)
            let edgeWeight = edgeWeightSmall.transformed(by: up).cropped(to: extent)
            let strength = min(0.95, 0.15 + 0.8 * smoothing)
            let mask = Self.scale(Self.multiply(skinMask, edgeWeight), by: strength)

            result = blurred
                .applyingFilter("CIBlendWithMask", parameters: [
                    kCIInputBackgroundImageKey: image,
                    kCIInputMaskImageKey: mask
                ])
                .cropped(to: region)
                .composited(over: image)
        }

        if brightening > 0.001 {
            let brightened = result
                .applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: 0.28 * brightening])
                .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1 - 0.12 * brightening])
            result = brightened
                .applyingFilter("CIBlendWithMask", parameters: [
                    kCIInputBackgroundImageKey: result,
                    kCIInputMaskImageKey: Self.scale(faceMask, by: 0.85)
                ])
                .cropped(to: region)
                .composited(over: result)
        }

        if params.teeth > 0.001 {
            result = Self.whitenTeeth(result, shape: shape, amount: params.teeth, region: region)
        }

        // Biến dạng làm sau cùng để các mặt nạ phía trên vẫn khớp đúng vị trí gốc.
        if params.slimming > 0.001 || params.eyes > 0.001 {
            result = Self.reshape(result, shape: shape, slimming: params.slimming, eyes: params.eyes)
        }

        return result.cropped(to: extent)
    }

    // MARK: - Làm đẹp tự nhiên cho video đã quay

    /// Kiểu nhẹ tay, không lộ vết sửa, cho video làm đẹp sau khi quay (không cần kịp 60 hình/giây):
    /// - chỉ mờ mụn, vết thâm, chỗ da không đều; vân da và lỗ chân lông được trả lại nên da không thành nhựa,
    /// - chỉ đụng chỗ có màu da (`skin`, xem `SkinTone`): tóc, râu, kính, nền không bị mờ hay sáng theo,
    /// - làm sáng phần tối và vừa, giữ độ tươi của da; cổ và tai sáng theo để mặt không trắng hơn cổ,
    /// - thon mặt, to mắt, trắng răng nhẹ hơn kiểu chụp ảnh, kéo hết thanh vẫn giống người thật.
    func retouch(_ image: CIImage, face: DetectedFace, skin: Data, params: BeautyParams) -> CIImage {
        let extent = image.extent
        guard extent.width > 0, extent.height > 0, params.isActive else { return image }
        let shape = FaceShape(face: face, extent: extent)
        let size = shape.box.width
        let drop = shape.box.height * 0.35
        // Mặt, tai và cổ.
        let head = Oval(center: CGPoint(x: shape.center.x + sin(shape.angle) * drop, y: shape.center.y - cos(shape.angle) * drop),
                        radii: CGSize(width: size * 1.15, height: shape.box.height * 1.45))
        let reach = max(head.radii.width, head.radii.height)
        let region = CGRect(x: head.center.x - reach, y: head.center.y - reach, width: reach * 2, height: reach * 2)
            .union(shape.bounds)
            .intersection(extent)
            .integral
        guard !region.isNull, region.width > 1, region.height > 1 else { return image }

        func blur(_ picture: CIImage, _ sigma: CGFloat) -> CIImage {
            picture.clampedToExtent().applyingGaussianBlur(sigma: Double(sigma)).cropped(to: extent)
        }
        /// a - b, chỗ âm thành 0.
        func minus(_ a: CIImage, _ b: CIImage) -> CIImage {
            b.applyingFilter("CISubtractBlendMode", parameters: [kCIInputBackgroundImageKey: a]).applyingFilter("CIColorClamp")
        }

        /// Dựng xong bước này rồi mới sang bước sau. Để Core Image gộp hết vào một bộ lọc thì biên dịch rất lâu, nhất là khi
        /// không thon mặt (nắn hình vốn tự tách bước).
        func done(_ picture: CIImage) -> CIImage { picture.cropped(to: region).insertingIntermediate(cache: false) }

        let looksLikeSkin = done(blur(blur(image, max(1, size * 0.008))
            .applyingFilter("CIColorCube", parameters: ["inputCubeDimension": SkinTone.cubeSide, "inputCubeData": skin]), max(1, size * 0.012)))
        var result = image

        if params.smoothing > 0.001 {
            let amount = CGFloat(params.smoothing)
            // Ba lớp: vân da (nhỏ hơn `light`), mụn và vết không đều (giữa `light` và `base`), khối sáng tối (`base`).
            let light = blur(image, max(0.8, size * 0.004))
            let half = image.transformed(by: CGAffineTransform(scaleX: 0.5, y: 0.5))
            let base = half.clampedToExtent()
                .applyingGaussianBlur(sigma: Double(max(1, size * (0.012 + 0.022 * amount) * 0.5)))
                .cropped(to: half.extent)
                .transformed(by: CGAffineTransform(scaleX: 2, y: 2))
                .cropped(to: extent)
            // Trọng số giữ cạnh: 1 ở vùng phẳng, về 0 ở cạnh mạnh (viền mũi, tóc, kính).
            let edges = light
                .applyingFilter("CIDifferenceBlendMode", parameters: [kCIInputBackgroundImageKey: base])
                .applyingFilter("CIMaximumComponent")
                .applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: -5, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: -5, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: -5, w: 0),
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                    "inputBiasVector": CIVector(x: 1, y: 1, z: 1, w: 0)
                ])
                .applyingFilter("CIColorClamp")
            // Bỏ lớp giữa, trả lại phần lớn vân da.
            let texture = 0.9 - 0.3 * params.smoothing
            let lighter = Self.scale(minus(image, light), by: texture)
                .applyingFilter("CILinearDodgeBlendMode", parameters: [kCIInputBackgroundImageKey: base])
            let evened = minus(lighter, Self.scale(minus(light, image), by: texture))

            let face = Self.multiply(Self.ellipse(center: shape.center, radii: shape.radii, angle: shape.angle,
                                                  inside: .white, outside: .black, softness: 0.35), Self.featureHoles(shape))
            let mask = Self.scale(Self.multiply(Self.multiply(face, looksLikeSkin), blur(edges, max(1, size * 0.006))),
                                  by: 0.25 + 0.65 * params.smoothing)
            result = done(evened
                .applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: image, kCIInputMaskImageKey: mask]))
                .composited(over: image)
        }

        if params.brightening > 0.001 {
            let around = Self.ellipse(center: head.center, radii: head.radii, angle: shape.angle,
                                      inside: .white, outside: .black, softness: 0.7)
            result = done(result
                .applyingFilter("CIGammaAdjust", parameters: ["inputPower": 1 - 0.18 * params.brightening])
                .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1 + 0.15 * params.brightening])
                .applyingFilter("CIBlendWithMask", parameters: [
                    kCIInputBackgroundImageKey: result,
                    kCIInputMaskImageKey: Self.multiply(around, looksLikeSkin)
                ]))
                .composited(over: result)
        }

        if params.teeth > 0.001 {
            result = Self.whitenTeeth(result, shape: shape, amount: params.teeth * 0.6, region: region)
        }
        if params.slimming > 0.001 || params.eyes > 0.001 {
            result = Self.reshape(result, shape: shape, slimming: params.slimming * 0.6, eyes: params.eyes * 0.55)
        }
        return result.cropped(to: extent)
    }

    /// Chỉ nắn hình như `retouch` đã nắn, cho lớp đi kèm của ảnh (phần sáng HDR).
    func reshaped(_ image: CIImage, face: DetectedFace, params: BeautyParams) -> CIImage {
        Self.reshape(image.clampedToExtent(), shape: FaceShape(face: face, extent: image.extent),
                     slimming: params.slimming * 0.6, eyes: params.eyes * 0.55).cropped(to: image.extent)
    }

    // MARK: - Trắng răng

    private static func whitenTeeth(_ image: CIImage, shape: FaceShape, amount: Double, region: CGRect) -> CIImage {
        // Miệng mở càng rộng càng rõ; miệng khép hoặc không thấy miệng thì mặt nạ đen (không làm nhạt màu môi).
        var open: CGFloat = 0
        var mouth = shape.nowhere
        if let lips = shape.innerLips, lips.width > 0, lips.height > 0, let lipsWidth = shape.lipsWidth, lipsWidth > 0 {
            mouth = Oval(center: CGPoint(x: lips.midX, y: lips.midY),
                         radii: CGSize(width: lips.width * 0.55, height: lips.height * 0.6))
            open = min(1, max(0, (lips.height / lipsWidth - 0.05) / 0.10))
        }
        let mouthMask = Self.ellipse(center: mouth.center, radii: mouth.radii, angle: shape.angle,
                                     inside: CIColor(red: open, green: open, blue: open), outside: .black,
                                     softness: 0.45)

        // Chỉ chỗ sáng (răng) mới được làm trắng, khoang miệng tối giữ nguyên.
        let gain: CGFloat = 3.5
        let brightOnly = image
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0.299 * gain, y: 0.587 * gain, z: 0.114 * gain, w: 0),
                "inputGVector": CIVector(x: 0.299 * gain, y: 0.587 * gain, z: 0.114 * gain, w: 0),
                "inputBVector": CIVector(x: 0.299 * gain, y: 0.587 * gain, z: 0.114 * gain, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: -0.58 * gain, y: -0.58 * gain, z: -0.58 * gain, w: 0)
            ])
            .applyingFilter("CIColorClamp")
        let mask = scale(multiply(mouthMask, brightOnly), by: min(1, 0.95 * amount))

        let whitened = image
            .applyingFilter("CIColorControls", parameters: [
                kCIInputSaturationKey: 1 - 0.75 * amount,
                kCIInputBrightnessKey: 0.05 * amount
            ])
            .applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: 0.12 * amount])
        return whitened
            .applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: image,
                kCIInputMaskImageKey: mask
            ])
            .cropped(to: region)
            .composited(over: image)
    }

    // MARK: - Thon mặt, to mắt

    private static func reshape(_ image: CIImage, shape: FaceShape, slimming: Double, eyes: Double) -> CIImage {
        var output = image
        if slimming > 0.001 {
            // Bóp nhẹ vào trong quanh vùng hàm / hai má (dưới tâm mặt, theo hướng nghiêng đầu).
            let down = CGPoint(x: sin(shape.angle), y: -cos(shape.angle))
            let offset = shape.box.height * 0.18
            let center = CGPoint(x: shape.box.midX + down.x * offset, y: shape.box.midY + down.y * offset)
            output = output.applyingFilter("CIBumpDistortion", parameters: [
                kCIInputCenterKey: CIVector(x: center.x, y: center.y),
                kCIInputRadiusKey: shape.box.width * 0.65,
                kCIInputScaleKey: -0.30 * slimming
            ])
        }
        if eyes > 0.001 {
            for eye in shape.eyes {
                // Không thấy mắt thì phóng ở giữa mặt, lệch chưa tới nửa điểm ảnh. Nhỏ hơn nữa thì Core Image bỏ hẳn
                // bước này, chuỗi lại đổi.
                let spot = eye ?? CGRect(x: shape.box.midX, y: shape.box.midY, width: 0, height: 0)
                output = output.applyingFilter("CIBumpDistortion", parameters: [
                    kCIInputCenterKey: CIVector(x: spot.midX, y: spot.midY),
                    kCIInputRadiusKey: max(spot.width * 1.5, shape.box.width * 0.12),
                    kCIInputScaleKey: eye == nil ? 0.01 : 0.32 * eyes
                ])
            }
        }
        return output
    }

    // MARK: - Hình dạng khuôn mặt (pixel, gốc dưới-trái)

    private struct Oval {
        let center: CGPoint
        let radii: CGSize
    }

    private struct FaceShape {
        let center: CGPoint
        let radii: CGSize
        let angle: CGFloat
        /// Hai mắt, hai lông mày, môi. Không thấy phần nào thì phần đó nằm ở `nowhere`, danh sách luôn đủ năm.
        let holes: [Oval]
        /// Chỗ ngoài hình, để một hình elip không có tác dụng gì mà chuỗi bộ lọc vẫn giữ nguyên.
        let nowhere: Oval
        /// Khung mặt, hai mắt (luôn đủ hai chỗ), viền trong của môi (pixel).
        let box: CGRect
        let eyes: [CGRect?]
        let innerLips: CGRect?
        let lipsWidth: CGFloat?

        init(face: DetectedFace, extent: CGRect) {
            func toPixels(_ r: CGRect) -> CGRect {
                CGRect(x: extent.minX + r.minX * extent.width,
                       y: extent.minY + r.minY * extent.height,
                       width: r.width * extent.width,
                       height: r.height * extent.height)
            }
            let box = toPixels(face.boundingBox)
            self.box = box
            eyes = [face.leftEye, face.rightEye].map { $0.map(toPixels) }
            innerLips = face.innerLips.map(toPixels)
            lipsWidth = face.lips.map(toPixels)?.width

            // Góc nghiêng đầu tính từ hai mắt (cùng hệ toạ độ với ảnh).
            var angle: CGFloat = 0
            if let l = face.leftEye, let r = face.rightEye {
                let p1 = CGPoint(x: toPixels(l).midX, y: toPixels(l).midY)
                let p2 = CGPoint(x: toPixels(r).midX, y: toPixels(r).midY)
                let (a, b) = p1.x <= p2.x ? (p1, p2) : (p2, p1)
                angle = atan2(b.y - a.y, b.x - a.x)
            }
            self.angle = angle

            // Khung Vision thường cắt mất trán: dời elip lên theo hướng đầu.
            let lift = box.height * 0.08
            center = CGPoint(x: box.midX - sin(angle) * lift, y: box.midY + cos(angle) * lift)
            radii = CGSize(width: box.width * 0.58, height: box.height * 0.70)

            let nowhere = Oval(center: CGPoint(x: extent.minX - 100, y: extent.minY - 100), radii: CGSize(width: 1, height: 1))
            self.nowhere = nowhere
            func hole(_ part: CGRect?, _ radii: (CGRect) -> CGSize) -> Oval {
                guard let r = part.map(toPixels), r.width > 0 else { return nowhere }
                return Oval(center: CGPoint(x: r.midX, y: r.midY), radii: radii(r))
            }
            func eye(_ r: CGRect) -> CGSize {
                CGSize(width: max(r.width * 0.78, box.width * 0.07),
                       height: max(r.height * 1.2, r.width * 0.38, box.height * 0.04))
            }
            func brow(_ r: CGRect) -> CGSize {
                CGSize(width: r.width * 0.6, height: max(r.height * 1.3, r.width * 0.18))
            }
            func lips(_ r: CGRect) -> CGSize {
                CGSize(width: r.width * 0.62, height: max(r.height * 0.75, r.width * 0.22))
            }
            holes = [hole(face.leftEye, eye), hole(face.rightEye, eye),
                     hole(face.leftBrow, brow), hole(face.rightBrow, brow), hole(face.lips, lips)]
        }

        var bounds: CGRect {
            let r = max(radii.width, radii.height)
            return CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
        }
    }

    // MARK: - Mặt nạ

    private static func featureHoles(_ shape: FaceShape) -> CIImage {
        var mask = CIImage(color: .white)
        for hole in shape.holes {
            let ellipse = Self.ellipse(center: hole.center, radii: hole.radii, angle: shape.angle,
                                       inside: .black, outside: .white, softness: 0.5)
            mask = ellipse.applyingFilter("CIMinimumCompositing", parameters: [kCIInputBackgroundImageKey: mask])
        }
        return mask
    }

    /// Elip mềm: gradient tròn được kéo giãn, xoay và dời tới vị trí.
    private static func ellipse(center: CGPoint, radii: CGSize, angle: CGFloat,
                                inside: CIColor, outside: CIColor, softness: CGFloat) -> CIImage {
        let unit: CGFloat = 100
        let gradient = CIFilter.radialGradient()
        gradient.center = .zero
        gradient.radius0 = Float(unit * (1 - softness))
        gradient.radius1 = Float(unit)
        gradient.color0 = inside
        gradient.color1 = outside
        guard let output = gradient.outputImage, radii.width > 0, radii.height > 0 else {
            return CIImage(color: outside)
        }
        let transform = CGAffineTransform(scaleX: radii.width / unit, y: radii.height / unit)
            .concatenating(CGAffineTransform(rotationAngle: angle))
            .concatenating(CGAffineTransform(translationX: center.x, y: center.y))
        return output.transformed(by: transform)
    }

    private static func multiply(_ a: CIImage, _ b: CIImage) -> CIImage {
        a.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: b])
    }

    private static func scale(_ mask: CIImage, by factor: Double) -> CIImage {
        let f = CGFloat(factor)
        return mask.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: f, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: f, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: f, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0)
        ])
    }
}

/// Màu da đo ngay trên khuôn mặt đang làm đẹp, nên đúng với mọi màu da và ánh sáng.
struct SkinTone {
    static let cubeSide = 32
    var y, cb, cr: Double

    init(red: Double, green: Double, blue: Double) {
        y = 0.2126 * red + 0.7152 * green + 0.0722 * blue
        cb = 0.5 + (blue - y) / 1.8556
        cr = 0.5 + (red - y) / 1.5748
    }

    /// Lấy màu giữa (trung vị) của vùng má và mũi, để lỗ mũi hay vệt bóng sáng không làm lệch.
    init?(picture: CGImage, face: DetectedFace) {
        let box = face.boundingBox, width = CGFloat(picture.width), height = CGFloat(picture.height)
        let cheeks = CGRect(x: (box.minX + box.width * 0.22) * width, y: (1 - box.minY - box.height * 0.55) * height,
                            width: box.width * 0.56 * width, height: box.height * 0.25 * height)
            .intersection(CGRect(x: 0, y: 0, width: width, height: height))
        let side = 24
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        guard !cheeks.isNull, cheeks.width >= 2, cheeks.height >= 2, let part = picture.cropping(to: cheeks) else { return nil }
        let drawn: Bool = bytes.withUnsafeMutableBytes { memory in
            // Cùng không gian màu với ảnh: giữ nguyên con số, như lúc Core Image xử lý.
            for space in [picture.colorSpace, CGColorSpaceCreateDeviceRGB()].compactMap({ $0 }) {
                guard let context = CGContext(data: memory.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                              bytesPerRow: side * 4, space: space,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { continue }
                context.draw(part, in: CGRect(x: 0, y: 0, width: side, height: side))
                return true
            }
            return false
        }
        guard drawn else { return nil }
        func middle(_ channel: Int) -> Double {
            Double(stride(from: channel, to: bytes.count, by: 4).map { bytes[$0] }.sorted()[side * side / 2]) / 255
        }
        self.init(red: middle(0), green: middle(1), blue: middle(2))
    }

    /// Đi dần về màu vừa đo, để độ sáng của da không nháy theo từng khung.
    func moved(toward next: SkinTone, by share: Double) -> SkinTone {
        var result = self
        result.y += (next.y - y) * share
        result.cb += (next.cb - cb) * share
        result.cr += (next.cr - cr) * share
        return result
    }

    func distance(to other: SkinTone) -> Double {
        max(abs(y - other.y), abs(cb - other.cb), abs(cr - other.cr))
    }

    /// Bảng màu cho `CIColorCube`: trắng với màu giống da, đen với màu khác, chuyển dần ở giữa.
    func cube() -> Data {
        func ramp(_ value: Double, _ from: Double, _ to: Double) -> Double {
            let t = min(1, max(0, (value - from) / (to - from)))
            return t * t * (3 - 2 * t)
        }
        // Da càng nhạt màu thì khoảng cho phép càng hẹp.
        let strength = hypot(cb - 0.5, cr - 0.5)
        let near = max(0.03, strength * 0.55), far = max(0.06, strength * 1.05)
        let side = Self.cubeSide, last = Double(side - 1)
        var values = [Float](repeating: 1, count: side * side * side * 4)
        var index = 0
        for blue in 0..<side {
            for green in 0..<side {
                for red in 0..<side {
                    let color = SkinTone(red: Double(red) / last, green: Double(green) / last, blue: Double(blue) / last)
                    let same = 1 - ramp(hypot(color.cb - cb, color.cr - cr), near, far)
                    // Tối hơn da nhiều là tóc, mày, râu, bóng đổ.
                    let weight = Float(same * ramp(color.y, y * 0.40, y * 0.70))
                    values[index] = weight
                    values[index + 1] = weight
                    values[index + 2] = weight
                    index += 4
                }
            }
        }
        return values.withUnsafeBufferPointer { Data(buffer: $0) }
    }
}

/// Bộ lọc màu toàn khung.
enum ColorFilterRenderer {
    static func apply(_ filter: ColorFilter, to image: CIImage) -> CIImage {
        let output: CIImage
        switch filter {
        case .original:
            return image
        case .vivid:
            output = image
                .applyingFilter("CIVibrance", parameters: ["inputAmount": 0.6])
                .applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: 1.06, kCIInputSaturationKey: 1.08])
        case .warm:
            output = channelScale(image, r: 1.08, g: 1.02, b: 0.90)
        case .cool:
            output = channelScale(image, r: 0.92, g: 1.0, b: 1.08)
        case .mono:
            output = image.applyingFilter("CIPhotoEffectMono")
        case .vintage:
            output = image.applyingFilter("CIPhotoEffectTransfer")
        }
        return output.cropped(to: image.extent)
    }

    private static func channelScale(_ image: CIImage, r: CGFloat, g: CGFloat, b: CGFloat) -> CIImage {
        image.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: r, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: g, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: b, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0)
        ])
    }
}
