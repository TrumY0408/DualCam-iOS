import AVFoundation
import AVKit
import Photos
import PhotosUI
import SwiftUI
import UIKit

/// Xem lại ảnh / video vừa chụp ngay trong app. Mở ra là các ô nhỏ, mới nhất trước; chạm một ô để xem to,
/// vuốt qua lại, phát video, cắt video, làm đẹp, chia sẻ, xoá. Giữ một ô để tích chọn nhiều mục rồi chia sẻ hoặc xoá
/// cùng lúc. Nút Thêm lấy ảnh, video có sẵn trong Thư viện vào để làm đẹp, cắt.
struct GalleryView: View {
    @ObservedObject var store: CaptureStore
    var onClose: () -> Void

    /// Mục đang xem to, nil = đang ở màn hình ô.
    @State private var selection: UUID?
    /// Các mục đã tích, nil = không ở chế độ chọn.
    @State private var picked: Set<UUID>?
    @State private var askDelete = false
    @State private var trimTarget: CaptureItem?
    @State private var beautyTarget: CaptureItem?
    @StateObject private var library = LibraryImport()
    @State private var choosing = false
    /// Các mục vừa chọn trong Thư viện.
    @State private var chosen: [PhotosPickerItem] = []
    /// Các mục có Live Photo đang mở bảng chia sẻ.
    @State private var sharing: ShareBatch?
    @State private var message: String?
    @State private var messageTask: Task<Void, Never>?

    private var current: CaptureItem? {
        store.items.first { $0.id == selection }
    }

    private var pickedItems: [CaptureItem] {
        store.items.filter { picked?.contains($0.id) == true }
    }

    /// Nút Xoá đang nhắm tới: mục đang xem to, hoặc các mục đã tích.
    private var deleteTargets: [CaptureItem] {
        current.map { [$0] } ?? pickedItems
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 0) {
                if picked == nil { gridHeader } else { pickHeader }
                if store.items.isEmpty {
                    Spacer()
                    Text("Chưa có ảnh hoặc video nào.\nBấm Thêm để lấy từ Thư viện.")
                        .multilineTextAlignment(.center)
                        .foregroundStyle(Color.white.opacity(0.7))
                    Spacer()
                } else {
                    GalleryGrid(store: store, picked: picked, onTap: tap, onHold: hold)
                }
                if picked != nil { pickBar }
            }
            // Giữ nguyên bên dưới khi xem to, để quay lại đúng chỗ đang cuộn.
            .accessibilityHidden(selection != nil)

            if selection != nil {
                viewer
                    .transition(.opacity)
            }

            if let step = library.current {
                Color.black.opacity(0.4).ignoresSafeArea()
                LibraryImportCard(step: step) { library.stop() }
            }

            if let message {
                VStack {
                    Text(message)
                        .font(.subheadline.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color.black.opacity(0.75), in: Capsule())
                        .padding(.top, 70)
                        .padding(.horizontal, 20)
                    Spacer()
                }
                .allowsHitTesting(false)
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(true)
        .onAppear {
            // Phát tiếng qua loa ngoài (camera đã tạm tắt khi mở màn hình này).
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try? AVAudioSession.sharedInstance().setActive(true)
        }
        .confirmationDialog(deleteTargets.count > 1 ? "Xoá \(deleteTargets.count) mục?" : "Xoá mục này?",
                            isPresented: $askDelete, titleVisibility: .visible) {
            let targets = deleteTargets
            if targets.contains(where: { $0.assetID?.isEmpty == false }) {
                Button("Xoá khỏi Thư viện Ảnh và DualCam", role: .destructive) {
                    delete(targets, fromPhotos: true)
                }
                Button("Chỉ xoá khỏi DualCam") {
                    delete(targets, fromPhotos: false)
                }
            } else {
                Button("Xoá khỏi DualCam", role: .destructive) {
                    delete(targets, fromPhotos: false)
                }
            }
            Button("Huỷ", role: .cancel) {}
        } message: {
            // Mục chưa vào Thư viện thì bản trong DualCam là bản duy nhất.
            let only = deleteTargets.filter { $0.assetID == nil }.count
            if only > 0 { Text("\(only) mục chưa vào Thư viện Ảnh, xoá là mất hẳn.") }
        }
        .sheet(item: $sharing) { ShareSheet(items: $0.items).presentationDetents([.medium, .large]) }
        .sheet(item: $trimTarget) { item in
            TrimView(url: store.url(for: item)) { trimmedURL, start in
                keep(trimmedURL, kind: .video, label: "Đã cắt", areas: BeautyArea.trimmed(item.beautyAreas ?? [], from: start), name: "đoạn cắt")
            }
        }
        .sheet(item: $beautyTarget) { item in
            BeautifyView(url: store.url(for: item), kind: item.kind, areas: item.beautyAreas ?? [], note: beautyNote(item)) { editedURL in
                keep(editedURL, kind: item.kind, label: "Đã làm đẹp", areas: item.beautyAreas ?? [],
                     name: item.kind == .photo ? "ảnh đã làm đẹp" : "video đã làm đẹp")
            }
        }
        .photosPicker(isPresented: $choosing, selection: $chosen, maxSelectionCount: LibraryImport.limit, selectionBehavior: .ordered,
                      matching: .any(of: [.images, .videos]), preferredItemEncoding: .current)
        .onChange(of: chosen) { _, picks in
            guard !picks.isEmpty else { return }
            chosen = []
            bring(picks)
        }
    }

