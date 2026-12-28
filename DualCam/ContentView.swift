import AVFoundation
import SwiftUI
import UIKit

/// Màn hình camera (bố cục theo app Camera của iPhone, chế độ Dual Capture):
/// - khung xem trước rộng hết màn hình, dính mép trên; lưới 3x3; chạm để lấy nét,
/// - thanh trên: khuôn mặt · FHD 60 FPS (chạm để đổi 30/60) | đèn · nút 9 chấm,
/// - nút 9 chấm mở bảng điều khiển chứa mọi công cụ: làm đẹp · bộ lọc · hẹn giờ · quay kép · bố cục…,
/// - hàng zoom (kéo ngang hoặc giữ để mở vòng xoay) + nút quay lớn; khi đang quay: tạm dừng · dừng · chụp nhanh, đồng hồ đỏ góc trên,
/// - thanh dưới: ảnh vừa chụp · VIDEO / ẢNH · đổi camera.
struct ContentView: View {
    enum Panel: Equatable {
        case controls
        case beauty
        case filters
    }

    @StateObject private var model = CameraModel()
    @Environment(\.scenePhase) private var scenePhase
    @State private var panel: Panel?
    @State private var pipDragStart: CGPoint?
    @State private var pipDragMoved = false
    /// Mép dưới thanh trên và mép trên hàng nút dưới (toạ độ màn hình): ô nhỏ phải lộ ra một phần giữa hai mép này.
    @State private var topBarBottom: CGFloat = 0
    @State private var controlsTop: CGFloat = .infinity
    @State private var pinchBaseZoom: CGFloat?
    @State private var focusPoint: CGPoint?
    @State private var focusID = 0

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            previewLayer
                .ignoresSafeArea()

            // Nháy trắng khi chụp.
            Color.white
                .opacity(model.flash ? 0.7 : 0)
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .animation(.easeOut(duration: 0.2), value: model.flash)

            VStack(spacing: 0) {
                topBar
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { topBarBottom = $0 }
                Spacer(minLength: 0)
                if let panel {
                    panelView(panel)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                } else {
                    captureControls
                        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { controlsTop = $0 }
                    bottomBar
                }
            }

            if let countdown = model.countdown {
                Text("\(countdown)")
                    .font(.system(size: 120, weight: .bold, design: .rounded))
                    .foregroundStyle(Color.white)
                    .shadow(color: .black.opacity(0.5), radius: 10)
                    .allowsHitTesting(false)
                    .id(countdown)
                    .transition(.scale.combined(with: .opacity))
            }

            if let toast = model.toast {
                toastView(toast)
            }

            if let message = model.errorMessage {
                errorView(message)
            }

