import AVFoundation
import CoreImage
import ImageIO
import Photos
import PhotosUI
import SwiftUI

/// Đoạn phim đi kèm một ảnh Live Photo (khoảng 1,5 giây trước và sau lúc bấm, có tiếng).
struct LiveMovie {
    let url: URL
    /// Lúc bấm chụp, tính từ đầu phim.
    let stillTime: CMTime

    static func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("Live-" + UUID().uuidString).appendingPathExtension("mov")
    }
}

/// Dấu ghép cặp của Live Photo: ảnh và phim mang cùng một mã thì Thư viện Ảnh mới coi là một.
enum LivePhotoPair {
    /// Chỗ để mã trong phần dữ liệu riêng của Apple ở file ảnh.
    static let makerKey = "17"
    static let contentKey = "com.apple.quicktime.content.identifier"
    static let stillKey = "com.apple.quicktime.still-image-time"

    static func identifier(of photo: Data) -> String? {
        guard let source = CGImageSourceCreateWithData(photo as CFData, nil),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let maker = info[kCGImagePropertyMakerAppleDictionary] as? [String: Any] else { return nil }
        return maker[makerKey] as? String
    }

    /// Ghi mã vào ảnh nếu ảnh chưa có.
    static func tagged(_ photo: Data, with identifier: String) -> Data {
        guard self.identifier(of: photo) != identifier else { return photo }
        let result = NSMutableData()
        guard let source = CGImageSourceCreateWithData(photo as CFData, nil), let type = CGImageSourceGetType(source),
              let destination = CGImageDestinationCreateWithData(result, type, 1, nil) else { return photo }
        let extra: [CFString: Any] = [
            kCGImagePropertyMakerAppleDictionary: [makerKey: identifier],
            kCGImageDestinationLossyCompressionQuality: 0.95
        ]
        CGImageDestinationAddImageFromSource(destination, source, 0, extra as CFDictionary)
        return CGImageDestinationFinalize(destination) ? result as Data : photo
    }

    static func contentItem(_ identifier: String) -> AVMetadataItem {
        item(contentKey, value: identifier as NSString, type: kCMMetadataBaseDataType_UTF8 as String)
    }

    static func stillItem() -> AVMetadataItem {
        item(stillKey, value: 0 as NSNumber, type: kCMMetadataBaseDataType_SInt8 as String)
    }

    private static func item(_ key: String, value: NSCopying & NSObjectProtocol, type: String) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.keySpace = .quickTimeMetadata
        item.key = key as NSString
        item.value = value
        item.dataType = type
        return item
    }
}

/// Dựng lại phim của Live Photo khi ảnh có làm đẹp, lọc màu, để lúc chạm giữ hai phần cùng một kiểu.
final class LiveMovieRenderer {
    private struct Failure: Error {
        let reason: String
    }

    /// Các rãnh của phim gốc, đọc sẵn trước khi dựng.
    private struct Source {
        let asset: AVURLAsset
        let video: AVAssetTrack
        let audio: AVAssetTrack?
        let audioFormat: CMFormatDescription?
        let size: CGSize
        /// Phải xoay bao nhiêu độ theo chiều kim đồng hồ để phim đứng thẳng.
        let turn: Int
        let bitRate: Int
        let colors: Colors
        let stillTime: CMTime
    }

    /// Hệ màu của phim: giữ như phim gốc, vì lúc dựng không đổi không gian màu.
    private struct Colors {
        var primaries = AVVideoColorPrimaries_ITU_R_709_2
        var transfer = AVVideoTransferFunction_ITU_R_709_2
        var matrix = AVVideoYCbCrMatrix_ITU_R_709_2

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
                let hlg = AVVideoTransferFunction_ITU_R_2100_HLG
                if value(kCMFormatDescriptionExtension_TransferFunction) == hlg { transfer = hlg }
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

    /// Làm lần lượt từng phim, để chụp liên tục cũng không tràn bộ nhớ.
    private let queue = DispatchQueue(label: "dualcam.live", qos: .userInitiated)
    private let context = FrameProcessor.makeContext()

