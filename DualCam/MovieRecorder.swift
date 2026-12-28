import AVFoundation
import CoreImage

/// Ghi khung ghép (pixel buffer đã dựng sẵn) + âm thanh micro ra file .mov
/// (HEVC 1080x1920 hoặc 4K, 30 hoặc 60 fps), có tạm dừng / tiếp tục.
/// Mọi hàm phải gọi trên cùng một hàng đợi.
final class MovieRecorder {
    enum RecorderError: LocalizedError {
        case cannotAddVideo

        var errorDescription: String? { "Không tạo được file video." }
    }

    /// Thử lần lượt; HEVC không mở được thì dùng H.264.
    static var codecs: [AVVideoCodecType] = [.hevc, .h264]
    /// Kiểu điểm ảnh gốc của camera; khung 4K ghi thẳng kiểu này cho nhẹ máy.
    static let cameraPixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
    static let filePrefix = "DualCam-"

    let url: URL
    private let width: Int
    private let height: Int
    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let audioInput: AVAssetWriterInput?
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let frameDuration: CMTime
    private var sessionStarted = false
    private var frameCount = 0
    private var finishing = false

    // Tạm dừng: khoảng thời gian dừng được trừ khỏi mốc thời gian để video liền mạch.
    private var isPaused = false
    private var resumePending = false
    private var timeOffset = CMTime.zero
    private var lastVideoTime: CMTime?
    private var lastAudioEnd: CMTime?

    /// Camera cần làm đẹp nằm ở đâu trên video, thêm một dòng mỗi lần đổi chỗ.
    private(set) var areas: [BeautyArea] = []
    private var startTime = CMTime.zero

    /// Mở một file mới để ghi.
    static func open(size: CGSize, fps: Int, audioSettings: [String: Any]?, bitRate: Int? = nil,
                     pixelFormat: OSType = MovieRecorder.cameraPixelFormat) throws -> MovieRecorder {
        var lastError: Error = RecorderError.cannotAddVideo
        for codec in codecs {
            do {
                return try MovieRecorder(codec: codec, size: size, fps: fps, audioSettings: audioSettings,
                                         bitRate: bitRate, pixelFormat: pixelFormat)
            } catch {
                Log.save.error("khong mo duoc bo ghi \(codec.rawValue, privacy: .public): \(String(describing: error), privacy: .public)")
                lastError = error
            }
        }
        throw lastError
    }

