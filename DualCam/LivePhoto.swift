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
    /// Làm lần lượt từng phim, để chụp liên tục cũng không tràn bộ nhớ.
    private let queue = DispatchQueue(label: "dualcam.live", qos: .userInitiated)
    private let context = FrameProcessor.makeContext()

    /// `turn`: phải xoay thêm bao nhiêu độ vì đang cầm máy ngang. Trả về nil nếu hỏng (ảnh vẫn lưu được như ảnh thường).
    func render(_ movie: LiveMovie, settings: RenderSettings, turn: Int, identifier: String) async -> URL? {
        let started = Date()
        do {
            let source = try await MovieRewriter.open(movie.url, turn: turn)
            let inside = movie.stillTime.isNumeric && movie.stillTime >= .zero && movie.stillTime < source.duration
            let tag = MovieRewriter.LiveTag(
                identifier: identifier,
                stillTime: inside ? movie.stillTime : CMTimeMultiplyByRatio(source.duration, multiplier: 1, divisor: 2))
            // Mặt đổi chậm so với 30 hình/giây: tìm khoảng 15 lần mỗi giây là đủ.
            let painter = BeautyPainter(context: context, params: settings.beauty(for: .back), filter: settings.colorFilter,
                                        natural: false, interval: 0.06)
            let rewriter = MovieRewriter(context: context)
            let url = LiveMovie.temporaryURL()
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async {
                    continuation.resume(with: Result {
                        try rewriter.write(source, to: url, live: tag, paint: { painter.paint($0, at: $1) })
                    })
                }
            }
            Log.camera.notice("dung lai phim live: \(Int(source.size.width))x\(Int(source.size.height)) xoay=\(source.turn) \(Int(Date().timeIntervalSince(started) * 1000)) ms")
            return url
        } catch {
            Log.camera.error("khong dung lai duoc phim live: \(String(describing: error), privacy: .public)")
            return nil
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
