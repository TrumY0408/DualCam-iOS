import AVFoundation
import SwiftUI
import UIKit

/// Làm đẹp một ảnh hoặc video có sẵn: xem thử, chỉnh mức, rồi lưu thành file mới. Bản gốc giữ nguyên.
struct BeautifyView: View {
    let url: URL
    let kind: CaptureItem.Kind
    /// Camera cần làm đẹp nằm ở đâu trên video; rỗng = cả hình.
    let areas: [BeautyArea]
    /// Điều người dùng nên biết trước khi lưu.
    let note: String?
    let onSaved: (URL) -> Void

    init(url: URL, kind: CaptureItem.Kind, areas: [BeautyArea] = [], note: String? = nil, onSaved: @escaping (URL) -> Void) {
        self.url = url
        self.kind = kind
        self.areas = areas
        self.note = note
        self.onSaved = onSaved
        _preview = State(initialValue: BeautyPreview(kind: kind))
    }

    private struct Request: Equatable {
        let time: Double
        let params: BeautyParams
        let ready: Bool
        let close: Bool
    }

    @Environment(\.dismiss) private var dismiss
    @State private var preview: BeautyPreview
    @State private var params = BeautyParams.natural
    @State private var duration: Double = 0
    @State private var time: Double = 0
    @State private var ready = false
    @State private var shot: BeautyPreview.Shot?
    @State private var showsOriginal = false
    /// Đang xem gần khuôn mặt.
    @State private var close = false
    /// Phần đã làm xong (0...1), nil = chưa bấm Lưu.
    @State private var progress: Double?
    @State private var started = Date()
    @State private var work: Task<Void, Never>?
    @State private var errorText: String?

    private var name: String { kind == .photo ? "ảnh" : "video" }

