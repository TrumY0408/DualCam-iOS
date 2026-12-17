import CoreImage
import CoreImage.CIFilterBuiltins

/// Vị trí một camera trên khung ghép.
struct Placement {
    /// Ảnh camera (toạ độ ảnh) -> khung ghép (toạ độ Core Image, gốc dưới-trái).
    let transform: CGAffineTransform
    /// Vùng nhìn thấy trên khung ghép.
    let clip: CGRect
}

/// Ghép khung hình cam sau + cam trước thành một khung dọc 1080 x 1920.
/// Khung này được dựng MỘT lần mỗi frame rồi dùng chung cho xem trước, video và ảnh.
final class FrameCompositor {
    private let canvas = CGRect(origin: .zero, size: Canvas.size)
    private let pipCornerRadius: CGFloat = 40
    private let faceLineWidth: CGFloat = 5

    /// Tính vị trí của từng camera đang hiện.
    func placements(backExtent: CGRect?, frontExtent: CGRect?, settings: RenderSettings) -> [CameraSide: Placement] {
        let mainSide: CameraSide = settings.backIsMain ? .back : .front
        let secondSide: CameraSide = settings.backIsMain ? .front : .back
        func extent(for side: CameraSide) -> CGRect? {
            side == .back ? backExtent : frontExtent
        }

        let picture = settings.shape.rect
        var result: [CameraSide: Placement] = [:]
        if !settings.dualCapture {
            if let e = extent(for: mainSide) {
                result[mainSide] = fill(e, into: picture)
            }
            return result
        }

        switch settings.layout {
        case .pip:
            if let e = extent(for: mainSide) {
                result[mainSide] = fill(e, into: picture)
            }
            if let e = extent(for: secondSide) {
                result[secondSide] = fill(e, into: Canvas.pipRectCI(center: settings.pipCenter, shape: settings.shape))
            }
        case .split:
            let half = picture.height / 2
            if let e = extent(for: mainSide) {
                result[mainSide] = fill(e, into: CGRect(x: 0, y: picture.midY, width: picture.width, height: half))
            }
            if let e = extent(for: secondSide) {
                result[secondSide] = fill(e, into: CGRect(x: 0, y: picture.minY, width: picture.width, height: half))
            }
        }
        return result
    }

    /// Dựng khung ghép (không có khung khuôn mặt). `zoom`: phóng to cả khung bấy nhiêu lần, để ghép ảnh chụp đủ
    /// điểm ảnh.
    func compose(back: CIImage?, front: CIImage?, settings: RenderSettings, zoom: CGFloat = 1) -> CIImage {
        let enlarge = CGAffineTransform(scaleX: zoom, y: zoom)
        let canvas = self.canvas.applying(enlarge)
        var output = CIImage(color: .black).cropped(to: canvas)
        let spots = self.placements(backExtent: back?.extent, frontExtent: front?.extent, settings: settings)
            .mapValues { zoom == 1 ? $0 : Placement(transform: $0.transform.concatenating(enlarge),
                                                   clip: $0.clip.applying(enlarge).integral) }
        let mainSide: CameraSide = settings.backIsMain ? .back : .front
        let secondSide: CameraSide = settings.backIsMain ? .front : .back

        func placed(_ side: CameraSide) -> CIImage? {
            guard let image = side == .back ? back : front, let p = spots[side] else { return nil }
            // Ảnh chụp: kéo dài mép ra ngoài để viền không bị tối do làm tròn điểm ảnh.
            return (zoom == 1 ? image : image.clampedToExtent()).transformed(by: p.transform).cropped(to: p.clip)
        }

        if let main = placed(mainSide) {
            output = main.composited(over: output)
        }

        if settings.dualCapture, let second = placed(secondSide), let rect = spots[secondSide]?.clip {
            switch settings.layout {
            case .pip:
                let shape = roundedRect(rect, radius: pipCornerRadius * zoom, color: .white)
                output = second.applyingFilter("CIBlendWithAlphaMask", parameters: [
                    kCIInputBackgroundImageKey: output,
                    kCIInputMaskImageKey: shape
                ])
            case .split:
                output = second.composited(over: output)
                let divider = CIImage(color: .black)
                    .cropped(to: CGRect(x: 0, y: canvas.midY - 3 * zoom, width: canvas.width, height: 6 * zoom))
                output = divider.composited(over: output)
            }
        }

        return output.cropped(to: canvas)
    }