            if let state = model.selfTest {
                SelfTestView(state: state,
                             kind: model.selfTestKind,
                             onCancel: { model.cancelSelfTest() },
                             onClose: { model.closeSelfTest() })
            }
        }
        .animation(.easeOut(duration: 0.25), value: model.countdown)
        .preferredColorScheme(.dark)
        .statusBarHidden(true)
        .fullScreenCover(isPresented: $model.showGallery, onDismiss: {
            model.galleryDidClose()
        }) {
            GalleryView(store: model.store) {
                model.closeGallery()
            }
        }
        .alert("Không lưu được video", isPresented: hasRecordingProblem) {
            Button("Đã hiểu", role: .cancel) {}
        } message: {
            Text("Lý do: \(model.recordingProblem ?? ""). Hãy chụp màn hình này lại để sửa.")
        }
        .alert("iPhone sắp hết bộ nhớ", isPresented: $model.showStorageAlert) {
            Button("Đã hiểu", role: .cancel) {}
        } message: {
            Text("DualCam đã tự dừng quay và lưu lại video. Hãy xoá bớt dữ liệu trên iPhone rồi quay tiếp.")
        }
        .alert("DualCam chưa được lưu vào Ảnh", isPresented: $model.showPhotosAccessAlert) {
            Button("Mở Cài đặt") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            Button("Để sau", role: .cancel) {}
        } message: {
            Text("Trong Cài đặt của DualCam, chọn Ảnh rồi cho phép thêm ảnh. Ảnh và video vừa rồi vẫn giữ trong DualCam và sẽ tự vào Thư viện khi bạn mở lại app.")
        }
        .task { await model.start() }
        // Bấm nút Camera Control khi app đang ở màn hình xem lại: về camera.
        .onReceive(NotificationCenter.default.publisher(for: .openCamera)) { _ in
            model.closeGallery()
        }
        .onChange(of: scenePhase) { _, phase in
            model.handleScenePhase(phase)
        }
    }

    private var hasRecordingProblem: Binding<Bool> {
        Binding(get: { model.recordingProblem != nil },
                set: { if !$0 { model.recordingProblem = nil } })
    }

    // MARK: - Xem trước

    private var previewLayer: some View {
        GeometryReader { proxy in
            let rect = Canvas.displayRect(in: proxy.size)
            let picture = Canvas.pictureRect(in: proxy.size, shape: shape)
            let globalTop = proxy.frame(in: .global).minY
            ZStack(alignment: .topLeading) {
                CameraPreview(renderer: model.previewRenderer, onHardwareButton: { press in
                    model.hardwareButton(press)
                })

                if model.showGrid {
                    GridLines()
                        .stroke(Color.white.opacity(0.35), lineWidth: 0.5)
                        .frame(width: picture.width, height: picture.height)
                        .offset(x: picture.minX, y: picture.minY)
                        .allowsHitTesting(false)
                }

                if let focusPoint {
                    FocusSquare()
                        .id(focusID)
                        .position(focusPoint)
                        .allowsHitTesting(false)
                }

                Color.clear
                    .contentShape(Rectangle())
                    .gesture(previewGesture(displayRect: rect, picture: picture, globalTop: globalTop))
                    .simultaneousGesture(pinchGesture)
            }
        }
    }

    private var shape: FrameShape { model.mode == .photo ? .photo : .video }

    // MARK: - Thanh trên

    private var topBar: some View {
        HStack(alignment: .center, spacing: 8) {
            if model.isRecording {
                TimerBadge(seconds: model.recordingSeconds, paused: model.isPaused)
                Text(model.resolutionText)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.85))
            } else {
                CircleIconButton(systemName: model.showFaceBoxes ? "person.crop.square.fill" : "person.crop.square",
                                 active: model.showFaceBoxes, size: 36) {
                    model.showFaceBoxes.toggle()
                }
                if model.mode == .photo {
                    Button {
                        model.togglePhotoSize()
                    } label: {
                        Text(model.photoText)
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(model.photoLargest && model.canChoosePhotoSize ? Color.yellow : Color.white)
                            .padding(.horizontal, 10)
                            .frame(height: 30)
                            .background(Capsule().fill(Color.black.opacity(0.4)))
                    }
                    .buttonStyle(.plain)
                    .disabled(!model.canChoosePhotoSize)
                } else {
                    // Như app Camera: chạm nửa trái đổi Full HD ↔ 4K, chạm nửa phải đổi 60 ↔ 30.
                    HStack(spacing: 0) {
                        Button {
                            model.toggleFourK()
                        } label: {
                            Text(model.resolutionLabel)
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(model.fourK ? Color.yellow : Color.white)
                                .padding(.leading, 12)
                                .padding(.trailing, 5)
                                .frame(height: 30)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Độ phân giải \(model.resolutionLabel)")
                        Text("·")
                        Button {
                            model.toggleFrameRate()
                        } label: {
                            HStack(spacing: 4) {
                                Text("\(model.fps)")
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundStyle(model.fps >= 60 ? Color.yellow : Color.white)
                                Text("FPS")
                                    .font(.system(size: 9, weight: .semibold))
                            }
                            .padding(.leading, 5)
                            .padding(.trailing, 12)
                            .frame(height: 30)
                            .contentShape(Rectangle())
                        }
                    }
                    .foregroundStyle(Color.white)
                    .background(Capsule().fill(Color.black.opacity(0.4)))
                    .buttonStyle(.plain)
                }
                if model.showFaceBoxes && model.faceCount > 0 {
                    Label("\(model.faceCount)", systemImage: "person.fill")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(Color.black)
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .background(Capsule().fill(Color.yellow))
                }
            }

            // Đang chờ cử chỉ: cười để chụp / giơ tay để quay.
            if model.smileShutter || model.palmShutter {
                HStack(spacing: 5) {
                    if model.smileShutter { Image(systemName: "face.smiling") }
                    if model.palmShutter { Image(systemName: "hand.raised.fill") }
                }
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(Color.yellow)
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(Capsule().fill(Color.black.opacity(0.4)))
                .accessibilityLabel("Đang chờ cử chỉ để chụp hoặc quay")
            }

            Spacer(minLength: 0)

            if !model.isRecording {
                HStack(spacing: 0) {
                    if model.mode == .photo {
                        Button {
                            model.toggleLivePhoto()
                        } label: {
                            Image(systemName: model.takesLivePhoto ? "livephoto" : "livephoto.slash")
                                .foregroundStyle(model.takesLivePhoto ? Color.yellow : Color.white)
                                .opacity(model.canChoosePhotoSize ? 1 : 0.4)
                                .frame(width: 40, height: 34)
                        }
                        .accessibilityLabel("Live Photo")
                        .accessibilityValue(model.takesLivePhoto ? "Bật" : "Tắt")
                        Button {
                            model.cyclePhotoFlash()
                        } label: {
                            Image(systemName: flashIcon)
                                .foregroundStyle(model.photoFlash == .on ? Color.yellow : Color.white)
                                .frame(width: 40, height: 34)
                        }
                        .accessibilityLabel("Đèn flash")
                    } else {
                        Button {
                            model.torchOn.toggle()
                        } label: {
                            Image(systemName: model.torchOn ? "bolt.fill" : "bolt.slash.fill")
                                .foregroundStyle(model.torchOn ? Color.yellow : Color.white)
                                .frame(width: 40, height: 34)
                        }
                    }
                    Button {
                        // Đang mở bảng nào cũng đóng lại; chưa mở thì mở bảng điều khiển.
                        show(panel == nil ? .controls : nil)
                    } label: {
                        Image(systemName: "circle.grid.3x3.fill")
                            .foregroundStyle(panel != nil ? Color.yellow : Color.white)
                            .frame(width: 40, height: 34)
                    }
                    .accessibilityLabel("Bảng điều khiển")
                }
                .font(.system(size: 15, weight: .semibold))
                .buttonStyle(.plain)
                .background(Capsule().fill(Color.black.opacity(0.4)))
            }
        }
        .frame(height: 44)
        .padding(.horizontal, 16)
        .padding(.top, 4)
    }

    private var flashIcon: String {
        switch model.photoFlash {
        case .auto: return "bolt.badge.automatic.fill"
        case .on: return "bolt.fill"
        default: return "bolt.slash.fill"
        }
    }

    // MARK: - Hàng zoom + nút quay

    private var captureControls: some View {
        ZStack(alignment: .bottom) {
            if model.backIsMain {
                ZoomControl(zoom: model.zoom, marks: model.zoomMarks, range: model.zoomRange) { value, settled in
                    model.setZoom(value, settled: settled)
                }
            }

            ZStack {
                ShutterButton(mode: model.mode, isRecording: model.isRecording) {
                    model.shutter()
                }
                if model.isRecording {
                    HStack {
                        CircleIconButton(systemName: model.isPaused ? "play.fill" : "pause.fill", size: 52) {
                            model.togglePause()
                        }
                        Spacer()
                        Button {
                            model.takeSnapshot()
                        } label: {
                            Circle()
                                .fill(Color.white)
                                .frame(width: 52, height: 52)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 34)
                }
            }
            .frame(height: 84)
            .padding(.bottom, 12)
        }
        // Vòng zoom cao hơn khung này: khi mở thì nhô lên trên hình, không đẩy các nút khác.
        .frame(height: 168, alignment: .bottom)
    }

    // MARK: - Thanh dưới

    private var bottomBar: some View {
        HStack {
            ThumbnailButton(image: model.thumbnail) {
                model.openGallery()
            }
            Spacer()
            ModeSwitcher(selection: $model.mode)
            Spacer()
            CircleIconButton(systemName: "arrow.triangle.2.circlepath", size: 46) {
                model.swapCameras()
            }
        }
        .padding(.horizontal, 22)
        .frame(height: 64)
        .padding(.bottom, 4)
        .opacity(model.isRecording ? 0 : 1)
        .allowsHitTesting(!model.isRecording)
    }

    // MARK: - Bảng điều khiển

    @ViewBuilder
    private func panelView(_ panel: Panel) -> some View {
        switch panel {
        case .controls:
            ControlsPanel(model: model,
                          openBeauty: { show(.beauty) },
                          openFilters: { show(.filters) },
                          startSelfTest: { kind in
                              show(nil)
                              model.startSelfTest(kind)
                          })
        case .beauty:
            BeautyPanel(model: model) { show(.controls) }
        case .filters:
            FiltersPanel(model: model) { show(.controls) }
        }
    }

    private func show(_ target: Panel?) {
        withAnimation(.easeInOut(duration: 0.25)) { panel = target }
    }

    // MARK: - Cử chỉ

    /// - kéo ô nhỏ: đặt đi đâu cũng được trong khung (kể cả sau các nút, miễn còn lộ một phần để kéo lại),
    ///   nhớ chỗ đặt cho lần mở app sau; chạm ô nhỏ: đổi camera chính,
    /// - chạm chỗ khác: lấy nét + đo sáng tại điểm đó,
    /// - đang mở bảng: chạm khung hình để đóng bảng.
    private func previewGesture(displayRect rect: CGRect, picture: CGRect, globalTop: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard panel == nil, model.dualCapture, model.layout == .pip,
                      rect.width > 0, rect.height > 0 else { return }
                let free = pipFreeRange(displayRect: rect, globalTop: globalTop)
                if pipDragStart == nil {
                    let start = normalized(value.startLocation, in: rect)
                    guard Canvas.pipRectNormalized(center: model.pipCenter, shape: shape).contains(start) else { return }
                    pipDragStart = Canvas.clampedCenter(model.pipCenter, shape: shape, free: free)
                }
                guard let origin = pipDragStart else { return }
                if hypot(value.translation.width, value.translation.height) > 8 {
                    pipDragMoved = true
                }
                guard pipDragMoved else { return }
                model.pipCenter = Canvas.clampedCenter(CGPoint(
                    x: origin.x + value.translation.width / rect.width,
                    y: origin.y + value.translation.height / rect.height
                ), shape: shape, free: free)
            }
            .onEnded { value in
                defer {
                    pipDragStart = nil
                    pipDragMoved = false
                }
                if panel != nil {
                    withAnimation(.easeInOut(duration: 0.25)) { panel = nil }
                    return
                }
                let isTap = hypot(value.translation.width, value.translation.height) < 10
                if pipDragStart != nil {
                    if pipDragMoved { model.pipPlaced() } else { model.swapCameras() }
                    return
                }
                guard isTap, picture.contains(value.location) else { return }
                model.focus(atCanvasPoint: normalized(value.location, in: rect))
                focusPoint = value.location
                focusID += 1
            }
    }

    /// Khoảng dọc trên khung ghép (pixel, gốc trên) giữa thanh trên và hàng nút dưới.
    private func pipFreeRange(displayRect rect: CGRect, globalTop: CGFloat) -> ClosedRange<CGFloat>? {
        let k = Canvas.size.height / rect.height
        let top = (topBarBottom - globalTop - rect.minY) * k
        let bottom = (controlsTop - globalTop - rect.minY) * k
        guard top.isFinite, bottom.isFinite, bottom > top else { return nil }
        return top...bottom
    }

    private func normalized(_ point: CGPoint, in rect: CGRect) -> CGPoint {
        CGPoint(x: (point.x - rect.minX) / rect.width, y: (point.y - rect.minY) / rect.height)
    }

    /// Chụm/mở hai ngón để zoom camera sau.
    private var pinchGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                guard model.backIsMain else { return }
                if pinchBaseZoom == nil { pinchBaseZoom = model.zoom }
                let base = pinchBaseZoom ?? model.zoom
                model.setZoom(base * value.magnification, settled: false)
            }
            .onEnded { _ in
                // Nhấc tay: chốt mức zoom, app chọn lại ống kính nếu cần.
                if pinchBaseZoom != nil { model.setZoom(model.zoom) }
                pinchBaseZoom = nil
            }
    }

    // MARK: - Thông báo

    private func toastView(_ text: String) -> some View {
        VStack {
            Text(text)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color.black.opacity(0.7), in: Capsule())
                .padding(.top, 64)
            Spacer()
        }
        .allowsHitTesting(false)
    }

    private func errorView(_ message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "video.slash.fill")
                .font(.largeTitle)
            Text(message)
                .multilineTextAlignment(.center)
            if model.status == .denied {
                Button("Mở Cài đặt") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .foregroundStyle(Color.white)
        .padding(24)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .padding(32)
    }
}

