import CoreGraphics
import Foundation

/// Camera nào tạo ra khung hình.
enum CameraSide: Hashable {
    case back
    case front
}

enum CaptureMode: String, CaseIterable, Identifiable {
    case video = "VIDEO"
    case photo = "ẢNH"
    var id: String { rawValue }
}

/// Cách ghép 2 camera lên một khung hình.
enum CameraLayout: String, CaseIterable, Identifiable {
    case pip      // một camera toàn màn hình, camera kia ở ô nhỏ
    case split    // chia đôi trên / dưới
    var id: String { rawValue }
}

/// Hẹn giờ trước khi chụp / bắt đầu quay.
enum SelfTimer: Int, CaseIterable {
    case off = 0
    case three = 3
    case ten = 10

    var label: String { self == .off ? "TẮT" : "\(rawValue)S" }
    var next: SelfTimer {
        let all = SelfTimer.allCases
        let index = all.firstIndex(of: self) ?? 0
        return all[(index + 1) % all.count]
    }
}

/// Bộ lọc màu áp lên cả khung hình (sau khi làm mịn da).
enum ColorFilter: String, CaseIterable, Identifiable {
    case original = "Gốc"
    case vivid = "Tươi"
    case warm = "Ấm"
    case cool = "Lạnh"
    case mono = "Đen trắng"
    case vintage = "Hoài cổ"
    var id: String { rawValue }
}

/// Mức làm đẹp cho một camera, mỗi mục 0...1.
struct BeautyParams: Equatable {
    var smoothing: Double = 0.55    // làm mịn da
    var brightening: Double = 0.25  // làm sáng da
    var slimming: Double = 0        // thon mặt
    var eyes: Double = 0            // to mắt
    var teeth: Double = 0           // trắng răng

    static let standard = BeautyParams()
    /// Không làm đẹp: hình giữ nguyên độ nét của camera.
    static let off = BeautyParams(smoothing: 0, brightening: 0, slimming: 0, eyes: 0, teeth: 0)

    var isActive: Bool {
        smoothing > 0.001 || brightening > 0.001 || slimming > 0.001 || eyes > 0.001 || teeth > 0.001
    }
}

/// Cài đặt mà luồng xử lý khung hình đọc mỗi frame. Giao diện ghi, luồng camera đọc.
struct RenderSettings {
    var beautyBack = BeautyParams.off
    var beautyFront = BeautyParams.standard
    var colorFilter: ColorFilter = .original
    var layout: CameraLayout = .pip
    var backIsMain: Bool = true         // cam sau là khung lớn
    var pipCenter: CGPoint = Canvas.defaultPipCenter // tâm ô PiP, chuẩn hoá, gốc trên-trái
    var showFaceBoxes: Bool = true
    var dualCapture: Bool = true        // false = chỉ hiện camera chính
    var faceFocus: Bool = true          // tự lấy nét + đo sáng theo khuôn mặt

    func beauty(for side: CameraSide) -> BeautyParams {
        side == .back ? beautyBack : beautyFront
    }
}

/// Giá trị được bảo vệ bằng khoá, dùng chung giữa các luồng.
final class Locked<Value> {
    private var value: Value
    private let lock = NSLock()

    init(_ value: Value) {
        self.value = value
    }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Value) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func mutate(_ body: (inout Value) -> Void) {
        lock.lock()
        body(&value)
        lock.unlock()
    }
}

/// Khung hình đầu ra (ảnh và video): dọc 1080 x 1920.
enum Canvas {
    static let size = CGSize(width: 1080, height: 1920)
    /// Ô PiP: rộng 30% khung, tỉ lệ 3:4 (dọc), góc trên-phải.
    static let pipWidthFraction: CGFloat = 0.30
    static let pipAspect: CGFloat = 4.0 / 3.0
    static let sideMargin: CGFloat = 28
    static let topMargin: CGFloat = 150     // tránh Dynamic Island
    static let bottomMargin: CGFloat = 430  // tránh hàng zoom, nút quay và thanh dưới (cả trên iPad)
    static let defaultPipCenter = CGPoint(x: 0.82, y: 0.26)

