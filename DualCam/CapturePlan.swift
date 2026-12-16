import Foundation

/// Cách chạy hai camera cùng lúc.
///
/// "Nét" = cảm biến đọc đủ chi tiết. "Không nét" = gộp điểm ảnh: mát hơn nhiều nhưng hình mềm hơn, chỉ
/// dùng cho camera đang nằm ở ô nhỏ. Camera đang ở khung lớn thì luôn nét, dù máy có nóng hơn.
struct CapturePlan: Hashable {
    let backSharp: Bool
    let frontSharp: Bool
    /// Camera trước bị giới hạn cứng ở 30 khung/giây (khi nó ở ô nhỏ).
    let frontCapped: Bool
    /// Camera sau lấy hình cao bao nhiêu điểm ảnh. Hơn 1080 thì app thu nhỏ về Full HD: nét hơn hẳn lấy
    /// thẳng Full HD, giống cách app Camera làm.
    var backHeight: Int32 = 1080

    /// Mức tải iOS tính cho một cách chạy. `hardware` > 1: không chạy được. `pressure` > 1: chạy được
    /// nhưng máy nóng dần, không quay lâu được.
    struct Cost {
        let hardware: Float
        let pressure: Float
    }

    /// Mọi cách chạy app có thể cần.
    static let all: [CapturePlan] = [
        CapturePlan(backSharp: true, frontSharp: false, frontCapped: true),
        CapturePlan(backSharp: true, frontSharp: true, frontCapped: true),
        CapturePlan(backSharp: true, frontSharp: false, frontCapped: false),
        CapturePlan(backSharp: false, frontSharp: true, frontCapped: false),
        CapturePlan(backSharp: true, frontSharp: true, frontCapped: false)
    ]

    /// Các cách chạy cần đo. `largerHeights`: các mức cao hơn Full HD mà camera sau có.
    static func toMeasure(highRate: Bool, largerHeights: [Int32]) -> [CapturePlan] {
        let base = all.filter { highRate || !$0.frontCapped }
        return base + largerHeights.flatMap { height in base.filter(\.backSharp).map { $0.with(backHeight: height) } }
    }

    private func with(backHeight: Int32) -> CapturePlan {
        var plan = self
        plan.backHeight = backHeight
        return plan
    }

    /// Các cách chạy chấp nhận được, tốt nhất trước. Lưu riêng thì cả hai camera đều cần nét; nặng quá
    /// thì chỉ camera phụ chịu mềm hơn.
    static func wanted(frontSmall: Bool, backSmall: Bool, separate: Bool, highRate: Bool,
                       largerHeights: [Int32] = []) -> [CapturePlan] {
        let capped = frontSmall && highRate
        let ideal = CapturePlan(backSharp: !backSmall || separate,
                                frontSharp: !frontSmall || separate,
                                frontCapped: capped)
        let lighter = CapturePlan(backSharp: !backSmall, frontSharp: backSmall, frontCapped: capped)
        let base = ideal == lighter ? [ideal] : [ideal, lighter]
        guard !backSmall else { return base }
        return largerHeights.flatMap { height in base.map { $0.with(backHeight: height) } } + base
    }

    /// Cách đầu tiên chạy lâu được; không có thì lấy cách mát nhất. nil = phần cứng không kham nổi cách nào.
    static func best(of plans: [CapturePlan], costs: [CapturePlan: Cost]) -> CapturePlan? {
        let usable = plans.filter { plan in
            guard let cost = costs[plan] else { return false }
            return cost.hardware <= 1
        }
        func pressure(_ plan: CapturePlan) -> Float { costs[plan]?.pressure ?? .infinity }
        return usable.first { pressure($0) <= 1 } ?? usable.min { pressure($0) < pressure($1) }
    }
}
