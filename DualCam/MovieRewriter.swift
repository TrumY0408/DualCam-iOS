import AVFoundation
import CoreImage
import VideoToolbox

/// Dựng lại từng khung hình của một phim đã quay rồi ghi thành file mới, tiếng chép nguyên. Dùng cho phim của Live Photo
/// và cho việc làm đẹp video sau khi quay.
final class MovieRewriter {
    struct Failure: Error {
        let reason: String
    }

    /// Phần riêng của Live Photo: mã ghép cặp với ảnh, và lúc bấm chụp.
    struct LiveTag {
        let identifier: String
        let stillTime: CMTime
    }

    /// Các rãnh của phim gốc, đọc sẵn trước khi dựng.
    struct Source {
        let duration: CMTime
        fileprivate let asset: AVURLAsset
        fileprivate let video: AVAssetTrack
        fileprivate let audio: AVAssetTrack?
        fileprivate let audioFormat: CMFormatDescription?
        /// Cỡ phim ghi ra (đã đứng thẳng).
        let size: CGSize
        /// Phải xoay bao nhiêu độ theo chiều kim đồng hồ để phim đứng thẳng.
        let turn: Int
        fileprivate let bitRate: Int
        fileprivate let frameRate: Int
        fileprivate let colors: Colors
        var isDeep: Bool { colors.isDeep }
        fileprivate var pixelFormat: OSType {
            colors.isDeep ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : MovieRecorder.cameraPixelFormat
        }
    }