    private init(codec: AVVideoCodecType, size: CGSize, fps: Int, audioSettings: [String: Any]?, bitRate: Int?,
                 pixelFormat: OSType) throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(Self.filePrefix + UUID().uuidString)
            .appendingPathExtension("mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        // Cứ 2 giây chốt một đoạn vào file: lỡ app bị ngắt giữa chừng thì phần đã quay vẫn mở được.
        writer.movieFragmentInterval = CMTime(value: 2, timescale: 1)

        // HEVC bằng bộ mã hoá phần cứng: Full HD 60 fps ~ 20 Mbps, 30 fps ~ 12 Mbps.
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitRate ?? (fps > 30 ? 20_000_000 : 12_000_000),
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoMaxKeyFrameIntervalKey: fps
            ]
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(videoInput) else { throw RecorderError.cannotAddVideo }
        writer.add(videoInput)

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
                kCVPixelBufferWidthKey as String: Int(size.width),
                kCVPixelBufferHeightKey as String: Int(size.height),
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
            ]
        )

        var audioInput: AVAssetWriterInput?
        if let audioSettings {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            input.expectsMediaDataInRealTime = true
            if writer.canAdd(input) {
                writer.add(input)
                audioInput = input
            }
        }

        guard writer.startWriting() else {
            try? FileManager.default.removeItem(at: url)
            throw writer.error ?? RecorderError.cannotAddVideo
        }

        self.url = url
        self.width = Int(size.width)
        self.height = Int(size.height)
        self.writer = writer
        self.videoInput = videoInput
        self.audioInput = audioInput
        self.adaptor = adaptor
        self.frameDuration = CMTime(value: 1, timescale: CMTimeScale(max(fps, 1)))
    }

    // MARK: - Tạm dừng

    func pause() {
        isPaused = true
    }

    func resume() {
        guard isPaused else { return }
        isPaused = false
        resumePending = true
    }

    // MARK: - Ghi

    /// Nhận được khung tiếp theo ngay.
    var isReady: Bool { videoInput.isReadyForMoreMediaData }

    /// Ghi một khung đã dựng sẵn, đúng kiểu điểm ảnh đã chọn lúc mở file. Khung khác cỡ (còn sót từ lúc chưa bấm quay
    /// 4K) thì bỏ qua. Trả về false khi khung cần ghi mà bộ ghi không kịp nhận.
    @discardableResult
    func appendPixelBuffer(_ pixelBuffer: CVPixelBuffer, at time: CMTime, area: CGRect = BeautyArea.full) -> Bool {
        guard !finishing, !isPaused, writer.status == .writing,
              CVPixelBufferGetWidth(pixelBuffer) == width, CVPixelBufferGetHeight(pixelBuffer) == height else { return true }

        if resumePending {
            // Khung đầu tiên sau khi tiếp tục: cộng dồn khoảng đã dừng vào độ lệch.
            if let last = lastVideoTime {
                let gap = CMTimeSubtract(CMTimeSubtract(time, last), frameDuration)
                if CMTimeCompare(gap, .zero) > 0 {
                    timeOffset = CMTimeAdd(timeOffset, gap)
                }
            }
            resumePending = false
        }

        let adjusted = CMTimeSubtract(time, timeOffset)
        if !sessionStarted {
            writer.startSession(atSourceTime: adjusted)
            startTime = adjusted
            sessionStarted = true
        }
        lastVideoTime = time

        guard videoInput.isReadyForMoreMediaData else { return false }
        guard adaptor.append(pixelBuffer, withPresentationTime: adjusted) else {
            Log.save.error("ghi khung hong: \(String(describing: self.writer.error), privacy: .public)")
            return false
        }
        frameCount += 1
        if areas.last?.rect != area {
            areas.append(BeautyArea(time: CMTimeSubtract(adjusted, startTime).seconds, rect: area))
        }
        return true
    }

    func appendAudio(_ sampleBuffer: CMSampleBuffer) {
        guard sessionStarted, !finishing, !isPaused, !resumePending, writer.status == .writing,
              let audioInput, audioInput.isReadyForMoreMediaData else { return }

        let buffer: CMSampleBuffer
        if CMTimeCompare(timeOffset, .zero) == 0 {
            buffer = sampleBuffer
        } else if let shifted = Self.shift(sampleBuffer, by: timeOffset) {
            buffer = shifted
        } else {
            return
        }

        // Không bao giờ ghi âm thanh lùi thời gian (sẽ làm hỏng file).
        let start = CMSampleBufferGetPresentationTimeStamp(buffer)
        if let lastAudioEnd, CMTimeCompare(start, lastAudioEnd) < 0 { return }
        if audioInput.append(buffer) {
            lastAudioEnd = CMTimeAdd(start, CMSampleBufferGetDuration(buffer))
        }
    }

    /// Đóng file. Trả về file video, hoặc lý do nếu không có video nào dùng được.
    func finish(completion: @escaping (URL?, String?) -> Void) {
        guard !finishing else {
            completion(nil, "đang đóng file")
            return
        }
        finishing = true
        let writer = self.writer
        let url = self.url
        let frames = frameCount
        guard sessionStarted, frames > 0 else {
            Log.save.error("khong co khung hinh nao: status=\(writer.status.rawValue) loi=\(String(describing: writer.error), privacy: .public)")
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: url)
            completion(nil, Self.reason(writer.error) ?? "camera không gửi hình trong lúc quay")
            return
        }
        guard writer.status == .writing else {
            Self.rescue(url, error: writer.error, completion: completion)
            return
        }
        videoInput.markAsFinished()
        audioInput?.markAsFinished()
        writer.finishWriting {
            if writer.status == .completed {
                Log.save.notice("dong file video xong: \(frames) khung")
                completion(url, nil)
            } else {
                Self.rescue(url, error: writer.error, completion: completion)
            }
        }
    }

    /// Bộ ghi bị lỗi giữa chừng: phần đã chốt vào file vẫn phát được thì giữ lại.
    private static func rescue(_ url: URL, error: Error?, completion: @escaping (URL?, String?) -> Void) {
        Log.save.error("ghi video hong: \(String(describing: error), privacy: .public)")
        Task {
            let asset = AVURLAsset(url: url)
            let playable = (try? await asset.load(.isPlayable)) ?? false
            let duration = (try? await asset.load(.duration))?.seconds ?? 0
            if playable, duration > 0.5 {
                Log.save.notice("cuu duoc \(duration) giay video")
                completion(url, nil)
            } else {
                try? FileManager.default.removeItem(at: url)
                completion(nil, reason(error) ?? "file video bị hỏng")
            }
        }
    }

    private static func reason(_ error: Error?) -> String? {
        guard let error = error as NSError? else { return nil }
        return "\(error.localizedDescription) (\(error.code))"
    }

    /// Dời mốc thời gian của một đoạn âm thanh lùi lại `offset`.
    private static func shift(_ sampleBuffer: CMSampleBuffer, by offset: CMTime) -> CMSampleBuffer? {
        var count: CMItemCount = 0
        CMSampleBufferGetSampleTimingInfoArray(sampleBuffer, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
        guard count > 0 else { return nil }
        var timing = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: count)
        var filled: CMItemCount = 0
        CMSampleBufferGetSampleTimingInfoArray(sampleBuffer, entryCount: count, arrayToFill: &timing, entriesNeededOut: &filled)
        for index in 0..<count {
            timing[index].presentationTimeStamp = CMTimeSubtract(timing[index].presentationTimeStamp, offset)
            if timing[index].decodeTimeStamp.isValid {
                timing[index].decodeTimeStamp = CMTimeSubtract(timing[index].decodeTimeStamp, offset)
            }
        }
        var shifted: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault,
                                              sampleBuffer: sampleBuffer,
                                              sampleTimingEntryCount: count,
                                              sampleTimingArray: &timing,
                                              sampleBufferOut: &shifted)
        return shifted
    }
}
