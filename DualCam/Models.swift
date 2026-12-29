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

/// Hình dạng khung: video 9:16, ảnh 4:3 như app Camera.
enum FrameShape {
    case video
    case photo

    /// Vùng có hình trên khung 1080 x 1920, ngoài vùng này để đen. Nằm chính giữa nên tính từ góc trên hay góc
    /// dưới đều như nhau. Camera gửi hình cùng tỉ lệ với vùng này.
    var rect: CGRect {
        switch self {
        case .video: return CGRect(origin: .zero, size: Canvas.size)
        case .photo: return CGRect(x: 0, y: 240, width: 1080, height: 1440)
        }
    }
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
    /// Mức mở đầu khi làm đẹp ảnh, video đã có: da sạch và đều màu như ảnh, video mẫu, vẫn còn lỗ chân lông.
    static let natural = BeautyParams(smoothing: 0.6, brightening: 0.35, slimming: 0, eyes: 0, teeth: 0)

    var isActive: Bool {
        smoothing > 0.001 || brightening > 0.001 || slimming > 0.001 || eyes > 0.001 || teeth > 0.001
    }

    func scaled(by share: Double) -> BeautyParams {
        BeautyParams(smoothing: smoothing * share, brightening: brightening * share, slimming: slimming * share,
                     eyes: eyes * share, teeth: teeth * share)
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
    var shape: FrameShape = .video      // khung 9:16 hay 4:3

    /// Hai camera cùng hiện thì chỉ camera trước được làm đẹp, cho nhẹ máy. Hiện một camera thì camera đó.
    func beauty(for side: CameraSide) -> BeautyParams {
        if side == .front { return beautyFront }
        return dualCapture ? .off : beautyBack
    }
}

/// Từ giây `time` của video, camera cần làm đẹp nằm ở `rect` trên khung (chuẩn hoá 0...1, gốc dưới-trái như Core Image).
/// Ghi lại lúc quay để làm đẹp sau khi quay vẫn đúng người, kể cả khi ô nhỏ bị kéo đi hay đổi kiểu ghép giữa chừng.
struct BeautyArea: Codable, Equatable {
    let time: Double
    let rect: CGRect

    static let full = CGRect(x: 0, y: 0, width: 1, height: 1)
    /// Giờ của khung trong file bị làm tròn: cho lệch chưa tới một phần tư khung ở 60 hình/giây.
    private static let slack = 0.004

    /// Cùng cách chọn với `RenderSettings.beauty`: hai camera cùng hiện thì camera trước, một camera thì cả hình.
    static func rect(for s: RenderSettings) -> CGRect {
        guard s.dualCapture, s.backIsMain || s.layout == .split else { return full }
        let size = Canvas.size
        let spot = s.layout == .pip
            ? Canvas.pipRectCI(center: s.pipCenter, shape: s.shape)
            : CGRect(x: 0, y: s.backIsMain ? 0 : size.height / 2, width: size.width, height: size.height / 2)
        return CGRect(x: spot.minX / size.width, y: spot.minY / size.height,
                      width: spot.width / size.width, height: spot.height / size.height)
    }

    static func rect(in areas: [BeautyArea], at seconds: Double) -> CGRect {
        (areas.last { $0.time <= seconds + slack } ?? areas.first)?.rect ?? full
    }

