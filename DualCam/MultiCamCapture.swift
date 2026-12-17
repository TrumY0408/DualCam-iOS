import AVFoundation

enum CaptureSetupError: LocalizedError {
    case multiCamNotSupported
    case cameraUnavailable(String)
    case configurationFailed(String)

    var errorDescription: String? {
        switch self {
        case .multiCamNotSupported:
            return "Máy này không hỗ trợ dùng 2 camera cùng lúc."
        case .cameraUnavailable(let name):
            return "Không mở được camera \(name)."
        case .configurationFailed(let reason):
            return "Không cấu hình được camera: \(reason)"
        }
    }
}

/// Thông tin ống kính của camera sau, tính theo "zoom hiển thị" như app Camera (0.5x / 1x / 2x / 5x).
struct LensInfo {
    /// Các nút zoom nhanh.
    var presets: [CGFloat] = [1, 2, 3, 5]
    var minZoom: CGFloat = 1
    /// Zoom xa nhất, như iPhone 16 Pro Max: chụp ảnh tới 25x, quay video tới 15x.
    static let maxPhotoZoom: CGFloat = 25
    static let maxVideoZoom: CGFloat = 15
    /// Zoom hiển thị = videoZoomFactor x hệ số này (0.5 khi camera có ống góc siêu rộng).
    var multiplier: CGFloat = 1
    /// Từ mức zoom này camera có ống tele thật.
    var teleZoom: CGFloat?
    /// Tiêu cự quy đổi (mm) của ống chính và ống góc siêu rộng, nil khi iOS không cho biết.
    var mainMillimeters: CGFloat?
    var wideMillimeters: CGFloat?

    /// Các mốc trên vòng zoom, kèm tiêu cự.
    var marks: [ZoomMark] {
        presets.map { zoom in
            let millimeters = zoom < 1 ? wideMillimeters : mainMillimeters.map { $0 * zoom }
            return ZoomMark(zoom: zoom, millimeters: millimeters.map { Int($0.rounded()) })
        }
    }

    /// Ống chính không đủ, phải dùng camera nhiều ống kính.
    func needsOtherLens(at zoom: CGFloat) -> Bool {
        if zoom < 0.95 { return true }
        guard let teleZoom else { return false }
        return zoom >= teleZoom - 0.05
    }
}

/// Mở đồng thời camera sau + camera trước (+ micro) bằng AVCaptureMultiCamSession.
/// Ưu tiên Full HD (1920x1080) 60 fps; nếu phần cứng không kham nổi thì tự hạ từng bậc.
/// Máy không chạy được 2 camera cùng lúc (iPad thường, iPhone đời cũ): dùng 1 camera, nút đổi camera để chuyển.
/// Mọi khung hình và âm thanh được đẩy sang `processor` trên cùng một hàng đợi `dataQueue`.
final class MultiCamCapture: NSObject {
    /// true = chạy được 2 camera cùng lúc.
    let isMultiCam: Bool
    let session: AVCaptureSession
    let dataQueue = DispatchQueue(label: "dualcam.data", qos: .userInteractive)
    private let sessionQueue = DispatchQueue(label: "dualcam.session")

    private let backOutput = AVCaptureVideoDataOutput()
    private let frontOutput = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()

    private(set) var backDevice: AVCaptureDevice?
    private(set) var frontDevice: AVCaptureDevice?
    /// "FHD" khi chạy 1080p, "720p" khi phải hạ độ phân giải.
    private(set) var resolutionLabel = "FHD"
    /// Số khung/giây của video ghép (theo camera sau).
    private(set) var activeFPS = 30
    /// Các mức zoom của camera sau (tính cả ống góc rộng / tele khi máy có).
    private(set) var lens = LensInfo()
    /// Số khung/giây của camera trước (để ghi file riêng).
    var frontFrameRate: Int { wantedFrontFPS }

    /// Gọi khi số khung/giây thực tế thay đổi (máy nóng, đổi 30/60).
    var onFrameRateChange: ((Int) -> Void)?
    /// Gọi khi camera phải tạm dừng hoặc không bật được một tính năng (chuỗi để hiện cho người dùng).
    var onNotice: ((String) -> Void)?
    /// Gọi khi chống rung không bật được cùng cấu hình hiện tại.
    var onStabilizationRejected: (() -> Void)?
    /// Gọi khi zoom bằng nút Camera Control của iPhone 16.
    var onSystemZoomChange: ((CGFloat) -> Void)?
    /// Gọi khi chỉnh sáng bằng nút Camera Control.
    var onSystemBiasChange: ((Float) -> Void)?

    private var hasAudio = false
    private var isConfigured = false
    private var backFPS = 30
    private var frontFPS = 30
    private var formatHeight: Int32 = 1080
    /// Các mức cao hơn Full HD mà camera sau chạy được cùng camera trước ở tốc độ hiện tại, cao nhất trước.
    private var largerHeights: [Int32] = []
    /// Camera trước đang ở ô nhỏ: 30 khung/giây là đủ, máy mát hơn nhiều.
    private var frontIsSmall = true
    private var backIsSmall = false
    /// Đang bật Lưu riêng: cả hai camera đều cần nét.
    private var savesSeparately = false
    private var isRecording = false
    /// Cách chạy hai camera hiện tại, và mức tải của từng cách (đo lúc camera chưa chạy).
    private var activePlan: CapturePlan?
    private var planCosts: [CapturePlan: CapturePlan.Cost] = [:]
    private var lastFaceMove: [CameraSide: Date] = [:]
    private var frontMirrored = true
    /// Zoom hiển thị mong muốn của camera sau (1 = ống chính 1x).
    private var desiredDisplayZoom: CGFloat = 1
    private var desiredBias: Float = 0
    /// Lấy nét theo mặt: điểm đã đặt gần nhất, và hạn khoá sau khi người dùng chạm tay để lấy nét.
    private var lastFacePoint: [CameraSide: CGPoint] = [:]
    private var manualFocusUntil: [CameraSide: Date] = [:]
    private var torchOn = false
    private var stabilizationOn = true
    private var pressureObservers: [NSKeyValueObservation] = []
    private var runtimeErrorObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?
    private var controlsDelegate: AnyObject?
    /// Các mục riêng của app trên nút Camera Control (AVCaptureControl, từ iOS 18).
    private var buttonControls: [AnyObject] = []
    private var backInput: AVCaptureDeviceInput?
    private var frontInput: AVCaptureDeviceInput?
    private struct BackCamera {
        let device: AVCaptureDevice
        let input: AVCaptureDeviceInput
        let multiplier: CGFloat
    }
    /// Quay kép: ống kính chính (nét và mát nhất), dùng từ 1x trở lên.
    private var mainBack: BackCamera?
    /// Quay kép: camera có ống góc rộng và camera có ống tele, chỉ mở khi zoom cần tới.
    private var wideBack: BackCamera?
    private var teleBack: BackCamera?
    /// Hệ số zoom hiển thị của camera sau đang mở.
    private var backMultiplier: CGFloat = 1
    private var lastLensNotice = Date.distantPast
    /// Chế độ 1 camera: camera đang mở.
    private var activeSingleSide: CameraSide = .back