// MARK: - Bảng của nút 9 chấm (giống bảng điều khiển của app Camera)

struct ControlsPanel: View {
    @ObservedObject var model: CameraModel
    let openBeauty: () -> Void
    let openFilters: () -> Void
    let startSelfTest: (SelfTestKind) -> Void
    @State private var showExposure = false
    @State private var askSelfTest = false

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 4)

    var body: some View {
        VStack(spacing: 16) {
            if showExposure {
                HStack(spacing: 10) {
                    Image(systemName: "sun.min")
                    Slider(value: $model.exposureBias, in: -2...2)
                        .tint(Color.yellow)
                    Image(systemName: "sun.max.fill")
                    Text(String(format: "%+.1f", model.exposureBias))
                        .font(.footnote.weight(.semibold))
                        .monospacedDigit()
                        .frame(width: 38, alignment: .trailing)
                }
                .font(.footnote)
            }

            LazyVGrid(columns: columns, spacing: 14) {
                PanelButton(icon: "sparkles", title: "LÀM ĐẸP", active: model.beautyEnabled) {
                    openBeauty()
                }
                PanelButton(icon: "camera.filters",
                            title: model.colorFilter == .original ? "BỘ LỌC" : model.colorFilter.rawValue.uppercased(),
                            active: model.colorFilter != .original) {
                    openFilters()
                }
                PanelButton(icon: "timer", title: model.selfTimer == .off ? "HẸN GIỜ" : model.selfTimer.label,
                            active: model.selfTimer != .off) {
                    model.cycleSelfTimer()
                }
                PanelButton(icon: "pip.fill", title: model.mode == .photo ? "CAM TRƯỚC" : "QUAY KÉP", active: model.dualCapture,
                            enabled: model.supportsDualCapture) {
                    model.toggleDualCapture()
                }
                PanelButton(icon: model.layout == .pip ? "pip" : "rectangle.split.1x2",
                            title: model.layout == .pip ? "Ô NHỎ" : "CHIA ĐÔI",
                            enabled: model.dualCapture) {
                    model.toggleLayout()
                }
                PanelButton(icon: model.torchOn ? "bolt.fill" : "bolt.slash.fill",
                            title: "ĐÈN", active: model.torchOn) {
                    model.torchOn.toggle()
                }
                PanelButton(icon: "plusminus", title: "PHƠI SÁNG",
                            active: showExposure || abs(model.exposureBias) > 0.05) {
                    withAnimation(.easeInOut(duration: 0.2)) { showExposure.toggle() }
                }
                PanelButton(icon: "figure.run", title: "CHỐNG RUNG", active: model.stabilization) {
                    model.stabilization.toggle()
                }
                PanelButton(icon: "4k.tv", title: "4K 60", active: model.fourK,
                            enabled: model.canShootFourK && !model.isRecording && model.mode == .video) {
                    model.toggleFourK()
                }
                PanelButton(icon: "speedometer", title: "\(model.fps) FPS", active: model.fps >= 60,
                            enabled: !model.isRecording && model.mode == .video) {
                    model.toggleFrameRate()
                }
                PanelButton(icon: "faceid",
                            title: model.faceCount > 0 ? "KHUÔN MẶT (\(model.faceCount))" : "KHUÔN MẶT",
                            active: model.showFaceBoxes) {
                    model.showFaceBoxes.toggle()
                }
                PanelButton(icon: "squareshape.split.3x3", title: "LƯỚI", active: model.showGrid) {
                    model.showGrid.toggle()
                }
                PanelButton(icon: "arrow.left.and.right", title: "GƯƠNG", active: model.mirrorFront) {
                    model.mirrorFront.toggle()
                }
                PanelButton(icon: "viewfinder", title: "NÉT THEO MẶT", active: model.faceFocus) {
                    model.faceFocus.toggle()
                }
                PanelButton(icon: "square.on.square", title: "LƯU RIÊNG", active: model.saveSeparateFiles,
                            enabled: model.canSaveSeparate && !model.isRecording) {
                    model.saveSeparateFiles.toggle()
                }
                PanelButton(icon: "face.smiling", title: "CƯỜI ĐỂ CHỤP", active: model.smileShutter) {
                    model.smileShutter.toggle()
                }
                PanelButton(icon: "hand.raised", title: "GIƠ TAY", active: model.palmShutter) {
                    model.palmShutter.toggle()
                }
            }

            if model.supportsDualCapture {
                Button {
                    askSelfTest = true
                } label: {
                    Label("Tự đo máy", systemImage: "gauge.with.dots.needle.67percent")
                        .font(.footnote.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(Color.white.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(model.isRecording)
            }
        }
        .alert("Tự đo máy?", isPresented: $askSelfTest) {
            Button("Đo thường") { startSelfTest(.normal) }
            Button("Đo kiểu concert") { startSelfTest(.concert) }
            Button("Huỷ", role: .cancel) {}
        } message: {
            Text("DualCam bật 2 camera và micro, tự quay thử khoảng 4 phút để đo độ mượt và độ nóng. Video thử bị xoá ngay, không vào app Ảnh. Đo xong camera tự tắt.\n\nKiểu concert: app tự giả cảnh tối, đèn chớp, đám đông tới 25 khuôn mặt và làm máy bận, nóng lên.")
        }
        .foregroundStyle(Color.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 20)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 36, style: .continuous))
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
    }
}