    // MARK: - Màn hình ô

    private var gridHeader: some View {
        HStack {
            RoundButton(icon: "xmark", label: "Đóng", action: onClose)
                .frame(width: 100, alignment: .leading)
            Spacer(minLength: 0)
            VStack(spacing: 1) {
                Text("Ảnh và video")
                    .font(.headline)
                Text("\(store.items.count) mục")
                    .font(.footnote.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(Color.white.opacity(0.7))
            }
            Spacer(minLength: 0)
            Button {
                choosing = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "photo.badge.plus")
                    Text("Thêm")
                }
                .font(.system(size: 15, weight: .semibold))
                .fixedSize()
                .padding(.horizontal, 12)
                .frame(height: 44)
                .background(Capsule().fill(Color.white.opacity(0.16)))
            }
            .buttonStyle(.plain)
            .disabled(library.current != nil)
            .accessibilityLabel("Thêm từ Thư viện")
            .frame(width: 100, alignment: .trailing)
        }
        .foregroundStyle(Color.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    /// Thanh trên khi đang chọn nhiều mục.
    private var pickHeader: some View {
        let count = pickedItems.count
        let all = count == store.items.count
        return HStack {
            Button {
                withAnimation(.easeOut(duration: 0.18)) { picked = nil }
            } label: {
                Text("Huỷ").frame(width: 90, height: 44, alignment: .leading).contentShape(Rectangle())
            }
            Spacer()
            Text(count == 0 ? "Chọn mục" : "Đã chọn \(count)")
                .font(.headline)
                .monospacedDigit()
            Spacer()
            Button {
                picked = all ? [] : Set(store.items.map(\.id))
            } label: {
                Text(all ? "Bỏ chọn" : "Chọn hết").frame(width: 90, height: 44, alignment: .trailing).contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private var pickBar: some View {
        HStack(spacing: 0) {
            shareButton(pickedItems)
            Button {
                askDelete = true
            } label: {
                ToolLabel(icon: "trash", title: "Xoá", tint: Color.red)
            }
        }
        .buttonStyle(.plain)
        .padding(.vertical, 8)
        .opacity(pickedItems.isEmpty ? 0.35 : 1)
        .disabled(pickedItems.isEmpty)
    }

    /// Chạm một ô: xem to, hoặc tích / bỏ tích khi đang chọn.
    private func tap(_ item: CaptureItem) {
        guard var ids = picked else { return open(item) }
        if ids.remove(item.id) == nil { ids.insert(item.id) }
        picked = ids
    }

    /// Giữ một ô: bắt đầu chọn, tích luôn ô đó.
    private func hold(_ item: CaptureItem) {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        guard picked == nil else { return tap(item) }
        withAnimation(.easeOut(duration: 0.18)) { picked = [item.id] }
    }

    private func open(_ item: CaptureItem) {
        withAnimation(.easeOut(duration: 0.18)) { selection = item.id }
    }

    private func backToGrid() {
        withAnimation(.easeOut(duration: 0.18)) { selection = nil }
    }

    // MARK: - Xem to

    private var viewer: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            TabView(selection: $selection) {
                ForEach(store.items) { item in
                    // Đang làm đẹp thì dừng phát video bên dưới.
                    GalleryPage(item: item, store: store, isActive: selection == item.id && beautyTarget == nil)
                        .tag(Optional(item.id))
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea(edges: .bottom)

            VStack(spacing: 0) {
                header
                Spacer(minLength: 0)
                toolbar
            }
        }
    }

    private var header: some View {
        HStack {
            RoundButton(icon: "square.grid.3x3.fill", label: "Xem tất cả", action: backToGrid)
                .frame(width: 60, alignment: .leading)
            Spacer()
            if let item = current {
                VStack(spacing: 2) {
                    Text(item.date.formatted(date: .abbreviated, time: .shortened))
                        .font(.subheadline.weight(.semibold))
                    if let label = item.label {
                        Text(label)
                            .font(.caption)
                            .foregroundStyle(Color.yellow)
                    }
                }
            }
            Spacer()
            Text(counterText)
                .font(.footnote.weight(.semibold))
                .monospacedDigit()
                .frame(width: 60, alignment: .trailing)
        }
        .foregroundStyle(Color.white)
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    private var counterText: String {
        guard let item = current, let index = store.items.firstIndex(of: item) else { return "" }
        return "\(index + 1)/\(store.items.count)"
    }

    private var toolbar: some View {
        HStack(spacing: 0) {
            if let item = current {
                shareButton([item])
                if item.kind == .video {
                    Button {
                        trimTarget = item
                    } label: {
                        ToolLabel(icon: "scissors", title: "Cắt")
                    }
                }
                Button {
                    beautyTarget = item
                } label: {
                    ToolLabel(icon: "sparkles", title: "Làm đẹp")
                }
                Button {
                    if let url = URL(string: "photos-redirect://") {
                        UIApplication.shared.open(url)
                    }
                } label: {
                    ToolLabel(icon: "photo.on.rectangle", title: "Thư viện")
                }
                Button {
                    askDelete = true
                } label: {
                    ToolLabel(icon: "trash", title: "Xoá", tint: Color.red)
                }
            }
        }
        .buttonStyle(.plain)
        .padding(.vertical, 10)
        .background(Capsule().fill(Color.black.opacity(0.55)))
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    // MARK: - Hành động

    /// `ShareLink` chỉ gửi được phần ảnh của Live Photo, nên có Live Photo thì mở bảng chia sẻ kiểu UIKit.
    @ViewBuilder
    private func shareButton(_ items: [CaptureItem]) -> some View {
        let label = ToolLabel(icon: "square.and.arrow.up", title: "Chia sẻ")
        if items.contains(where: { $0.movieName != nil }) {
            Button {
                Task { @MainActor in
                    var parts: [Any] = []
                    for item in items {
                        if let live = await LivePhotoLoader.load(item, from: store) {
                            parts.append(live)
                        } else {
                            parts.append(store.url(for: item))
                        }
                    }
                    sharing = ShareBatch(items: parts)
                }
            } label: {
                label
            }
        } else {
            ShareLink(items: items.map { store.url(for: $0) }) { label }
        }
    }

    private func delete(_ items: [CaptureItem], fromPhotos: Bool) {
        Task { @MainActor in
            if fromPhotos {
                guard await PhotoLibrary.deleteAssets(items.compactMap(\.assetID)) else {
                    show("Chưa xoá: bạn đã huỷ, hoặc DualCam chưa được phép truy cập Ảnh")
                    return
                }
            }
            let index = items.first.flatMap { store.items.firstIndex(of: $0) } ?? 0
            store.remove(items)
            picked = nil
            if store.items.isEmpty {
                onClose()
                return
            }
            if selection != nil { selection = store.items[min(index, store.items.count - 1)].id }
            let done = items.count > 1 ? "Đã xoá \(items.count) mục" : "Đã xoá"
            let kept = !fromPhotos && items.contains { $0.assetID != nil }
            show(kept ? done + " khỏi DualCam (bản trong Thư viện Ảnh vẫn còn)" : done)
        }
    }

    /// Lấy các mục vừa chọn trong Thư viện vào app. Chọn một mục thì mở to luôn.
    private func bring(_ picks: [PhotosPickerItem]) {
        Task { @MainActor in
            let result = await library.fetch(picks, into: store)
            if result.failed > 0 {
                show("Không lấy được \(result.failed) mục. Nếu ảnh nằm trên iCloud, hãy kiểm tra mạng rồi thử lại")
            } else if result.added.count > 1 {
                show("Đã thêm \(result.added.count) mục. Chạm một mục rồi bấm Làm đẹp")
            }
            if picks.count == 1, let item = result.added.first, selection == nil, picked == nil { open(item) }
        }
    }

    /// Điều cần biết trước khi làm đẹp một ảnh đặc biệt.
    private func beautyNote(_ item: CaptureItem) -> String? {
        if item.isProxy == true {
            return "Bản trong DualCam của ảnh này là bản tạm. Muốn đủ nét nhất, bấm Thêm để lấy lại ảnh từ Thư viện rồi làm đẹp."
        }
        return item.movieName == nil ? nil : "Ảnh mới là ảnh thường, không còn chuyển động. Live Photo gốc vẫn giữ nguyên."
    }

    /// Giữ một ảnh, video vừa làm ra từ mục khác, rồi chép vào Thư viện. `name`: gọi nó là gì trong lời báo.
    private func keep(_ url: URL, kind: CaptureItem.Kind, label: String, areas: [BeautyArea], name: String) {
        Task { @MainActor in
            let background = BackgroundTime("edited")
            defer { background.end() }
            guard let item = store.add(movingFrom: url, kind: kind, assetID: nil, label: label, areas: areas) else {
                show("Không lưu được \(name)")
                return
            }
            selection = item.id
            switch await PhotoLibrary.save(store.url(for: item), kind: kind) {
            case .saved(let id):
                store.markSaved(item.id, assetID: id)
                show("Đã lưu \(name) vào Thư viện")
            case .denied:
                show("Đã lưu trong DualCam. Muốn vào Thư viện, hãy bật quyền Ảnh cho DualCam trong Cài đặt")
            case .failed(let reason):
                show("Đã lưu trong DualCam, chưa vào được Thư viện (\(reason))")
            }
        }
    }

    private func show(_ text: String) {
        message = text
        messageTask?.cancel()
        messageTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if !Task.isCancelled { message = nil }
        }
    }
}

private struct RoundButton: View {
    let icon: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Color.white)
                .frame(width: 44, height: 44)
                .background(Circle().fill(Color.white.opacity(0.16)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// Lưới 3 cột các ảnh / video.
private struct GalleryGrid: View {
    @ObservedObject var store: CaptureStore
    /// Các mục đã tích, nil = không ở chế độ chọn.
    let picked: Set<UUID>?
    let onTap: (CaptureItem) -> Void
    let onHold: (CaptureItem) -> Void

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 3), count: 3)

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 3) {
                ForEach(store.items) { item in
                    GalleryCell(item: item, url: store.url(for: item), ticked: picked.map { $0.contains(item.id) })
                        .accessibilityAction { onTap(item) }
                        .accessibilityAction(named: "Chọn") { onHold(item) }
                        .overlay {
                            TouchArea(onTap: { onTap(item) }, onHold: { onHold(item) })
                                .accessibilityHidden(true)
                        }
                }
            }
            .padding(.bottom, 24)
        }
    }
}

/// Chạm / giữ một ô. Dùng bộ nhận của UIKit vì `onTapGesture` đi cùng `onLongPressGesture` của SwiftUI coi
/// giữ rồi nhấc tay cũng là chạm (mở to thay vì tích). Vuốt thì khung cuộn nhận như thường.
private struct TouchArea: UIViewRepresentable {
    let onTap: () -> Void
    let onHold: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        let hold = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.held(_:)))
        hold.minimumPressDuration = 0.3
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped))
        tap.require(toFail: hold)
        view.addGestureRecognizer(hold)
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.onTap = onTap
        context.coordinator.onHold = onHold
    }

    final class Coordinator: NSObject {
        var onTap: () -> Void = {}
        var onHold: () -> Void = {}

        @objc func tapped() { onTap() }

        @objc func held(_ press: UILongPressGestureRecognizer) {
            if press.state == .began { onHold() }
        }
    }
}