    weak var processor: FrameProcessor?

    override init() {
        let multi = AVCaptureMultiCamSession.isMultiCamSupported
        isMultiCam = multi
        session = multi ? AVCaptureMultiCamSession() : AVCaptureSession()
        super.init()
    }

    /// Camera làm "nhịp" cho khung ghép: cam sau khi quay kép, camera đang mở khi chỉ có 1 camera.
    private var clockDevice: AVCaptureDevice? {
        isMultiCam || activeSingleSide == .back ? backDevice : frontDevice
    }

    /// > 1: máy không giữ được lâu vì nóng (chỉ để ghi nhật ký).
    private var pressureCost: Float {
        (session as? AVCaptureMultiCamSession)?.systemPressureCost ?? 0
    }

    private var multiCamCost: Float {
        (session as? AVCaptureMultiCamSession)?.hardwareCost ?? 0
    }

    // MARK: - Vòng đời

    func configure(preferredFPS: Int, completion: @escaping (Result<Int, Error>) -> Void) {
        sessionQueue.async {
            if self.isConfigured {
                completion(.success(self.activeFPS))
                return
            }
            do {
                try self.configureSession(preferredFPS: preferredFPS)
                self.isConfigured = true
                completion(.success(self.activeFPS))
            } catch {
                completion(.failure(error))
            }
        }
    }

    func start() {
        sessionQueue.async {
            guard self.isConfigured, !self.session.isRunning else { return }
            self.session.startRunning()
            self.applyDeviceState()
        }
    }

    func stop() {
        sessionQueue.async {
            guard self.session.isRunning else { return }
            self.session.stopRunning()
        }
    }

    /// Đổi 30 / 60 fps khi đang chạy. Trả về số fps thực tế đạt được.
    func setFrameRate(_ fps: Int, completion: @escaping (Int) -> Void) {
        sessionQueue.async {
            guard self.isConfigured else {
                completion(self.activeFPS)
                return
            }
            // Dừng phiên trong lúc thử cấu hình để không bao giờ chạy cấu hình vượt sức phần cứng.
            let wasRunning = self.session.isRunning
            if wasRunning { self.session.stopRunning() }
            self.applyBestFormats(preferredFPS: fps)
            if wasRunning { self.session.startRunning() }
            self.applyDeviceState()
            completion(self.activeFPS)
        }
    }

    /// Chế độ 1 camera: chuyển sang camera sau / trước. Trả về số fps thực tế.
    func setSingleCamera(_ side: CameraSide, preferredFPS: Int, completion: @escaping (Int) -> Void) {
        sessionQueue.async {
            guard !self.isMultiCam, self.isConfigured, side != self.activeSingleSide,
                  let backInput = self.backInput, let frontInput = self.frontInput else {
                completion(self.activeFPS)
                return
            }
            let oldInput = self.activeSingleSide == .back ? backInput : frontInput
            let newInput = side == .back ? backInput : frontInput
            let output = side == .back ? self.backOutput : self.frontOutput

            self.session.beginConfiguration()
            self.session.removeInput(oldInput)
            do {
                try self.attach(newInput, to: output, mirrored: side == .front && self.frontMirrored)
                self.activeSingleSide = side
            } catch {
                // Không mở được camera kia: quay lại camera cũ.
                let oldOutput = self.activeSingleSide == .back ? self.backOutput : self.frontOutput
                try? self.attach(oldInput, to: oldOutput,
                                 mirrored: self.activeSingleSide == .front && self.frontMirrored)
            }
            self.session.commitConfiguration()
            self.applyBestFormats(preferredFPS: preferredFPS)
            self.applyDeviceState()
            completion(self.activeFPS)
        }
    }

    /// Cài đặt âm thanh cho AVAssetWriter, nil nếu không có micro.
    var audioSettingsForRecording: [String: Any]? {
        guard hasAudio else { return nil }
        if let recommended = audioOutput.recommendedAudioSettingsForAssetWriter(writingTo: .mov) {
            return recommended
        }
        return [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVNumberOfChannelsKey: 1,
            AVSampleRateKey: 48_000,
            AVEncoderBitRateKey: 128_000
        ]
    }

    // MARK: - Điều khiển

    /// Zoom camera sau theo zoom hiển thị (0.5 / 1 / 2 / 5...). Máy có nhiều ống kính sẽ tự chuyển
    /// sang ống góc siêu rộng / tele thật. `settled` = đã chọn xong (bấm nút hoặc nhấc tay), không phải đang
    /// kéo dở. Luôn lướt tới mức mới: đặt thẳng theo từng lần chạm thì video giật nấc.
    func setBackZoom(_ displayZoom: CGFloat, settled: Bool) {
        sessionQueue.async {
            let wanted = self.pickBackLens(for: displayZoom, settled: settled)
            self.desiredDisplayZoom = wanted
            guard let device = self.backDevice else { return }
            let zoom = self.deviceZoomFactor(forDisplay: wanted, device: device)
            do {
                try device.lockForConfiguration()
                device.ramp(toVideoZoomFactor: zoom,
                            withRate: ZoomScale.rampRate(from: device.videoZoomFactor, to: zoom))
                device.unlockForConfiguration()
            } catch {
                // Bỏ qua: zoom không quan trọng bằng việc giữ camera chạy.
            }
        }
    }

    /// Bật/tắt đèn (đèn flash của camera sau, sáng liên tục).
    func setTorch(_ on: Bool) {
        sessionQueue.async {
            self.torchOn = on
            self.applyTorch()
        }
    }

    /// Bù phơi sáng (EV) cho cả hai camera.
    func setExposureBias(_ bias: Float) {
        sessionQueue.async {
            self.desiredBias = bias
            self.applyExposureBias()
        }
    }

    /// Camera nào đang ở ô nhỏ, và có lưu riêng không. Camera ở khung lớn luôn chạy nét đủ chi tiết;
    /// camera ở ô nhỏ chạy chế độ mát hơn.
    func setRoles(frontSmall: Bool, backSmall: Bool, separate: Bool) {
        sessionQueue.async {
            guard self.isMultiCam,
                  self.frontIsSmall != frontSmall || self.backIsSmall != backSmall
                    || self.savesSeparately != separate else { return }
            self.frontIsSmall = frontSmall
            self.backIsSmall = backSmall
            self.savesSeparately = separate
            self.refreshPlan()
        }
    }