// MARK: - Bảng làm đẹp

struct BeautyPanel: View {
    @ObservedObject var model: CameraModel
    let onBack: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                PanelBackButton(title: "LÀM ĐẸP", action: onBack)
                Spacer()
                Button("Đặt lại") {
                    model.resetBeauty()
                }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Color.yellow)
            }

            // Mỗi camera nhớ một mức riêng, nhưng mỗi lúc chỉ một camera được làm đẹp.
            Text(model.beautyTarget == .front ? "Cam trước · chỉ khuôn mặt to nhất" : "Cam sau · chỉ khuôn mặt to nhất")
                .font(.footnote)
                .foregroundStyle(Color.white.opacity(0.7))

            SliderRow(icon: "sparkles", title: "Làm mịn da", value: $model.editingBeauty.smoothing)
            SliderRow(icon: "sun.max.fill", title: "Làm sáng da", value: $model.editingBeauty.brightening)
            SliderRow(icon: "person.crop.circle", title: "Thon mặt", value: $model.editingBeauty.slimming)
            SliderRow(icon: "eye", title: "To mắt", value: $model.editingBeauty.eyes)
            SliderRow(icon: "mouth", title: "Trắng răng", value: $model.editingBeauty.teeth)
        }
        .foregroundStyle(Color.white)
        .padding(20)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 36, style: .continuous))
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
    }
}

