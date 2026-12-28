import AVFoundation
import SwiftUI
import UIKit

/// Trạng thái giao diện + điều khiển camera. Mọi thứ ở đây chạy trên luồng chính.
@MainActor
final class CameraModel: ObservableObject {
    enum Status: Equatable {
        case idle
        case running
        case denied
        case failed(String)
    }

    @Published private(set) var status: Status = .idle
    @Published var mode: CaptureMode = .video {
        didSet {
            if zoom > maxZoom { setZoom(maxZoom) }
            if mode != oldValue {
                swapLook()
                switchMode()
            }
            syncCameraButton()
        }
    }
    /// Ảnh 48 MP thay cho 24 MP (camera sau, khi không phóng to).
    @Published private(set) var photoLargest = false { didSet { pushSettings() } }
    /// Cỡ ảnh của từng camera ở chế độ ẢNH (triệu điểm ảnh); rỗng khi ảnh lấy từ khung đang xem.
    @Published private(set) var photoMegapixels: [CameraSide: Int] = [:]
    /// Chụp Live Photo bằng camera sau. Lần mở app sau vẫn giữ.
    @Published private(set) var livePhoto = UserDefaults.standard.bool(forKey: CameraModel.livePhotoKey) {
        didSet { pushSettings() }
    }
    private static let livePhotoKey = "livePhoto"
    /// Đèn flash khi chụp ảnh. Tự động như app Camera.
    @Published var photoFlash: AVCaptureDevice.FlashMode = .auto
    @Published private(set) var isRecording = false
    @Published private(set) var isPaused = false
    @Published private(set) var recordingSeconds = 0
    @Published private(set) var backFaceCount = 0
    @Published private(set) var frontFaceCount = 0
    @Published private(set) var toast: String?
    @Published private(set) var flash = false
    /// Zoom hiển thị của camera sau (0.5 = góc siêu rộng, 1 = ống chính, 5 = tele).
    @Published private(set) var zoom: CGFloat = 1 { didSet { syncCameraButton() } }
    @Published private(set) var zoomMarks = LensInfo().marks
    @Published private(set) var minZoom: CGFloat = 1
    @Published private(set) var thumbnail: UIImage?
    @Published private(set) var resolutionLabel = "FHD"
    @Published private(set) var fps = 60
    /// Chế độ VIDEO quay 4K 60 bằng riêng camera sau (iOS không cho 4K 60 khi chạy cùng camera trước).
    @Published private(set) var fourK = false
    @Published private(set) var canShootFourK = false
    @Published private(set) var countdown: Int?
    /// false = máy chỉ mở được 1 camera mỗi lần (nút đổi camera để chuyển).
    @Published private(set) var supportsDualCapture = true
    @Published var selfTimer: SelfTimer = .off
    /// Màn hình xem lại ảnh / video trong app.
    @Published var showGallery = false
    /// Lý do quay hỏng, hiện thành hộp thoại để kịp đọc (nil = không có).
    @Published var recordingProblem: String?
    /// Bài tự đo máy đang chạy hoặc vừa xong (nil = không có).
    @Published private(set) var selfTest: SelfTestState?
    private(set) var selfTestKind = SelfTestKind.normal
    /// Hiện hộp thoại hướng dẫn bật quyền Ảnh.
    @Published var showPhotosAccessAlert = false
    /// Đã tự dừng quay vì iPhone sắp hết bộ nhớ.
    @Published var showStorageAlert = false

    // Cài đặt hình ảnh: mỗi lần đổi sẽ đẩy sang luồng xử lý khung hình.
    @Published var beautyFront = BeautyParams.standard { didSet { pushSettings() } }
    /// Camera sau mặc định không làm đẹp, để hình nét như app Camera.
    @Published var beautyBack = BeautyParams.off { didSet { pushSettings() } }
    @Published var colorFilter: ColorFilter = .original { didSet { pushSettings() } }
    @Published var layout: CameraLayout = .pip { didSet { pushSettings() } }
    @Published var backIsMain = true {
        didSet {
            pushSettings()
            if backIsMain != oldValue { camerasChanged() }
        }
    }
    @Published var pipCenter = Canvas.savedPipCenter { didSet { pushSettings() } }
    @Published var showFaceBoxes = true { didSet { pushSettings() } }
    @Published var dualCapture = true {
        didSet {
            pushSettings()
            if dualCapture != oldValue { camerasChanged() }
        }
    }
    /// Tự lấy nét + đo sáng theo khuôn mặt.
    @Published var faceFocus = true {
        didSet {
            pushSettings()
            if !faceFocus { capture.resetFaceFocus() }
            showToast(faceFocus ? "Lấy nét và chỉnh sáng theo khuôn mặt" : "Tắt lấy nét theo khuôn mặt")
        }
    }

    // Cài đặt camera.
    @Published var mirrorFront = true { didSet { capture.setFrontMirrored(mirrorFront) } }
    @Published var torchOn = false { didSet { capture.setTorch(torchOn) } }
    @Published var exposureBias: Double = 0 {
        didSet { if !biasFromButton { capture.setExposureBias(Float(exposureBias)) } }
    }
    /// Bật sẵn như app Camera: tay rung nhẹ cũng làm chi tiết bị nhoè.
    @Published var stabilization = true { didSet { capture.setStabilization(stabilization) } }
    @Published var showGrid = true

