import CoreGraphics
import Foundation

/// Đường đi của khuôn mặt được làm đẹp trong cả phim, dựng xong trước khi sửa khung đầu tiên. Vision hay mất dấu vài phần
/// mười giây lúc mặt quay nghiêng hay chạm mép hình; biết trước mặt sẽ hiện lại ở đâu thì nối liền được đoạn đó, da không
/// lúc mịn lúc không.
struct FacePath {
    /// Một lần tìm mặt.
    struct Look {
        let time: Double
        /// Cỡ vùng tìm mặt: đổi kiểu ghép thì toạ độ trước và sau không dính gì nhau.
        let area: CGSize
        let face: DetectedFace
        let tone: SkinTone
    }

    struct Spot {
        let face: DetectedFace
        let tone: SkinTone
        /// 0...1: mặt mới hiện ra hay vừa đi mất thì đổi dần, không bật tắt cái phụt.
        let level: Double
    }

    private static let fade = 0.35
    /// Mất dấu lâu hơn bấy nhiêu giây thì coi như mặt đã ra khỏi hình.
    private static let bridge = 1.5
    /// Khung cuối nằm ngay sau lần tìm cuối thì vẫn đủ tác dụng.
    private static let slack = 0.05
    /// Màu da lấy trung bình trong khoảng bấy nhiêu giây hai bên, để da không đổi màu theo góc quay.
    private static let calm = 0.8

    private let looks: [Look]

    /// `looks`: chỉ những lần thấy mặt, theo thứ tự thời gian.
    init(_ looks: [Look]) {
        self.looks = looks
    }

    var isEmpty: Bool { looks.isEmpty }

    func spot(at time: Double, area: CGSize) -> Spot? {
        let next = firstIndex(after: time)
        let last = next > 0 && looks[next - 1].area == area ? looks[next - 1] : nil
        let coming = next < looks.count && looks[next].area == area ? looks[next] : nil
        if let last, let coming, Self.isSame(last, coming) {
            let share = (time - last.time) / (coming.time - last.time)
            return Spot(face: last.face.moved(toward: coming.face, by: share), tone: tone(at: time, near: next, area: area), level: 1)
        }
        let leaving = last.map { 1 - max(0, time - $0.time - Self.slack) / Self.fade } ?? 0
        let arriving = coming.map { 1 - ($0.time - time) / Self.fade } ?? 0
        guard let look = leaving >= arriving ? last : coming, max(leaving, arriving) > 0 else { return nil }
        return Spot(face: look.face, tone: tone(at: time, near: next, area: area), level: min(1, max(leaving, arriving)))
    }

    private func firstIndex(after time: Double) -> Int {
        var low = 0, high = looks.count
        while low < high {
            let middle = (low + high) / 2
            if looks[middle].time > time { high = middle } else { low = middle + 1 }
        }
        return low
    }

    private static func isSame(_ a: Look, _ b: Look) -> Bool {
        let one = a.face.boundingBox, two = b.face.boundingBox
        let size = max(one.width, two.width), ratio = size / max(0.0001, min(one.width, two.width))
        return b.time - a.time <= bridge && ratio < 1.7
            && abs(one.midX - two.midX) < size * 1.2 && abs(one.midY - two.midY) < max(one.height, two.height) * 1.2
    }

    private func tone(at time: Double, near index: Int, area: CGSize) -> SkinTone {
        var sum = (y: 0.0, cb: 0.0, cr: 0.0), total = 0.0
        /// false khi đã ra ngoài khoảng cần lấy.
        func add(_ look: Look) -> Bool {
            let distance = abs(look.time - time) / Self.calm
            guard distance < 2, look.area == area else { return false }
            let weight = exp(-distance * distance)
            sum = (sum.y + look.tone.y * weight, sum.cb + look.tone.cb * weight, sum.cr + look.tone.cr * weight)
            total += weight
            return true
        }
        var before = index - 1, after = index
        while before >= 0, add(looks[before]) { before -= 1 }
        while after < looks.count, add(looks[after]) { after += 1 }
        guard total > 0 else { return looks[min(index, looks.count - 1)].tone }
        return SkinTone(y: sum.y / total, cb: sum.cb / total, cr: sum.cr / total)
    }
}

extension DetectedFace {
    /// Khuôn mặt ở giữa hai lần tìm. Mắt, môi chỉ thấy ở một lần thì lấy theo lần đó, đặt đúng chỗ trong khung mặt mới.
    func moved(toward next: DetectedFace, by share: Double) -> DetectedFace {
        let t = CGFloat(min(1, max(0, share)))
        func between(_ a: CGRect, _ b: CGRect) -> CGRect {
            CGRect(x: a.minX + (b.minX - a.minX) * t, y: a.minY + (b.minY - a.minY) * t,
                   width: a.width + (b.width - a.width) * t, height: a.height + (b.height - a.height) * t)
        }
        let box = between(boundingBox, next.boundingBox)
        func placed(_ part: CGRect, from old: CGRect) -> CGRect {
            let x = box.width / max(0.0001, old.width), y = box.height / max(0.0001, old.height)
            return CGRect(x: box.minX + (part.minX - old.minX) * x, y: box.minY + (part.minY - old.minY) * y,
                          width: part.width * x, height: part.height * y)
        }
        var result = self
        result.boundingBox = box
        let parts: [WritableKeyPath<DetectedFace, CGRect?>] = [\.leftEye, \.rightEye, \.leftBrow, \.rightBrow, \.lips, \.innerLips]
        for part in parts {
            switch (self[keyPath: part], next[keyPath: part]) {
            case let (a?, b?): result[keyPath: part] = between(a, b)
            case let (a?, nil): result[keyPath: part] = placed(a, from: boundingBox)
            case let (nil, b?): result[keyPath: part] = placed(b, from: next.boundingBox)
            default: break
            }
        }
        return result
    }
}