    /// Hệ màu của phim: giữ như phim gốc, vì lúc dựng không đổi không gian màu.
    fileprivate struct Colors {
        var primaries = AVVideoColorPrimaries_ITU_R_709_2
        var transfer = AVVideoTransferFunction_ITU_R_709_2
        var matrix = AVVideoYCbCrMatrix_ITU_R_709_2
        /// Phim HDR (app Camera của iPhone quay sẵn kiểu này): phải giữ đủ 10 bit, 8 bit thì trời và da bị vằn.
        var isDeep = false

        init(_ format: CMFormatDescription?) {
            func value(_ key: CFString) -> String? {
                format.flatMap { CMFormatDescriptionGetExtension($0, extensionKey: key) } as? String
            }
            switch value(kCMFormatDescriptionExtension_ColorPrimaries) {
            case AVVideoColorPrimaries_P3_D65:
                primaries = AVVideoColorPrimaries_P3_D65
            case AVVideoColorPrimaries_ITU_R_2020:
                primaries = AVVideoColorPrimaries_ITU_R_2020
                matrix = AVVideoYCbCrMatrix_ITU_R_2020
                if let bright = value(kCMFormatDescriptionExtension_TransferFunction),
                   [AVVideoTransferFunction_ITU_R_2100_HLG, AVVideoTransferFunction_SMPTE_ST_2084_PQ].contains(bright) {
                    transfer = bright
                    isDeep = true
                }
            default:
                break
            }
        }

        func tag(_ buffer: CVPixelBuffer) {
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, primaries as CFString, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, transfer as CFString, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, matrix as CFString, .shouldPropagate)
        }
    }

    /// Không có khung nào mới trong bấy nhiêu giây thì coi như kẹt.
    #if targetEnvironment(simulator)
    private static let patience: TimeInterval = 180
    #else
    private static let patience: TimeInterval = 60
    #endif
    private let context: CIContext

    init(context: CIContext) {
        self.context = context
    }

    /// `turn`: phải xoay thêm bao nhiêu độ vì lúc quay cầm máy ngang.
    static func open(_ url: URL, turn: Int = 0) async throws -> Source {
        let asset = AVURLAsset(url: url)
        guard let video = try await asset.loadTracks(withMediaType: .video).first else { throw Failure(reason: "khong co hinh") }
        let (size, transform, rate, formats) = try await video.load(.naturalSize, .preferredTransform, .estimatedDataRate,
                                                                    .formatDescriptions)
        let frameRate = try await video.load(.nominalFrameRate)
        // Video iPhone 16 có hai rãnh tiếng (thường và không gian), chỉ một rãnh đang bật.
        var audio: AVAssetTrack?
        for track in try await asset.loadTracks(withMediaType: .audio) where audio == nil {
            if try await track.load(.isEnabled) { audio = track }
        }
        let audioFormat = try await audio?.load(.formatDescriptions).first
        let duration = try await asset.load(.duration)
        let own = Int((atan2(transform.b, transform.a) * 180 / .pi).rounded())
        let total = ((own + turn) % 360 + 360) % 360
        let sideways = total == 90 || total == 270
        return Source(duration: duration, asset: asset, video: video, audio: audioFormat == nil ? nil : audio,
                      audioFormat: audioFormat,
                      // Bộ nén chỉ nhận cỡ chẵn.
                      size: CGSize(width: ((sideways ? size.height : size.width) / 2).rounded(.down) * 2,
                                   height: ((sideways ? size.width : size.height) / 2).rounded(.down) * 2),
                      turn: total,
                      // Nén lần hai: cho rộng hơn bản gốc một chút để không mất nét. Video 4K gốc khoảng 55 Mbps.
                      bitRate: Int(min(max(rate * 1.3, 8_000_000), 75_000_000)),
                      frameRate: max(1, Int(frameRate.rounded())),
                      colors: Colors(formats.first))
    }

    /// Đọc qua phim một lượt mà không ghi gì: `visit` nhận từng khung đã đứng thẳng và giây của nó, đúng như `paint` sẽ nhận.
    func scan(_ source: Source, isCancelled: () -> Bool, progress: (Double) -> Void, visit: (CIImage, Double) -> Void) throws {
        let reader = try AVAssetReader(asset: source.asset)
        let frames = try Self.addFrames(of: source, to: reader)
        guard reader.startReading() else { throw reader.error ?? Failure(reason: "khong doc duoc phim") }
        let length = max(0.001, source.duration.seconds)
        var hasMore = true
        while hasMore, !isCancelled() {
            autoreleasepool {
                guard let sample = frames.copyNextSampleBuffer() else {
                    hasMore = false
                    return
                }
                guard let picture = CMSampleBufferGetImageBuffer(sample) else { return }
                let seconds = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                visit(PhotoComposer.turned(CIImage(cvPixelBuffer: picture), by: source.turn), seconds)
                progress(min(1, max(0, seconds / length)))
            }
        }
        if isCancelled() {
            reader.cancelReading()
            throw CancellationError()
        }
        guard reader.status == .completed else { throw reader.error ?? Failure(reason: "doc do dang") }
    }

    private static func addFrames(of source: Source, to reader: AVAssetReader) throws -> AVAssetReaderTrackOutput {
        let frames = AVAssetReaderTrackOutput(track: source.video, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: source.pixelFormat,
            kCVPixelBufferMetalCompatibilityKey as String: true
        ])
        frames.alwaysCopiesSampleData = false
        guard reader.canAdd(frames) else { throw Failure(reason: "khong doc duoc hinh") }
        reader.add(frames)
        return frames
    }

    /// Ghi phim mới vào `url`; hỏng hoặc bị huỷ thì tự xoá file dở. Chạy xong mới trả về, nên gọi trên hàng đợi riêng.
    /// `paint`: nhận khung đã đứng thẳng và giây của nó trong phim, trả về khung đã sửa (gọi lần lượt từ đầu tới cuối).
    func write(_ source: Source, to url: URL, live: LiveTag? = nil, isCancelled: @escaping () -> Bool = { false },
               progress: @escaping (Double) -> Void = { _ in }, paint: @escaping (CIImage, Double) -> CIImage) throws {
        var opened: Sink?
        var problem: Error = Failure(reason: "khong co bo nen")
        // H.264 không giữ được HDR.
        for codec in MovieRecorder.codecs where opened == nil && (codec == .hevc || !source.colors.isDeep) {
            do { opened = try Self.makeSink(source, url: url, codec: codec, live: live) } catch { problem = error }
        }
        guard let sink = opened else { throw problem }
        let writer = sink.writer
        var finished = false
        defer {
            if !finished {
                if writer.status == .writing { writer.cancelWriting() }
                try? FileManager.default.removeItem(at: url)
            }
        }

        let reader = try AVAssetReader(asset: source.asset)
        let frames = try Self.addFrames(of: source, to: reader)
        var sound: AVAssetReaderTrackOutput?
        if let track = source.audio {
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            guard reader.canAdd(output) else { throw Failure(reason: "khong doc duoc tieng") }
            reader.add(output)
            sound = output
        }
        guard reader.startReading() else { throw reader.error ?? Failure(reason: "khong doc duoc phim") }

        writer.startSession(atSourceTime: .zero)
        if let live, let still = sink.still {
            let moment = AVTimedMetadataGroup(items: [LivePhotoPair.stillItem()],
                                              timeRange: CMTimeRange(start: live.stillTime, duration: CMTime(value: 1, timescale: 30)))
            guard still.append(moment) else { throw writer.error ?? Failure(reason: "khong ghi duoc moc thoi gian") }
            still.assetWriterInput.markAsFinished()
        }

        let group = DispatchGroup()
        let count = Locked(0), lastFrame = Locked(Date())
        // Cho nhật ký: đang ở khâu nào; khung lâu nhất mất bao nhiêu giây để chờ bộ nén, đọc, dựng, ghi.
        let stage = Locked("cho bo nen"), slowest = Locked((frame: 0, parts: [0.0]))
        let length = max(0.001, source.duration.seconds)
        Self.pump(sink.video, writer: writer, group: group) {
            let started = Date()
            stage.set("doc hinh")
            defer { stage.set("cho bo nen") }
            guard !isCancelled(), let sample = frames.copyNextSampleBuffer() else { return false }
            stage.set("dung hinh")
            let read = Date()
            guard let picture = CMSampleBufferGetImageBuffer(sample) else { return true }
            let time = CMSampleBufferGetPresentationTimeStamp(sample)
            guard let pool = sink.pixels.pixelBufferPool,
                  let drawn = self.draw(picture, source: source, pool: pool, paint: { paint($0, time.seconds) }) else { return false }
            stage.set("ghi hinh")
            let ready = Date()
            guard sink.pixels.append(drawn, withPresentationTime: time) else { return false }
            let parts = [started.timeIntervalSince(lastFrame.get()), read.timeIntervalSince(started), ready.timeIntervalSince(read),
                         Date().timeIntervalSince(ready)]
            if parts.reduce(0, +) > slowest.get().parts.reduce(0, +) { slowest.set((frame: count.get(), parts: parts)) }
            count.mutate { $0 += 1 }
            lastFrame.set(Date())
            progress(min(1, max(0, time.seconds / length)))
            return true
        }
        if let input = sink.audio, let sound {
            Self.pump(input, writer: writer, group: group) {
                guard !isCancelled(), let sample = sound.copyNextSampleBuffer() else { return false }
                return input.append(sample)
            }
        }
        while group.wait(timeout: .now() + 0.5) == .timedOut {
            // Bộ ghi hỏng (thường vì app bị đưa ra nền) thì không gọi lại nữa: thôi ngay, khỏi chờ.
            let stuck = Date().timeIntervalSince(lastFrame.get()) > Self.patience
            guard writer.status == .writing, !stuck else {
                Log.save.error("dung phim dung lai: khau \(stage.get(), privacy: .public), da xong \(count.get()) khung")
                reader.cancelReading()
                throw writer.error ?? Failure(reason: "dung phim bi ket")
            }
        }
        if isCancelled() {
            reader.cancelReading()
            throw CancellationError()
        }
        guard reader.status == .completed, writer.status == .writing, count.get() > 0 else {
            throw reader.error ?? writer.error ?? Failure(reason: "doc do dang, \(count.get()) khung")
        }
        let closed = DispatchSemaphore(value: 0)
        writer.finishWriting { closed.signal() }
        closed.wait()
        guard writer.status == .completed else { throw writer.error ?? Failure(reason: "khong dong duoc file") }
        finished = true
        let worst = slowest.get(), parts = worst.parts.map { String(Int($0 * 1000)) }.joined(separator: "+")
        Log.save.notice("dung phim xong: \(count.get()) khung, lau nhat khung \(worst.frame): cho+doc+dung+ghi=\(parts, privacy: .public) ms")
    }

    private func draw(_ frame: CVPixelBuffer, source: Source, pool: CVPixelBufferPool, paint: (CIImage) -> CIImage) -> CVPixelBuffer? {
        var made: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &made)
        guard let buffer = made else { return nil }
        source.colors.tag(buffer)
        let result = paint(PhotoComposer.turned(CIImage(cvPixelBuffer: frame), by: source.turn))
        let destination = CIRenderDestination(pixelBuffer: buffer)
        destination.colorSpace = nil
        guard let task = try? context.startTask(toRender: result.cropped(to: CGRect(origin: .zero, size: source.size)),
                                                to: destination),
              (try? task.waitUntilCompleted()) != nil else { return nil }
        return buffer
    }

    // MARK: - Bộ ghi

    /// Bộ ghi đã mở sẵn, chờ đưa hình vào.
    private struct Sink {
        let writer: AVAssetWriter
        let video: AVAssetWriterInput
        let pixels: AVAssetWriterInputPixelBufferAdaptor
        let audio: AVAssetWriterInput?
        let still: AVAssetWriterInputMetadataAdaptor?
    }

    private static func makeSink(_ source: Source, url: URL, codec: AVVideoCodecType, live: LiveTag?) throws -> Sink {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        if let live { writer.metadata = [LivePhotoPair.contentItem(live.identifier)] }

        let width = Int(source.size.width), height = Int(source.size.height)
        var quality: [String: Any] = [
            AVVideoAverageBitRateKey: source.bitRate,
            AVVideoExpectedSourceFrameRateKey: source.frameRate
        ]
        if source.colors.isDeep { quality[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel as String }
        let settings: [String: Any] = [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: source.colors.primaries,
                AVVideoTransferFunctionKey: source.colors.transfer,
                AVVideoYCbCrMatrixKey: source.colors.matrix
            ],
            AVVideoCompressionPropertiesKey: quality
        ]
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else { throw Failure(reason: "khong nen duoc \(codec.rawValue)") }
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let pixels = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: source.pixelFormat,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ])
        let still = live == nil ? nil : try makeStillInput()

        // Tiếng chép nguyên, không nén lại.
        let audio = source.audioFormat.map { AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: $0) }
        for input in [video, audio, still?.assetWriterInput].compactMap({ $0 }) {
            guard writer.canAdd(input) else { throw Failure(reason: "khong gan duoc \(input.mediaType.rawValue)") }
            writer.add(input)
        }
        guard writer.startWriting() else {
            try? FileManager.default.removeItem(at: url)
            throw writer.error ?? Failure(reason: "khong mo duoc file")
        }
        return Sink(writer: writer, video: video, pixels: pixels, audio: audio, still: still)
    }

    /// Rãnh ghi lúc bấm chụp của Live Photo.
    private static func makeStillInput() throws -> AVAssetWriterInputMetadataAdaptor {
        let spec: [CFString: Any] = [
            kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier: "mdta/" + LivePhotoPair.stillKey,
            kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType: kCMMetadataBaseDataType_SInt8
        ]
        var format: CMFormatDescription?
        CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
            allocator: kCFAllocatorDefault, metadataType: kCMMetadataFormatType_Boxed,
            metadataSpecifications: [spec] as CFArray, formatDescriptionOut: &format)
        guard let format else { throw Failure(reason: "khong tao duoc moc thoi gian") }
        return AVAssetWriterInputMetadataAdaptor(
            assetWriterInput: AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: format))
    }

    /// Đưa dữ liệu vào một rãnh mỗi khi bộ ghi sẵn sàng, tới khi `step` trả về false.
    private static func pump(_ input: AVAssetWriterInput, writer: AVAssetWriter, group: DispatchGroup,
                             step: @escaping () -> Bool) {
        group.enter()
        let done = Locked(false)
        input.requestMediaDataWhenReady(on: DispatchQueue(label: "dualcam.movie.\(input.mediaType.rawValue)")) {
            while !done.get(), input.isReadyForMoreMediaData {
                guard !autoreleasepool(invoking: step) else { continue }
                done.set(true)
                // Bộ ghi đã hỏng mà còn đóng rãnh thì iOS làm văng app.
                if writer.status == .writing { input.markAsFinished() }
                group.leave()
            }
        }
    }
}