    /// Vị trí khung trên màn hình: rộng hết chiều ngang, dính mép trên (gốc trên-trái).
    /// Phần dưới còn lại của màn hình dành cho thanh điều khiển.
    static func displayRect(in viewSize: CGSize) -> CGRect {
        guard viewSize.width > 0, viewSize.height > 0 else { return .zero }
        let s = min(viewSize.width / size.width, viewSize.height / size.height)
        let w = size.width * s
        let h = size.height * s
        return CGRect(x: (viewSize.width - w) / 2, y: 0, width: w, height: h)
    }

    /// Ô PiP tính bằng pixel của khung, gốc trên-trái (dùng cho giao diện).
    static func pipRectTopLeft(center: CGPoint) -> CGRect {
        let w = size.width * pipWidthFraction
        let h = w * pipAspect
        var cx = center.x * size.width
        var cy = center.y * size.height
        cx = min(max(cx, sideMargin + w / 2), size.width - sideMargin - w / 2)
        cy = min(max(cy, topMargin + h / 2), size.height - bottomMargin - h / 2)
        return CGRect(x: cx - w / 2, y: cy - h / 2, width: w, height: h)
    }

    /// Cùng ô đó trong hệ toạ độ Core Image (gốc dưới-trái).
    static func pipRectCI(center: CGPoint) -> CGRect {
        let r = pipRectTopLeft(center: center)
        return CGRect(x: r.minX, y: size.height - r.maxY, width: r.width, height: r.height)
    }

    /// Ô PiP chuẩn hoá 0...1, gốc trên-trái.
    static func pipRectNormalized(center: CGPoint) -> CGRect {
        let r = pipRectTopLeft(center: center)
        return CGRect(x: r.minX / size.width, y: r.minY / size.height,
                      width: r.width / size.width, height: r.height / size.height)
    }

    /// Điểm chạm trên khung ghép (chuẩn hoá, gốc trên-trái) -> camera nào và điểm nào trong ảnh camera đó
    /// (chuẩn hoá, gốc trên-trái). Trả về nil nếu chạm vào ô PiP.
    static func cameraPoint(at point: CGPoint, settings: RenderSettings) -> (side: CameraSide, point: CGPoint)? {
        let mainSide: CameraSide = settings.backIsMain ? .back : .front
        let secondSide: CameraSide = settings.backIsMain ? .front : .back
        let p = CGPoint(x: point.x * size.width, y: point.y * size.height)
        let full = CGRect(origin: .zero, size: size)

        func imagePoint(in region: CGRect) -> CGPoint {
            // Ảnh camera (dọc 9:16) lấp đầy vùng, cắt phần thừa.
            let s = max(region.width / size.width, region.height / size.height)
            let shown = CGSize(width: size.width * s, height: size.height * s)
            let origin = CGPoint(x: region.midX - shown.width / 2, y: region.midY - shown.height / 2)
            return CGPoint(x: (p.x - origin.x) / shown.width, y: (p.y - origin.y) / shown.height)
        }

        guard settings.dualCapture else { return (mainSide, imagePoint(in: full)) }
        switch settings.layout {
        case .pip:
            if pipRectTopLeft(center: settings.pipCenter).contains(p) { return nil }
            return (mainSide, imagePoint(in: full))
        case .split:
            let half = size.height / 2
            if p.y < half {
                return (mainSide, imagePoint(in: CGRect(x: 0, y: 0, width: size.width, height: half)))
            }
            return (secondSide, imagePoint(in: CGRect(x: 0, y: half, width: size.width, height: half)))
        }
    }

    /// Giữ tâm PiP sao cho ô nằm trọn trong khung.
    static func clampedCenter(_ center: CGPoint) -> CGPoint {
        let r = pipRectTopLeft(center: center)
        return CGPoint(x: r.midX / size.width, y: r.midY / size.height)
    }
}