/// Ảnh thu nhỏ và độ dài video đã đọc, để cuộn qua lại không phải đọc lại file.
@MainActor
private enum GalleryCache {
    static let images: NSCache<NSUUID, UIImage> = {
        let cache = NSCache<NSUUID, UIImage>()
        cache.countLimit = 60
        return cache
    }()
    static var durations: [UUID: Double] = [:]
}

/// Một ô: ảnh thu nhỏ, độ dài video, ghi chú (camera sau / trước / đã cắt), dấu chưa vào Thư viện.
private struct GalleryCell: View {
    let item: CaptureItem
    let url: URL
    /// Đã tích hay chưa, nil = không ở chế độ chọn.
    let ticked: Bool?

    @State private var image: UIImage?
    @State private var duration: Double?

    var body: some View {
        Color.white.opacity(0.08)
            .aspectRatio(3 / 4, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                }
            }
            .overlay(alignment: .bottom) { caption }
            .overlay(alignment: .topTrailing) {
                if item.assetID == nil {
                    Image(systemName: "exclamationmark.icloud.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.yellow)
                        .shadow(color: .black, radius: 2)
                        .padding(6)
                }
            }
            .overlay { if ticked == true { Color.white.opacity(0.25) } }
            .overlay(alignment: .topLeading) {
                if let ticked {
                    Image(systemName: ticked ? "checkmark.circle.fill" : "circle")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(ticked ? Color.black : Color.white, Color.yellow)
                        .font(.system(size: 24, weight: .semibold))
                        .shadow(color: .black.opacity(0.5), radius: 2)
                        .padding(6)
                }
            }
            .clipped()
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(spokenLabel)
            .accessibilityAddTraits(ticked == true ? [.isButton, .isSelected] : .isButton)
            .task(id: item.id) { await load() }
    }