    /// Tỉ lệ camera này hiện trên khung ghép (1 = đúng kích thước gốc). Ô nhỏ chỉ ~0.3: thu nhỏ ảnh
    /// TRƯỚC khi làm đẹp thì số điểm ảnh phải xử lý giảm khoảng 10 lần mà hình ra vẫn như cũ.
    func displayScale(of side: CameraSide, extent: CGRect, settings: RenderSettings) -> CGFloat {
        let isBack = side == .back
        let spots = placements(backExtent: isBack ? extent : nil, frontExtent: isBack ? nil : extent, settings: settings)
        return spots[side]?.transform.a ?? 1
    }

    /// Khung góc quanh các khuôn mặt, toạ độ khung ghép gốc trên-trái (lớp vector trên màn hình xem trước).
    func faceMarks(faces: [CameraSide: [DetectedFace]],
                   extents: [CameraSide: CGRect],
                   settings: RenderSettings) -> FaceMarks {
        let spots = self.placements(backExtent: extents[.back], frontExtent: extents[.front], settings: settings)
        let mainSide: CameraSide = settings.backIsMain ? .back : .front
        let pipRect: CGRect? = settings.dualCapture && settings.layout == .pip
            ? Canvas.pipRectCI(center: settings.pipCenter, shape: settings.shape)
            : nil

        var marks = FaceMarks()
        for (side, list) in faces {
            guard !list.isEmpty, let p = spots[side], let e = extents[side] else { continue }
            for face in list {
                let box = CGRect(x: e.minX + face.boundingBox.minX * e.width,
                                 y: e.minY + face.boundingBox.minY * e.height,
                                 width: face.boundingBox.width * e.width,
                                 height: face.boundingBox.height * e.height)
                    .applying(p.transform)
                // Mặt của camera chính nằm dưới ô nhỏ thì không vẽ.
                if side == mainSide, let pipRect, pipRect.contains(CGPoint(x: box.midX, y: box.midY)) {
                    continue
                }
                let bars = Self.brackets(around: box, lineWidth: faceLineWidth)
                    .map { $0.intersection(p.clip) }
                    .filter { !$0.isNull && $0.width > 0 && $0.height > 0 }
                    .map { CGRect(x: $0.minX, y: canvas.height - $0.maxY, width: $0.width, height: $0.height) }
                if face.isHeld {
                    marks.faded += bars
                } else {
                    marks.solid += bars
                }
            }
        }
        return marks
    }

    /// Tám thanh tạo thành bốn góc của khung.
    private static func brackets(around r: CGRect, lineWidth t: CGFloat) -> [CGRect] {
        let len = max(t * 3, min(r.width, r.height) * 0.22)
        return [
            CGRect(x: r.minX, y: r.minY, width: len, height: t),
            CGRect(x: r.minX, y: r.minY, width: t, height: len),
            CGRect(x: r.maxX - len, y: r.minY, width: len, height: t),
            CGRect(x: r.maxX - t, y: r.minY, width: t, height: len),
            CGRect(x: r.minX, y: r.maxY - t, width: len, height: t),
            CGRect(x: r.minX, y: r.maxY - len, width: t, height: len),
            CGRect(x: r.maxX - len, y: r.maxY - t, width: len, height: t),
            CGRect(x: r.maxX - t, y: r.maxY - len, width: t, height: len)
        ]
    }

    /// Phóng ảnh lấp đầy `rect` (cắt phần thừa).
    private func fill(_ e: CGRect, into rect: CGRect) -> Placement {
        guard e.width > 0, e.height > 0 else {
            return Placement(transform: .identity, clip: rect)
        }
        let s = max(rect.width / e.width, rect.height / e.height)
        let transform = CGAffineTransform(a: s, b: 0, c: 0, d: s,
                                          tx: rect.midX - e.midX * s,
                                          ty: rect.midY - e.midY * s)
        return Placement(transform: transform, clip: rect)
    }

    private func roundedRect(_ rect: CGRect, radius: CGFloat, color: CIColor) -> CIImage {
        let generator = CIFilter.roundedRectangleGenerator()
        generator.extent = rect
        generator.radius = Float(radius)
        generator.color = color
        return generator.outputImage ?? CIImage.empty()
    }
}