// MARK: - Bảng bộ lọc

struct FiltersPanel: View {
    @ObservedObject var model: CameraModel
    let onBack: () -> Void

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 10), count: 3)

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PanelBackButton(title: "BỘ LỌC", action: onBack)
            LazyVGrid(columns: columns, spacing: 10) {
                ForEach(ColorFilter.allCases) { filter in
                    let selected = model.colorFilter == filter
                    Button {
                        model.colorFilter = filter
                    } label: {
                        Text(filter.rawValue)
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(selected ? Color.black : Color.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(selected ? Color.yellow : Color.white.opacity(0.12),
                                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .foregroundStyle(Color.white)
        .padding(20)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 36, style: .continuous))
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
    }
}

// MARK: - Thành phần giao diện

struct GridLines: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for i in 1...2 {
            let x = rect.minX + rect.width * CGFloat(i) / 3
            path.move(to: CGPoint(x: x, y: rect.minY))
            path.addLine(to: CGPoint(x: x, y: rect.maxY))
            let y = rect.minY + rect.height * CGFloat(i) / 3
            path.move(to: CGPoint(x: rect.minX, y: y))
            path.addLine(to: CGPoint(x: rect.maxX, y: y))
        }
        return path
    }
}

/// Ô vuông vàng chỗ vừa chạm lấy nét: thu nhỏ lại rồi mờ dần.
struct FocusSquare: View {
    @State private var shrunk = false
    @State private var faded = false