    /// Khi quay, ghi thêm 2 video riêng (camera sau, camera trước) bên cạnh video ghép.
    @Published var saveSeparateFiles = false {
        didSet {
            pushRoles()
            showToast(saveSeparateFiles
                      ? "Quay sẽ lưu thêm 2 video riêng: camera sau và camera trước"
                      : "Chỉ lưu video ghép")
        }
    }
    /// Cười để chụp ảnh.
    @Published var smileShutter = false {
        didSet {
            pushGestureOptions()
            if smileShutter { showToast("Cười vào camera để chụp ảnh") }
        }
    }
    /// Giơ bàn tay mở để bắt đầu / dừng quay (hoặc chụp ở chế độ ẢNH).
    @Published var palmShutter = false {
        didSet {
            pushGestureOptions()
            if palmShutter { showToast("Giơ bàn tay mở về phía camera để bắt đầu / dừng") }
        }
    }

    let previewRenderer: PreviewRenderer
    let store = CaptureStore()
    private let capture: MultiCamCapture
    private let processor: FrameProcessor
    private let composer = PhotoComposer()
    private let liveRenderer = LiveMovieRenderer()
    private var isConfigured = false
    /// Camera đang đổi giữa VIDEO và ẢNH; bấm quay lúc này thì chờ đổi xong mới quay.
    private var isSwitchingMode = false
    private var recordWhenReady = false
    /// Các camera đang hiện của chế độ kia. ẢNH mặc định chỉ có camera sau, như app Camera; VIDEO giữ cả hai.
    private var otherLook = (dual: false, backIsMain: true)
    private var isSwappingLook = false
    /// Số khung/giây người dùng chọn (mặc định Full HD 60 fps).
    private var preferredFPS = 60
    private var recordedBeforePause: TimeInterval = 0
    private var segmentStart: Date?
    private var timer: Timer?
    private var toastTask: Task<Void, Never>?
    private var countdownTask: Task<Void, Never>?
    private var selfTestTask: Task<Void, Never>?
    /// Các mục trên nút Camera Control (CameraButton, từ iOS 18).
    private var cameraButton: AnyObject?
    /// Mức sáng vừa được chỉnh bằng nút: iOS đã đặt vào camera rồi, không đặt lại.
    private var biasFromButton = false
    /// Đang nhấn nút cứng, và đang quay vì giữ nút.
    private var isPressingButton = false
    private var holdTask: Task<Void, Never>?
    private var isHolding = false
    private var isRetryingSaves = false
    /// Số ảnh/video đang chép vào Thư viện (để không lưu lại trùng).
    private var activeSaves = 0

    init() {
        // Không đổi không gian màu: xử lý thẳng màu camera, bớt hai lần quy đổi cho mỗi điểm ảnh.
        let context = FrameProcessor.makeContext()
        let renderer = PreviewRenderer()
        let capture = MultiCamCapture()
        let processor = FrameProcessor(ciContext: context, preview: renderer, queue: capture.dataQueue)

        self.previewRenderer = renderer
        self.capture = capture
        self.processor = processor

        capture.processor = processor
        // iPad thường / iPhone đời cũ: chỉ 1 camera mỗi lần.
        supportsDualCapture = capture.isMultiCam
        processor.singleCameraMode = !capture.isMultiCam
        if !capture.isMultiCam {
            dualCapture = false
        }
        processor.onFaceCount = { [weak self] back, front in
            Task { @MainActor in
                guard let self else { return }
                if self.backFaceCount != back { self.backFaceCount = back }
                if self.frontFaceCount != front { self.frontFaceCount = front }
            }
        }
        processor.onFaceFocus = { [weak capture] side, point in
            capture?.faceFocus(side, at: point)
        }
        processor.gestures.onEvent = { [weak self] event in
            Task { @MainActor in
                self?.handleGesture(event)
            }
        }
        capture.onFrameRateChange = { [weak self] value in
            Task { @MainActor in
                guard let self else { return }
                self.fps = value
                if value < self.preferredFPS {
                    self.showToast("Máy đang nóng — tạm giảm còn \(value) FPS")
                }
            }
        }
        capture.onNotice = { [weak self] text in
            Task { @MainActor in
                self?.showToast(text)
            }
        }
        capture.onStabilizationRejected = { [weak self] in
            Task { @MainActor in
                guard let self, self.stabilization else { return }
                self.stabilization = false
                self.showToast("Chống rung không chạy được cùng 2 camera ở mức này")
            }
        }
        capture.onFourKLost = { [weak self] in
            Task { @MainActor in
                guard let self, self.fourK else { return }
                self.setFourK(false)
                self.showToast("Quay 4K bị lỗi trên máy này, đã về Full HD")
            }
        }
        capture.onLiveLost = { [weak self] in
            Task { @MainActor in
                guard let self, self.livePhoto else { return }
                self.livePhoto = false
                self.showToast("Live Photo bị lỗi, đã chuyển về ảnh thường")
            }
        }
        capture.onPhotoSizeChange = { [weak self] sizes in
            Task { @MainActor in
                self?.photoMegapixels = sizes
            }
        }
        capture.onSystemZoomChange = { [weak self] value in
            Task { @MainActor in
                self?.zoom = value
            }
        }
        capture.onSystemBiasChange = { [weak self] value in
            Task { @MainActor in
                guard let self else { return }
                self.biasFromButton = true
                self.exposureBias = Double(value)
                self.biasFromButton = false
            }
        }
        pushSettings()
        Task { @MainActor in
            self.thumbnail = await self.store.latestThumbnail()
        }
    }

    var errorMessage: String? {
        switch status {
        case .denied:
            return "DualCam chưa được phép dùng camera. Hãy bật quyền Camera cho DualCam trong Cài đặt."
        case .failed(let message):
            return message
        default:
            return nil
        }
    }