    /// Đổi sang cách chạy hợp với vai trò hiện tại. Đang quay thì để yên cho video khỏi khựng.
    private func refreshPlan() {
        guard isMultiCam, isConfigured else { return }
        if !isRecording, let plan = wantedPlan(), plan != activePlan {
            applyPlan(plan)
            logPlan()
            applyDeviceState()
        } else {
            applyRates()
        }
    }

    private func wantedPlan() -> CapturePlan? {
        let plans = CapturePlan.wanted(frontSmall: frontIsSmall, backSmall: backIsSmall,
                                       separate: savesSeparately, highRate: frontFPS > 30,
                                       largerHeights: largerHeights)
        return CapturePlan.best(of: plans, costs: planCosts)
    }

    /// Ghi nhật ký những gì quyết định độ nét của camera sau lúc bấm quay.
    private func logPicture() {
        guard let device = backDevice else { return }
        let format = device.activeFormat
        let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        let stabilizer = backOutput.connection(with: .video)?.activeVideoStabilizationMode.rawValue ?? -1
        let shutter = device.exposureDuration.seconds * 1000
        Log.camera.notice("hinh cam sau: \(dims.width)x\(dims.height) gop=\(format.isVideoBinned) zoom=\(Double(device.videoZoomFactor)) chong rung=\(stabilizer) hdr=\(device.isVideoHDREnabled) mau=\(device.activeColorSpace.rawValue) man trap=\(shutter)ms iso=\(device.iso) lay net=\(device.lensPosition) dang lay net=\(device.isAdjustingFocus)")
    }

    private func logPlan() {
        guard let plan = activePlan else { return }
        Log.camera.notice("dang chay: sau cao=\(plan.backHeight) net sau=\(plan.backSharp) truoc=\(plan.frontSharp) truoc toi da 30=\(plan.frontCapped) hardware=\(self.multiCamCost) pressure=\(self.pressureCost)")
    }

    /// Tốc độ của camera trước khi máy không nóng.
    private var wantedFrontFPS: Int {
        isMultiCam && frontIsSmall ? min(frontFPS, 30) : frontFPS
    }

    /// Camera trước đang bị giới hạn cứng ở 30 khung/giây: iOS dành ít tài nguyên hơn nên máy mát hơn
    /// so với chỉ chỉnh tốc độ.
    private var frontIsCapped: Bool { frontInput?.videoMinFrameDurationOverride.isValid ?? false }

    /// Đặt số khung/giây của các camera theo mức nóng hiện tại.
    private func applyRates() {
        if let clock = clockDevice {
            let fps = rate(backFPS, for: clock, level: clock.systemPressureState.level)
            if setRate(fps, on: clock), fps != activeFPS {
                activeFPS = fps
                onFrameRateChange?(fps)
            }
        }
        guard isMultiCam, let front = frontDevice else { return }
        setRate(rate(allowedFrontFPS, for: front, level: front.systemPressureState.level), on: front)
    }

    private var allowedFrontFPS: Int {
        frontIsCapped ? min(wantedFrontFPS, 30) : wantedFrontFPS
    }

    /// Báo đang quay, để không đổi cấu hình camera giữa chừng.
    func setRecording(_ on: Bool) {
        sessionQueue.async {
            self.isRecording = on
            if on { self.logPicture() }
            if !on { self.refreshPlan() }
        }
    }

    // MARK: - Ống kính camera sau (quay kép)

    /// Chọn ống kính cho mức zoom: từ 1x dùng ống chính; dưới 1x mở camera có ống góc rộng, từ mức tele mở
    /// camera có ống tele. Trả về mức zoom dùng được. `settled` = đã chọn xong (bấm nút hoặc nhấc tay).
    private func pickBackLens(for zoom: CGFloat, settled: Bool) -> CGFloat {
        guard isMultiCam, isConfigured, let mainBack else { return zoom }
        let other = zoom < 1 ? wideBack : teleBack
        let target = lens.needsOtherLens(at: zoom) ? other ?? mainBack : mainBack
        let needsWide = zoom < 1 && target.device === wideBack?.device
        // Đang kéo dở thì chỉ đổi ống khi xuống dưới 1x (ống chính không rộng hơn được). Lên ống tele hay về
        // lại ống chính thì chờ nhấc tay, để hình không khựng giữa lúc kéo.
        guard target.device !== backDevice, settled || needsWide else { return zoom }
        if isRecording {
            // Đổi ống kính làm video khựng: giữ ống đang dùng tới khi quay xong.
            guard needsWide else { return zoom }
            refuseWideLens("Góc rộng 0,5x phải chọn trước khi bấm quay")
            return 1
        }
        desiredDisplayZoom = zoom
        if useBack(target) { return zoom }
        if needsWide {
            refuseWideLens("Không mở được góc rộng cùng lúc với camera trước")
            return 1
        }
        if target.device === teleBack?.device {
            // Ống tele không chạy được cùng camera trước: thôi không thử lại, phóng to từ ống chính.
            teleBack = nil
            lens.teleZoom = nil
        }
        return zoom
    }

    private func refuseWideLens(_ reason: String) {
        onSystemZoomChange?(1)
        guard Date().timeIntervalSince(lastLensNotice) > 2 else { return }
        lastLensNotice = Date()
        onNotice?(reason)
    }

    /// Đổi camera sau. Không được thì mở lại camera cũ và trả về false.
    private func useBack(_ target: BackCamera) -> Bool {
        let cameras = [mainBack, wideBack, teleBack].compactMap { $0 }
        guard let front = frontDevice,
              let previous = cameras.first(where: { $0.device === backDevice }) else { return false }
        let fps = backFPS
        let wasRunning = session.isRunning
        if wasRunning { session.stopRunning() }

        func open(_ camera: BackCamera, allowFallback: Bool) -> Bool {
            session.beginConfiguration()
            for other in cameras where session.inputs.contains(other.input) {
                session.removeInput(other.input)
            }
            let attached = (try? attach(camera.input, to: backOutput, mirrored: false)) != nil
            session.commitConfiguration()
            guard attached else { return false }
            backDevice = camera.device
            backInput = camera.input
            backMultiplier = camera.multiplier
            return applyBestFormats(preferredFPS: fps, allowFallback: allowFallback)
        }

        let changed = open(target, allowFallback: false)
        if !changed { _ = open(previous, allowFallback: true) }
        logPlan()
        lastFacePoint[.back] = nil
        if let back = backDevice {
            observeSystemPressure(on: [back, front])
            if #available(iOS 18.0, *) { installCameraControl(back: back) }
        }
        if wasRunning { session.startRunning() }
        applyDeviceState()
        return changed
    }

