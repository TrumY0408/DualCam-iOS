import AVFoundation
import AVKit
import SwiftUI
import UIKit

/// Khung góc quanh khuôn mặt, toạ độ khung ghép 1080x1920, gốc trên-trái.
struct FaceMarks: Equatable {
    /// Các thanh của khung đang bám theo mặt.
    var solid: [CGRect] = []
    /// Các thanh của mặt vừa mất dấu (vẽ mờ).
    var faded: [CGRect] = []
}

/// Đưa khung ghép lên màn hình.
///
/// Khung đã dựng xong được giao thẳng cho AVSampleBufferDisplayLayer: không phải vẽ lại lần hai và
/// không dùng luồng chính, nên giao diện không bị khựng theo camera. Khung góc khuôn mặt là lớp
/// vector riêng nằm trên, không tốn công dựng hình.
final class PreviewRenderer {
    let displayLayer = AVSampleBufferDisplayLayer()
    let solidLayer = CAShapeLayer()
    let fadedLayer = CAShapeLayer()

    private let output: AVSampleBufferVideoRenderer
    /// Chỉ dùng trên hàng đợi xuất hình.
    private var format: CMVideoFormatDescription?

    init() {
        output = displayLayer.sampleBufferRenderer
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.black.cgColor
        for (layer, alpha) in [(solidLayer, 1.0), (fadedLayer, 0.45)] {
            layer.fillColor = UIColor(red: 1, green: 0.84, blue: 0.04, alpha: alpha).cgColor
            layer.anchorPoint = .zero
            layer.bounds = CGRect(origin: .zero, size: Canvas.size)
        }
    }

    /// Hiện một khung. Gọi lần lượt từ một hàng đợi (không phải luồng chính).
    func enqueue(_ buffer: CVPixelBuffer, at time: CMTime) {
        // Vừa quay lại app hoặc lớp hiển thị bị lỗi: xoá trạng thái cũ rồi hiện tiếp.
        if output.status == .failed || output.requiresFlushToResumeDecoding {
            output.flush()
        }
        guard output.isReadyForMoreMediaData else { return }

        if format == nil || !CMVideoFormatDescriptionMatchesImageBuffer(format!, imageBuffer: buffer) {
            var created: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
                                                         imageBuffer: buffer,
                                                         formatDescriptionOut: &created)
            format = created
        }
        guard let format else { return }

        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault,
                                                 imageBuffer: buffer,
                                                 formatDescription: format,
                                                 sampleTiming: &timing,
                                                 sampleBufferOut: &sample)
        guard let sample else { return }

        // Hiện ngay khi có, không chờ theo mốc thời gian.
        if let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(list) > 0 {
            let entry = unsafeBitCast(CFArrayGetValueAtIndex(list, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(entry,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        output.enqueue(sample)
    }

    /// Cập nhật khung khuôn mặt (gọi trên luồng chính).
    func show(_ marks: FaceMarks) {
        func path(_ bars: [CGRect]) -> CGPath {
            let path = CGMutablePath()
            path.addRects(bars)
            return path
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        solidLayer.path = path(marks.solid)
        fadedLayer.path = path(marks.faded)
        CATransaction.commit()
    }
}

final class PreviewSurfaceView: UIView {
    private let renderer: PreviewRenderer

    init(renderer: PreviewRenderer) {
        self.renderer = renderer
        super.init(frame: .zero)
        backgroundColor = .black
        layer.addSublayer(renderer.displayLayer)
        layer.addSublayer(renderer.solidLayer)
        layer.addSublayer(renderer.fadedLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("Không dùng storyboard")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Cùng vị trí với giao diện (Canvas.displayRect): dính mép trên.
        let rect = Canvas.displayRect(in: bounds.size)
        guard rect.width > 0 else { return }
        let scale = rect.width / Canvas.size.width
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        renderer.displayLayer.frame = rect
        for layer in [renderer.solidLayer, renderer.fadedLayer] {
            layer.setAffineTransform(CGAffineTransform(scaleX: scale, y: scale))
            layer.position = rect.origin
        }
        CATransaction.commit()
    }
}

struct CameraPreview: UIViewRepresentable {
    let renderer: PreviewRenderer
    /// Nút Camera Control (iPhone 16) hoặc nút âm lượng.
    var onHardwareButton: ((HardwarePress) -> Void)?

    func makeUIView(context: Context) -> PreviewSurfaceView {
        let view = PreviewSurfaceView(renderer: renderer)
        if #available(iOS 17.2, *), let action = onHardwareButton {
            let interaction = AVCaptureEventInteraction(handler: { event in
                switch event.phase {
                case .began: action(.began)
                case .ended: action(.ended)
                default: action(.cancelled)
                }
            })
            view.addInteraction(interaction)
        }
        return view
    }

    func updateUIView(_ uiView: PreviewSurfaceView, context: Context) {}
}