    var faceCount: Int { backFaceCount + frontFaceCount }
    /// Camera được làm đẹp: hai camera cùng hiện thì camera trước, một camera thì camera đó (`RenderSettings.beauty`).
    var beautyTarget: CameraSide { !dualCapture && backIsMain ? .back : .front }
    var beautyEnabled: Bool { editingBeauty.isActive }
    var resolutionText: String { "\(resolutionLabel) · \(fps) FPS" }
    /// Cỡ ảnh sẽ lưu ở chế độ ẢNH: bằng ảnh của camera chính.
    var photoText: String {
        photoMegapixels[backIsMain ? .back : .front].map { "4:3 · \($0) MP" } ?? "4:3 · HD"
    }
    /// Ảnh chụp bằng riêng camera sau: đủ điểm ảnh và xử lý như app Camera.
    private var usesRearPhoto: Bool { mode == .photo && usesOnlyRear }
    /// Dùng phiên chỉ có camera sau: ảnh 24 / 48 MP, hoặc video 4K 60.
    private var usesOnlyRear: Bool { supportsDualCapture && !dualCapture && backIsMain && (mode == .photo || fourK) }
    /// Camera đang thật sự chạy 4K.
    private var isFourKRunning: Bool { mode == .video && fourK && resolutionLabel == "4K" }
    /// Ảnh để nguyên như iOS chụp ra, không làm đẹp hay lọc màu.
    private var keepsOriginalPhoto: Bool { !beautyBack.isActive && colorFilter == .original }
    var canChoosePhotoSize: Bool { usesRearPhoto }
    /// Lần bấm chụp tới có ra Live Photo không. Có camera trước thì iOS không cho chụp Live Photo.
    var takesLivePhoto: Bool { livePhoto && usesRearPhoto }

    /// Lưu riêng chỉ có ý nghĩa khi đang quay kép.
    var canSaveSeparate: Bool { supportsDualCapture && dualCapture }

    /// Mức làm đẹp của camera đang được làm đẹp.
    var editingBeauty: BeautyParams {
        get { beautyTarget == .front ? beautyFront : beautyBack }
        set {
            if beautyTarget == .front {
                beautyFront = newValue
            } else {
                beautyBack = newValue
            }
        }
    }

    // MARK: - Vòng đời