    /// Số khung/giây cho phép theo mức nóng của máy.
    private static func fps(_ configured: Int, under level: AVCaptureDevice.SystemPressureState.Level) -> Int {
        switch level {
        case .serious: return min(configured, 30)
        case .critical, .shutdown: return min(configured, 24)
        default: return configured
        }
    }

    /// Số khung/giây nên chạy. Đang quay mà đã phải hạ thì giữ nguyên tới khi máy nguội hẳn, để video
    /// không lúc 60 lúc 30.
    private func rate(_ configured: Int, for device: AVCaptureDevice,
                      level: AVCaptureDevice.SystemPressureState.Level) -> Int {
        let fps = Self.fps(configured, under: level)
        let current = device.activeVideoMinFrameDuration
        guard isRecording, level != .nominal, current.isNumeric, current.seconds > 0 else { return fps }
        return min(fps, Int((1 / current.seconds).rounded()))
    }

    /// Đổi số khung/giây của một camera. Định dạng không hỗ trợ thì bỏ qua (đặt bừa sẽ làm app văng).
    @discardableResult
    private func setRate(_ fps: Int, on device: AVCaptureDevice) -> Bool {
        let target = Float64(fps)
        guard device.activeFormat.videoSupportedFrameRateRanges.contains(where: {
            $0.minFrameRate <= target && target <= $0.maxFrameRate
        }) else { return false }
        let duration = CMTime(value: 1, timescale: CMTimeScale(fps))
        guard CMTimeCompare(device.activeVideoMinFrameDuration, duration) != 0
            || CMTimeCompare(device.activeVideoMaxFrameDuration, duration) != 0 else { return true }
        do {
            try device.lockForConfiguration()
            device.activeVideoMinFrameDuration = duration
            device.activeVideoMaxFrameDuration = duration
            device.unlockForConfiguration()
            return true
        } catch {
            return false
        }
    }

    /// Chống rung cho camera sau.
    func setStabilization(_ enabled: Bool) {
        sessionQueue.async {
            self.stabilizationOn = enabled
            self.applyStabilization()
        }
    }

    /// Lật ảnh camera trước như gương.
    func setFrontMirrored(_ mirrored: Bool) {
        sessionQueue.async {
            self.frontMirrored = mirrored
            guard let connection = self.frontOutput.connection(with: .video),
                  connection.isVideoMirroringSupported else { return }
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = mirrored
        }
    }

    /// Chạm để lấy nét + đo sáng. `point`: toạ độ chuẩn hoá trong ảnh dọc của camera (gốc trên-trái).
    /// Sau khi chạm, tạm ngưng lấy nét theo mặt ở camera đó vài giây để không bị kéo đi chỗ khác.
    func focus(_ side: CameraSide, at point: CGPoint) {
        sessionQueue.async {
            self.manualFocusUntil[side] = Date().addingTimeInterval(4)
            self.lastFacePoint[side] = nil
            self.applyPointOfInterest(side, point)
        }
    }

    /// Lấy nét + đo sáng theo khuôn mặt chính (gọi vài lần mỗi giây). `point` nil = không còn mặt
    /// -> trả về giữa khung. Chỉ đổi khi mặt dịch đủ xa để ống kính không "thở" liên tục.
    func faceFocus(_ side: CameraSide, at point: CGPoint?) {
        sessionQueue.async {
            if let until = self.manualFocusUntil[side], until > Date() { return }
            if let point {
                if let last = self.lastFacePoint[side], hypot(last.x - point.x, last.y - point.y) < 0.1 { return }
                // Tối đa 1 lần/giây: đặt lại liên tục làm hình cứ nhoè rồi rõ, sáng rồi tối.
                if let moved = self.lastFaceMove[side], Date().timeIntervalSince(moved) < 1 { return }
                self.lastFaceMove[side] = Date()
                self.lastFacePoint[side] = point
                self.applyPointOfInterest(side, point)
            } else if self.lastFacePoint[side] != nil {
                self.lastFacePoint[side] = nil
                self.applyPointOfInterest(side, CGPoint(x: 0.5, y: 0.5))
            }
        }
    }

    /// Tắt lấy nét theo mặt: đưa điểm lấy nét về giữa khung.
    func resetFaceFocus() {
        sessionQueue.async {
            for side in Array(self.lastFacePoint.keys) {
                self.lastFacePoint[side] = nil
                self.applyPointOfInterest(side, CGPoint(x: 0.5, y: 0.5))
            }
        }
    }