    private var place: String {
        areas.contains { $0.rect != BeautyArea.full } ? "phần camera trước" : name
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 14) {
                picture
                if let progress {
                    working(progress)
                } else {
                    controls
                }
                if let errorText {
                    Text(errorText)
                        .font(.footnote.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(Color.red)
                }
            }
            .padding()
            .navigationTitle("Làm đẹp \(name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(progress == nil ? "Huỷ" : "Dừng") {
                        if let work { work.cancel() } else { dismiss() }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if progress != nil {
                        ProgressView()
                    } else {
                        Button("Lưu", action: save)
                            .disabled(!ready || !params.isActive)
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled(progress != nil)
        .task { await open() }
        .task(id: Request(time: time, params: params, ready: ready, close: close)) { await refresh() }
        // iOS không cho dựng hình khi app ở nền: dừng hẳn, đừng để ra một file hỏng.
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            guard let work else { return }
            work.cancel()
            errorText = "Đã dừng vì DualCam bị đưa ra nền. Bấm Lưu để làm lại, và giữ app mở tới khi xong."
        }
        .onDisappear { work?.cancel() }
    }

    // MARK: - Hình xem thử

    private var picture: some View {
        ZStack {
            if let shot {
                Image(uiImage: showsOriginal ? shot.original : shot.edited)
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .contentShape(Rectangle())
                    .onLongPressGesture(minimumDuration: 600, maximumDistance: 60, perform: {},
                                        onPressingChanged: { showsOriginal = $0 })
                    .accessibilityLabel("Hình xem thử")
                    .overlay(alignment: .bottomTrailing) { if shot.canZoom { zoomButton } }
                    // Phần camera trước chỉ rộng vài trăm điểm ảnh, phóng to quá thì mờ.
                    .frame(maxWidth: shot.isPart ? 280 : .infinity)
            } else if errorText == nil {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var zoomButton: some View {
        Button {
            close.toggle()
        } label: {
            Image(systemName: close ? "minus.magnifyingglass" : "plus.magnifyingglass")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Color.white)
                .frame(width: 44, height: 44)
                .background(Circle().fill(Color.black.opacity(0.55)))
        }
        .buttonStyle(.plain)
        .padding(8)
        .accessibilityLabel(close ? "Xem cả hình" : "Xem gần khuôn mặt")
    }

    private var hint: String {
        guard let shot else { return " " }
        if shot.hasFace { return "Giữ vào hình để so với bản gốc" }
        return kind == .photo ? "Không thấy khuôn mặt nào trong ảnh này" : "Khung này không thấy khuôn mặt, kéo thanh dưới để chọn khung khác"
    }

    private var controls: some View {
        VStack(spacing: 8) {
            Text(hint)
                .font(.footnote)
                .multilineTextAlignment(.center)
                .foregroundStyle(Color.secondary)
            if kind == .video {
                Slider(value: $time, in: 0...max(duration, 0.1))
                    .tint(Color.white)
                    .disabled(!ready)
                    .accessibilityLabel("Chọn khung xem thử")
            }
            SliderRow(icon: "sparkles", title: "Làm mịn da", value: $params.smoothing)
            SliderRow(icon: "sun.max.fill", title: "Làm sáng da", value: $params.brightening)
            SliderRow(icon: "person.crop.circle", title: "Thon mặt", value: $params.slimming)
            SliderRow(icon: "eye", title: "To mắt", value: $params.eyes)
            SliderRow(icon: "mouth", title: "Trắng răng", value: $params.teeth)
            if let note {
                Text(note)
                    .font(.footnote)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(Color.yellow)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func working(_ value: Double) -> some View {
        VStack(spacing: 10) {
            // Ảnh chỉ mất vài giây, không đếm phần trăm.
            if kind == .video {
                ProgressView(value: value)
                    .tint(Color.yellow)
            }
            Text(kind == .photo ? "Đang làm đẹp ảnh" : "Đang làm đẹp \(Int(value * 100))%\(remaining(value))")
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
            Text("Giữ DualCam mở tới khi xong, đừng khoá máy hay sang app khác.")
                .font(.footnote)
                .multilineTextAlignment(.center)
                .foregroundStyle(Color.secondary)
        }
        .padding(.vertical, 20)
    }

    private func remaining(_ value: Double) -> String {
        guard value > 0.05 else { return "" }
        let left = Date().timeIntervalSince(started) * (1 - value) / value
        return left > 90 ? ", còn khoảng \(Int((left / 60).rounded())) phút" : ", còn khoảng \(max(5, Int(left / 5) * 5)) giây"
    }

    // MARK: - Hành động

    private func open() async {
        guard kind == .video else {
            ready = true
            return
        }
        let length = await CaptureStore.videoDuration(url) ?? 0
        guard length > 0 else {
            errorText = "Không đọc được video"
            return
        }
        duration = length
        // Mở ngay chỗ có khuôn mặt, để thấy tác dụng của các thanh trượt.
        time = await preview.firstFace(in: url, duration: length, areas: areas)
        ready = true
    }

    private func refresh() async {
        guard ready else { return }
        // Kéo thanh trượt liên tục: chỉ dựng mức cuối cùng.
        try? await Task.sleep(nanoseconds: 40_000_000)
        guard !Task.isCancelled,
              let next = await preview.shot(of: url, at: time, areas: areas, params: params, close: close) else {
            if !Task.isCancelled, shot == nil { errorText = "Không đọc được \(name)" }
            return
        }
        guard !Task.isCancelled else { return }
        shot = next
        // Đổi sang khung không có mặt nhỏ thì nút phóng mất, đừng để kẹt ở kiểu xem gần.
        if !next.canZoom { close = false }
    }

    private func render() async throws -> URL {
        switch kind {
        case .photo:
            return try await PhotoBeautifier().render(url, params: params)
        case .video:
            return try await VideoBeautifier().render(url, areas: areas, params: params) { value in
                Task { @MainActor in if progress != nil { progress = value } }
            }
        }
    }

    private func save() {
        errorText = nil
        progress = 0
        started = Date()
        let keptAwake = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        work = Task { @MainActor in
            defer {
                progress = nil
                work = nil
                UIApplication.shared.isIdleTimerDisabled = keptAwake
            }
            do {
                let result = try await render()
                guard !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: result)
                    return
                }
                onSaved(result)
                dismiss()
            } catch is CancellationError {
                return
            } catch BeautyProblem.noFace {
                errorText = "Không thấy khuôn mặt nào trong \(place), nên không có gì để làm đẹp."
            } catch {
                // Đã bấm Dừng hoặc rời app: không phải lỗi.
                guard !Task.isCancelled else { return }
                errorText = (error as? AVError)?.code == .diskFull
                    ? "iPhone không đủ chỗ trống để lưu \(name) mới."
                    : "Không làm đẹp được \(name) này. Bản gốc vẫn còn nguyên."
            }
        }
    }
}