    func start() async {
        let videoGranted = await AVCaptureDevice.requestAccess(for: .video)
        guard videoGranted else {
            status = .denied
            return
        }
        // Không có micro vẫn quay được (video không tiếng).
        _ = await AVCaptureDevice.requestAccess(for: .audio)

        let interrupted = isConfigured ? [] : CaptureStore.interruptedRecordings()
        if !isConfigured {
            do {
                let preferred = preferredFPS
                let achieved = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int, Error>) in
                    capture.configure(preferredFPS: preferred) { result in
                        continuation.resume(with: result)
                    }
                }
                isConfigured = true
                fps = achieved
                resolutionLabel = capture.resolutionLabel
                let lens = capture.lens
                zoomMarks = lens.marks
                minZoom = lens.minZoom
                canShootFourK = capture.supportsFourK
                if #available(iOS 18.0, *) {
                    let button = CameraButton(model: self, stops: lens.presets)
                    cameraButton = button
                    capture.setButtonControls(button.controls)
                }
                if mode == .photo || fourK { switchMode() }
                if achieved < preferred {
                    showToast("Quay kép trên máy này tối đa \(achieved) FPS")
                }
            } catch {
                status = .failed(error.localizedDescription)
                return
            }
        }
        capture.start()
        status = .running
        UIApplication.shared.isIdleTimerDisabled = true
        Log.camera.notice("chay \(self.resolutionLabel, privacy: .public) \(self.fps) fps, kep=\(self.supportsDualCapture)")
        SelfTestHistory.logLast()
        // Hỏi quyền Ảnh ngay từ đầu, không đợi tới lúc lưu.
        _ = await PhotoLibrary.ensureAddAccess()
        if await store.recover(interrupted) > 0 {
            showToast("Đã khôi phục video đang quay dở lần trước")
        }
        await retryUnsaved()
        if !supportsDualCapture {
            showToast("Máy này chỉ mở được 1 camera mỗi lần — bấm đổi camera để chuyển")
        }
    }

    func handleScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .active:
            guard isConfigured, !showGallery, selfTest == nil else { return }
            capture.start()
            if torchOn { capture.setTorch(true) }
            UIApplication.shared.isIdleTimerDisabled = true
            Task { @MainActor in await self.retryUnsaved() }
        case .background:
            cancelCountdown()
            if let task = selfTestTask {
                // Xin thêm thời gian để kịp xoá video thử.
                let background = BackgroundTime("selftest")
                task.cancel()
                Task { @MainActor in
                    await task.value
                    background.end()
                }
            }
            if isRecording { stopRecording() }
            capture.stop()
            UIApplication.shared.isIdleTimerDisabled = false
        default:
            break
        }
    }

    // MARK: - Nút bấm

    /// Nút tròn lớn (và nút Camera Control / âm lượng): chụp ảnh, hoặc bắt đầu / dừng quay.
    /// Có hẹn giờ thì đếm ngược trước; bấm lần nữa khi đang đếm để huỷ.
    func shutter() {
        guard selfTest == nil else { return }
        if countdown != nil {
            cancelCountdown()
            return
        }
        if isRecording {
            stopRecording()
            return
        }
        guard selfTimer != .off else {
            performShutter()
            return
        }
        startCountdown(seconds: selfTimer.rawValue)
    }

    /// Nút Camera Control / âm lượng. Bấm rồi thả = nút chụp. Ở chế độ ẢNH, giữ nút = quay, thả ra = dừng,
    /// như app Camera.
    func hardwareButton(_ press: HardwarePress) {
        switch press {
        case .began:
            isPressingButton = true
            guard mode == .photo, status == .running, !isRecording, countdown == nil, selfTest == nil else { return }
            holdTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, self.mode == .photo, !self.isRecording else { return }
                self.isHolding = true
                self.mode = .video
                self.startRecording()
            }
        case .ended, .cancelled:
            // Thả tay của lần bấm mở app: lần bấm đó không bắt đầu trong app, không phải để chụp.
            guard isPressingButton else { return }
            isPressingButton = false
            holdTask?.cancel()
            holdTask = nil
            if isHolding {
                isHolding = false
                finishHold()
            } else if press == .ended {
                shutter()
            }
        }
    }

    private func finishHold() {
        Task { @MainActor in
            // Thả khi camera còn đang đổi sang VIDEO: đợi quay được đã (lâu nhất 3 giây).
            for _ in 0..<60 where self.recordWhenReady { try? await Task.sleep(nanoseconds: 50_000_000) }
            // Thả quá sớm thì quay thêm chút cho video không bị rỗng.
            let left = 0.8 - Date().timeIntervalSince(self.segmentStart ?? .distantPast)
            if left > 0 { try? await Task.sleep(nanoseconds: UInt64(left * 1_000_000_000)) }
            self.stopRecording()
            self.mode = .photo
        }
    }

    /// Mỗi chế độ nhớ riêng cách hiện camera của nó.
    private func swapLook() {
        guard supportsDualCapture else { return }
        isSwappingLook = true
        let look = otherLook
        otherLook = (dualCapture, backIsMain)
        dualCapture = look.dual
        backIsMain = look.backIsMain
        isSwappingLook = false
    }

    /// Đổi camera đang hiện. ẢNH: đổi giữa phiên chụp camera sau và phiên hai camera. VIDEO đang ở 4K mà cần camera
    /// trước thì về Full HD.
    private func camerasChanged() {
        guard supportsDualCapture, !isSwappingLook else { return }
        if mode == .photo {
            switchMode()
        } else if fourK {
            fourK = false
            showToast("Về Full HD: 4K 60 chỉ quay được bằng riêng camera sau")
            switchMode()
        }
    }

    /// Full HD ↔ 4K 60 (chỉ camera sau), khi chưa quay.
    func toggleFourK() {
        guard isConfigured, !isRecording, !isSwitchingMode, mode == .video else { return }
        guard canShootFourK else {
            showToast("Máy này không quay được 4K 60")
            return
        }
        setFourK(!fourK)
        showToast(fourK ? "4K 60 bằng riêng camera sau" : "Full HD, quay cả hai camera")
    }

    private func setFourK(_ on: Bool) {
        guard on != fourK else { return }
        isSwappingLook = true
        fourK = on
        dualCapture = !on
        backIsMain = true
        isSwappingLook = false
        if on { preferredFPS = 60 }
        switchMode()
    }

    /// Đang quay 4K thì không bật được camera trước: phiên 4K chỉ có camera sau.
    private var refusesFrontCamera: Bool {
        guard isRecording, isFourKRunning else { return false }
        showToast("Đang quay 4K bằng camera sau. Dừng quay rồi mới đổi camera")
        return true
    }

    func toggleDualCapture() {
        if !refusesFrontCamera { dualCapture.toggle() }
    }

    /// Ảnh 24 MP ↔ 48 MP, như nút HEIF Max của app Camera.
    func togglePhotoSize() {
        guard usesRearPhoto else { return }
        photoLargest.toggle()
        showToast(photoLargest ? "Ảnh 48 MP ở ống kính có hỗ trợ, khi không phóng to" : "Ảnh 24 MP như app Camera")
    }

    func toggleLivePhoto() {
        guard usesRearPhoto else {
            showToast("Live Photo chỉ chụp được bằng riêng camera sau")
            return
        }
        livePhoto.toggle()
        UserDefaults.standard.set(livePhoto, forKey: Self.livePhotoKey)
        showToast(livePhoto ? "Bật Live Photo: có tiếng và chuyển động trước, sau lúc bấm" : "Tắt Live Photo")
    }

    /// Đổi camera giữa quay video (9:16) và chụp ảnh (4:3).
    private func switchMode() {
        pushSettings()
        guard isConfigured else { return }
        isSwitchingMode = true
        let photo = mode == .photo, rear = usesOnlyRear
        capture.setMode(photo: photo, rearOnly: rear, preferredFPS: preferredFPS) { [weak self] achieved in
            Task { @MainActor in
                // Người dùng đã đổi lần nữa: chờ lần sau cùng.
                guard let self, (self.mode == .photo) == photo, self.usesOnlyRear == rear else { return }
                self.isSwitchingMode = false
                self.fps = achieved
                self.resolutionLabel = self.capture.resolutionLabel
                self.photoMegapixels = self.capture.photoMegapixels
                if !photo, rear, !self.isFourKRunning {
                    self.setFourK(false)
                    self.showToast("Không mở được 4K 60, giữ Full HD")
                    return
                }
                if self.recordWhenReady {
                    self.recordWhenReady = false
                    self.startRecording()
                }
            }
        }
    }

    /// Đèn flash: tự động → bật → tắt.
    func cyclePhotoFlash() {
        switch photoFlash {
        case .auto: photoFlash = .on
        case .on: photoFlash = .off
        default: photoFlash = .auto
        }
        showToast(photoFlash == .auto ? "Đèn flash tự động" : photoFlash == .on ? "Luôn bật đèn flash" : "Tắt đèn flash")
    }

    private func startCountdown(seconds: Int) {
        countdownTask?.cancel()
        countdownTask = Task { @MainActor in
            for remaining in stride(from: seconds, to: 0, by: -1) {
                self.countdown = remaining
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled {
                    self.countdown = nil
                    return
                }
            }
            self.countdown = nil
            self.performShutter()
        }
    }

    private func performShutter() {
        switch mode {
        case .photo:
            takePhoto()
        case .video:
            startRecording()
        }
    }

    private func cancelCountdown() {
        countdownTask?.cancel()
        countdownTask = nil
        countdown = nil
    }

    func cycleSelfTimer() {
        selfTimer = selfTimer.next
        showToast(selfTimer == .off ? "Tắt hẹn giờ" : "Hẹn giờ \(selfTimer.rawValue) giây")
    }

    /// Đổi 30 ↔ 60 fps (không đổi được khi đang quay).
    func toggleFrameRate() {
        guard isConfigured, !isRecording, mode == .video else { return }
        let requested = preferredFPS == 60 ? 30 : 60
        preferredFPS = requested
        capture.setFrameRate(requested) { [weak self] achieved in
            Task { @MainActor in
                guard let self else { return }
                self.fps = achieved
                self.resolutionLabel = self.capture.resolutionLabel
                if achieved < requested {
                    self.showToast("Quay kép trên máy này tối đa \(achieved) FPS")
                } else {
                    self.showToast("\(self.isFourKRunning ? "4K" : "Full HD") \(achieved) FPS")
                }
            }
        }
    }

    /// Chạm vào khung hình để lấy nét + đo sáng. `point`: chuẩn hoá trên khung ghép, gốc trên-trái.
    func focus(atCanvasPoint point: CGPoint) {
        let settings = processor.settings.get()
        guard let target = Canvas.cameraPoint(at: point, settings: settings,
                                              aspects: processor.cameraAspects.get()) else { return }
        capture.focus(target.side, at: target.point)
    }

    /// Kéo ô nhỏ xong: nhớ chỗ này cho lần mở app sau.
    func pipPlaced() {
        Canvas.savePipCenter(pipCenter)
    }

    /// Nút trắng khi đang quay: chụp một ảnh mà không dừng quay.
    func takeSnapshot() {
        takePhoto()
    }

    func toggleLayout() {
        layout = layout == .pip ? .split : .pip
    }

    func swapCameras() {
        if refusesFrontCamera {
            syncCameraButton()
            return
        }
        backIsMain.toggle()
        guard !supportsDualCapture else { return }
        // Một camera: phải đóng camera này, mở camera kia.
        capture.setSingleCamera(backIsMain ? .back : .front, preferredFPS: preferredFPS) { [weak self] achieved in
            Task { @MainActor in
                guard let self else { return }
                self.fps = achieved
                self.resolutionLabel = self.capture.resolutionLabel
            }
        }
    }

    private var maxZoom: CGFloat { mode == .photo ? LensInfo.maxPhotoZoom : LensInfo.maxVideoZoom }

    /// Khoảng zoom kéo được. Đang quay Full HD thì không mở được ống góc rộng nên dừng ở 1x; quay 4K thì đổi ống
    /// kính thoải mái.
    var zoomRange: ClosedRange<CGFloat> {
        (isRecording && !isFourKRunning && zoom >= 0.95 ? max(1, minZoom) : minZoom)...maxZoom
    }

    /// Zoom hiển thị (0.5x / 1x / 2x / 5x...). Máy nhiều ống kính tự chuyển ống thật.
    func setZoom(_ value: CGFloat, settled: Bool = true) {
        let clamped = min(max(value, minZoom), maxZoom)
        zoom = clamped
        capture.setBackZoom(clamped, settled: settled)
    }

    func cycleColorFilter() {
        let all = ColorFilter.allCases
        let index = all.firstIndex(of: colorFilter) ?? 0
        colorFilter = all[(index + 1) % all.count]
        showToast("Bộ lọc: \(colorFilter.rawValue)")
    }

    /// Đặt lại làm đẹp của camera đang chỉnh.
    func resetBeauty() {
        editingBeauty = beautyTarget == .front ? .standard : .off
    }

    // MARK: - Xem lại trong app

    /// Nút ảnh nhỏ góc dưới: mở màn hình xem lại (chưa có gì thì mở app Ảnh).
    func openGallery() {
        guard !store.items.isEmpty else {
            openPhotosApp()
            return
        }
        cancelCountdown()
        showGallery = true
        // Tắt camera khi đang xem lại cho máy mát và để video phát tiếng.
        capture.stop()
    }

    func closeGallery() {
        showGallery = false
    }

    /// Gọi khi màn hình xem lại đã đóng.
    func galleryDidClose() {
        if isConfigured {
            capture.start()
            if torchOn { capture.setTorch(true) }
        }
        Task { @MainActor in
            self.thumbnail = await self.store.latestThumbnail()
        }
    }

    func openPhotosApp() {
        if let url = URL(string: "photos-redirect://") {
            UIApplication.shared.open(url)
        }
    }

    // MARK: - Cử chỉ

    private func pushGestureOptions() {
        processor.gestures.options.set(GestureDetector.Options(smile: smileShutter, palm: palmShutter))
    }

    private func handleGesture(_ event: GestureDetector.Event) {
        guard status == .running, !showGallery, countdown == nil, selfTest == nil else { return }
        switch event {
        case .smile:
            guard smileShutter, !isRecording else { return }
            takePhoto()
            showToast("Đã chụp khi bạn cười")
        case .palm:
            guard palmShutter else { return }
            if isRecording {
                stopRecording()
                return
            }
            let seconds = max(3, selfTimer.rawValue)
            showToast(mode == .video ? "Thấy tay — bắt đầu quay sau \(seconds) giây" : "Thấy tay — chụp sau \(seconds) giây")
            startCountdown(seconds: seconds)
        }
    }

    // MARK: - Chụp ảnh

    private func takePhoto() {
        guard status == .running else { return }
        flash = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 120_000_000)
            self.flash = false
        }
        let background = BackgroundTime("photo")
        if takesLivePhoto, !isRecording { showToast("LIVE · giữ yên máy") }
        let keep: (Data?, Bool, URL?) -> Void = { data, isProxy, movie in
            Task { @MainActor in
                defer { background.end() }
                guard let data else {
                    self.showToast("Không chụp được ảnh")
                    return
                }
                // Giữ bản trong app trước, rồi mới chép vào Thư viện: lỡ lưu hỏng vẫn còn để lưu lại.
                guard let item = self.store.addPhoto(data: data, assetID: nil, isProxy: isProxy, movie: movie) else {
                    self.showToast("Không lưu được ảnh — kiểm tra bộ nhớ iPhone")
                    return
                }
                let result = await self.copyToLibrary(item)
                if let image = await self.store.latestThumbnail() { self.thumbnail = image }
                self.report([result], savedMessage: item.movieName == nil ? "Đã lưu ảnh vào Thư viện" : "Đã lưu Live Photo vào Thư viện")
            }
        }
        let save: (Data?) -> Void = { keep($0, false, nil) }
        // Đang quay, hoặc ở chế độ VIDEO: lấy luôn khung đang xem, video không bị khựng.
        let processor = self.processor
        guard mode == .photo, !isRecording else {
            processor.capturePhoto(completion: save)
            return
        }
        // Chế độ ẢNH: chụp ảnh thật từ các camera đang hiện rồi ghép lại. Hỏng ở bước nào thì lấy khung đang xem.
        let main: CameraSide = backIsMain ? .back : .front
        let settings = processor.settings.get()
        let composer = self.composer
        let finish: (CameraPhotos?) -> Void = { photos in
            guard let photos else {
                processor.capturePhoto(completion: save)
                return
            }
            composer.compose(photos, settings: settings) { data in
                if let data { save(data) } else { processor.capturePhoto(completion: save) }
            }
        }
        let capture = self.capture, flash = photoFlash
        let sides: [CameraSide] = dualCapture ? [main, backIsMain ? .front : .back] : [main]
        guard usesRearPhoto else {
            capture.capturePhotos(sides, main: main, flash: flash, completion: finish)
            return
        }
        // Riêng camera sau: lưu đúng file iOS chụp ra (24 / 48 MP, HDR, đủ thông tin). Chỉ dựng lại khi có làm
        // đẹp hoặc lọc màu, vẫn đủ điểm ảnh.
        let original = keepsOriginalPhoto, liveRenderer = self.liveRenderer
        capture.captureRear(flash: flash) { photo in
            guard let photo else {
                capture.capturePhotos(sides, main: main, flash: flash, completion: finish)
                return
            }
            if original, photo.turn == 0 {
                keep(photo.data, photo.isProxy, photo.movie?.url)
                return
            }
            var photos = CameraPhotos(back: photo.data, turn: photo.turn, maxPixels: photo.pixels)
            guard let movie = photo.movie else {
                finish(photos)
                return
            }
            // Live Photo: phim cũng phải làm đẹp, lọc màu như ảnh. Phim hỏng thì vẫn lưu ảnh.
            let pair = UUID().uuidString
            photos.livePair = pair
            composer.compose(photos, settings: settings) { data in
                Task.detached {
                    defer { try? FileManager.default.removeItem(at: movie.url) }
                    guard let data else {
                        processor.capturePhoto(completion: save)
                        return
                    }
                    let edited = await liveRenderer.render(movie, settings: settings, turn: photo.turn, identifier: pair)
                    keep(edited == nil ? data : LivePhotoPair.tagged(data, with: pair), false, edited)
                }
            }
        }
    }

    /// Chép một mục trong app vào Thư viện Ảnh và ghi nhận kết quả.
    private func copyToLibrary(_ item: CaptureItem) async -> PhotoLibrary.SaveResult {
        activeSaves += 1
        defer { activeSaves -= 1 }
        let result = await PhotoLibrary.save(store.url(for: item), kind: item.kind, isProxy: item.isProxy == true,
                                             movie: store.movieURL(for: item))
        if let id = result.assetID { store.markSaved(item.id, assetID: id) }
        return result
    }

    /// Báo kết quả lưu. Thiếu quyền thì hiện hộp thoại có nút mở Cài đặt.
    private func report(_ results: [PhotoLibrary.SaveResult], savedMessage: String) {
        var failure: String?
        for result in results {
            switch result {
            case .saved:
                continue
            case .denied:
                showPhotosAccessAlert = true
                return
            case .failed(let reason):
                failure = reason
            }
        }
        if let failure {
            showToast("Chưa lưu được vào Thư viện (\(failure)). DualCam sẽ thử lại khi mở app")
        } else {
            showToast(savedMessage)
        }
    }

    /// Đưa những ảnh/video trước đây chưa lưu được vào Thư viện (sau khi đã có quyền).
    private func retryUnsaved() async {
        guard PhotoLibrary.canAdd, !isRetryingSaves, activeSaves == 0, !isRecording else { return }
        let waiting = store.unsaved
        guard !waiting.isEmpty else { return }
        isRetryingSaves = true
        defer { isRetryingSaves = false }
        let background = BackgroundTime("retry")
        defer { background.end() }
        var count = 0
        for item in waiting {
            // Mục có thể vừa được lưu hoặc xoá trong lúc chờ.
            guard store.items.contains(where: { $0.id == item.id && $0.assetID == nil }) else { continue }
            if await copyToLibrary(item).assetID != nil { count += 1 }
        }
        if count > 0 { showToast("Đã đưa \(count) ảnh/video cũ vào Thư viện Ảnh") }
    }

    // MARK: - Quay video

    private func startRecording() {
        guard status == .running, !isRecording else { return }
        if isSwitchingMode {
            recordWhenReady = true
            return
        }
        isRecording = true
        capture.setRecording(true)
        isPaused = false
        recordingSeconds = 0
        recordedBeforePause = 0
        segmentStart = Date()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.updateRecordingTime()
            }
        }
        processor.startRecording(audioSettings: capture.audioSettingsForRecording,
                                 fps: fps,
                                 separate: saveSeparateFiles && canSaveSeparate,
                                 frontFPS: capture.frontFrameRate,
                                 fourK: isFourKRunning) { error in
            guard let error else { return }
            Task { @MainActor in
                self.resetRecordingState()
                self.showToast("Không quay được: \(error.localizedDescription)")
            }
        }
    }

    /// Nút tạm dừng / tiếp tục khi đang quay.
    func togglePause() {
        guard isRecording else { return }
        if isPaused {
            isPaused = false
            segmentStart = Date()
            processor.resumeRecording()
        } else {
            isPaused = true
            if let start = segmentStart {
                recordedBeforePause += Date().timeIntervalSince(start)
            }
            segmentStart = nil
            processor.pauseRecording()
        }
        updateRecordingTime()
    }

    private func stopRecording() {
        recordWhenReady = false
        guard isRecording else { return }
        resetRecordingState()
        // Chuyển sang app khác ngay sau khi dừng quay vẫn lưu cho xong.
        let background = BackgroundTime("video")
        processor.stopRecording { files in
            Task { @MainActor in
                await self.saveRecording(files)
                background.end()
            }
        }
    }

    private func saveRecording(_ files: RecordedFiles) async {
        // Video ghép hỏng thì vẫn giữ và lưu các video riêng quay được.
        if files.main == nil {
            recordingProblem = files.problem ?? "không rõ lý do"
        }
        // File riêng trước, video ghép sau cùng để nó đứng đầu khi xem lại.
        var results: [PhotoLibrary.SaveResult] = []
        let entries: [(URL?, String?)] = [(files.front, "Camera trước"), (files.back, "Camera sau"), (files.main, nil)]
        for (url, label) in entries {
            guard let url else { continue }
            // Giữ bản trong app trước, rồi mới chép vào Thư viện.
            if let item = store.addVideo(movingFrom: url, assetID: nil, label: label) {
                results.append(await copyToLibrary(item))
            } else {
                results.append(await PhotoLibrary.save(url, kind: .video))
                try? FileManager.default.removeItem(at: url)
            }
        }
        guard !results.isEmpty else { return }
        // Ảnh thu nhỏ làm sau cùng, không để nó giữ chân việc lưu.
        Task { @MainActor in
            if let image = await self.store.latestThumbnail() { self.thumbnail = image }
        }
        report(results, savedMessage: results.count > 1
               ? "Đã lưu \(results.count) video vào Thư viện"
               : "Đã lưu video vào Thư viện")
    }

    private func updateRecordingTime() {
        let running = segmentStart.map { Date().timeIntervalSince($0) } ?? 0
        let seconds = Int(recordedBeforePause + running)
        guard seconds != recordingSeconds else { return }
        recordingSeconds = seconds
        if seconds > 0, seconds % 5 == 0 { checkStorage() }
    }

    /// Quay lâu mà iPhone sắp đầy: tự dừng và lưu, không để video hỏng vì hết chỗ.
    private func checkStorage() {
        Task.detached(priority: .utility) {
            let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]
            guard let values = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: keys) else { return }
            let free = max(values.volumeAvailableCapacityForImportantUsage ?? 0, Int64(values.volumeAvailableCapacity ?? 0))
            guard free > 0, free < 500_000_000 else { return }
            await MainActor.run {
                guard self.isRecording else { return }
                Log.save.notice("sap het bo nho (\(free) byte): tu dung quay")
                self.stopRecording()
                self.showStorageAlert = true
            }
        }
    }

    private func resetRecordingState() {
        isRecording = false
        capture.setRecording(false)
        isPaused = false
        timer?.invalidate()
        timer = nil
        segmentStart = nil
    }

    // MARK: - Tự đo máy

    /// Tự quay thử vài phút, ghi số hình/giây và mức nóng. Video thử bị xoá, không vào Thư viện Ảnh.
    func startSelfTest(_ kind: SelfTestKind = .normal) {
        guard status == .running, !isRecording, selfTest == nil, supportsDualCapture else { return }
        cancelCountdown()
        selfTestKind = kind
        selfTestTask = Task { @MainActor in await self.runSelfTest() }
    }

    func cancelSelfTest() {
        selfTestTask?.cancel()
    }

    /// Đóng bảng kết quả, mở lại camera.
    func closeSelfTest() {
        guard case .finished = selfTest else { return }
        selfTest = nil
        capture.start()
        UIApplication.shared.isIdleTimerDisabled = true
    }

    private func runSelfTest() async {
        // Về VIDEO trước: mỗi chế độ nhớ riêng cách hiện camera.
        let savedMode = mode
        mode = .video
        let savedFourK = fourK
        setFourK(false)
        let saved = (separate: saveSeparateFiles, stabilized: stabilization, dual: dualCapture,
                     layout: layout, backIsMain: backIsMain, beautyBack: beautyBack, beautyFront: beautyFront)
        let steps = selfTestKind.steps
        var left = steps.reduce(0) { $0 + $1.seconds }
        // Phủ màn hình đo lên trước khi đổi cài đặt, để không bấm nhầm nút nào.
        selfTest = .running(name: steps[0].name, index: 1, count: steps.count, remaining: left)
        dualCapture = true
        layout = .pip
        backIsMain = true

        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        Log.perf.notice("TUDO bat dau, ban \(version, privacy: .public), \(self.selfTestKind == .concert ? "concert" : "thuong", privacy: .public)")
        var results: [SelfTestResult] = []
        var scene: StressScene?
        var busy: BusyLoad?
        for (index, step) in steps.enumerated() where !Task.isCancelled {
            selfTest = .running(name: step.name, index: index + 1, count: steps.count, remaining: left)
            if saveSeparateFiles != step.separate { saveSeparateFiles = step.separate }
            if stabilization != step.stabilized { stabilization = step.stabilized }
            if let load = step.stress {
                beautyBack = .off
                beautyFront = !load.beauty ? .off : saved.beautyFront.isActive ? saved.beautyFront : .standard
                if let scene { scene.load.set(load) } else { scene = StressScene(load: load) }
                processor.setStress(scene)
                busy = load.busy ? BusyLoad() : nil
            }
            // Đợi camera ổn định sau khi đổi cấu hình.
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            // Cảnh giả được vẽ sẵn ở nền, chỉ mất một lúc ở chặng đầu.
            for _ in 0..<60 where scene?.isReady == false && !Task.isCancelled { try? await Task.sleep(nanoseconds: 250_000_000) }
            if Task.isCancelled { break }

            var startProblem: String?
            if step.records { startProblem = await startTestRecording(separate: step.separate) }
            processor.stats.startCollecting()
            for _ in 0..<step.seconds {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                // Máy nóng tới mức nguy hiểm thì dừng, không cố đo tiếp.
                if Task.isCancelled || ProcessInfo.processInfo.thermalState == .critical { break }
                left -= 1
                selfTest = .running(name: step.name, index: index + 1, count: steps.count, remaining: left)
            }
            let samples = processor.stats.stopCollecting()
            var files = "khong quay"
            if step.records { files = await finishTestRecording(startProblem: startProblem) }
            if Task.isCancelled { break }

            let result = SelfTestResult(step: step, samples: samples, files: files)
            Log.perf.notice("\(result.logLine, privacy: .public)")
            results.append(result)
            if ProcessInfo.processInfo.thermalState == .critical { break }
        }

        busy?.stop()
        processor.setStress(nil)
        beautyBack = saved.beautyBack
        beautyFront = saved.beautyFront
        saveSeparateFiles = saved.separate
        stabilization = saved.stabilized
        dualCapture = saved.dual
        layout = saved.layout
        backIsMain = saved.backIsMain
        setFourK(savedFourK)
        mode = savedMode
        toastTask?.cancel()
        toast = nil
        selfTestTask = nil

        if Task.isCancelled {
            Log.perf.notice("TUDO bi dung giua chung")
            selfTest = nil
            return
        }
        // Đo xong: tắt camera và cho màn hình tự tắt, để máy nguội dù không có ai cầm.
        capture.stop()
        UIApplication.shared.isIdleTimerDisabled = false
        SelfTestHistory.save(results)
        selfTest = .finished(results)
        Log.perf.notice("TUDO xong")
    }

    /// Trả về lý do nếu không bắt đầu quay được.
    private func startTestRecording(separate: Bool) async -> String? {
        capture.setRecording(true)
        return await withCheckedContinuation { continuation in
            processor.startRecording(audioSettings: capture.audioSettingsForRecording, fps: fps,
                                     separate: separate && canSaveSeparate,
                                     frontFPS: capture.frontFrameRate) { error in
                continuation.resume(returning: error?.localizedDescription)
            }
        }
    }

    /// Đóng file thử, ghi lại độ dài và dung lượng rồi xoá.
    private func finishTestRecording(startProblem: String?) async -> String {
        capture.setRecording(false)
        let files: RecordedFiles = await withCheckedContinuation { continuation in
            processor.stopRecording { continuation.resume(returning: $0) }
        }
        var parts: [String] = []
        if let problem = startProblem ?? files.problem { parts.append("loi: \(problem)") }
        for (label, url) in [("ghep", files.main), ("sau", files.back), ("truoc", files.front)] {
            guard let url else { continue }
            let seconds = await CaptureStore.videoDuration(url) ?? 0
            let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            parts.append(String(format: "%@ %.1fs %dMB", label, seconds, bytes / 1_000_000))
            try? FileManager.default.removeItem(at: url)
        }
        return parts.joined(separator: ", ")
    }

    // MARK: - Tiện ích

    func showToast(_ message: String) {
        toast = message
        toastTask?.cancel()
        toastTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if !Task.isCancelled { self.toast = nil }
        }
    }

    /// Camera ở khung lớn chạy nét đủ chi tiết. Camera ở ô nhỏ (hoặc không hiện) chạy chế độ mát hơn, trừ
    /// khi lưu riêng. Camera trước không chiếm cả khung (ô nhỏ, chia đôi, hoặc ẩn) thì lấy khung 4:3 đủ góc
    /// cảm biến, để ô nhỏ 3:4 không phải cắt bớt; lưu riêng thì giữ 16:9 cho file riêng của nó.
    private func pushRoles() {
        let hasSmall = layout == .pip || !dualCapture
        let separate = saveSeparateFiles && canSaveSeparate
        capture.setRoles(frontSmall: backIsMain && hasSmall, backSmall: !backIsMain && hasSmall,
                         separate: separate,
                         frontWide: !separate && (backIsMain || (dualCapture && layout == .split)))
    }

    /// Báo nút Camera Control các giá trị vừa đổi trên màn hình.
    private func syncCameraButton() {
        if #available(iOS 18.0, *) { (cameraButton as? CameraButton)?.sync() }
    }

    private func pushSettings() {
        pushRoles()
        syncCameraButton()
        capture.setPhotoOptions(largest: photoLargest, plain: keepsOriginalPhoto, live: livePhoto)
        processor.settings.set(RenderSettings(
            beautyBack: beautyBack,
            beautyFront: beautyFront,
            colorFilter: colorFilter,
            layout: layout,
            backIsMain: backIsMain,
            pipCenter: pipCenter,
            showFaceBoxes: showFaceBoxes,
            dualCapture: dualCapture,
            faceFocus: faceFocus,
            shape: mode == .photo ? .photo : .video
        ))
    }
}
