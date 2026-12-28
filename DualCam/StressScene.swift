import CoreGraphics
import CoreVideo
import Foundation
import QuartzCore
import Vision

/// Một chặng đo kiểu concert nặng tới đâu.
struct StressLoad {
    /// Số khuôn mặt trong hình từng camera, thay đổi liên tục trong khoảng này.
    let front: ClosedRange<Int>
    let back: ClosedRange<Int>
    let beauty: Bool
    /// Thêm việc nền cho máy bận và nóng lên.
    let busy: Bool
}

/// Cảnh concert giả cho bài tự đo máy: nền tối, đèn quét và chớp, nhiễu hạt, đám đông ra vào khung liên tục.
/// Camera thật vẫn chạy và giữ nhịp, chỉ hình bị thay; Vision vẫn chạy trên từng khung, chỉ danh sách mặt bị thay. Nhờ vậy
/// phần nhận diện, làm đẹp, ghép khung và ghi video đều chịu tải như lúc quay thật.
final class StressScene {
    let load: Locked<StressLoad>

    private struct Reel {
        let size: CGSize
        var frames: [CVPixelBuffer] = []
        var next = 0
    }

    /// Đủ để hai khung liền nhau luôn khác hẳn nhau (khó nén), mà chỉ tốn khoảng 90 MB.
    private static let frameCount = 16
    private let reels = Locked<[CameraSide: Reel]>([:])
    private let queue = DispatchQueue(label: "dualcam.stress", qos: .userInitiated)
    private let started = CACurrentMediaTime()

    init(load: StressLoad) {
        self.load = Locked(load)
    }

    /// Đã vẽ xong hình cho cả hai camera.
    var isReady: Bool {
        let all = reels.get()
        return [CameraSide.back, .front].allSatisfy { all[$0]?.frames.isEmpty == false }
    }

    /// Hình thay cho khung camera vừa gửi, cùng cỡ. Hình được vẽ sẵn ở nền; chưa xong thì trả lại khung của camera.
    func frame(like camera: CVPixelBuffer, side: CameraSide) -> CVPixelBuffer {
        let size = CGSize(width: CVPixelBufferGetWidth(camera), height: CVPixelBufferGetHeight(camera))
        var found: CVPixelBuffer?
        var isNew = false
        reels.mutate { all in
            if let reel = all[side], reel.size == size {
                guard !reel.frames.isEmpty else { return }
                found = reel.frames[reel.next % reel.frames.count]
                all[side]?.next += 1
            } else {
                all[side] = Reel(size: size)
                isNew = true
            }
        }
        if isNew {
            queue.async {
                let noise = Self.makeNoise()
                let frames = (0..<Self.frameCount).compactMap { Self.draw(size, index: $0, noise: noise) }
                self.reels.mutate { if $0[side]?.size == size { $0[side]?.frames = frames } }
            }
        }
        return found ?? camera
    }

    // MARK: - Đám đông

    /// Các khuôn mặt giả lúc này.
    func faces(_ side: CameraSide) -> [DetectedFace] {
        let load = self.load.get()
        return Self.crowd(at: CACurrentMediaTime() - started, count: side == .front ? load.front : load.back,
                          close: side == .front)
    }

    /// Cứ 0,4 giây lại có người vào hoặc ra khung; ai cũng lắc lư, có lúc quay mặt nên mất một mắt hay môi. `close`: người
    /// đầu tiên đứng sát camera (người cầm máy), người thứ hai thỉnh thoảng ghé vào to hơn hẳn.
    static func crowd(at time: Double, count range: ClosedRange<Int>, close: Bool) -> [DetectedFace] {
        let people = range.lowerBound + Int(time / 0.4) * 7 % range.count
        return (0..<people).map { index in
            let i = Double(index)
            var width = 0.05 + 0.02 * Double(index % 5)
            var x = 0.08 + 0.84 * (i * 0.37).truncatingRemainder(dividingBy: 1) + 0.03 * sin(time * 2 + i)
            var y = 0.10 + 0.75 * (i * 0.61).truncatingRemainder(dividingBy: 1) + 0.03 * cos(time * 2.3 + i)
            if close, index == 0 {
                width = 0.34 + 0.06 * sin(time * 0.9)
                x = 0.5 + 0.12 * sin(time * 1.3)
                y = 0.5 + 0.08 * sin(time * 1.7)
            } else if close, index == 1 {
                width = 0.18 + 0.30 * max(0, sin(time * 0.5))
            }
            let height = width * 0.7
            let left = min(max(x - width / 2, 0), 1 - width), bottom = min(max(y - height / 2, 0), 1 - height)
            func part(_ x: Double, _ y: Double, _ w: Double, _ h: Double) -> CGRect {
                CGRect(x: left + width * x, y: bottom + height * y, width: width * w, height: height * h)
            }
            var face = DetectedFace(observation: VNFaceObservation(boundingBox: part(0, 0, 1, 1)))
            let turned = Int(time * 1.5 + i) % 4 == 0
            face.leftEye = part(0.20, 0.60, 0.20, 0.07)
            face.leftBrow = part(0.18, 0.75, 0.24, 0.05)
            if !turned {
                face.rightEye = part(0.60, 0.60, 0.20, 0.07)
                face.rightBrow = part(0.58, 0.75, 0.24, 0.05)
            }
            if Int(time * 1.1 + i) % 5 != 0 {
                face.lips = part(0.35, 0.20, 0.30, 0.12)
                face.innerLips = part(0.38, 0.22, 0.24, 0.02 + 0.06 * abs(sin(time * 5 + i)))
            }
            return face
        }
    }