    /// `turn`: phải xoay thêm bao nhiêu độ vì đang cầm máy ngang. Trả về nil nếu hỏng (ảnh vẫn lưu được như ảnh thường).
    func render(_ movie: LiveMovie, settings: RenderSettings, turn: Int, identifier: String) async -> URL? {
        let started = Date()
        do {
            let source = try await Self.open(movie, turn: turn)
            let url: URL = try await withCheckedThrowingContinuation { continuation in
                queue.async { continuation.resume(with: Result { try self.write(source, settings: settings, identifier: identifier) }) }
            }
            Log.camera.notice("dung lai phim live: \(Int(source.size.width))x\(Int(source.size.height)) xoay=\(source.turn) \(Int(Date().timeIntervalSince(started) * 1000)) ms")
            return url
        } catch {
            Log.camera.error("khong dung lai duoc phim live: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    private static func open(_ movie: LiveMovie, turn: Int) async throws -> Source {
        let asset = AVURLAsset(url: movie.url)
        guard let video = try await asset.loadTracks(withMediaType: .video).first else { throw Failure(reason: "khong co hinh") }
        let (size, transform, rate, formats) = try await video.load(.naturalSize, .preferredTransform, .estimatedDataRate,
                                                                    .formatDescriptions)
        let audio = try await asset.loadTracks(withMediaType: .audio).first
        let audioFormat = try await audio?.load(.formatDescriptions).first
        let duration = try await asset.load(.duration)
        let own = Int((atan2(transform.b, transform.a) * 180 / .pi).rounded())
        let total = ((own + turn) % 360 + 360) % 360
        let sideways = total == 90 || total == 270
        let inside = movie.stillTime.isNumeric && movie.stillTime >= .zero && movie.stillTime < duration
        return Source(asset: asset, video: video, audio: audioFormat == nil ? nil : audio, audioFormat: audioFormat,
                      // Bộ nén chỉ nhận cỡ chẵn.
                      size: CGSize(width: ((sideways ? size.height : size.width) / 2).rounded(.down) * 2,
                                   height: ((sideways ? size.width : size.height) / 2).rounded(.down) * 2),
                      turn: total,
                      bitRate: Int(min(max(rate * 1.3, 8_000_000), 40_000_000)),
                      colors: Colors(formats.first),
                      stillTime: inside ? movie.stillTime : CMTimeMultiplyByRatio(duration, multiplier: 1, divisor: 2))
    }

    /// Bộ ghi đã mở sẵn, chờ đưa hình vào.
    private struct Sink {
        let writer: AVAssetWriter
        let video: AVAssetWriterInput
        let pixels: AVAssetWriterInputPixelBufferAdaptor
        let audio: AVAssetWriterInput?
        let still: AVAssetWriterInputMetadataAdaptor
    }

    private static func makeSink(_ source: Source, codec: AVVideoCodecType, identifier: String) throws -> Sink {
        let url = LiveMovie.temporaryURL()
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        writer.metadata = [LivePhotoPair.contentItem(identifier)]

        let width = Int(source.size.width), height = Int(source.size.height)
        let settings: [String: Any] = [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: source.colors.primaries,
                AVVideoTransferFunctionKey: source.colors.transfer,
                AVVideoYCbCrMatrixKey: source.colors.matrix
            ],
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: source.bitRate]
        ]
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else { throw Failure(reason: "khong nen duoc \(codec.rawValue)") }
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let pixels = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: MovieRecorder.cameraPixelFormat,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ])