    private var caption: some View {
        HStack(spacing: 4) {
            if let label = item.label {
                Text(label)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            Spacer(minLength: 0)
            if item.movieName != nil { Image(systemName: "livephoto") }
            if item.kind == .video {
                Image(systemName: "play.fill")
                    .font(.system(size: 9))
                if let duration {
                    Text(Self.clock(duration))
                        .monospacedDigit()
                }
            }
        }
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(Color.white)
        .padding(.horizontal, 6)
        .padding(.top, 14)
        .padding(.bottom, 5)
        .background(LinearGradient(colors: [.clear, .black.opacity(0.65)], startPoint: .top, endPoint: .bottom))
    }

    private var spokenLabel: String {
        var parts = [item.kind == .photo ? "Ảnh" : "Video"]
        if item.movieName != nil { parts.append("Live Photo") }
        if let label = item.label { parts.append(label) }
        parts.append(item.date.formatted(date: .abbreviated, time: .shortened))
        if item.assetID == nil { parts.append("chưa vào Thư viện Ảnh") }
        return parts.joined(separator: ", ")
    }

    private func load() async {
        let key = item.id as NSUUID
        image = GalleryCache.images.object(forKey: key)
        duration = GalleryCache.durations[item.id]
        if image == nil, let loaded = await CaptureStore.thumbnail(for: item, url: url, width: 440) {
            GalleryCache.images.setObject(loaded, forKey: key)
            image = loaded
        }
        if item.kind == .video, duration == nil, let seconds = await CaptureStore.videoDuration(url) {
            GalleryCache.durations[item.id] = seconds
            duration = seconds
        }
    }

    private static func clock(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

private struct ToolLabel: View {
    let icon: String
    let title: String
    var tint: Color = .white

    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 19, weight: .semibold))
                .frame(height: 24)
                .accessibilityHidden(true)
            Text(title)
                .font(.system(size: 11, weight: .semibold))
        }
        .foregroundStyle(tint)
        .frame(maxWidth: .infinity, minHeight: 44)
        .contentShape(Rectangle())
    }
}

