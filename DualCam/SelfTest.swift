import Foundation
import SwiftUI

/// Đo trong điều kiện thường, hay trong cảnh concert giả (xem `StressScene`).
enum SelfTestKind {
    case normal
    case concert

    var steps: [SelfTestStep] { self == .normal ? SelfTestStep.all : SelfTestStep.concert }
}

/// Một chặng của bài tự đo máy.
struct SelfTestStep {
    let name: String
    /// Tên không dấu cho nhật ký (đọc qua cáp không bị lỗi phông).
    let key: String
    let records: Bool
    let separate: Bool
    let stabilized: Bool
    let seconds: Int
    /// nil = quay cảnh thật trước ống kính.
    var stress: StressLoad?

    /// Nhẹ trước, nặng sau: xem trước, quay thường, thêm Lưu riêng, rồi thêm cả Chống rung.
    static let all = [
        SelfTestStep(name: "Chỉ xem trước", key: "xem truoc", records: false, separate: false, stabilized: false, seconds: 20),
        SelfTestStep(name: "Quay thường", key: "quay thuong", records: true, separate: false, stabilized: false, seconds: 60),
        SelfTestStep(name: "Lưu riêng", key: "luu rieng", records: true, separate: true, stabilized: false, seconds: 60),
        SelfTestStep(name: "Lưu riêng + Chống rung", key: "luu rieng + chong rung", records: true, separate: true, stabilized: true, seconds: 60)
    ]

    /// Kiểu concert: chặng đầu làm mốc, chặng tắt làm đẹp để biết khựng có phải do làm đẹp không, chặng cuối nặng nhất.
    static let concert = [
        SelfTestStep(name: "Một người, đèn chớp", key: "concert 1 nguoi", records: true, separate: false, stabilized: false,
                     seconds: 30, stress: StressLoad(front: 1...1, back: 0...0, beauty: true, busy: false)),
        SelfTestStep(name: "Đông người", key: "concert dong nguoi", records: true, separate: false, stabilized: false,
                     seconds: 60, stress: StressLoad(front: 1...12, back: 6...25, beauty: true, busy: false)),
        SelfTestStep(name: "Đông người, tắt làm đẹp", key: "concert tat lam dep", records: true, separate: false, stabilized: false,
                     seconds: 45, stress: StressLoad(front: 1...12, back: 6...25, beauty: false, busy: false)),
        SelfTestStep(name: "Đông người, máy bận và nóng", key: "concert may ban", records: true, separate: false, stabilized: false,
                     seconds: 90, stress: StressLoad(front: 1...12, back: 6...25, beauty: true, busy: true))
    ]
}

/// Kết quả một chặng.
struct SelfTestResult: Codable, Identifiable {
    let name: String
    let key: String
    let averageFPS: Double
    let lowestFPS: Double
    /// Số khung bị bỏ trong cả chặng.
    let dropped: Int
    /// Thời gian xử lý trung bình của một khung (mili giây).
    let milliseconds: Double
    /// Mức nóng cao nhất (ProcessInfo.ThermalState: 0 mát ... 3 rất nóng).
    let thermal: Int
    /// Các file đã quay (độ dài, dung lượng), hoặc lý do không có file.
    let files: String
    /// Khoảng đứng hình lâu nhất (giây) và phần khung bị mất (0...1). nil ở kết quả đo bằng bản app cũ.
    let longestGap: Double?
    let lossRate: Double?

    var id: String { name }

    init(step: SelfTestStep, samples: [FrameSample], files: String) {
        name = step.name
        key = step.key
        let time = samples.reduce(0) { $0 + $1.seconds }
        averageFPS = time > 0 ? samples.reduce(0) { $0 + $1.fps * $1.seconds } / time : 0
        lowestFPS = samples.map(\.fps).min() ?? 0
        dropped = samples.reduce(0) { $0 + $1.dropped }
        milliseconds = samples.isEmpty ? 0 : samples.reduce(0) { $0 + $1.milliseconds } / Double(samples.count)
        thermal = samples.map(\.thermal).max() ?? ProcessInfo.processInfo.thermalState.rawValue
        self.files = files
        longestGap = samples.map(\.gap).max()
        let shown = samples.reduce(0) { $0 + $1.fps * $1.seconds }
        lossRate = shown > 0 ? Double(dropped) / (shown + Double(dropped)) : nil
    }

    /// Nhận xét dễ hiểu: từ 0,1 giây là mắt thấy khựng, từ nửa giây là đứng hình rõ.
    var verdict: Verdict? {
        guard let longestGap else { return nil }
        let loss = lossRate ?? 1
        if longestGap >= 0.5 || loss >= 0.1 { return .laggy }
        return longestGap >= 0.1 || loss >= 0.02 || lowestFPS < averageFPS * 0.8 ? .uneven : .smooth
    }