        let spec: [CFString: Any] = [
            kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier: "mdta/" + LivePhotoPair.stillKey,
            kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType: kCMMetadataBaseDataType_SInt8
        ]
        var format: CMFormatDescription?
        CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
            allocator: kCFAllocatorDefault, metadataType: kCMMetadataFormatType_Boxed,
            metadataSpecifications: [spec] as CFArray, formatDescriptionOut: &format)
        guard let format else { throw Failure(reason: "khong tao duoc moc thoi gian") }
        let still = AVAssetWriterInputMetadataAdaptor(
            assetWriterInput: AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: format))

        // Tiếng chép nguyên, không nén lại.
        let audio = source.audioFormat.map { AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: $0) }
        for input in [video, audio, still.assetWriterInput].compactMap({ $0 }) {
            guard writer.canAdd(input) else { throw Failure(reason: "khong gan duoc \(input.mediaType.rawValue)") }
            writer.add(input)
        }
        guard writer.startWriting() else {
            try? FileManager.default.removeItem(at: url)
            throw writer.error ?? Failure(reason: "khong mo duoc file")
        }
        return Sink(writer: writer, video: video, pixels: pixels, audio: audio, still: still)
    }

    private func write(_ source: Source, settings: RenderSettings, identifier: String) throws -> URL {
        var opened: Sink?
        var problem: Error = Failure(reason: "khong co bo nen")
        for codec in MovieRecorder.codecs where opened == nil {
            do { opened = try Self.makeSink(source, codec: codec, identifier: identifier) } catch { problem = error }
        }
        guard let sink = opened else { throw problem }
        let writer = sink.writer
        var finished = false
        defer {
            if !finished {
                if writer.status == .writing { writer.cancelWriting() }
                try? FileManager.default.removeItem(at: writer.outputURL)
            }
        }

        let reader = try AVAssetReader(asset: source.asset)
        let frames = AVAssetReaderTrackOutput(track: source.video, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: MovieRecorder.cameraPixelFormat,
            kCVPixelBufferMetalCompatibilityKey as String: true
        ])
        frames.alwaysCopiesSampleData = false
        guard reader.canAdd(frames) else { throw Failure(reason: "khong doc duoc hinh") }
        reader.add(frames)
        var sound: AVAssetReaderTrackOutput?
        if let track = source.audio {
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            guard reader.canAdd(output) else { throw Failure(reason: "khong doc duoc tieng") }
            reader.add(output)
            sound = output
        }
        guard reader.startReading() else { throw reader.error ?? Failure(reason: "khong doc duoc phim") }

        writer.startSession(atSourceTime: .zero)
        let moment = AVTimedMetadataGroup(items: [LivePhotoPair.stillItem()],
                                          timeRange: CMTimeRange(start: source.stillTime, duration: CMTime(value: 1, timescale: 30)))
        guard sink.still.append(moment) else { throw writer.error ?? Failure(reason: "khong ghi duoc moc thoi gian") }
        sink.still.assetWriterInput.markAsFinished()

        let group = DispatchGroup()
        let painter = Painter(context: context, settings: settings, source: source)
        Self.pump(sink.video, group: group) {
            guard let sample = frames.copyNextSampleBuffer() else { return false }
            guard let picture = CMSampleBufferGetImageBuffer(sample) else { return true }
            guard let pool = sink.pixels.pixelBufferPool, let drawn = painter.draw(picture, pool: pool) else { return false }
            return sink.pixels.append(drawn, withPresentationTime: CMSampleBufferGetPresentationTimeStamp(sample))
        }
        if let input = sink.audio, let sound {
            Self.pump(input, group: group) {
                guard let sample = sound.copyNextSampleBuffer() else { return false }
                return input.append(sample)
            }
        }
        guard group.wait(timeout: .now() + 60) == .success else {
            reader.cancelReading()
            throw writer.error ?? Failure(reason: "dung phim qua lau")
        }
        guard reader.status == .completed, writer.status == .writing, painter.count > 0 else {
            throw reader.error ?? writer.error ?? Failure(reason: "doc do dang, \(painter.count) khung")
        }
        let closed = DispatchSemaphore(value: 0)
        writer.finishWriting { closed.signal() }
        closed.wait()
        guard writer.status == .completed else { throw writer.error ?? Failure(reason: "khong dong duoc file") }
        finished = true
        return writer.outputURL
    }

    /// Đưa dữ liệu vào một rãnh mỗi khi bộ ghi sẵn sàng, tới khi `step` trả về false.
    private static func pump(_ input: AVAssetWriterInput, group: DispatchGroup, step: @escaping () -> Bool) {
        group.enter()
        let done = Locked(false)
        input.requestMediaDataWhenReady(on: DispatchQueue(label: "dualcam.live.\(input.mediaType.rawValue)")) {
            while !done.get(), input.isReadyForMoreMediaData {
                guard !autoreleasepool(invoking: step) else { continue }
                done.set(true)
                input.markAsFinished()
                group.leave()
            }
        }
    }

    /// Vẽ từng khung: xoay đứng, làm đẹp, lọc màu như ảnh.
    private final class Painter {
        private let context: CIContext
        private let settings: RenderSettings
        private let source: Source
        private let beauty = BeautyFilter()
        private let tracker = FaceTracker()
        private var faces: [DetectedFace] = []
        private(set) var count = 0

        init(context: CIContext, settings: RenderSettings, source: Source) {
            self.context = context
            self.settings = settings
            self.source = source
        }

        func draw(_ frame: CVPixelBuffer, pool: CVPixelBufferPool) -> CVPixelBuffer? {
            var made: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &made)
            guard let buffer = made else { return nil }
            source.colors.tag(buffer)

            let image = PhotoComposer.turned(CIImage(cvPixelBuffer: frame), by: source.turn)
            let params = settings.beauty(for: .back)
            // Mặt đổi chậm so với 30 hình/giây: tìm cách một khung là đủ.
            if params.isActive, count % 2 == 0 { faces = tracker.update(with: find(in: image)) }
            let result = ColorFilterRenderer.apply(settings.colorFilter,
                                                   to: beauty.apply(to: image, faces: faces, params: params))
            let destination = CIRenderDestination(pixelBuffer: buffer)
            destination.colorSpace = nil
            let area = CGRect(origin: .zero, size: source.size)
            guard let task = try? context.startTask(toRender: result.cropped(to: area), to: destination),
                  (try? task.waitUntilCompleted()) != nil else { return nil }
            count += 1
            return buffer
        }

        private func find(in image: CIImage) -> [DetectedFace] {
            let scale = min(1, 960 / max(image.extent.width, image.extent.height))
            let small = scale < 1 ? FrameProcessor.shrink(image, by: scale, best: false) : image
            guard let picture = context.createCGImage(small, from: small.extent) else { return [] }
            return FaceDetector.faces(in: picture)
        }
    }
}

