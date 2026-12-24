import Foundation
import Photos
import UIKit

/// Lưu ảnh / video vào Thư viện Ảnh. Lưu chỉ cần quyền "thêm"; quyền đọc/ghi chỉ được hỏi khi
/// người dùng bấm Xoá trong app (để xoá đúng ảnh/video DualCam đã lưu).
enum PhotoLibrary {
    enum SaveResult {
        /// Mã của ảnh/video trong Thư viện ("" nếu hệ thống không trả về mã).
        case saved(String)
        /// Người dùng chưa cho phép DualCam thêm vào Ảnh.
        case denied
        case failed(String)

        var assetID: String? {
            if case .saved(let id) = self { return id }
            return nil
        }
    }

    /// Đã được phép thêm ảnh chưa (không hỏi).
    static var canAdd: Bool {
        let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        return status == .authorized || status == .limited
    }

    /// Hỏi quyền nếu chưa hỏi bao giờ.
    static func ensureAddAccess() async -> Bool {
        if PHPhotoLibrary.authorizationStatus(for: .addOnly) == .notDetermined {
            _ = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        }
        return canAdd
    }

    /// Chép một file ảnh / video vào Thư viện (file gốc giữ lại để xem lại trong app).
    /// `isProxy`: ảnh camera sau mà iOS còn xử lý nốt trong Thư viện (như app Camera).
    /// `movie`: phim đi kèm, để ảnh vào Thư viện thành Live Photo.
    static func save(_ url: URL, kind: CaptureItem.Kind, isProxy: Bool = false, movie: URL? = nil) async -> SaveResult {
        guard await ensureAddAccess() else {
            let status = PHPhotoLibrary.authorizationStatus(for: .addOnly).rawValue
            Log.save.error("chua co quyen them vao Anh: status=\(status)")
            return .denied
        }
        // Video dài nặng nhiều GB: nhân bản file (iPhone chia sẻ dữ liệu, không tốn thêm chỗ) rồi để Ảnh lấy
        // luôn bản đó, khỏi phải chép lại từ đầu.
        if kind == .video {
            let twin = FileManager.default.temporaryDirectory
                .appendingPathComponent("Anh-\(UUID().uuidString)").appendingPathExtension(url.pathExtension)
            defer { try? FileManager.default.removeItem(at: twin) }
            if (try? FileManager.default.copyItem(at: url, to: twin)) != nil {
                let result = await add(twin, kind: kind, move: true)
                if case .saved = result { return result }
            }
        }
        // Không nhận bản tạm (để quá lâu chẳng hạn) thì lưu như ảnh thường, vẫn xem được. Không nhận phim đi kèm
        // thì lưu riêng ảnh.
        let pairs: [URL?] = movie.map { [$0, nil] } ?? [nil]
        for proxy in isProxy ? [true, false] : [false] {
            for pair in pairs where proxy || pair != nil {
                let result = await add(url, kind: kind, move: false, isProxy: proxy, movie: pair)
                if case .saved = result { return result }
            }
        }
        return await add(url, kind: kind, move: false)
    }

    private static func add(_ url: URL, kind: CaptureItem.Kind, move: Bool, isProxy: Bool = false,
                            movie: URL? = nil) async -> SaveResult {
        let identifier = Locked<String?>(nil)
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let options = PHAssetResourceCreationOptions()
                options.shouldMoveFile = move
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: isProxy ? .photoProxy : kind == .photo ? .photo : .video, fileURL: url, options: options)
                if let movie { request.addResource(with: .pairedVideo, fileURL: movie, options: options) }
                identifier.set(request.placeholderForCreatedAsset?.localIdentifier)
            }
            Log.save.notice("da luu \(kind.rawValue, privacy: .public) vao Anh, chuyen=\(move) ban tam=\(isProxy) live=\(movie != nil)")
            return .saved(identifier.get() ?? "")
        } catch {
            let detail = error as NSError
            Log.save.error("luu \(kind.rawValue, privacy: .public) hong, chuyen=\(move) ban tam=\(isProxy) live=\(movie != nil): \(detail.domain, privacy: .public) \(detail.code) \(detail.localizedDescription, privacy: .public)")
            return .failed("\(detail.domain) \(detail.code)")
        }
    }

    /// Xoá ảnh/video trong Thư viện (iOS hỏi xác nhận). false nếu chưa có quyền, người dùng huỷ, hoặc lỗi.
    static func deleteAssets(_ identifiers: [String]) async -> Bool {
        let ids = identifiers.filter { !$0.isEmpty }
        guard !ids.isEmpty else { return false }
        var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined {
            status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        guard status == .authorized || status == .limited else { return false }
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        guard assets.count > 0 else { return false }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(assets)
            }
            return true
        } catch {
            return false
        }
    }
}

/// Xin iOS cho app chạy thêm một lúc sau khi bị chuyển xuống nền, để đóng file và lưu cho xong.
@MainActor
final class BackgroundTime {
    private var id = UIBackgroundTaskIdentifier.invalid

    init(_ name: String) {
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