    /// Các vùng của đoạn cắt bắt đầu từ giây `start`.
    static func trimmed(_ areas: [BeautyArea], from start: Double) -> [BeautyArea] {
        guard !areas.isEmpty else { return [] }
        return [BeautyArea(time: 0, rect: rect(in: areas, at: start))]
            + areas.filter { $0.time > start + slack }.map { BeautyArea(time: $0.time - start, rect: $0.rect) }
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
    /// Ô PiP: rộng 30% khung, tỉ lệ 3:4 (dọc), mặc định góc trên-phải, kéo đi đâu cũng được.
    static let pipWidthFraction: CGFloat = 0.30
    static let pipAspect: CGFloat = 4.0 / 3.0
    /// Ô PiP đặt được ở bất cứ đâu trong khung, chỉ chừa lề này.
    static let sideMargin: CGFloat = 28
    static let defaultPipCenter = CGPoint(x: 0.82, y: 0.26)
    /// Phần ô PiP luôn phải lộ ra ngoài các nút, để còn chạm kéo lại được.
    static let pipGripFraction: CGFloat = 1.0 / 3.0
    private static let pipCenterKey = "pipCenter"

    /// Vị trí ô PiP người dùng đặt lần trước (mở lại app vẫn giữ).
    static var savedPipCenter: CGPoint {
        guard let saved = UserDefaults.standard.array(forKey: pipCenterKey) as? [Double], saved.count == 2,
              saved.allSatisfy({ $0.isFinite }) else { return defaultPipCenter }
        return CGPoint(x: saved[0], y: saved[1])
    }

    static func savePipCenter(_ center: CGPoint) {
        UserDefaults.standard.set([Double(center.x), Double(center.y)], forKey: pipCenterKey)
    }

    /// Vị trí khung trên màn hình: rộng hết chiều ngang, dính mép trên (gốc trên-trái).
    /// Phần dưới còn lại của màn hình dành cho thanh điều khiển.
    static func displayRect(in viewSize: CGSize) -> CGRect {
        guard viewSize.width > 0, viewSize.height > 0 else { return .zero }
        let s = min(viewSize.width / size.width, viewSize.height / size.height)
        let w = size.width * s
        let h = size.height * s
        return CGRect(x: (viewSize.width - w) / 2, y: 0, width: w, height: h)
    }

    /// Phần có hình trên màn hình (chế độ ẢNH chỉ là vùng 4:3 ở giữa khung).
    static func pictureRect(in viewSize: CGSize, shape: FrameShape) -> CGRect {
        let full = displayRect(in: viewSize)
        let s = full.width / size.width
        let r = shape.rect
        return CGRect(x: full.minX + r.minX * s, y: full.minY + r.minY * s, width: r.width * s, height: r.height * s)
    }

    /// Ô PiP tính bằng pixel của khung, gốc trên-trái (dùng cho giao diện).
    static func pipRectTopLeft(center: CGPoint, shape: FrameShape = .video) -> CGRect {
        let w = size.width * pipWidthFraction
        let h = w * pipAspect
        let top = shape.rect.minY + sideMargin
        let bottom = shape.rect.maxY - sideMargin
        var cx = center.x * size.width
        var cy = center.y * size.height
        cx = min(max(cx, sideMargin + w / 2), size.width - sideMargin - w / 2)
        cy = min(max(cy, top + h / 2), bottom - h / 2)
        return CGRect(x: cx - w / 2, y: cy - h / 2, width: w, height: h)
    }

    /// Cùng ô đó trong hệ toạ độ Core Image (gốc dưới-trái).
    static func pipRectCI(center: CGPoint, shape: FrameShape = .video) -> CGRect {
        let r = pipRectTopLeft(center: center, shape: shape)
        return CGRect(x: r.minX, y: size.height - r.maxY, width: r.width, height: r.height)
    }

    /// Ô PiP chuẩn hoá 0...1, gốc trên-trái.
    static func pipRectNormalized(center: CGPoint, shape: FrameShape = .video) -> CGRect {
        let r = pipRectTopLeft(center: center, shape: shape)
        return CGRect(x: r.minX / size.width, y: r.minY / size.height,
                      width: r.width / size.width, height: r.height / size.height)
    }

    /// Điểm chạm trên khung ghép (chuẩn hoá, gốc trên-trái) -> camera nào và điểm nào trong ảnh camera đó
    /// (chuẩn hoá, gốc trên-trái). Trả về nil nếu chạm vào ô PiP hoặc ngoài vùng có hình.
    /// `aspects`: tỉ lệ rộng / cao (đã xoay dọc) của hình từng camera; thiếu thì coi như cùng tỉ lệ với khung.
    static func cameraPoint(at point: CGPoint, settings: RenderSettings,
                            aspects: [CameraSide: CGFloat] = [:]) -> (side: CameraSide, point: CGPoint)? {
        let mainSide: CameraSide = settings.backIsMain ? .back : .front
        let secondSide: CameraSide = settings.backIsMain ? .front : .back
        let p = CGPoint(x: point.x * size.width, y: point.y * size.height)
        let full = settings.shape.rect
        guard full.contains(p) else { return nil }

        func imagePoint(in region: CGRect, side: CameraSide) -> CGPoint {
            // Ảnh camera lấp đầy vùng, cắt phần thừa.
            let aspect = aspects[side].flatMap { $0 > 0 && $0.isFinite ? $0 : nil } ?? full.width / full.height
            let s = max(region.width / aspect, region.height)
            let shown = CGSize(width: aspect * s, height: s)
            let origin = CGPoint(x: region.midX - shown.width / 2, y: region.midY - shown.height / 2)
            return CGPoint(x: (p.x - origin.x) / shown.width, y: (p.y - origin.y) / shown.height)
        }

        guard settings.dualCapture else { return (mainSide, imagePoint(in: full, side: mainSide)) }
        switch settings.layout {
        case .pip:
            if pipRectTopLeft(center: settings.pipCenter, shape: settings.shape).contains(p) { return nil }
            return (mainSide, imagePoint(in: full, side: mainSide))
        case .split:
            let half = full.height / 2
            if p.y < full.midY {
                return (mainSide, imagePoint(in: CGRect(x: 0, y: full.minY, width: full.width, height: half),
                                             side: mainSide))
            }
            return (secondSide, imagePoint(in: CGRect(x: 0, y: full.midY, width: full.width, height: half),
                                           side: secondSide))
        }
    }

    /// Giữ tâm PiP sao cho ô nằm trọn trong khung. `free`: khoảng dọc trên khung (pixel, gốc trên) không bị
    /// thanh trên và các nút dưới che; ô phải lộ ít nhất một phần ba trong khoảng đó để còn chạm kéo được.
    static func clampedCenter(_ center: CGPoint, shape: FrameShape = .video,
                              free: ClosedRange<CGFloat>? = nil) -> CGPoint {
        var r = pipRectTopLeft(center: center, shape: shape)
        if let free {
            let grip = r.height * pipGripFraction
            if r.minY > free.upperBound - grip { r.origin.y = free.upperBound - grip }
            if r.maxY < free.lowerBound + grip { r.origin.y = free.lowerBound + grip - r.height }
            r = pipRectTopLeft(center: CGPoint(x: r.midX / size.width, y: r.midY / size.height), shape: shape)
        }
        return CGPoint(x: r.midX / size.width, y: r.midY / size.height)
    }
}