    var body: some View {
        RoundedRectangle(cornerRadius: 4)
            .stroke(Color.yellow, lineWidth: 1.5)
            .frame(width: 76, height: 76)
            .scaleEffect(shrunk ? 1 : 1.4)
            .opacity(faded ? 0 : 1)
            .onAppear {
                withAnimation(.easeOut(duration: 0.25)) { shrunk = true }
                withAnimation(.easeIn(duration: 0.5).delay(1.0)) { faded = true }
            }
    }
}

struct CircleIconButton: View {
    let systemName: String
    var active = false
    var size: CGFloat = 40
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: size * 0.4, weight: .semibold))
                .foregroundStyle(active ? Color.yellow : Color.white)
                .frame(width: size, height: size)
                .background(Circle().fill(Color.black.opacity(0.45)))
        }
        .buttonStyle(.plain)
    }
}

/// Tiêu đề bảng con kèm mũi tên quay về bảng điều khiển.
struct PanelBackButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.left")
                Text(title)
            }
            .font(.footnote.weight(.bold))
            .foregroundStyle(Color.white)
            .padding(.vertical, 6)
            .padding(.trailing, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Quay lại bảng điều khiển")
    }
}

struct PanelButton: View {
    let icon: String
    let title: String
    var active = false
    var enabled = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(active ? Color.yellow : Color.white)
                    .frame(width: 54, height: 54)
                    .background(Circle().fill(Color.white.opacity(active ? 0.22 : 0.12)))
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.35)
        .disabled(!enabled)
    }
}

