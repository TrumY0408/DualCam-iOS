import AVFoundation
import Foundation
import ImageIO
import UIKit

/// Một ảnh / video DualCam đã chụp, có bản sao trong app để xem lại, cắt, chia sẻ, xoá.
struct CaptureItem: Codable, Identifiable, Equatable {
    enum Kind: String, Codable {
        case photo
        case video
    }

    let id: UUID
    let kind: Kind
    let fileName: String
    /// Mã trong Thư viện Ảnh (nil nếu chưa lưu được vào Thư viện).
    var assetID: String?
    let date: Date
    /// Ghi chú ngắn: "Camera sau", "Camera trước", "Đã cắt".
    var label: String?
    /// Ảnh camera sau còn chờ iOS xử lý nốt: phải đưa vào Thư viện đúng loại "bản tạm" thì mới thành ảnh 24 MP.
    var isProxy: Bool?
    /// Phim đi kèm khi là Live Photo.
    var movieName: String?
}

/// Giữ bản sao 30 ảnh/video gần nhất trong thư mục của app (không sao lưu lên iCloud).
/// Bản trong Thư viện Ảnh không bị ảnh hưởng khi app dọn bớt bản sao cũ.
@MainActor
final class CaptureStore: ObservableObject {
    /// Mới nhất trước.
    @Published private(set) var items: [CaptureItem] = []

    private let folder: URL
    private let indexURL: URL
    private let maxItems = 30

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        var folder = base.appendingPathComponent("Captures", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
        self.folder = folder
        indexURL = folder.appendingPathComponent("index.json")
        load()
        #if DEBUG
        // Bài kiểm thử giao diện cần sẵn ảnh để bấm thử (máy giả lập không có camera).
        if items.isEmpty, ProcessInfo.processInfo.arguments.contains("-anh-mau") { addSamples() }
        #endif
    }

    #if DEBUG
    private func addSamples() {
        for index in 0..<18 {
            let size = CGSize(width: 270, height: 480)
            let image = UIGraphicsImageRenderer(size: size).image { context in
                UIColor(hue: CGFloat(index) / 18, saturation: 0.6, brightness: 0.8, alpha: 1).setFill()
                context.fill(CGRect(origin: .zero, size: size))
            }
            if let data = image.jpegData(compressionQuality: 0.8) { addPhoto(data: data, assetID: "") }
        }
    }
    #endif

    func url(for item: CaptureItem) -> URL {
        folder.appendingPathComponent(item.fileName)
    }

    /// Phim của Live Photo, nil nếu là ảnh thường.
    func movieURL(for item: CaptureItem) -> URL? {
        item.movieName.map { folder.appendingPathComponent($0) }
    }

    private func removeFiles(of item: CaptureItem) {
        for file in [url(for: item), movieURL(for: item)].compactMap({ $0 }) { try? FileManager.default.removeItem(at: file) }
    }

    /// `movie`: phim đi kèm của Live Photo, được chuyển vào thư mục của app.
    @discardableResult
    func addPhoto(data: Data, assetID: String?, isProxy: Bool = false, movie: URL? = nil) -> CaptureItem? {
        let id = UUID()
        let name = id.uuidString + (Self.isHEIF(data) ? ".heic" : ".jpg")
        do {
            try data.write(to: folder.appendingPathComponent(name), options: .atomic)
        } catch {
            return nil
        }
        var item = CaptureItem(id: id, kind: .photo, fileName: name, assetID: assetID, date: Date(), label: nil,
                               isProxy: isProxy ? true : nil)
        if let movie {
            let movieName = id.uuidString + ".mov"
            do {
                try FileManager.default.moveItem(at: movie, to: folder.appendingPathComponent(movieName))
                item.movieName = movieName
            } catch {
                Log.save.error("khong giu duoc phim live: \(error.localizedDescription, privacy: .public)")
            }
        }
        insert(item)
        return item
    }

    /// File HEIC có chữ "ftyp" ở byte thứ 5 đến 8; JPEG thì không.
    private static func isHEIF(_ data: Data) -> Bool {
        data.count > 12 && data.dropFirst(4).prefix(4).elementsEqual("ftyp".utf8)
    }

