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

    // MARK: - Làm đẹp tự nhiên cho ảnh, video đã có

    /// Mọi khuôn mặt đều đưa về rộng bấy nhiêu điểm ảnh rồi mới làm mịn: mặt to hay nhỏ đều cùng tác dụng, ảnh 48 MP cũng
    /// không nặng hơn, và cỡ các bước làm mờ không đổi theo khuôn mặt.
    private static let workWidth: CGFloat = 320

    /// Da sạch và đều màu mà vẫn là da thật, cho ảnh và video làm đẹp sau khi chụp / quay (không cần kịp 60 hình/giây).
    /// Mức chỉnh theo ảnh và video mẫu:
    /// - lấp đốm sẫm (mụn, nốt, chân râu) bằng màu da ngay cạnh, rồi mới làm mịn, nên không để lại quầng mờ quanh đốm,
    /// - đều màu: vết đỏ, vết vàng nâu, bóng râu lấy màu của vùng da quanh nó. Không kéo cả mặt về một màu: má, mũi vẫn hồng
    ///   hơn trán và cằm như người thật, quay nghiêng hay ngửa mặt thì màu không đổi,
    /// - giữ nét đường hàm, cánh mũi, rãnh má, chân tóc: chỗ nào hai bên khác độ sáng thì không làm mịn. Thiếu bước này mặt
    ///   mờ như phủ sương, cằm chảy vào cổ (bản 3.1),
    /// - màu da về gần tỉ lệ vàng / đỏ của mẫu, cả mặt lẫn cổ: da hồng tái ấm lên, da video HDR bớt cam,
    /// - quầng dưới mắt sáng thêm một chút; bóng đổ chỗ khác gần như để yên cho mặt có khối,
    /// - giữ một phần lỗ chân lông; bóng sáng trên trán, mũi trong và trắng hơn, nên da không thành nhựa, mặt không bẹt,
    /// - chỉ đụng chỗ có màu da (`skin`): tóc, mày, kính, nền không bị mờ hay sáng theo,
    /// - làm sáng phần tối và vừa, giữ độ tươi của da; cổ và tai sáng theo để mặt không trắng hơn cổ,
    /// - thon mặt, to mắt, trắng răng nhẹ hơn kiểu chụp ảnh, kéo hết thanh vẫn giống người thật.
    func retouch(_ image: CIImage, face: DetectedFace, skin: SkinTables, params: BeautyParams) -> CIImage {
        let extent = image.extent
        guard extent.width > 0, extent.height > 0, params.isActive else { return image }
        let shape = FaceShape(face: face, extent: extent)
        let size = max(1, shape.box.width)
        let drop = shape.box.height * 0.35
        // Mặt, tai và cổ.
        let head = Oval(center: CGPoint(x: shape.center.x + sin(shape.angle) * drop, y: shape.center.y - cos(shape.angle) * drop),
                        radii: CGSize(width: size * 1.15, height: shape.box.height * 1.45))
        let around = Self.ellipse(center: head.center, radii: head.radii, angle: shape.angle,
                                  inside: .white, outside: .black, softness: 0.7)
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
        func plus(_ a: CIImage, _ b: CIImage) -> CIImage {
            a.applyingFilter("CILinearDodgeBlendMode", parameters: [kCIInputBackgroundImageKey: b])
        }
        func blend(_ top: CIImage, over bottom: CIImage, _ mask: CIImage) -> CIImage {
            top.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: bottom, kCIInputMaskImageKey: mask])
        }
        func recolored(_ picture: CIImage, _ table: Data) -> CIImage {
            picture.applyingFilter("CIColorCube", parameters: ["inputCubeDimension": SkinTables.side, "inputCubeData": table])
        }

        // Đỏ: đúng màu da. Xanh lá: rộng hơn, nhận cả vết đỏ, vết vàng nâu, da trong bóng. Xanh dương: như xanh lá, trừ vệt bóng.
        let likeness = blur(recolored(blur(image, max(1, size * 0.008)), skin.likeness), max(1, size * 0.012))
        var result = image

        if params.smoothing > 0.001 {
            let amount = CGFloat(params.smoothing)
            // Ba lớp: vân da (nhỏ hơn `light`), đốm và vết không đều (giữa `light` và `base`), khối sáng tối (`base`).
            let light = blur(image, max(0.8, size * 0.004))
            let zoom = Self.workWidth / size
            let toSmall = CGAffineTransform(scaleX: zoom, y: zoom)
            let small = light.clampedToExtent().transformed(by: toSmall)
            let filled = small
                .applyingFilter("CIMorphologyRectangleMaximum", parameters: ["inputWidth": 7, "inputHeight": 7])
                .applyingFilter("CIMorphologyRectangleMinimum", parameters: ["inputWidth": 7, "inputHeight": 7])
            // Màu da quanh từng chỗ, tính từ da thôi: chỗ là tóc, nền thì thay bằng màu da chung.
            let tone = skin.tone.rgb, none = CIVector(x: 0, y: 0, z: 0, w: 0)
            let plain = small.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": none, "inputGVector": none, "inputBVector": none, "inputAVector": none,
                "inputBiasVector": CIVector(x: tone.red, y: tone.green, z: tone.blue, w: 1)
            ])
            let own = Self.channel(likeness, 1).clampedToExtent().transformed(by: toSmall)
            let local = blend(small, over: plain, Self.scale(own, by: 0.75)).applyingGaussianBlur(sigma: Double(Self.workWidth * 0.10))
            // Tóc, lông mày không được góp màu vào bước làm mịn, không thì da cạnh đó bị xám.
            let clean = blend(filled, over: local, own)
            let soft = Double(Self.workWidth * (0.010 + 0.014 * amount))
            let even = clean.applyingGaussianBlur(sigma: soft)
            // 1 ở vùng phẳng, về 0 ở ranh giới sáng tối. Xét cả vùng quanh đó: xét từng điểm thì ngay giữa ranh giới lại bị coi
            // là phẳng. Tính trên hình đã xoá hẳn các chấm, để mụn không bị coi là nét.
            let blank = clean
                .applyingFilter("CIMorphologyRectangleMaximum", parameters: ["inputWidth": 11, "inputHeight": 11])
                .applyingFilter("CIMorphologyRectangleMinimum", parameters: ["inputWidth": 11, "inputHeight": 11])
            // Nhân lên trước khi bình phương: số quá nhỏ thì Core Image làm tròn mất.
            let step = Self.scale(blank
                .applyingFilter("CIDifferenceBlendMode", parameters: [kCIInputBackgroundImageKey: blank.applyingGaussianBlur(sigma: soft)])
                .applyingFilter("CIMaximumComponent"), by: 1 / 0.018 / 4)
            let level = Self.scale(Self.multiply(step, step).applyingGaussianBlur(sigma: Double(Self.workWidth * 0.012)), by: -16, plus: 1.25)
                .applyingFilter("CIColorClamp")
            // Chỗ tối hơn da nhiều là sợi tóc, lông mày chứ không phải mụn: để yên.
            let bare = Self.scale(minus(even, small).applyingFilter("CIMaximumComponent"), by: -1 / 0.12, plus: 0.22 / 0.12)
                .applyingFilter("CIColorClamp")
                .applyingGaussianBlur(sigma: Double(Self.workWidth * 0.007))
            func back(_ picture: CIImage) -> CIImage {
                picture.transformed(by: CGAffineTransform(scaleX: 1 / zoom, y: 1 / zoom)).cropped(to: extent)
            }
            // Ở ranh giới sáng tối thì giữ khối của hình gốc, nhưng vân da vẫn được làm mịn như chỗ khác.
            let base = blend(back(even), over: light, back(level))
            let texture = 0.80 - 0.50 * params.smoothing
            let smooth = minus(plus(Self.scale(minus(image, light), by: texture), base), Self.scale(minus(light, image), by: texture))

            // Rộng hơn khung mặt nhiều: quay nghiêng thì khung không tới má gần tai. Tóc, nền đã có mặt nạ màu da chừa ra.
            let radii = CGSize(width: size * 0.80, height: shape.box.height * 0.88)
            let inner = Self.multiply(Self.ellipse(center: shape.center, radii: radii, angle: shape.angle,
                                                   inside: .white, outside: .black, softness: 0.30), Self.featureHoles(shape))
            let place = Self.multiply(inner, Self.channel(likeness, 1))
            let strength = 1 - pow(1 - min(1, params.smoothing), 2)
            result = blend(smooth, over: image, Self.scale(Self.multiply(place, back(bare)), by: strength))

            // Đều màu theo vùng da quanh đó, độ sáng giữ nguyên.
            let nearby = back(local)
            let toned = nearby.applyingFilter("CIColorBlendMode", parameters: [kCIInputBackgroundImageKey: result])
            result = blend(toned, over: result, Self.scale(Self.multiply(inner, Self.channel(likeness, 2)), by: min(1, 1.3 * params.smoothing)))

            // Đỡ tối ở chỗ sẫm, làm trong vệt bóng; dưới mắt được trọn mức, chỗ khác một phần ba.
            let lift = Self.scale(Self.underEyes(shape), by: 0.70, plus: 0.30)
            result = blend(recolored(result, skin.lifted), over: result,
                           Self.scale(Self.multiply(place, lift), by: min(1, 1.4 * params.smoothing)))
            // Màu da, trừ môi và mắt.
            let warm = Self.multiply(Self.multiply(around, Self.channel(likeness, 1)), Self.featureHoles(shape))
            let tint = skin.tint
            result = blend(Self.tinted(result, keep: tint.keep, add: tint.add), over: result,
                           Self.scale(warm, by: min(1, 1.8 * params.smoothing)))
                .cropped(to: region)
                .composited(over: image)
        }

        if params.brightening > 0.001 {
            let lifted = result
                .applyingFilter("CIGammaAdjust", parameters: ["inputPower": 1 - 0.18 * params.brightening])
                .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1 + 0.06 * params.brightening])
            result = blend(lifted, over: result, Self.multiply(around, Self.channel(likeness, 0)))
                .cropped(to: region)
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

    /// Hai quầng dưới mắt. Không thấy mắt thì elip nằm ngoài hình, chuỗi bộ lọc vẫn như cũ.
    private static func underEyes(_ shape: FaceShape) -> CIImage {
        var mask = CIImage(color: .black)
        for eye in shape.eyes {
            var spot = shape.nowhere
            if let eye, eye.width > 0 {
                let drop = eye.width * 0.52
                spot = Oval(center: CGPoint(x: eye.midX + sin(shape.angle) * drop, y: eye.midY - cos(shape.angle) * drop),
                            radii: CGSize(width: eye.width * 0.75, height: eye.width * 0.42))
            }
            mask = Self.ellipse(center: spot.center, radii: spot.radii, angle: shape.angle, inside: .white, outside: .black, softness: 0.8)
                .applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: mask])
        }
        return mask
    }

    /// Lấy riêng một kênh (0 đỏ, 1 xanh lá, 2 xanh dương) làm mặt nạ.
    private static func channel(_ image: CIImage, _ index: Int) -> CIImage {
        let pick = CIVector(x: index == 0 ? 1 : 0, y: index == 1 ? 1 : 0, z: index == 2 ? 1 : 0, w: 0)
        return image.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": pick, "inputGVector": pick, "inputBVector": pick,
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0)
        ])
    }

    /// Phần vàng mới = `keep` phần vàng cũ + `add` phần đỏ; độ sáng và phần đỏ giữ nguyên.
    private static func tinted(_ image: CIImage, keep: Double, add: Double) -> CIImage {
        let r: CGFloat = 0.2126, g: CGFloat = 0.7152, b: CGFloat = 0.0722
        let a = CGFloat(keep), k = CGFloat(add * 1.8556 / 1.5748), rest = 1 - a + k
        let blue = (r: rest * r - k, g: rest * g, b: rest * b + a)
        return image.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 1, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: -b * blue.r / g, y: 1 - b * blue.g / g, z: b * (1 - blue.b) / g, w: 0),
            "inputBVector": CIVector(x: blue.r, y: blue.g, z: blue.b, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0)
        ]).applyingFilter("CIColorClamp")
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

    private static func scale(_ mask: CIImage, by factor: Double, plus bias: Double = 0) -> CIImage {
        let f = CGFloat(factor), b = CGFloat(bias)
        return mask.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: f, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: f, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: f, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            "inputBiasVector": CIVector(x: b, y: b, z: b, w: 0)
        ])
    }
}