// MARK: - Xem và chia sẻ trong app

enum LivePhotoLoader {
    /// nil nếu mục này là ảnh thường hoặc video.
    @MainActor
    static func load(_ item: CaptureItem, from store: CaptureStore) async -> PHLivePhoto? {
        guard let movie = store.movieURL(for: item) else { return nil }
        return await load(photo: store.url(for: item), movie: movie)
    }

    /// Mở cặp file thành Live Photo. nil nếu hai file không ghép được với nhau.
    @MainActor
    static func load(photo: URL, movie: URL, size: CGSize = CGSize(width: 1320, height: 1760)) async -> PHLivePhoto? {
        await withCheckedContinuation { continuation in
            let answered = Locked(false)
            PHLivePhoto.request(withResourceFileURLs: [photo, movie], placeholderImage: nil, targetSize: size,
                                contentMode: .aspectFit) { live, info in
                // iOS có thể đưa bản mờ trước rồi mới tới bản đủ nét.
                if live != nil, (info[PHLivePhotoInfoIsDegradedKey] as? NSNumber)?.boolValue == true { return }
                var first = false
                answered.mutate { first = !$0; $0 = true }
                guard first else { return }
                if live == nil { Log.save.error("khong mo duoc live photo: \(String(describing: info), privacy: .public)") }
                continuation.resume(returning: live)
            }
        }
    }
}

/// Khung xem Live Photo của iOS: chạm giữ để xem chuyển động, mở ra thì chạy nhẹ một nhịp như app Ảnh.
struct LivePhotoPlayer: UIViewRepresentable {
    let photo: PHLivePhoto
    let isActive: Bool

    func makeUIView(context: Context) -> PHLivePhotoView {
        let view = PHLivePhotoView()
        view.contentMode = .scaleAspectFit
        return view
    }

    func updateUIView(_ view: PHLivePhotoView, context: Context) {
        let isNew = view.livePhoto !== photo
        if isNew { view.livePhoto = photo }
        if isActive, isNew || !context.coordinator.wasActive {
            view.startPlayback(with: .hint)
        } else if !isActive {
            view.stopPlayback()
        }
        context.coordinator.wasActive = isActive
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var wasActive = false
    }
}

struct ShareBatch: Identifiable {
    let id = UUID()
    let items: [Any]
}

/// Bảng chia sẻ của iOS cho Live Photo (`ShareLink` chỉ gửi được phần ảnh).
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