    /// Đặt điểm lấy nét + đo sáng (gọi trên sessionQueue).
    private func applyPointOfInterest(_ side: CameraSide, _ point: CGPoint) {
        guard let device = side == .back ? backDevice : frontDevice else { return }
        // Ảnh dọc (đã xoay 90°) -> toạ độ cảm biến (ngang, nút Home bên phải).
        let x = min(max(point.x, 0), 1)
        let y = min(max(point.y, 0), 1)
        let mirrored = side == .front && frontMirrored
        let devicePoint = CGPoint(x: y, y: mirrored ? x : 1 - x)
        do {
            try device.lockForConfiguration()
            if device.isFocusPointOfInterestSupported, device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusPointOfInterest = devicePoint
                device.focusMode = .continuousAutoFocus
            }
            if device.isExposurePointOfInterestSupported, device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposurePointOfInterest = devicePoint
                device.exposureMode = .continuousAutoExposure
            }
            device.unlockForConfiguration()
        } catch {
            // Không lấy nét được: giữ chế độ tự động.
        }
    }

    // MARK: - Cấu hình phiên

    private func configureSession(preferredFPS: Int) throws {
        let (front, frontIn) = try makeInput(position: .front)
        frontDevice = front
        frontInput = frontIn

        session.beginConfiguration()
        do {
            if isMultiCam {
                try attach(frontIn, to: frontOutput, mirrored: true)
            }
        } catch {
            session.commitConfiguration()
            throw error
        }
        hasAudio = addMicrophone()
        session.commitConfiguration()

        // Quay kép: mở thẳng ống kính chính. Camera "ảo" nhiều ống kính nóng hơn, và hay tự nhảy sang ống
        // góc rộng (mềm hơn) khi quay gần, nên chỉ mở khi người dùng zoom ra .5.
        // Một camera: ưu tiên camera "ảo" 3 ống kính, rồi 2 ống, cuối cùng ống chính.
        let candidates: [AVCaptureDevice.DeviceType] = isMultiCam
            ? [.builtInWideAngleCamera]
            : [.builtInTripleCamera, .builtInDualWideCamera, .builtInWideAngleCamera]
        var chosen: AVCaptureDevice?
        for type in candidates {
            guard let device = AVCaptureDevice.default(type, for: .video, position: .back),
                  let input = try? AVCaptureDeviceInput(device: device) else { continue }
            let isLast = type == .builtInWideAngleCamera

            session.beginConfiguration()
            let attached = (try? attach(input, to: backOutput, mirrored: false)) != nil
            session.commitConfiguration()
            guard attached else { continue }
            backDevice = device
            backInput = input

            if applyBestFormats(preferredFPS: preferredFPS, allowFallback: isLast) {
                chosen = device
                break
            }
            // Không đạt: gỡ ra, thử loại kế tiếp.
            session.beginConfiguration()
            session.removeInput(input)
            session.commitConfiguration()
            backDevice = nil
            backInput = nil
        }
        guard let back = chosen else {
            throw CaptureSetupError.configurationFailed(isMultiCam
                ? "phần cứng không đủ cho 2 camera."
                : "không tìm được chế độ quay phù hợp.")
        }
        lens = Self.lensInfo(for: back)
        backMultiplier = lens.multiplier
        if isMultiCam, let backInput {
            mainBack = BackCamera(device: back, input: backInput, multiplier: lens.multiplier)
            findOtherBacks(with: front)
            logPlan()
            logFormats(back: back, front: front)
        }
        applyDeviceState()

        observeSystemPressure(on: [back, front])
        if #available(iOS 18.0, *) {
            installCameraControl(back: back)
        }

        runtimeErrorObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name("AVCaptureSessionRuntimeErrorNotification"),
            object: session,
            queue: nil
        ) { [weak self] note in
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
            Log.camera.error("camera loi: \(String(describing: error), privacy: .public)")
            guard let self else { return }
            self.sessionQueue.async {
                if !self.session.isRunning { self.session.startRunning() }
            }
        }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name("AVCaptureSessionWasInterruptedNotification"),
            object: session,
            queue: nil
        ) { [weak self] note in
            let code = note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int ?? 0
            Log.camera.notice("camera tam dung: ly do=\(code)")
            if code == AVCaptureSession.InterruptionReason.videoDeviceNotAvailableDueToSystemPressure.rawValue {
                self?.onNotice?("iPhone quá nóng nên camera tạm nghỉ, đợi máy nguội bớt")
            }
        }
    }

    /// Tìm camera có ống góc rộng và camera có ống tele chạy được cùng camera trước. iPhone 16 Pro Max không
    /// chạy được cả 3 ống kính kèm camera trước, nên tele lấy từ cặp ống chính + tele. Cặp này tự lùi về ống
    /// chính khi vật ở gần hoặc trời tối.
    private func findOtherBacks(with front: AVCaptureDevice) {
        func find(_ types: [AVCaptureDevice.DeviceType]) -> (camera: BackCamera, info: LensInfo)? {
            for type in types {
                guard let device = AVCaptureDevice.default(type, for: .video, position: .back),
                      multiCamSupports(device, with: front),
                      let input = try? AVCaptureDeviceInput(device: device) else { continue }
                let info = Self.lensInfo(for: device)
                return (BackCamera(device: device, input: input, multiplier: info.multiplier), info)
            }
            return nil
        }
        if let wide = find([.builtInTripleCamera, .builtInDualWideCamera]) {
            wideBack = wide.camera
            lens = wide.info
            if wide.info.teleZoom != nil {
                teleBack = wide.camera
                return
            }
        }
        if let tele = find([.builtInDualCamera]), let zoom = tele.info.teleZoom {
            teleBack = tele.camera
            lens.teleZoom = zoom
            lens.presets = lens.presets.filter { $0 <= 2 && $0 < zoom } + [zoom]
        }
    }

    /// Ghi nhật ký các chế độ quay kép từ Full HD trở lên.
    private func logFormats(back: AVCaptureDevice, front: AVCaptureDevice) {
        func height(_ format: AVCaptureDevice.Format) -> Int32 {
            CMVideoFormatDescriptionGetDimensions(format.formatDescription).height
        }
        func name(_ format: AVCaptureDevice.Format) -> String {
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let type = CMFormatDescriptionGetMediaSubType(format.formatDescription)
            let code = String(bytes: [24, 16, 8, 0].map { UInt8((type >> $0) & 0xff) }, encoding: .ascii) ?? "?"
            return "\(dims.width)x\(dims.height) \(code)"
        }
        func maxFPS(_ format: AVCaptureDevice.Format) -> Float64 {
            format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
        }
        for set in multiCamSets(with: front) {
            let names = set.filter { $0.position == .back }
                .map { $0.deviceType.rawValue.replacingOccurrences(of: "AVCaptureDeviceTypeBuiltIn", with: "") }
            Log.camera.notice("to hop cung cam truoc: \(names.sorted().joined(separator: " + "), privacy: .public)")
        }
        Log.camera.notice("ong tele: \(self.teleBack?.device.deviceType.rawValue ?? "khong", privacy: .public) tu \(Double(self.lens.teleZoom ?? 0))x")
        for device in [back, front] {
            let side = device.position == .back ? "sau" : "truoc"
            Log.camera.notice("dang dung \(side, privacy: .public): \(name(device.activeFormat), privacy: .public) toi da \(maxFPS(device.activeFormat)) gop=\(device.activeFormat.isVideoBinned) zoom toi da=\(Double(device.activeFormat.videoMaxZoomFactor))")
            for format in device.formats where format.isMultiCamSupported && height(format) >= 1080 {
                Log.camera.notice("che do kep \(side, privacy: .public): \(name(format), privacy: .public) toi da \(maxFPS(format)) gop=\(format.isVideoBinned) hdr=\(format.isVideoHDRSupported)")
            }
        }
    }

    /// Hai camera này có chạy cùng lúc được không (theo danh sách tổ hợp của máy).
    private func multiCamSupports(_ back: AVCaptureDevice, with front: AVCaptureDevice) -> Bool {
        multiCamSets(with: front).contains { set in set.contains { $0.uniqueID == back.uniqueID } }
    }

    /// Các tổ hợp camera mà máy cho chạy cùng lúc với camera trước.
    private func multiCamSets(with front: AVCaptureDevice) -> [Set<AVCaptureDevice>] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera,
                          .builtInUltraWideCamera, .builtInTelephotoCamera],
            mediaType: .video,
            position: .unspecified
        ).supportedMultiCamDeviceSets.filter { set in set.contains { $0.uniqueID == front.uniqueID } }
    }

    /// Các mốc zoom hiển thị theo ống kính thật của camera.
    private static func lensInfo(for device: AVCaptureDevice) -> LensInfo {
        let types: [AVCaptureDevice.DeviceType] = device.isVirtualDevice
            ? device.constituentDevices.map(\.deviceType)
            : [device.deviceType]
        let hasUltraWide = types.contains(.builtInUltraWideCamera)
        let hasTele = types.contains(.builtInTelephotoCamera)
        let switchOvers = device.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat(truncating: $0) }

        var multiplier: CGFloat = 1
        if hasUltraWide, let first = switchOvers.first, first > 0 {
            multiplier = 1 / first
        }
        if #available(iOS 18.0, *) {
            let value = CGFloat(device.displayVideoZoomFactorMultiplier)
            if value > 0 { multiplier = value }
        }

        var info = LensInfo()
        info.multiplier = multiplier
        info.minZoom = Self.rounded(device.minAvailableVideoZoomFactor * multiplier)
        if hasTele, let teleSwitch = switchOvers.last {
            info.teleZoom = Self.rounded(teleSwitch * multiplier)
            info.presets = (hasUltraWide ? [info.minZoom] : []) + [1, 2, Self.rounded(teleSwitch * multiplier)]
        } else if hasUltraWide {
            info.presets = [info.minZoom, 1, 2, 5]
        } else {
            info.presets = [1, 2, 3, 5]
        }
        info.mainMillimeters = millimeters(of: .builtInWideAngleCamera)
        info.wideMillimeters = millimeters(of: .builtInUltraWideCamera)
        return info
    }

    /// Tiêu cự quy đổi của một ống kính sau (iOS 26 trở lên mới cho biết).
    private static func millimeters(of type: AVCaptureDevice.DeviceType) -> CGFloat? {
        guard #available(iOS 26.0, *),
              let device = AVCaptureDevice.default(type, for: .video, position: .back) else { return nil }
        let value = CGFloat(device.nominalFocalLengthIn35mmFilm)
        return value > 0 ? value : nil
    }

    private static func rounded(_ value: CGFloat) -> CGFloat {
        (value * 10).rounded() / 10
    }

    private func makeInput(position: AVCaptureDevice.Position) throws -> (AVCaptureDevice, AVCaptureDeviceInput) {
        let name = position == .back ? "sau" : "trước"
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position) else {
            throw CaptureSetupError.cameraUnavailable(name)
        }
        return (device, try AVCaptureDeviceInput(device: device))
    }

    /// Gắn camera vào phiên và nối thẳng tới đầu ra của nó (gọi giữa begin/commitConfiguration).
    private func attach(_ input: AVCaptureDeviceInput,
                        to output: AVCaptureVideoDataOutput,
                        mirrored: Bool) throws {
        let device = input.device
        let name = device.position == .back ? "sau" : "trước"
        guard session.canAddInput(input) else {
            throw CaptureSetupError.configurationFailed("không thêm được camera \(name).")
        }
        session.addInputWithNoConnections(input)

        guard let port = input.ports(for: .video,
                                     sourceDeviceType: device.deviceType,
                                     sourceDevicePosition: device.position).first else {
            session.removeInput(input)
            throw CaptureSetupError.configurationFailed("không tìm thấy cổng video camera \(name).")
        }

        if !session.outputs.contains(output) {
            guard session.canAddOutput(output) else {
                session.removeInput(input)
                throw CaptureSetupError.configurationFailed("không thêm được đầu ra camera \(name).")
            }
            session.addOutputWithNoConnections(output)
            // YUV 4:2:0 (định dạng gốc của cảm biến): nhẹ hơn BGRA ~60% băng thông bộ nhớ,
            // Vision và Core Image đều đọc trực tiếp.
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: dataQueue)
        }

        let connection = AVCaptureConnection(inputPorts: [port], output: output)
        guard session.canAddConnection(connection) else {
            session.removeInput(input)
            throw CaptureSetupError.configurationFailed("không nối được camera \(name).")
        }
        session.addConnection(connection)

        // Khung hình dọc (portrait) cho cả hai camera.
        if connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90
        }
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = mirrored
        }
    }

    @discardableResult
    private func addMicrophone() -> Bool {
        guard let mic = AVCaptureDevice.default(for: .audio),
              let input = try? AVCaptureDeviceInput(device: mic),
              session.canAddInput(input) else { return false }
        session.addInputWithNoConnections(input)

        let backPorts = input.ports(for: .audio, sourceDeviceType: mic.deviceType, sourceDevicePosition: .back)
        guard let port = backPorts.first ?? input.ports.first(where: { $0.mediaType == .audio }) else { return false }

        guard session.canAddOutput(audioOutput) else { return false }
        session.addOutputWithNoConnections(audioOutput)
        audioOutput.setSampleBufferDelegate(self, queue: dataQueue)

        let connection = AVCaptureConnection(inputPorts: [port], output: audioOutput)
        guard session.canAddConnection(connection) else { return false }
        session.addConnection(connection)
        return true
    }

    // MARK: - Chọn định dạng (Full HD 60 fps)

    /// Thử lần lượt từ tốt nhất xuống, lấy cấu hình đầu tiên phần cứng kham được:
    /// 1080p60 cả hai → 1080p60 sau + 1080p30 trước → 1080p30 → 720p30.
    /// `allowFallback` = false: chỉ nhận đúng 1080p với số khung/giây mong muốn.
    @discardableResult
    private func applyBestFormats(preferredFPS: Int, allowFallback: Bool = true) -> Bool {
        var attempts: [(height: Int32, backFPS: Int, frontFPS: Int)] = []
        if preferredFPS > 30 {
            attempts.append((1080, preferredFPS, preferredFPS))
            if isMultiCam && allowFallback {
                attempts.append((1080, preferredFPS, 30))
            }
        }
        if allowFallback || preferredFPS <= 30 {
            attempts.append((1080, 30, 30))
        }
        if allowFallback {
            attempts.append((720, 30, 30))
        }

        for attempt in attempts {
            if isMultiCam {
                formatHeight = attempt.height
                backFPS = attempt.backFPS
                frontFPS = attempt.frontFPS
                largerHeights = attempt.height >= 1080 ? heightsAboveFullHD(fps: attempt.backFPS) : []
                measurePlans()
                guard let plan = wantedPlan(), applyPlan(plan) else { continue }
            } else {
                // Một camera: chỉ chỉnh camera đang mở.
                guard let device = clockDevice else { return false }
                session.beginConfiguration()
                let ok = selectFormat(for: device, height: attempt.height, fps: attempt.backFPS)
                session.commitConfiguration()
                guard ok else { continue }
                backFPS = attempt.backFPS
                frontFPS = attempt.backFPS
            }
            activeFPS = attempt.backFPS
            resolutionLabel = attempt.height >= 1080 ? "FHD" : "\(attempt.height)p"
            return true
        }
        return false
    }

    /// Đo mức tải của từng cách chạy với độ phân giải và tốc độ hiện tại. Chỉ gọi khi phiên chưa chạy.
    private func measurePlans() {
        planCosts = [:]
        for plan in CapturePlan.toMeasure(highRate: frontFPS > 30, largerHeights: largerHeights) {
            guard applyPlan(plan) else { continue }
            let cost = CapturePlan.Cost(hardware: multiCamCost, pressure: pressureCost)
            planCosts[plan] = cost
            Log.camera.notice("thu \(max(self.formatHeight, plan.backHeight))p \(self.backFPS)/\(self.frontFPS) may=\(self.backDevice?.deviceType.rawValue ?? "?", privacy: .public) net=\(plan.backSharp)/\(plan.frontSharp) toi da 30=\(plan.frontCapped) hardware=\(cost.hardware) pressure=\(cost.pressure)")
        }
    }

    private func heightsAboveFullHD(fps: Int) -> [Int32] {
        guard let back = backDevice else { return [] }
        let target = Float64(fps)
        let types = [kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        let heights = back.formats.filter { format in
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return format.isMultiCamSupported && dims.height > 1080 && dims.height <= 2160
                && dims.width * 9 == dims.height * 16
                && types.contains(CMFormatDescriptionGetMediaSubType(format.formatDescription))
                && format.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= target && target <= $0.maxFrameRate }
        }.map { CMVideoFormatDescriptionGetDimensions($0.formatDescription).height }
        return Set(heights).sorted(by: >)
    }

    /// Đặt định dạng của cả hai camera theo một cách chạy.
    @discardableResult
    private func applyPlan(_ plan: CapturePlan) -> Bool {
        guard let back = backDevice, let front = frontDevice else { return false }
        session.beginConfiguration()
        // Bỏ giới hạn cũ trước khi đổi tốc độ, đặt giới hạn mới sau cùng.
        frontInput?.videoMinFrameDurationOverride = .invalid
        let backOK = selectFormat(for: back, height: plan.backHeight > 1080 ? plan.backHeight : formatHeight,
                                  fps: backFPS, binned: !plan.backSharp)
        let frontOK = selectFormat(for: front, height: formatHeight, fps: plan.frontCapped ? 30 : frontFPS,
                                   binned: !plan.frontSharp)
        if plan.frontCapped, frontOK {
            frontInput?.videoMinFrameDurationOverride = CMTime(value: 1, timescale: 30)
        }
        session.commitConfiguration()
        guard backOK, frontOK else { return false }
        activePlan = plan
        return true
    }

    /// Chọn định dạng (hỗ trợ multi-cam nếu đang quay kép), cao đúng `height` (ưu tiên 16:9), chạy được `fps`.
    /// `binned`: ưu tiên loại gộp điểm ảnh.
    private func selectFormat(for device: AVCaptureDevice, height: Int32, fps: Int, binned: Bool = false) -> Bool {
        let target = Float64(fps)
        let fullRange = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let videoRange = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let needsMultiCam = isMultiCam

        let usable = device.formats.filter { format in
            guard !needsMultiCam || format.isMultiCamSupported else { return false }
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            guard dims.height == height else { return false }
            let subtype = CMFormatDescriptionGetMediaSubType(format.formatDescription)
            guard subtype == fullRange || subtype == videoRange else { return false }
            return format.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= target && target <= $0.maxFrameRate }
        }
        let widescreen = usable.filter { format in
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return dims.width * 9 == dims.height * 16
        }
        let candidates = widescreen.isEmpty ? usable : widescreen

        func score(_ format: AVCaptureDevice.Format) -> Int {
            let subtype = CMFormatDescriptionGetMediaSubType(format.formatDescription)
            let maxFPS = format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 30
            var value = 0
            if format.isVideoBinned == binned { value += 20 }
            if maxFPS <= 60 { value += 10 }       // tránh định dạng slow-motion tốn tài nguyên
            if subtype == fullRange { value += 1 }
            return value
        }

        guard let best = candidates.max(by: { score($0) < score($1) }) else { return false }
        do {
            try device.lockForConfiguration()
            // Đặt lại đúng định dạng đang chạy cũng làm hình khựng: chỉ đổi khi khác.
            if device.activeFormat != best { device.activeFormat = best }
            let duration = CMTime(value: 1, timescale: CMTimeScale(fps))
            device.activeVideoMinFrameDuration = duration
            device.activeVideoMaxFrameDuration = duration
            device.unlockForConfiguration()
            return true
        } catch {
            return false
        }
    }

    // MARK: - Áp lại trạng thái (sau khi đổi định dạng, zoom/đèn/phơi sáng bị đặt lại)

    private func applyDeviceState() {
        if let back = backDevice {
            do {
                try back.lockForConfiguration()
                back.videoZoomFactor = deviceZoomFactor(forDisplay: desiredDisplayZoom, device: back)
                back.unlockForConfiguration()
            } catch {}
        }
        applyTorch()
        applyExposureBias()
        applyStabilization()
        applyRates()
    }

    private func applyTorch() {
        guard let device = backDevice, device.hasTorch else { return }
        let mode: AVCaptureDevice.TorchMode = torchOn ? .on : .off
        guard device.isTorchModeSupported(mode), device.torchMode != mode else { return }
        do {
            try device.lockForConfiguration()
            device.torchMode = mode
            device.unlockForConfiguration()
        } catch {
            // Đèn đang bị hệ thống dùng hoặc máy quá nóng.
        }
    }

    private func applyExposureBias() {
        for device in [backDevice, frontDevice].compactMap({ $0 }) { setBias(on: device) }
    }

    private func setBias(on device: AVCaptureDevice) {
        let value = min(max(desiredBias, device.minExposureTargetBias), device.maxExposureTargetBias)
        guard (try? device.lockForConfiguration()) != nil else { return }
        device.setExposureTargetBias(value, completionHandler: nil)
        device.unlockForConfiguration()
    }

    private func applyStabilization() {
        guard let connection = backOutput.connection(with: .video) else { return }
        let supported = connection.isVideoStabilizationSupported
            && backDevice?.activeFormat.isVideoStabilizationModeSupported(.standard) == true
        guard stabilizationOn else {
            if connection.preferredVideoStabilizationMode != .off { connection.preferredVideoStabilizationMode = .off }
            return
        }
        if supported, connection.preferredVideoStabilizationMode != .standard {
            connection.preferredVideoStabilizationMode = .standard
        }
        Log.camera.notice("chong rung: ho tro=\(supported) hardware=\(self.multiCamCost) pressure=\(self.pressureCost)")
        // Vượt sức phần cứng thì cả phiên camera sẽ dừng: thà tắt chống rung.
        if !supported || multiCamCost > 1.0 {
            connection.preferredVideoStabilizationMode = .off
            stabilizationOn = false
            onStabilizationRejected?()
        }
    }

    /// Zoom hiển thị -> videoZoomFactor của thiết bị (trong giới hạn của định dạng đang chạy).
    private func deviceZoomFactor(forDisplay display: CGFloat, device: AVCaptureDevice) -> CGFloat {
        let multiplier = backMultiplier > 0 ? backMultiplier : 1
        let factor = display / multiplier
        let maxZoom = min(device.activeFormat.videoMaxZoomFactor,
                          device.maxAvailableVideoZoomFactor,
                          LensInfo.maxPhotoZoom / multiplier)
        return min(max(factor, device.minAvailableVideoZoomFactor), max(maxZoom, device.minAvailableVideoZoomFactor))
    }

    // MARK: - Nút Camera Control (iPhone 16)

    /// Gắn thêm các mục riêng của app vào nút, theo thứ tự ưu tiên.
    @available(iOS 18.0, *)
    func setButtonControls(_ controls: [AVCaptureControl]) {
        sessionQueue.async {
            self.buttonControls = controls
            if let back = self.backDevice { self.installCameraControl(back: back) }
        }
    }

    /// iOS đã tự chỉnh sáng camera sau (không được đặt lại nó lúc này): chỉ chỉnh camera trước theo.
    private func systemBiasChanged(_ bias: Float) {
        onSystemBiasChange?(bias)
        sessionQueue.async {
            self.desiredBias = bias
            if let front = self.frontDevice { self.setBias(on: front) }
        }
    }

    @available(iOS 18.0, *)
    private func installCameraControl(back: AVCaptureDevice) {
        guard session.supportsControls else { return }
        let delegate = CameraControlDelegate()
        session.setControlsDelegate(delegate, queue: sessionQueue)
        controlsDelegate = delegate

        let zoomSlider = AVCaptureSystemZoomSlider(device: back) { [weak self] factor in
            guard let self else { return }
            // Thanh trượt báo videoZoomFactor của thiết bị: đổi ra zoom hiển thị (0.5x...).
            let value = CGFloat(factor) * (self.backMultiplier > 0 ? self.backMultiplier : 1)
            self.desiredDisplayZoom = value
            self.onSystemZoomChange?(value)
        }
        let biasSlider = AVCaptureSystemExposureBiasSlider(device: back) { [weak self] bias in
            self?.systemBiasChanged(bias)
        }
        // Zoom, ống kính, phơi sáng, rồi tới các mục khác.
        var controls: [AVCaptureControl] = [zoomSlider]
        let own = buttonControls.compactMap { $0 as? AVCaptureControl }
        controls += own.prefix(1)
        controls.append(biasSlider)
        controls += own.dropFirst()

        session.beginConfiguration()
        for control in session.controls { session.removeControl(control) }
        for control in controls where session.controls.count < session.maxControlsCount && session.canAddControl(control) {
            session.addControl(control)
        }
        session.commitConfiguration()
        Log.camera.notice("nut camera: gan \(self.session.controls.count)/\(controls.count) muc, toi da \(self.session.maxControlsCount)")
    }

    // MARK: - Nhiệt độ máy

    /// Máy nóng: 60 → 30 fps (nghiêm trọng) → 24 fps (nguy hiểm), thay vì để hệ thống tắt camera.
    private func observeSystemPressure(on devices: [AVCaptureDevice]) {
        pressureObservers = devices.map { device in
            device.observe(\.systemPressureState, options: [.new]) { [weak self] device, _ in
                self?.handleSystemPressure(device.systemPressureState, device: device)
            }
        }
    }

    private func handleSystemPressure(_ state: AVCaptureDevice.SystemPressureState, device: AVCaptureDevice) {
        sessionQueue.async {
            // Chế độ 1 camera: bỏ qua camera đang tắt.
            guard self.isMultiCam || device === self.clockDevice else { return }
            let isClock = device === self.clockDevice
            Log.camera.notice("nhiet \(state.level.rawValue, privacy: .public) clock=\(isClock)")
            guard state.level != .shutdown else { return }
            let configured = device === self.backDevice ? self.backFPS : self.allowedFrontFPS
            let fps = self.rate(configured, for: device, level: state.level)
            guard self.setRate(fps, on: device) else { return }
            if isClock, fps != self.activeFPS {
                self.activeFPS = fps
                self.onFrameRateChange?(fps)
            }
        }
    }
}