struct ShutterButton: View {
    let mode: CaptureMode
    let isRecording: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .strokeBorder(Color.white, lineWidth: 4)
                    .frame(width: 82, height: 82)
                if mode == .photo && !isRecording {
                    Circle()
                        .fill(Color.white)
                        .frame(width: 68, height: 68)
                } else {
                    RoundedRectangle(cornerRadius: isRecording ? 9 : 34, style: .continuous)
                        .fill(Color.red)
                        .frame(width: isRecording ? 34 : 68, height: isRecording ? 34 : 68)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: isRecording)
        }
        .buttonStyle(.plain)
    }
}

struct TimerBadge: View {
    let seconds: Int
    let paused: Bool

    var body: some View {
        Text(String(format: "%02d:%02d:%02d", seconds / 3600, (seconds / 60) % 60, seconds % 60))
            .font(.system(size: 15, weight: .semibold))
            .monospacedDigit()
            .foregroundStyle(Color.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.red.opacity(paused ? 0.5 : 1)))
    }
}

struct ModeSwitcher: View {
    @Binding var selection: CaptureMode

    var body: some View {
        HStack(spacing: 2) {
            ForEach(CaptureMode.allCases) { mode in
                let selected = selection == mode
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { selection = mode }
                } label: {
                    Text(mode.rawValue)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(selected ? Color.yellow : Color.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(Capsule().fill(Color.white.opacity(selected ? 0.18 : 0)))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(Capsule().fill(Color.white.opacity(0.1)))
    }
}

struct ThumbnailButton: View {
    let image: UIImage?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    Color.white.opacity(0.12)
                    Image(systemName: "photo")
                        .foregroundStyle(Color.white.opacity(0.7))
                }
            }
            .frame(width: 46, height: 46)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.white.opacity(0.25), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Xem lại ảnh và video")
    }
}

struct SliderRow: View {
    let icon: String
    let title: String
    @Binding var value: Double

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .frame(width: 20)
            Text(title)
                .frame(width: 96, alignment: .leading)
            Slider(value: $value, in: 0...1)
                .tint(Color.yellow)
            Text("\(Int((value * 100).rounded()))")
                .monospacedDigit()
                .frame(width: 32, alignment: .trailing)
        }
        .font(.footnote.weight(.medium))
    }
}