/// Một trang: ảnh, hoặc trình phát video.
private struct GalleryPage: View {
    let item: CaptureItem
    let store: CaptureStore
    let isActive: Bool

    @State private var image: UIImage?
    /// Có khi là Live Photo: chạm giữ để xem chuyển động.
    @State private var live: PHLivePhoto?
    @State private var player: AVPlayer?

    private var url: URL { store.url(for: item) }

    var body: some View {
        ZStack {
            switch item.kind {
            case .photo:
                if let live {
                    LivePhotoPlayer(photo: live, isActive: isActive)
                } else if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                } else {
                    ProgressView()
                }
            case .video:
                if let player {
                    VideoPlayer(player: player)
                } else {
                    ProgressView()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: url) {
            switch item.kind {
            case .photo:
                // Vừa đủ nét cho màn hình: mở cả ảnh 48 MP tốn gần 200 MB bộ nhớ.
                image = await CaptureStore.thumbnail(for: item, url: url, width: 1320)
            case .video:
                if player == nil { player = AVPlayer(url: url) }
            }
        }
        .onChange(of: isActive) { _, active in
            if !active { player?.pause() }
        }
        .task(id: isActive) {
            // Chỉ mở phim của trang đang xem, trang bên cạnh để ảnh tĩnh cho nhẹ.
            if isActive, live == nil { live = await LivePhotoLoader.load(item, from: store) }
        }
        .onDisappear {
            player?.pause()
        }
    }
}

/// Cắt đầu / đuôi video rồi lưu thành video mới (không nén lại nên rất nhanh, giữ nguyên chất lượng).
struct TrimView: View {
    let url: URL
    /// File mới, và giây bắt đầu của nó trong video gốc.
    var onSaved: (URL, Double) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var player = AVPlayer()
    @State private var duration: Double = 0
    @State private var start: Double = 0
    @State private var end: Double = 0
    @State private var exporting = false
    @State private var errorText: String?

