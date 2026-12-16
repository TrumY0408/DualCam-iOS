import CoreImage
import CoreImage.CIFilterBuiltins

/// Làm đẹp theo từng khuôn mặt:
/// - làm mịn da và làm sáng da chỉ trong vùng da mặt: mặt nạ hình elip theo từng khuôn mặt, khoét
///   mắt / lông mày / môi để giữ nét; làm mờ ở nửa độ phân giải rồi trộn có "giữ cạnh": chỗ chênh lệch
///   lớn (viền mũi, tóc, kính) giữ nguyên, chỗ chênh lệch nhỏ (lỗ chân lông, mụn, vết thâm) được làm mịn,
/// - trắng răng: chỉ làm trắng phần sáng bên trong miệng khi miệng mở,
/// - thon mặt và to mắt: bóp nhẹ vùng cằm / hai má, phóng nhẹ quanh mắt.
/// Các phép tính chạy thẳng trên màu của camera (gamma), không đổi qua lại không gian màu tuyến tính.
final class BeautyFilter {

    func apply(to image: CIImage, faces: [DetectedFace], params: BeautyParams) -> CIImage {
        let extent = image.extent
        guard !faces.isEmpty, extent.width > 0, extent.height > 0, params.isActive else { return image }
        let smoothing = params.smoothing
        let brightening = params.brightening

        let shapes = faces.map { FaceShape(face: $0, extent: extent) }
        // Chỉ xử lý trong vùng quanh các khuôn mặt để tiết kiệm GPU.
        let region = shapes.map(\.bounds)
            .reduce(CGRect.null) { $0.union($1) }
            .insetBy(dx: -32, dy: -32)
            .intersection(extent)
            .integral
        guard !region.isNull, region.width > 1, region.height > 1 else { return image }

        let faceMask = Self.faceMask(shapes)
        var result = image

        if smoothing > 0.001 {
            let skinMask = Self.multiply(faceMask, Self.featureHoles(shapes))
            let faceWidth = shapes.map(\.faceWidth).max() ?? extent.width * 0.3

            let scale: CGFloat = 0.5
            let down = CGAffineTransform(scaleX: scale, y: scale)
            let up = CGAffineTransform(scaleX: 1 / scale, y: 1 / scale)
            let small = image.transformed(by: down)
            let sigma = max(1.0, Double(faceWidth * scale) * (0.010 + 0.035 * smoothing))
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
            result = Self.whitenTeeth(result, shapes: shapes, amount: params.teeth, region: region)
        }

        // Biến dạng làm sau cùng để các mặt nạ phía trên vẫn khớp đúng vị trí gốc.
        if params.slimming > 0.001 || params.eyes > 0.001 {
            result = Self.reshape(result, shapes: shapes, slimming: params.slimming, eyes: params.eyes)
        }

        return result.cropped(to: extent)
    }

    // MARK: - Trắng răng

    private static func whitenTeeth(_ image: CIImage, shapes: [FaceShape], amount: Double, region: CGRect) -> CIImage {
        var mouthMask = CIImage(color: .black)
        var hasOpenMouth = false
        for shape in shapes {
            guard let mouth = shape.innerLips, let lipsWidth = shape.lipsWidth, lipsWidth > 0 else { continue }
            // Miệng mở càng rộng càng rõ; miệng khép thì bỏ qua (không làm nhạt màu môi).
            let openness = mouth.height / lipsWidth
            let open = min(1, max(0, (openness - 0.05) / 0.10))
            guard open > 0.01 else { continue }
            hasOpenMouth = true
            let ellipse = Self.ellipse(center: CGPoint(x: mouth.midX, y: mouth.midY),
                                       radii: CGSize(width: mouth.width * 0.55, height: mouth.height * 0.6),
                                       angle: shape.angle,
                                       inside: CIColor(red: open, green: open, blue: open),
                                       outside: .black,
                                       softness: 0.45)
            mouthMask = ellipse.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: mouthMask])
        }
        guard hasOpenMouth else { return image }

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

    private static func reshape(_ image: CIImage, shapes: [FaceShape], slimming: Double, eyes: Double) -> CIImage {
        var output = image
        for shape in shapes {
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
                    output = output.applyingFilter("CIBumpDistortion", parameters: [
                        kCIInputCenterKey: CIVector(x: eye.midX, y: eye.midY),
                        kCIInputRadiusKey: max(eye.width * 1.5, shape.box.width * 0.12),
                        kCIInputScaleKey: 0.32 * eyes
                    ])
                }
            }
        }
        return output
    }

    // MARK: - Hình dạng khuôn mặt (pixel, gốc dưới-trái)

    private struct FaceShape {
        let center: CGPoint
        let radii: CGSize
        let angle: CGFloat
        let faceWidth: CGFloat
        let holes: [(center: CGPoint, radii: CGSize)]
        /// Khung mặt, hai mắt, viền trong của môi (pixel).
        let box: CGRect
        let eyes: [CGRect]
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
            eyes = [face.leftEye, face.rightEye].compactMap { $0 }.map(toPixels)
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
            faceWidth = box.width

            var holes: [(CGPoint, CGSize)] = []
            for eye in [face.leftEye, face.rightEye].compactMap({ $0 }).map(toPixels) {
                holes.append((CGPoint(x: eye.midX, y: eye.midY),
                              CGSize(width: max(eye.width * 0.78, box.width * 0.07),
                                     height: max(eye.height * 1.2, eye.width * 0.38, box.height * 0.04))))
            }
            for brow in [face.leftBrow, face.rightBrow].compactMap({ $0 }).map(toPixels) {
                holes.append((CGPoint(x: brow.midX, y: brow.midY),
                              CGSize(width: brow.width * 0.6,
                                     height: max(brow.height * 1.3, brow.width * 0.18))))
            }
            if let lips = face.lips.map(toPixels) {
                holes.append((CGPoint(x: lips.midX, y: lips.midY),
                              CGSize(width: lips.width * 0.62, height: max(lips.height * 0.75, lips.width * 0.22))))
            }
            self.holes = holes.map { (center: $0.0, radii: $0.1) }
        }

        var bounds: CGRect {
            let r = max(radii.width, radii.height)
            return CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
        }
    }

    // MARK: - Mặt nạ

    private static func faceMask(_ shapes: [FaceShape]) -> CIImage {
        var mask = CIImage(color: .black)
        for shape in shapes {
            let ellipse = Self.ellipse(center: shape.center, radii: shape.radii, angle: shape.angle,
                                       inside: .white, outside: .black, softness: 0.35)
            mask = ellipse.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: mask])
        }
        return mask
    }

    private static func featureHoles(_ shapes: [FaceShape]) -> CIImage {
        var mask = CIImage(color: .white)
        for shape in shapes {
            for hole in shape.holes {
                let ellipse = Self.ellipse(center: hole.center, radii: hole.radii, angle: shape.angle,
                                           inside: .black, outside: .white, softness: 0.5)
                mask = ellipse.applyingFilter("CIMinimumCompositing", parameters: [kCIInputBackgroundImageKey: mask])
            }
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
