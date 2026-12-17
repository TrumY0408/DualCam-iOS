import AppIntents
import SwiftUI
import WidgetKit

@main
struct ControlsBundle: WidgetBundle {
    var body: some Widget {
        OpenCameraControl()
    }
}

/// Nút "Mở DualCam" cho Trung tâm điều khiển, màn hình khoá và nút Tác vụ.
struct OpenCameraControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "vn.appcamera.dualcam.mo-camera") {
            ControlWidgetButton(action: OpenCameraIntent()) {
                Label("DualCam", systemImage: "arrow.triangle.2.circlepath.camera.fill")
            }
        }
        .displayName("Mở DualCam")
        .description("Mở camera trước và sau.")
    }
}