/// Bắt buộc phải có để gắn thanh zoom vào nút Camera Control.
@available(iOS 18.0, *)
final class CameraControlDelegate: NSObject, AVCaptureSessionControlsDelegate {
    func sessionControlsDidBecomeActive(_ session: AVCaptureSession) {}
    func sessionControlsWillEnterFullscreenAppearance(_ session: AVCaptureSession) {}
    func sessionControlsWillExitFullscreenAppearance(_ session: AVCaptureSession) {}
    func sessionControlsDidBecomeInactive(_ session: AVCaptureSession) {}
}

// MARK: - Nhận khung hình

extension MultiCamCapture: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        if output === backOutput {
            processor?.handleVideo(sampleBuffer, side: .back)
        } else if output === frontOutput {
            processor?.handleVideo(sampleBuffer, side: .front)
        } else if output === audioOutput {
            processor?.handleAudio(sampleBuffer)
        }
    }

    /// Khung bị camera bỏ vì app chưa xử lý kịp (chỉ để đo).
    func captureOutput(_ output: AVCaptureOutput,
                       didDrop sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard output === backOutput || output === frontOutput else { return }
        let reason = CMGetAttachment(sampleBuffer, key: kCMSampleBufferAttachmentKey_DroppedFrameReason,
                                     attachmentModeOut: nil) as? String
        if reason == kCMSampleBufferDroppedFrameReason_OutOfBuffers as String {
            processor?.stats.starved()
        } else {
            processor?.stats.late()
        }
    }
}