    /// Chuyển file video tạm vào thư mục của app.
    @discardableResult
    func addVideo(movingFrom source: URL, assetID: String?, label: String?) -> CaptureItem? {
        let id = UUID()
        let name = id.uuidString + ".mov"
        do {
            try FileManager.default.moveItem(at: source, to: folder.appendingPathComponent(name))
        } catch {
            Log.save.error("khong giu duoc ban sao video: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        let item = CaptureItem(id: id, kind: .video, fileName: name, assetID: assetID, date: Date(), label: label)
        insert(item)
        return item
    }

    /// Các video đang quay dở ở lần mở app trước (iOS tắt app, máy hết pin). Gọi lúc vừa mở app, trước
    /// khi quay video mới.
    static func interruptedRecordings() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: FileManager.default.temporaryDirectory,
                                                                  includingPropertiesForKeys: nil)) ?? []
        return files.filter { url in
            let name = url.deletingPathExtension().lastPathComponent
            return url.pathExtension == "mov" && name.hasPrefix(MovieRecorder.filePrefix)
                && UUID(uuidString: String(name.dropFirst(MovieRecorder.filePrefix.count))) != nil
        }
    }

    /// Nhặt lại phần xem được của các video quay dở; file hỏng thì xoá. Trả về số video cứu được.
    func recover(_ files: [URL]) async -> Int {
        var count = 0
        for url in files {
            let playable = (try? await AVURLAsset(url: url).load(.isPlayable)) ?? false
            let seconds = await Self.videoDuration(url) ?? 0
            if playable, seconds > 0.5, addVideo(movingFrom: url, assetID: nil, label: "Khôi phục") != nil {
                Log.save.notice("khoi phuc video quay do: \(seconds) giay")
                count += 1
            } else {
                try? FileManager.default.removeItem(at: url)
            }
        }
        return count
    }

    /// Các mục chưa vào được Thư viện Ảnh, cũ nhất trước.
    var unsaved: [CaptureItem] { items.filter { $0.assetID == nil }.reversed() }

    /// Ghi nhận mục đã vào Thư viện Ảnh.
    func markSaved(_ id: UUID, assetID: String) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].assetID = assetID
        save()
    }

    func remove(_ gone: [CaptureItem]) {
        gone.forEach(removeFiles)
        let ids = Set(gone.map(\.id))
        items.removeAll { ids.contains($0.id) }
        save()
    }

    /// Ảnh thu nhỏ của mục mới nhất (cho nút góc dưới-trái).
    func latestThumbnail() async -> UIImage? {
        guard let item = items.first else { return nil }
        return await Self.thumbnail(for: item, url: url(for: item))
    }

    /// `width`: bề ngang ảnh thu nhỏ (điểm ảnh), vừa phủ kín khung dọc 9:16.
    static func thumbnail(for item: CaptureItem, url: URL, width: CGFloat = 135) async -> UIImage? {
        let size = CGSize(width: width, height: (width * 16 / 9).rounded())
        switch item.kind {
        case .photo:
            return await Task.detached { Self.photoThumbnail(url, covering: size) }.value
        case .video:
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = size
            guard let result = try? await generator.image(at: .zero) else { return nil }
            return UIImage(cgImage: result.image)
        }
    }

    /// Đọc thẳng bản nhỏ từ file, không mở cả ảnh hàng chục triệu điểm ảnh vào bộ nhớ.
    nonisolated private static func photoThumbnail(_ url: URL, covering size: CGSize) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? CGFloat,
              let height = info[kCGImagePropertyPixelHeight] as? CGFloat, width > 0, height > 0 else { return nil }
        let scale = min(1, max(size.width / width, size.height / height))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int((max(width, height) * scale).rounded(.up))
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map { UIImage(cgImage: $0) }
    }

    /// Độ dài video (giây), nil nếu không đọc được.
    static func videoDuration(_ url: URL) async -> Double? {
        guard let duration = try? await AVURLAsset(url: url).load(.duration) else { return nil }
        return duration.isNumeric ? duration.seconds : nil
    }

    // MARK: - Lưu danh sách

    private func insert(_ item: CaptureItem) {
        items.insert(item, at: 0)
        // Chỉ dọn mục đã có trong Thư viện Ảnh; mục chưa lưu được thì giữ lại để lưu sau.
        while items.count > maxItems, let index = items.lastIndex(where: { $0.assetID != nil }) {
            removeFiles(of: items.remove(at: index))
        }
        save()
    }

    private func load() {
        guard let data = try? Data(contentsOf: indexURL),
              let saved = try? JSONDecoder().decode([CaptureItem].self, from: data) else { return }
        items = saved.filter { FileManager.default.fileExists(atPath: url(for: $0).path) }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(items) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }
}
