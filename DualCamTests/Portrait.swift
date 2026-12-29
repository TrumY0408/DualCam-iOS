import CoreGraphics
import UIKit
import Vision
import XCTest
@testable import DualCam

/// Một khuôn mặt vẽ ra để xem làm đẹp có tự nhiên không: da có lỗ chân lông, mụn, một bên má trong bóng; tóc, cổ, nền.
/// Mọi toạ độ là điểm ảnh, gốc trên-trái.
struct Portrait {
    /// Màu da 0...255.
    let skin: [Double]

    let size = CGSize(width: 900, height: 1200)
    let cheek = CGRect(x: 305, y: 585, width: 60, height: 50)
    let neck = CGRect(x: 420, y: 940, width: 60, height: 50)
    let hair = CGRect(x: 420, y: 185, width: 60, height: 40)
    let background = CGRect(x: 40, y: 580, width: 60, height: 60)
    /// Nền ngay ngoài tóc: chỗ hay bị quầng sáng khi vùng làm đẹp là hình bầu dục.
    let besideFace = CGRect(x: 176, y: 600, width: 14, height: 60)
    let spots = [CGPoint(x: 330, y: 680), CGPoint(x: 402, y: 640), CGPoint(x: 500, y: 590), CGPoint(x: 545, y: 690),
                 CGPoint(x: 350, y: 560), CGPoint(x: 560, y: 600)]
    /// Một mảng ửng đỏ trên trán, và chỗ da thường ngay cạnh để so.
    let flush = CGRect(x: 385, y: 355, width: 30, height: 30)
    let plain = CGRect(x: 485, y: 355, width: 30, height: 30)
    private let box = CGRect(x: 250, y: 330, width: 400, height: 500)

    var face: DetectedFace {
        func part(_ x: Double, _ y: Double, _ width: Double, _ height: Double) -> CGRect {
            CGRect(x: x / size.width, y: 1 - (y + height) / size.height, width: width / size.width, height: height / size.height)
        }
        var face = DetectedFace(observation: VNFaceObservation(boundingBox: part(box.minX, box.minY, box.width, box.height)))
        face.leftEye = part(327, 505, 76, 36)
        face.rightEye = part(497, 505, 76, 36)
        face.leftBrow = part(317, 452, 96, 24)
        face.rightBrow = part(487, 452, 96, 24)
        face.lips = part(388, 718, 124, 44)
        face.innerLips = part(395, 738, 110, 4)
        return face
    }

    func draw() throws -> CGImage {
        let width = Int(size.width), height = Int(size.height)
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        func color(_ rgb: [Double], _ alpha: Double = 1) -> CGColor {
            CGColor(srgbRed: rgb[0] / 255, green: rgb[1] / 255, blue: rgb[2] / 255, alpha: alpha)
        }
        func oval(_ x: Double, _ y: Double, _ rx: Double, _ ry: Double, _ rgb: [Double]) {
            context.setFillColor(color(rgb))
            context.fillEllipse(in: CGRect(x: x - rx, y: y - ry, width: rx * 2, height: ry * 2))
        }
        context.setFillColor(color([96, 112, 128]))
        context.fill(CGRect(origin: .zero, size: size))
        context.setFillColor(color([110, 118, 122]))
        for x in stride(from: 0.0, to: 900, by: 60) { context.fill(CGRect(x: x, y: 0, width: 26, height: 1200)) }
        oval(450, 515, 245, 345, [38, 28, 24])

        // Da: mặt và cổ, một bên trong bóng, mụn đỏ, rồi lỗ chân lông.
        context.saveGState()
        let outline = CGMutablePath()
        outline.addRect(CGRect(x: 340, y: 780, width: 220, height: 280))
        outline.addEllipse(in: CGRect(x: 255, y: 250, width: 390, height: 630))
        context.addPath(outline)
        context.clip(using: .winding)
        context.setFillColor(color(skin))
        context.fill(CGRect(origin: .zero, size: size))
        let dark = skin.map { $0 * 0.62 }
        let shade = try XCTUnwrap(CGGradient(colorsSpace: nil, colors: [color(dark, 0.55), color(dark, 0)] as CFArray, locations: [0, 1]))
        context.drawRadialGradient(shade, startCenter: CGPoint(x: 700, y: 600), startRadius: 60,
                                   endCenter: CGPoint(x: 700, y: 600), endRadius: 260, options: .drawsBeforeStartLocation)
        let red = zip(skin, [0.82, 0.58, 0.55]).map(*)
        let mark = try XCTUnwrap(CGGradient(colorsSpace: nil, colors: [color(red, 0.7), color(red, 0)] as CFArray, locations: [0.2, 1]))
        for spot in spots { context.drawRadialGradient(mark, startCenter: spot, startRadius: 0, endCenter: spot, endRadius: 8, options: []) }
        let pink = zip(skin, [1, 0.86, 0.86]).map(*)
        let patch = try XCTUnwrap(CGGradient(colorsSpace: nil, colors: [color(pink), color(pink, 0)] as CFArray, locations: [0.5, 1]))
        let middle = CGPoint(x: flush.midX, y: flush.midY)
        context.drawRadialGradient(patch, startCenter: middle, startRadius: 0, endCenter: middle, endRadius: 42, options: [])
        // Số giả ngẫu nhiên cố định, để lần nào chạy cũng ra một hình.
        var seed: UInt64 = 7
        func next() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double(seed >> 33) / Double(UInt32.max >> 1)
        }
        for _ in 0..<90_000 {
            let gray = next() > 0.5 ? 255.0 : 0
            context.setFillColor(color([gray, gray, gray], 0.03 + 0.06 * next()))
            let side = 1.2 + 1.2 * next()
            context.fillEllipse(in: CGRect(x: 250 + next() * 400, y: 250 + next() * 810, width: side, height: side))
        }
        context.restoreGState()

