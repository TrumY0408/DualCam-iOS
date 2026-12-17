import AVFoundation
import AVKit
import LockedCameraCapture
import os
import SwiftUI

/// Chạy khi bấm nút Camera Control lúc iPhone đang khoá. iOS không cho app chính mở trên màn hình khoá, nên
/// phần này hiện hình camera ngay và xin Face ID để chuyển thẳng vào DualCam.
@main
struct CaptureExtension: LockedCameraCaptureExtension {
    var body: some LockedCameraCaptureExtensionScene {
        LockedCameraCaptureUIScene { session in
            LockedCameraView(session: session)
        }
    }
}

private struct LockedCameraView: View {
    let session: LockedCameraCaptureSession
    @StateObject private var camera = LockedCamera()
    @State private var isOpening = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            LockedPreview(session: camera.session).ignoresSafeArea()
            VStack(spacing: 12) {
                Spacer()
                Text("Mở khoá để quay và chụp bằng hai camera")
                    .font(.footnote)
                    .foregroundStyle(.white)
                    .shadow(radius: 3)
                Button {
                    Task { await openApp() }
                } label: {
                    Label("Mở DualCam", systemImage: "lock.open.fill")
                        .font(.headline)
                        .foregroundStyle(.black)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 14)
                        .background(Capsule().fill(.white))
                }
                .buttonStyle(.plain)
            }
            .padding(.bottom, 40)
        }
        // Phải có phần này và hình camera đang chạy, không thì iOS tắt màn hình này sau vài giây.
        .onCameraCaptureEvent { event in
            if event.phase == .ended { Task { await openApp() } }
        }
        .task {
            camera.start()
            await openApp()
        }
    }

    private func openApp() async {
        guard !isOpening else { return }
        isOpening = true
        defer { isOpening = false }
        for _ in 0..<3 {
            let asked = Date()
            do {
                try await session.openApplication(
                    for: NSUserActivity(activityType: NSUserActivityTypeLockedCameraCapture))
                camera.stop()      // nhả camera cho app chính
                return
            } catch {
                Logger(subsystem: "vn.appcamera.dualcam", category: "camera")
                    .notice("man hinh khoa: chua mo duoc app: \(String(describing: error), privacy: .public)")
                // Lỗi ngay tức thì là màn hình chưa sẵn sàng: thử lại. Lâu hơn là người dùng đã bấm huỷ.
                guard Date().timeIntervalSince(asked) < 0.3 else { return }
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
        }
    }
}

/// Hình xem trước của camera sau.
private final class LockedCamera: ObservableObject {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "dualcam.locked")

    func start() {
        queue.async { [session] in
            if session.inputs.isEmpty {
                guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
                      let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else { return }
                session.addInput(input)
            }
            if !session.isRunning { session.startRunning() }
        }
    }

    func stop() {
        queue.async { [session] in
            if session.isRunning { session.stopRunning() }
        }
    }
}

private struct LockedPreview: UIViewRepresentable {
    let session: AVCaptureSession

    final class Surface: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    }

    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        if let layer = view.layer as? AVCaptureVideoPreviewLayer {
            layer.session = session
            layer.videoGravity = .resizeAspectFill
        }
        return view
    }

    func updateUIView(_ uiView: Surface, context: Context) {}
}
