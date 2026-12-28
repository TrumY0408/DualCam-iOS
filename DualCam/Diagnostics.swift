import Foundation
import os

/// Nhật ký chẩn đoán: đọc được qua cáp khi iPhone cắm vào máy tính. Không ghi nội dung ảnh/video.
enum Log {
    static let perf = Logger(subsystem: "vn.appcamera.dualcam", category: "perf")
    static let save = Logger(subsystem: "vn.appcamera.dualcam", category: "save")
    static let camera = Logger(subsystem: "vn.appcamera.dualcam", category: "camera")
}

/// Số đo của một khoảng ~2 giây.
struct FrameSample {
    let seconds: Double
    let fps: Double
    let milliseconds: Double
    let dropped: Int
    let thermal: Int
    /// Khoảng đứng hình lâu nhất giữa hai khung liền nhau (giây).
    var gap = 0.0
}

/// Đếm số khung dựng được và thời gian dựng, cứ ~2 giây ghi một dòng vào nhật ký.
final class FrameStats {
    private struct Counters {
        var frames = 0
        var late = 0
        var starved = 0
        var skipped = 0
        var unsaved = 0
        var prepare = 0.0
        var total = 0.0
        var worst = 0.0
        var since = CFAbsoluteTimeGetCurrent()
        /// Lúc khung gần nhất hiện ra; lúc mới đếm thì tính từ lúc bắt đầu.
        var last = CFAbsoluteTimeGetCurrent()
        var gap = 0.0

        var dropped: Int { late + starved + skipped + unsaved }
    }

    private let counters = Locked(Counters())
    /// Khác nil khi đang gom số liệu cho bài tự đo máy.
    private let collected = Locked<[FrameSample]?>(nil)

    func startCollecting() {
        counters.set(Counters())
        collected.set([])
    }

    func stopCollecting() -> [FrameSample] {
        var samples = collected.get() ?? []
        collected.set(nil)
        // Đoạn cuối chưa đủ 2 giây, hoặc hình đang đứng hẳn: vẫn phải tính.
        let c = counters.get(), now = CFAbsoluteTimeGetCurrent(), elapsed = now - c.since
        if elapsed >= 1 {
            samples.append(FrameSample(seconds: elapsed, fps: Double(c.frames) / elapsed,
                                       milliseconds: c.frames > 0 ? c.total / Double(c.frames) * 1000 : 0, dropped: c.dropped,
                                       thermal: ProcessInfo.processInfo.thermalState.rawValue, gap: max(c.gap, now - c.last)))
        }
        return samples
    }

    /// Một khung đã dựng xong. `prepare`: thời gian chuẩn bị trên CPU, `total`: tới khi GPU xong (giây).
    func rendered(prepare: Double, total: Double, recording: Bool) {
        var line: String?
        var sample: FrameSample?
        counters.mutate { c in
            c.frames += 1
            c.prepare += prepare
            c.total += total
            c.worst = max(c.worst, total)
            let now = CFAbsoluteTimeGetCurrent()
            c.gap = max(c.gap, now - c.last)
            c.last = now
            let elapsed = now - c.since
            guard elapsed >= 2 else { return }
            let n = Double(c.frames)
            line = String(format: "fps=%.1f cpu=%.1fms total=%.1fms worst=%.1fms late=%d nobuf=%d skipped=%d thermal=%d rec=%d mat=%d dung=%.0fms",
                          n / elapsed, c.prepare / n * 1000, c.total / n * 1000, c.worst * 1000,
                          c.late, c.starved, c.skipped, ProcessInfo.processInfo.thermalState.rawValue, recording ? 1 : 0,
                          c.unsaved, c.gap * 1000)
            sample = FrameSample(seconds: elapsed, fps: n / elapsed, milliseconds: c.total / n * 1000,
                                 dropped: c.dropped,
                                 thermal: ProcessInfo.processInfo.thermalState.rawValue, gap: c.gap)
            c = Counters()
        }
        if let sample { collected.mutate { $0?.append(sample) } }
        if let line { Log.perf.notice("\(line, privacy: .public)") }
    }

    /// Camera phải bỏ một khung vì app xử lý chưa kịp.
    func late() { counters.mutate { $0.late += 1 } }
    /// Camera hết chỗ chứa vì app giữ khung quá lâu.
    func starved() { counters.mutate { $0.starved += 1 } }
    /// App tự bỏ một khung vì GPU còn bận.
    func skipped() { counters.mutate { $0.skipped += 1 } }
    /// Bộ ghi video không kịp nhận một khung: xem thì thấy mà file thì thiếu.
    func unsaved() { counters.mutate { $0.unsaved += 1 } }
}
