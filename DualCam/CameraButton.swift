import AVFoundation

/// Một lần bấm nút cứng (Camera Control hoặc âm lượng).
enum HardwarePress {
    case began
    case ended
    case cancelled
}

/// Ống kính đang chọn ứng với mức zoom: mốc lớn nhất không vượt quá mức đó.
enum LensStops {
    static func index(for zoom: CGFloat, in stops: [CGFloat]) -> Int {
        stops.lastIndex { $0 <= zoom + 0.01 } ?? 0
    }

    static func title(_ stop: CGFloat) -> String {
        stop == stop.rounded() ? "\(Int(stop))×" : String(format: "%.1f×", stop).replacingOccurrences(of: ".", with: ",")
    }
}

/// Các mục riêng của DualCam khi bấm nhẹ hai lần nút Camera Control (iPhone 16). Zoom và phơi sáng dùng mục
/// có sẵn của iOS, gắn trong MultiCamCapture. Mọi giá trị chỉ được đổi trên luồng chính.
@available(iOS 18.0, *)
@MainActor
final class CameraButton {
    private weak var model: CameraModel?
    private let stops: [CGFloat]
    private let lens: AVCaptureIndexPicker
    private let large = AVCaptureIndexPicker("Khung lớn", symbolName: "arrow.triangle.2.circlepath.camera",
                                             localizedIndexTitles: ["Camera sau", "Camera trước"])
    private let skin = AVCaptureSlider("Mịn da", symbolName: "sparkles", in: 0...100, step: 5)
    private let filter = AVCaptureIndexPicker("Bộ lọc", symbolName: "camera.filters",
                                              localizedIndexTitles: ColorFilter.allCases.map(\.rawValue))
    private let mode = AVCaptureIndexPicker("Chế độ", symbolName: "camera",
                                            localizedIndexTitles: CaptureMode.allCases.map(\.rawValue))

    /// Theo thứ tự ưu tiên: iOS giới hạn số mục, thừa thì bỏ bớt từ cuối.
    var controls: [AVCaptureControl] { [lens, large, skin, filter, mode] }

    init(model: CameraModel, stops: [CGFloat]) {
        self.model = model
        let usable = stops.isEmpty ? [1] : stops
        self.stops = usable
        lens = AVCaptureIndexPicker("Ống kính", symbolName: "camera.aperture",
                                    localizedIndexTitles: usable.map { LensStops.title($0) })
        skin.localizedValueFormat = "%.0f"
        lens.setActionQueue(.main) { [weak self] index in
            MainActor.assumeIsolated {
                guard let self, self.stops.indices.contains(index) else { return }
                self.model?.setZoom(self.stops[index])
            }
        }
        large.setActionQueue(.main) { [weak self] index in
            MainActor.assumeIsolated {
                guard let model = self?.model, model.backIsMain != (index == 0) else { return }
                model.swapCameras()
            }
        }
        skin.setActionQueue(.main) { [weak self] value in
            MainActor.assumeIsolated { self?.model?.editingBeauty.smoothing = Double(value) / 100 }
        }
        filter.setActionQueue(.main) { [weak self] index in
            MainActor.assumeIsolated { self?.model?.colorFilter = ColorFilter.allCases[index] }
        }
        mode.setActionQueue(.main) { [weak self] index in
            MainActor.assumeIsolated {
                guard let self, let model = self.model else { return }
                // Đang quay thì không đổi được chế độ: trả nút về như cũ.
                if model.isRecording { self.sync() } else { model.mode = CaptureMode.allCases[index] }
            }
        }
        sync()
    }

    /// Đưa các mục về đúng những gì app đang dùng (khi người dùng chỉnh trên màn hình).
    func sync() {
        guard let model else { return }
        set(lens, LensStops.index(for: model.zoom, in: stops))
        set(large, model.backIsMain ? 0 : 1)
        set(filter, ColorFilter.allCases.firstIndex(of: model.colorFilter) ?? 0)
        set(mode, CaptureMode.allCases.firstIndex(of: model.mode) ?? 0)
        let value = Float(min(max((model.editingBeauty.smoothing * 20).rounded() * 5, 0), 100))
        if abs(skin.value - value) > 2.5 { skin.value = value }
        // Video chỉ làm đẹp sau khi quay.
        let usesSkin = model.mode == .photo
        if skin.isEnabled != usesSkin { skin.isEnabled = usesSkin }
    }

    private func set(_ picker: AVCaptureIndexPicker, _ index: Int) {
        if picker.selectedIndex != index { picker.selectedIndex = index }
    }
}