    // MARK: - Vẽ hình

    /// Hạt nhiễu như khi camera phải đẩy sáng trong chỗ tối.
    private static func makeNoise() -> CGImage? {
        let side = 256
        let bytes = Data((0..<side * side).map { _ in UInt8.random(in: 0...255) })
        guard let provider = CGDataProvider(data: bytes as CFData) else { return nil }
        return CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: side,
                       space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    /// Vẽ thẳng lên hai lớp sáng / màu của khung camera.
    private static func draw(_ size: CGSize, index: Int, noise: CGImage?) -> CVPixelBuffer? {
        let width = Int(size.width), height = Int(size.height)
        let attributes: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        var made: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, width, height, MovieRecorder.cameraPixelFormat, attributes as CFDictionary, &made)
        guard let buffer = made else { return nil }
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
              let chroma = CVPixelBufferGetBaseAddressOfPlane(buffer, 1),
              let context = CGContext(data: luma, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRowOfPlane(buffer, 0),
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }

        let w = Double(width), h = Double(height)
        let phase = Double(index) / Double(frameCount) * 2 * .pi
        // Nền tối, cứ bốn khung chớp sáng một lần.
        context.setFillColor(gray: index % 4 == 0 ? 0.55 : 0.05, alpha: 1)
        context.fill(CGRect(origin: .zero, size: size))
        // Năm luồng đèn quét từ trên xuống.
        for beam in 0..<5 {
            let top = w * (0.1 + 0.2 * Double(beam)), bottom = w * (0.5 + 0.6 * sin(phase + Double(beam) * 1.3))
            context.setFillColor(gray: 0.95, alpha: 0.35)
            context.move(to: CGPoint(x: top - 6, y: h))
            context.addLine(to: CGPoint(x: top + 6, y: h))
            context.addLine(to: CGPoint(x: bottom + w * 0.12, y: 0))
            context.addLine(to: CGPoint(x: bottom - w * 0.12, y: 0))
            context.closePath()
            context.fillPath()
        }
        // Đám đông: nhiều đầu người ở nửa dưới, nhấp nhô.
        for person in 0..<60 {
            let p = Double(person)
            let head = w * (0.05 + 0.03 * Double(person % 4))
            context.setFillColor(gray: 0.12 + 0.10 * Double(person % 5), alpha: 1)
            context.fillEllipse(in: CGRect(x: w * (p * 0.37).truncatingRemainder(dividingBy: 1) - head / 2,
                                           y: h * 0.55 * (p * 0.61).truncatingRemainder(dividingBy: 1) + h * 0.01 * sin(phase * 2 + p),
                                           width: head, height: head * 1.3))
        }
        if let noise {
            context.setAlpha(0.22)
            context.interpolationQuality = .none
            context.draw(noise, in: CGRect(x: -CGFloat((index * 97) % 512), y: -CGFloat((index * 61) % 512), width: 512, height: 512),
                         byTiling: true)
        }

        // Màu đèn đổi theo từng khung, loang từ trái sang phải.
        let half = width / 2
        var row = [UInt8](repeating: 128, count: half * 2)
        for column in 0..<half {
            let angle = phase * 3 + Double(column) / Double(max(half, 1)) * 2
            row[column * 2] = UInt8(128 + 70 * cos(angle))
            row[column * 2 + 1] = UInt8(128 + 70 * sin(angle))
        }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        for line in 0..<height / 2 { memcpy(chroma + line * stride, row, min(row.count, stride)) }
        return buffer
    }
}

/// Việc nền giả để máy vừa bận vừa nóng lên. Tự dừng khi không còn ai giữ.
final class BusyLoad {
    private let running = Locked(true)

    init(threads: [QualityOfService] = [.userInitiated, .utility, .utility]) {
        for quality in threads {
            let thread = Thread { [running] in
                while running.get() {
                    // Làm 8 phần nghỉ 2 phần, như một app khác đang chạy nặng.
                    let until = CFAbsoluteTimeGetCurrent() + 0.008
                    while CFAbsoluteTimeGetCurrent() < until {}
                    Thread.sleep(forTimeInterval: 0.002)
                }
            }
            thread.qualityOfService = quality
            thread.start()
        }
    }

    func stop() { running.set(false) }

    deinit { stop() }
}
