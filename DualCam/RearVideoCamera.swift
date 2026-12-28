import AVFoundation

/// Quay 4K 60 bằng riêng camera sau, như app Camera. Chạy cùng camera trước thì iOS chỉ cho 4K tới 30 hình/giây, nên
/// đây là một phiên camera riêng có micro riêng, chỉ chạy khi phiên quay kép đang dừng. Dùng camera "ảo" gộp các
/// ống kính sau để zoom liền mạch từ 0,5x tới 5x, cả trong lúc quay. Mọi hàm gọi trên `sessionQueue` của
/// MultiCamCapture.
final class RearVideoCamera {
    let session = AVCaptureSession()
    let output = AVCaptureVideoDataOutput()
    let audio = AVCaptureAudioDataOutput()
    let device: AVCaptureDevice
    private let input: AVCaptureDeviceInput
    private(set) var hasAudio = false

    /// Camera sau gộp nhiều ống kính nhất mà quay được 4K 60. nil: máy này không có.
    static func findDevice() -> AVCaptureDevice? {
        let types: [AVCaptureDevice.DeviceType] = [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera,
                                                   .builtInWideAngleCamera]
        for type in types {
            if let device = AVCaptureDevice.default(type, for: .video, position: .back), format(of: device) != nil {
                return device
            }
        }
        return nil
    }

    /// Định dạng 3840x2160 chạy được cả 30 và 60 hình/giây.
    private static func format(of device: AVCaptureDevice) -> AVCaptureDevice.Format? {
        let fullRange = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let types = [fullRange, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        func maxFPS(_ format: AVCaptureDevice.Format) -> Float64 {
            format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
        }
        func score(_ format: AVCaptureDevice.Format) -> Int {
            var value = 0
            if !format.isVideoBinned { value += 8 }
            // App không chống rung; điểm này chỉ để vẫn chọn đúng loại định dạng đã dùng từ bản 2.2.
            if format.isVideoStabilizationModeSupported(.standard) { value += 4 }
            if maxFPS(format) <= 60 { value += 2 }       // tránh loại quay chậm, tốn tài nguyên
            if CMFormatDescriptionGetMediaSubType(format.formatDescription) == fullRange { value += 1 }
            return value
        }
        return device.formats.filter { format in
            let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return size.width == 3840 && size.height == 2160
                && types.contains(CMFormatDescriptionGetMediaSubType(format.formatDescription))
                && format.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= 30 && $0.maxFrameRate >= 60 }
        }.max { score($0) < score($1) }
    }

    init?(device: AVCaptureDevice,
          delegate: AVCaptureVideoDataOutputSampleBufferDelegate & AVCaptureAudioDataOutputSampleBufferDelegate,
          queue: DispatchQueue) {
        guard let input = try? AVCaptureDeviceInput(device: device) else { return nil }
        self.device = device
        self.input = input
        // Màu như quay kép (BT.709), để khung gốc của camera ghi thẳng được vào video.
        session.automaticallyConfiguresCaptureDeviceForWideColor = false
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(delegate, queue: queue)
        audio.setSampleBufferDelegate(delegate, queue: queue)
    }

    /// Mở camera và micro. Trả về false nếu iOS không cho (khi đó phiên để trống).
    func open(fps: Int) -> Bool {
        session.beginConfiguration()
        var attached = session.canAddInput(input)
        if attached { session.addInput(input) }
        if attached, !session.outputs.contains(output) {
            attached = session.canAddOutput(output)
            if attached { session.addOutput(output) }
        }
        hasAudio = attached && addMicrophone()
        if let connection = output.connection(with: .video), connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90
        }
        session.commitConfiguration()
        guard attached, output.connection(with: .video) != nil, select(fps: fps) else {
            close()
            return false
        }
        let size = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        Log.camera.notice("quay 4K: \(self.device.deviceType.rawValue, privacy: .public) \(size.width)x\(size.height) \(fps) hinh gop=\(self.device.activeFormat.isVideoBinned) tieng=\(self.hasAudio) mau=\(self.device.activeColorSpace.rawValue) zoom toi da=\(Double(self.device.activeFormat.videoMaxZoomFactor)) preset=\(self.session.sessionPreset.rawValue, privacy: .public)")
        return true
    }

    func close() {
        session.beginConfiguration()
        for input in session.inputs { session.removeInput(input) }
        session.commitConfiguration()
        hasAudio = false
    }

    /// Gọi giữa begin/commitConfiguration.
    private func addMicrophone() -> Bool {
        guard let device = AVCaptureDevice.default(for: .audio), let microphone = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(microphone) else { return false }
        session.addInput(microphone)
        if !session.outputs.contains(audio) {
            guard session.canAddOutput(audio) else { return false }
            session.addOutput(audio)
        }
        return audio.connection(with: .audio) != nil
    }

    /// Đặt 4K sau khi đã gắn camera: gắn xong iOS mới thôi tự chọn định dạng.
    private func select(fps: Int) -> Bool {
        guard let format = Self.format(of: device), (try? device.lockForConfiguration()) != nil else { return false }
        session.beginConfiguration()
        device.activeFormat = format
        if format.supportedColorSpaces.contains(.sRGB) { device.activeColorSpace = .sRGB }
        let duration = CMTime(value: 1, timescale: CMTimeScale(fps))
        device.activeVideoMinFrameDuration = duration
        device.activeVideoMaxFrameDuration = duration
        // Chỉ đổi ống kính khi zoom. Để tự do thì iOS hay nhảy sang ống góc rộng (mềm hơn) lúc quay gần.
        if device.primaryConstituentDeviceSwitchingBehavior != .unsupported {
            device.setPrimaryConstituentDeviceSwitchingBehavior(.restricted,
                                                                restrictedSwitchingBehaviorConditions: .videoZoomChanged)
        }
        session.commitConfiguration()
        device.unlockForConfiguration()
        let size = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        return size.height == 2160
    }
}
