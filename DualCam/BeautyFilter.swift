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