/// Màu da đo ngay trên khuôn mặt đang làm đẹp, nên đúng với mọi màu da và ánh sáng.
struct SkinTone {
    var y, cb, cr: Double

    init(red: Double, green: Double, blue: Double) {
        y = 0.2126 * red + 0.7152 * green + 0.0722 * blue
        cb = 0.5 + (blue - y) / 1.8556
        cr = 0.5 + (red - y) / 1.5748
    }

    init(y: Double, cb: Double, cr: Double) {
        self.y = y
        self.cb = cb
        self.cr = cr
    }

    var rgb: (red: Double, green: Double, blue: Double) {
        let red = y + 1.5748 * (cr - 0.5), blue = y + 1.8556 * (cb - 0.5)
        return (red, (y - 0.2126 * red - 0.0722 * blue) / 0.7152, blue)
    }

    /// Màu giữa (trung vị) của phần da trong khung mặt. Bỏ các điểm tối (tóc, mày, mắt, bóng đổ) và vài điểm sáng nhất
    /// (vệt bóng), nên quay nghiêng hay ngửa mặt thì số đo vẫn gần như cũ.
    init?(picture: CGImage, face: DetectedFace) {
        let box = face.boundingBox, width = CGFloat(picture.width), height = CGFloat(picture.height)
        let middle = CGRect(x: (box.minX + box.width * 0.12) * width, y: (1 - box.maxY + box.height * 0.15) * height,
                            width: box.width * 0.76 * width, height: box.height * 0.73 * height)
            .intersection(CGRect(x: 0, y: 0, width: width, height: height))
        let side = 24
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        guard !middle.isNull, middle.width >= 2, middle.height >= 2, let part = picture.cropping(to: middle) else { return nil }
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
        let pixels = stride(from: 0, to: bytes.count, by: 4)
            .map { SkinTone(red: Double(bytes[$0]) / 255, green: Double(bytes[$0 + 1]) / 255, blue: Double(bytes[$0 + 2]) / 255) }
            .sorted { $0.y < $1.y }
        let skin = pixels[pixels.count * 2 / 5..<pixels.count * 9 / 10]
        func median(_ part: KeyPath<SkinTone, Double>) -> Double { skin.map { $0[keyPath: part] }.sorted()[skin.count / 2] }
        self.init(y: median(\.y), cb: median(\.cb), cr: median(\.cr))
    }