    private var length: Double { max(0, end - start) }

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                VideoPlayer(player: player)
                    .frame(maxHeight: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

                if duration > 0 {
                    VStack(alignment: .leading, spacing: 10) {
                        timeRow(title: "Bắt đầu", value: start)
                        Slider(value: $start, in: 0...duration, onEditingChanged: { editing in
                            if !editing {
                                if start > end - 0.5 { start = max(0, end - 0.5) }
                                seek(to: start)
                            }
                        })
                        .tint(Color.yellow)
                        timeRow(title: "Kết thúc", value: end)
                        Slider(value: $end, in: 0...duration, onEditingChanged: { editing in
                            if !editing {
                                if end < start + 0.5 { end = min(duration, start + 0.5) }
                                seek(to: max(start, end - 1.5))
                            }
                        })
                        .tint(Color.yellow)
                        Text("Độ dài sau khi cắt: \(Self.format(length))")
                            .font(.footnote)
                            .foregroundStyle(Color.secondary)
                    }
                } else {
                    ProgressView()
                }

                if let errorText {
                    Text(errorText)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Color.red)
                }
            }
            .padding()
            .navigationTitle("Cắt video")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Huỷ") {
                        player.pause()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if exporting {
                        ProgressView()
                    } else {
                        Button("Lưu") {
                            Task { await export() }
                        }
                        .disabled(duration <= 0 || length < 0.5)
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .task {
            let asset = AVURLAsset(url: url)
            let seconds = (try? await asset.load(.duration))?.seconds ?? 0
            player.replaceCurrentItem(with: AVPlayerItem(asset: asset))
            if seconds.isFinite, seconds > 0 {
                duration = seconds
                end = seconds
            } else {
                errorText = "Không đọc được video"
            }
        }
        .onDisappear {
            player.pause()
        }
    }

    private func timeRow(title: String, value: Double) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(Self.format(value))
                .monospacedDigit()
        }
        .font(.subheadline.weight(.semibold))
    }

    private func seek(to seconds: Double) {
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600),
                    toleranceBefore: .zero,
                    toleranceAfter: .zero)
    }

    private func export() async {
        player.pause()
        exporting = true
        errorText = nil
        defer { exporting = false }

        let asset = AVURLAsset(url: url)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            errorText = "Không cắt được video này"
            return
        }
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("DualCam-cat-\(UUID().uuidString)")
            .appendingPathExtension("mov")
        session.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                                        end: CMTime(seconds: end, preferredTimescale: 600))
        do {
            if #available(iOS 18.0, *) {
                try await session.export(to: output, as: .mov)
            } else {
                session.outputURL = output
                session.outputFileType = .mov
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    session.exportAsynchronously {
                        continuation.resume()
                    }
                }
                guard session.status == .completed else {
                    throw session.error ?? (CocoaError(.fileWriteUnknown) as Error)
                }
            }
            onSaved(output, start)
            dismiss()
        } catch {
            try? FileManager.default.removeItem(at: output)
            errorText = "Không cắt được video"
        }
    }

    private static func format(_ seconds: Double) -> String {
        let total = max(0, seconds)
        let minutes = Int(total) / 60
        let rest = total - Double(minutes * 60)
        return String(format: "%d:%04.1f", minutes, rest)
    }
}