    enum Verdict: String {
        case smooth = "Mượt"
        case uneven = "Khựng nhẹ"
        case laggy = "Lag"

        var color: Color {
            switch self {
            case .smooth: return .green
            case .uneven: return .yellow
            case .laggy: return .red
            }
        }
    }

    var heat: String {
        switch thermal {
        case 0: return "Mát"
        case 1: return "Ấm"
        case 2: return "Nóng"
        default: return "Rất nóng"
        }
    }

    var logLine: String {
        String(format: "TUDO %@: tb=%.1f thap=%.1f bo=%d xuly=%.1fms nhiet=%d dung=%.0fms file=[%@]",
               key, averageFPS, lowestFPS, dropped, milliseconds, thermal, (longestGap ?? 0) * 1000, files)
    }
}

enum SelfTestState {
    case running(name: String, index: Int, count: Int, remaining: Int)
    case finished([SelfTestResult])
}

/// Giữ kết quả lần đo gần nhất, ghi lại vào nhật ký mỗi lần mở app để đọc được qua cáp bất cứ lúc nào.
enum SelfTestHistory {
    private static let key = "ketQuaTuDo"

    static func save(_ results: [SelfTestResult]) {
        if let data = try? JSONEncoder().encode(results) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    static func logLast() {
        guard let data = UserDefaults.standard.data(forKey: key),
              let results = try? JSONDecoder().decode([SelfTestResult].self, from: data) else { return }
        for result in results { Log.perf.notice("lan do truoc: \(result.logLine, privacy: .public)") }
    }
}

/// Màn hình phủ lên camera khi đang tự đo và khi có kết quả.
struct SelfTestView: View {
    let state: SelfTestState
    var kind = SelfTestKind.normal
    let onCancel: () -> Void
    let onClose: () -> Void

    var body: some View {
        ZStack {
            // Cảnh concert giả chớp liên tục, nhìn lâu hại mắt: che kín hẳn.
            Color.black.opacity(kind == .concert ? 1 : 0.78).ignoresSafeArea()
            VStack(spacing: 18) {
                switch state {
                case .running(let name, let index, let count, let remaining):
                    Text(kind == .concert ? "Đang đo kiểu concert" : "Đang tự đo máy")
                        .font(.title2.bold())
                    Text("\(index)/\(count): \(name)")
                        .font(.headline)
                        .foregroundStyle(Color.yellow)
                    Text("còn khoảng \(Self.clock(remaining))")
                        .font(.system(size: 40, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                    Text(kind == .concert
                         ? "Cứ để máy nằm yên, đừng thoát app. Máy ấm lên là bình thường. Video thử sẽ tự xoá, đo xong camera tự tắt."
                         : "Cứ để máy nằm yên, cắm cáp và đừng thoát app. Video thử sẽ tự xoá, đo xong camera tự tắt.")
                        .font(.subheadline)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(Color.white.opacity(0.8))
                    button("Dừng đo", action: onCancel)
                case .finished(let results):
                    Text("Đã đo xong")
                        .font(.title2.bold())
                    ForEach(results) { result in
                        row(result)
                    }
                    Text("Camera đã tắt. Kết quả đã ghi lại để đọc qua cáp.")
                        .font(.footnote)
                        .foregroundStyle(Color.white.opacity(0.8))
                    button("Xong", action: onClose)
                }
            }
            .foregroundStyle(Color.white)
            .padding(24)
        }
    }

    private func row(_ result: SelfTestResult) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(result.name)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if let verdict = result.verdict {
                    Text(verdict.rawValue)
                        .font(.footnote.weight(.bold))
                        .foregroundStyle(verdict.color)
                }
                Text(result.heat)
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(result.thermal >= 2 ? Color.orange : Color.green)
            }
            Text(String(format: "Trung bình %.0f, thấp nhất %.0f hình/giây, bỏ %d hình",
                        result.averageFPS, result.lowestFPS, result.dropped))
                .font(.footnote)
                .foregroundStyle(Color.white.opacity(0.8))
            if let gap = result.longestGap {
                Text("Đứng hình lâu nhất \(String(format: "%.2f", gap).replacingOccurrences(of: ".", with: ",")) giây")
                    .font(.footnote)
                    .foregroundStyle(Color.white.opacity(0.8))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func button(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.headline)
                .foregroundStyle(Color.black)
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(Color.yellow, in: Capsule())
        }
        .buttonStyle(.plain)
        .padding(.top, 6)
    }

    private static func clock(_ seconds: Int) -> String {
        String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}
