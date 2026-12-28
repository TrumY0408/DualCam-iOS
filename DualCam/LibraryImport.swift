import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Lấy ảnh, video có sẵn trong Thư viện vào DualCam để làm đẹp, cắt. iOS chỉ đưa cho app đúng những mục người dùng chọn,
/// nên không cần quyền xem Thư viện. App giữ bản sao riêng, bản trong Thư viện không bị đụng tới.
@MainActor
final class LibraryImport: ObservableObject {
    /// Chọn nhiều hơn thì các mục cũ trong màn xem lại (30 mục) bị đẩy ra hết.
    static let limit = 10

    /// Đang lấy mục nào; nil = không lấy gì. Ảnh, video nằm trên iCloud thì phải tải về, có khi mất vài phút.
    @Published private(set) var current: Step?
    private var stopped = false

    struct Step {
        let number: Int
        let count: Int
        let progress: Progress
    }

    /// `failed`: số mục không lấy được, không tính các mục bỏ dở vì bấm Dừng.
    func fetch(_ picks: [PhotosPickerItem], into store: CaptureStore) async -> (added: [CaptureItem], failed: Int) {
        stopped = false
        defer { current = nil }
        var added: [CaptureItem] = [], failed = 0
        // Màn xem lại xếp mục mới thêm lên đầu: thêm ngược để giữ đúng thứ tự đã chọn.
        for (index, pick) in picks.reversed().enumerated() where !stopped {
            let kind = Self.kind(of: pick.supportedContentTypes)
            let url: URL? = await withCheckedContinuation { continuation in
                let progress: Progress
                switch kind {
                case .photo: progress = pick.loadTransferable(type: PickedPhoto.self) { continuation.resume(returning: Self.file($0)?.url) }
                case .video: progress = pick.loadTransferable(type: PickedMovie.self) { continuation.resume(returning: Self.file($0)?.url) }
                }
                current = Step(number: index + 1, count: picks.count, progress: progress)
            }
            if let url, !stopped, let item = store.add(movingFrom: url, kind: kind, assetID: "", label: "Từ Thư viện") {
                added.append(item)
            } else {
                if let url { try? FileManager.default.removeItem(at: url) }
                if !stopped { failed += 1 }
            }
        }
        Log.save.notice("lay tu Thu vien: chon \(picks.count), duoc \(added.count), hong \(failed), dung=\(self.stopped)")
        return (added, failed)
    }

    func stop() {
        stopped = true
        current?.progress.cancel()
    }

    /// Live Photo có cả ảnh lẫn phim: lấy phần ảnh.
    nonisolated static func kind(of types: [UTType]) -> CaptureItem.Kind {
        let isPhoto = types.contains { $0.conforms(to: .image) || $0.conforms(to: .livePhoto) }
        return !isPhoto && types.contains { $0.conforms(to: .movie) } ? .video : .photo
    }

    nonisolated private static func file<File>(_ result: Result<File?, Error>) -> File? {
        do {
            return try result.get()
        } catch {
            Log.save.error("khong lay duoc tu Thu vien: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// iOS xoá file của nó ngay sau khi đưa, nên phải chép lại (iPhone chia sẻ dữ liệu, chép gần như tức thì).
    nonisolated fileprivate static func copy(_ file: URL) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Nhap-\(UUID().uuidString)").appendingPathExtension(file.pathExtension)
        try FileManager.default.copyItem(at: file, to: url)
        return url
    }
}

private struct PickedPhoto: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { PickedPhoto(url: try LibraryImport.copy($0.file)) }
    }
}

private struct PickedMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { PickedMovie(url: try LibraryImport.copy($0.file)) }
    }
}

/// Báo đang lấy tới đâu, đặt đè lên màn xem lại.
struct LibraryImportCard: View {
    let step: LibraryImport.Step
    let onStop: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Text(step.count > 1 ? "Đang lấy từ Thư viện \(step.number)/\(step.count)" : "Đang lấy từ Thư viện")
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
            ProgressView(step.progress)
                .labelsHidden()
                .tint(Color.yellow)
            Button("Dừng", action: onStop)
                .font(.subheadline.weight(.semibold))
                .frame(minWidth: 80, minHeight: 44)
        }
        .foregroundStyle(Color.white)
        .padding(18)
        .frame(width: 260)
        .background(Color.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Color.white.opacity(0.15)))
    }
}