    func distance(to other: SkinTone) -> Double {
        max(abs(y - other.y), abs(cb - other.cb), abs(cr - other.cr))
    }

    /// Cách pha lại màu da: phần vàng mới = `keep` phần vàng cũ + `add` phần đỏ, sao cho màu da này về tỉ lệ vàng / đỏ của
    /// mẫu. Pha như vậy thì chỗ hồng tái ấm lên nhiều, chỗ vàng sẵn (cằm, cổ) ấm lên ít. Da ngăm đổi ít hơn; da đã đủ vàng và
    /// đèn vàng giữ tỉ lệ cũ; ảnh đen trắng không có màu nên không đổi.
    /// `deep`: phim HDR, con số màu nén khác nên da trông cam hơn, phải bớt vàng.
    func tint(deep: Bool) -> (keep: Double, add: Double) {
        let ratio = min(2, max(0.3, (0.5 - cb) / max(0.004, cr - 0.5)))
        let goal = deep ? 1.10 : 0.86 - 0.14 * min(1, max(0, (0.60 - y) / 0.25))
        let keep = 0.65
        return (keep, min(ratio * 1.6, max(ratio * (deep ? 0.88 : 1), goal)) - keep * ratio)
    }
}

/// Bảng màu cho `CIColorCube`, dựng từ màu da đo được.
struct SkinTables {
    static let side = 32
    let tone: SkinTone
    let tint: (keep: Double, add: Double)
    /// Màu này giống da tới đâu. Đỏ: đúng màu da. Xanh lá: nhận cả vết đỏ, vết vàng nâu, da trong bóng. Xanh dương: như xanh
    /// lá nhưng chừa vệt bóng sáng, để vệt bóng vẫn trắng chứ không ngả vàng.
    let likeness: Data
    /// Đỡ tối ở chỗ sẫm hơn da, giữ nguyên màu; vệt bóng sáng thì trong và trắng hơn.
    let lifted: Data