        for x in [365.0, 535] {
            oval(x, 523, 38, 18, [236, 232, 228])
            oval(x, 523, 17, 17, [58, 38, 28])
            context.setStrokeColor(color([48, 34, 28]))
            context.setLineWidth(13)
            context.addLines(between: [CGPoint(x: x - 46, y: 470), CGPoint(x: x, y: 458), CGPoint(x: x + 46, y: 470)])
            context.strokePath()
        }
        oval(450, 740, 62, 22, [176, 88, 88])
        context.setStrokeColor(color(dark))
        context.setLineWidth(5)
        context.addArc(center: CGPoint(x: 450, y: 641), radius: 34, startAngle: 0.35, endAngle: .pi - 0.35, clockwise: false)
        context.strokePath()
        return try XCTUnwrap(context.makeImage())
    }
}

/// Đọc điểm ảnh của một hình để đo.
struct Pixels {
    private let width: Int
    private let height: Int
    private var bytes: [UInt8]

    init(_ image: CGImage) {
        width = image.width
        height = image.height
        bytes = [UInt8](repeating: 0, count: width * height * 4)
        let (columns, rows) = (width, height)
        bytes.withUnsafeMutableBytes { memory in
            let context = CGContext(data: memory.baseAddress, width: columns, height: rows, bitsPerComponent: 8, bytesPerRow: columns * 4,
                                    space: image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            context?.draw(image, in: CGRect(x: 0, y: 0, width: columns, height: rows))
        }
    }

    private func value(_ x: Int, _ y: Int, _ channel: Int) -> Double { Double(bytes[(y * width + x) * 4 + channel]) }
    private func gray(_ x: Int, _ y: Int) -> Double { (value(x, y, 0) + value(x, y, 1) + value(x, y, 2)) / 3 }

    private func average(_ rect: CGRect, _ read: (Int, Int) -> Double) -> Double {
        var total = 0.0, count = 0.0
        for y in Int(rect.minY)..<Int(rect.maxY) {
            for x in Int(rect.minX)..<Int(rect.maxX) {
                total += read(x, y)
                count += 1
            }
        }
        return total / count
    }

    func mean(in rect: CGRect) -> Double { average(rect, gray) }

    /// Đỏ hơn xanh lá bao nhiêu.
    func redness(in rect: CGRect) -> Double { average(rect) { value($0, $1, 0) - value($0, $1, 1) } }

    /// Độ gồ ghề nhỏ của da: mỗi điểm lệch bao nhiêu so với trung bình 7 x 7 quanh nó.
    func texture(in rect: CGRect) -> Double {
        average(rect) { x, y in
            let near = average(CGRect(x: x - 3, y: y - 3, width: 7, height: 7), gray)
            return pow(gray(x, y) - near, 2)
        }.squareRoot()
    }

    /// Mụn sẫm hơn da quanh nó bao nhiêu (kênh xanh lá, chỗ thấy rõ nhất).
    func spot(_ center: CGPoint) -> Double {
        let green = { (x: Int, y: Int) in value(x, y, 1) }
        return average(CGRect(x: center.x - 16, y: center.y - 16, width: 32, height: 32), green)
            - average(CGRect(x: center.x - 3, y: center.y - 3, width: 6, height: 6), green)
    }
}
