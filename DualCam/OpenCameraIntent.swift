import AppIntents
import Foundation

extension Notification.Name {
    /// Vừa bấm nút Camera Control / nút trong Trung tâm điều khiển để vào app.
    static let openCamera = Notification.Name("dualcam.openCamera")
}

/// Lệnh "mở camera DualCam" cho nút Camera Control, nút Tác vụ, màn hình khoá và Trung tâm điều khiển.
/// Tệp này phải nằm trong cả app lẫn hai phần mở rộng thì iOS mới nhận ra.
@available(iOS 18.0, *)
struct OpenCameraIntent: CameraCaptureIntent {
    static let title: LocalizedStringResource = "Mở DualCam"
    static let description = IntentDescription("Mở camera trước và sau để quay hoặc chụp.")

    @MainActor
    func perform() async throws -> some IntentResult {
        NotificationCenter.default.post(name: .openCamera, object: nil)
        return .result()
    }
}