    /// `deep`: phim HDR, vệt bóng đã sáng sẵn nên không thêm nữa.
    init(_ tone: SkinTone, deep: Bool = false) {
        let side = Self.side, last = Double(side - 1), count = side * side * side * 4
        var like = [Float](repeating: 1, count: count), light = like
        var index = 0
        for blue in 0..<side {
            for green in 0..<side {
                for red in 0..<side {
                    let rgb = (Double(red) / last, Double(green) / last, Double(blue) / last)
                    let color = SkinTone(red: rgb.0, green: rgb.1, blue: rgb.2)
                    let found = Self.likeness(of: color, to: tone)
                    like[index] = Float(found.strict)
                    like[index + 1] = Float(found.wide)
                    like[index + 2] = Float(found.matte)
                    let share = color.y / max(0.02, tone.y)
                    let more = max(0, tone.y - color.y) * 0.25 * Self.ramp(share, 0.25, 0.60)
                    let white = deep ? 0 : 1.0 * Self.ramp(share, 1, 1.40)
                    func raised(_ value: Double) -> Float { Float(min(1, value + more + (1 - value) * white)) }
                    light[index] = raised(rgb.0)
                    light[index + 1] = raised(rgb.1)
                    light[index + 2] = raised(rgb.2)
                    index += 4
                }
            }
        }
        self.tone = tone
        tint = tone.tint(deep: deep)
        likeness = like.withUnsafeBufferPointer { Data(buffer: $0) }
        lifted = light.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    private static func ramp(_ value: Double, _ from: Double, _ to: Double) -> Double {
        let t = min(1, max(0, (value - from) / (to - from)))
        return t * t * (3 - 2 * t)
    }

    private static func likeness(of color: SkinTone, to tone: SkinTone) -> (strict: Double, wide: Double, matte: Double) {
        let u = tone.cb - 0.5, v = tone.cr - 0.5, strength = hypot(u, v)
        // Da càng nhạt màu thì khoảng cho phép càng hẹp.
        let same = 1 - ramp(hypot(color.cb - tone.cb, color.cr - tone.cr), max(0.03, strength * 0.55), max(0.06, strength * 1.05))
        // Độ lệch màu so với da: dọc theo màu da (0 = xám, 1 = bằng da, hơn 1 = đậm hơn da) và ngang (đỏ hơn hay vàng hơn).
        let scale = pow(max(0.02, strength), 2)
        let along = ((color.cb - 0.5) * u + (color.cr - 0.5) * v) / scale
        let across = ((color.cr - 0.5) * u - (color.cb - 0.5) * v) / scale
        // Hồng hơn da nhiều là môi, son: để yên. Chỗ da ửng đỏ chỉ lệch chừng 0,1 tới 0,2.
        let near = ramp(along, 0.20, 0.60) * (1 - ramp(along, 2.6, 3.6))
            * (1 - ramp(across, 0.9, 1.6)) * (1 - ramp(-across, 0.3, 0.6))
        // Tối hơn da nhiều là tóc, mày, râu.
        let share = color.y / max(0.02, tone.y)
        let wide = max(same, near) * ramp(share, 0.28, 0.50)
        // Vệt bóng: sáng hơn da và nhạt màu hơn da.
        let shine = ramp(share, 1.02, 1.14) * ramp(1 - along, 0.10, 0.45)
        return (same * ramp(share, 0.40, 0.70), wide, wide * (1 - 0.85 * shine))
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
