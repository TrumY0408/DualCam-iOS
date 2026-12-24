import SwiftUI

/// Một mốc ống kính trên hàng zoom và vòng zoom.
struct ZoomMark: Equatable {
    let zoom: CGFloat
    /// Tiêu cự quy đổi (mm), nil khi iOS không cho biết.
    var millimeters: Int?
}

/// Thang chia của vòng zoom. Chia theo tỉ lệ nhân như app Camera: từ 1x lên 2x quay bằng từ 2x lên 4x.
enum ZoomScale {
    /// Bán kính vòng so với bề ngang của nó trên màn hình, đo từ ảnh chụp app Camera.
    static let radiusPerWidth: CGFloat = 0.552
    /// Vuốt ngang chừng này bề ngang vòng là đi hết từ 0,5x tới 15x.
    static let sweep: CGFloat = 0.7
    /// Góc quay (độ) khi zoom tăng e lần.
    static let degreesPerE: Double = Double(sweep / radiusPerWidth) * 180 / .pi / log(15 / 0.5)

    static func degrees(from: CGFloat, to: CGFloat) -> Double {
        log(Double(to / from)) * degreesPerE
    }

    /// Mức zoom sau khi kéo ngang `drag` điểm trên vòng bán kính `radius`. Kéo sang trái là phóng to.
    /// Dừng sát một mốc ống kính thì dính vào đúng mốc đó.
    static func zoom(from base: CGFloat, drag: CGFloat, radius: CGFloat,
                     range: ClosedRange<CGFloat>, marks: [ZoomMark]) -> CGFloat {
        let turned = -Double(drag / radius) * 180 / .pi
        let value = min(max(base * CGFloat(exp(turned / degreesPerE)), range.lowerBound), range.upperBound)
        return marks.map(\.zoom).first { range.contains($0) && abs(degrees(from: $0, to: value)) < 0.25 } ?? value
    }

    /// Tốc độ camera lướt tới mức zoom mới (số lần nhân đôi mỗi giây): còn xa thì nhanh, gần tới thì chậm lại.
    /// Nhờ vậy hình trôi đều theo ngón tay, không nhảy nấc theo từng lần chạm, và không quá gắt khi bấm nút.
    static func rampRate(from current: CGFloat, to target: CGFloat) -> Float {
        Float(min(max(abs(log(Double(target / current))) * 11.5, 0.5), 4))
    }

    /// Các vạch chia, thưa dần khi zoom lớn để không dính vào nhau.
    static func ticks(in range: ClosedRange<CGFloat>) -> [CGFloat] {
        let last = Int((range.upperBound * 100).rounded())
        var value = Int((range.lowerBound * 100).rounded())
        var ticks: [CGFloat] = []
        while value <= last {
            ticks.append(CGFloat(value) / 100)
            switch value {
            case ..<100: value += 10
            case ..<200: value += 20
            case ..<500: value += 50
            case ..<1000: value += 100
            default: value += 250
            }
        }
        return ticks
    }

    /// 0.5 -> "0,5", 1 -> "1", 2.4 -> "2,4".
    static func text(_ zoom: CGFloat) -> String {
        let tenths = Int((zoom * 10).rounded())
        return tenths % 10 == 0 ? "\(tenths / 10)" : "\(tenths / 10),\(tenths % 10)"
    }
}

/// Zoom như app Camera: bình thường là hàng nút, nút đang chọn nằm giữa. Giữ nhẹ một con số thì vòng xoay
/// hiện ra, vuốt trái phải để chỉnh; kéo ngang luôn cũng được. Thả tay một lúc vòng tự đóng. Nút quay nằm
/// đè lên vòng.
struct ZoomControl: View {
    /// Chiều cao khi mở vòng: nút quay cao 84, cách đáy 12, vòng nhô lên trên nút.
    static let height: CGFloat = 250
    /// Tâm hàng nút tính từ mép trên.
    private static let rowCenter: CGFloat = 103
    private static let spacing: CGFloat = 41

    let zoom: CGFloat
    let marks: [ZoomMark]
    let range: ClosedRange<CGFloat>
    /// `settled` = đã chọn xong (bấm nút hoặc nhấc tay), không phải đang kéo dở.
    let setZoom: (_ value: CGFloat, _ settled: Bool) -> Void

    @State private var isOpen: Bool
    /// Mức zoom lúc đặt tay xuống (nil = không chạm).
    @State private var dragBase: CGFloat?
    /// Quãng kéo tính tới lúc vòng mở ra, để hình không nhảy.
    @State private var dragOffset: CGFloat = 0
    /// Chờ mở vòng (đang giữ tay) hoặc chờ đóng vòng (đã thả tay).
    @State private var pending: Task<Void, Never>?
    @GestureState private var touching = false

    init(zoom: CGFloat, marks: [ZoomMark], range: ClosedRange<CGFloat>, isOpen: Bool = false,
         setZoom: @escaping (_ value: CGFloat, _ settled: Bool) -> Void) {
        self.zoom = zoom
        self.marks = marks
        self.range = range
        self.setZoom = setZoom
        _isOpen = State(initialValue: isOpen)
    }

    private var active: Int { marks.lastIndex { zoom >= $0.zoom - 0.05 } ?? 0 }

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let radius = min(width, 440) * ZoomScale.radiusPerWidth
            ZStack {
                if isOpen {
                    ZoomDial(zoom: zoom, marks: marks, range: range, radius: radius)
                        .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .bottom)))
                } else {
                    row
                        .position(x: width / 2, y: Self.rowCenter)
                        .transition(.opacity)
                }
            }
            .frame(width: width, height: proxy.size.height)
            .contentShape(touchArea(width: width, radius: radius))
            .gesture(drag(width: width, radius: radius))
        }
        .frame(height: Self.height)
        .onChange(of: touching) { _, isTouching in
            // Cử chỉ bị hệ thống ngắt ngang thì không có sự kiện nhấc tay: tự chốt.
            if !isTouching, dragBase != nil { finish(at: zoom) }
        }
        .onDisappear { pending?.cancel() }
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("zoom")
        .accessibilityLabel("Zoom")
        .accessibilityValue(ZoomScale.text(zoom) + "x")
        .accessibilityAdjustableAction { direction in
            let next = direction == .increment ? active + 1 : active - 1
            if marks.indices.contains(next) { setZoom(marks[next].zoom, true) }
        }
    }

    private var row: some View {
        ZStack {
            ForEach(marks.indices, id: \.self) { index in
                let selected = index == active
                Text(selected ? ZoomScale.text(zoom) + "x" : ZoomScale.text(marks[index].zoom))
                    .font(.system(size: 17, weight: .semibold, design: .rounded))
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .foregroundStyle(selected ? Color.yellow : Color.white)
                    .shadow(color: .black.opacity(selected ? 0 : 0.6), radius: 2)
                    .padding(.horizontal, 3)
                    .frame(width: 40, height: 40)
                    .background(Circle().fill(Color.black.opacity(selected ? 0.5 : 0)))
                    .offset(x: CGFloat(index - active) * Self.spacing)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: active)
    }

    /// Chỗ nhận chạm: hàng nút, hoặc cả vòng khi đang mở. Ngoài vùng này vẫn chạm để lấy nét như thường.
    private func touchArea(width: CGFloat, radius: CGFloat) -> Path {
        if isOpen { return ZoomDial.disc(width: width, radius: radius) }
        let left = width / 2 - (CGFloat(active) + 0.5) * Self.spacing
        return Path(CGRect(x: left, y: Self.rowCenter - 24, width: CGFloat(marks.count) * Self.spacing, height: 48))
    }

    // MARK: - Cử chỉ

    private func drag(width: CGFloat, radius: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($touching) { _, state, _ in state = true }
            .onChanged { value in
                let moved = value.translation.width
                if dragBase == nil {
                    dragBase = zoom
                    dragOffset = 0
                    pending?.cancel()
                    if !isOpen { after(0.25) { open() } }
                }
                if !isOpen {
                    dragOffset = moved
                    guard abs(moved) > 6 else { return }
                    pending?.cancel()
                    open()
                }
                setZoom(target(moved, radius: radius), false)
            }
            .onEnded { value in
                if isOpen {
                    // Nhấc tay ở đâu đứng yên ở đó: vuốt đã ngắn, vòng mà trôi thêm là lố mức muốn chọn. Tính lại từ
                    // ngón tay, vì `zoom` là mức của lần vẽ trước: vuốt nhanh hoặc máy vẽ chậm thì nó còn cũ.
                    finish(at: target(value.translation.width, radius: radius))
                } else {
                    // Chạm nhanh: nhảy tới mốc vừa chạm.
                    let index = active + Int(((value.startLocation.x - width / 2) / Self.spacing).rounded())
                    finish(at: marks.indices.contains(index) ? marks[index].zoom : zoom)
                }
            }
    }

    private func target(_ moved: CGFloat, radius: CGFloat) -> CGFloat {
        ZoomScale.zoom(from: dragBase ?? zoom, drag: moved - dragOffset, radius: radius, range: range, marks: marks)
    }

    private func open() {
        withAnimation(.easeOut(duration: 0.2)) { isOpen = true }
    }

    private func finish(at value: CGFloat) {
        dragBase = nil
        setZoom(value, true)
        pending?.cancel()
        guard isOpen else { return }
        after(2.5) { withAnimation(.easeIn(duration: 0.25)) { isOpen = false } }
    }

    private func after(_ seconds: Double, _ action: @escaping @MainActor () -> Void) {
        pending = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            if !Task.isCancelled { action() }
        }
    }
}

/// Mặt vòng zoom: vạch chia, mốc ống kính kèm tiêu cự, mũi tên vàng chỉ mức đang chọn.
struct ZoomDial: View {
    let zoom: CGFloat
    let marks: [ZoomMark]
    let range: ClosedRange<CGFloat>
    let radius: CGFloat

    static func disc(width: CGFloat, radius: CGFloat) -> Path {
        Path(ellipseIn: CGRect(x: width / 2 - radius, y: 0, width: radius * 2, height: radius * 2))
    }

    /// Hai đầu vòng mờ dần, để số không lòi xuống nền đen dưới hình xem trước.
    private static func visibility(at angle: Double) -> Double {
        min(max((72 - abs(angle)) / 8, 0), 1)
    }

    var body: some View {
        SwiftUI.Canvas { context, size in
            context.fill(Self.disc(width: size.width, radius: radius), with: .color(.black.opacity(0.55)))

            /// Vẽ một phần tử đã quay `angle` độ quanh tâm vòng; gốc toạ độ là điểm cao nhất của vòng.
            func turned(_ angle: Double, _ draw: (GraphicsContext) -> Void) {
                var layer = context
                layer.translateBy(x: size.width / 2, y: radius)
                layer.rotate(by: .degrees(angle))
                layer.translateBy(x: 0, y: -radius)
                layer.opacity = Self.visibility(at: angle)
                draw(layer)
            }

            let shown = marks.filter { range.contains($0.zoom) }
            for tick in ZoomScale.ticks(in: range) where !shown.contains(where: { abs($0.zoom - tick) < 0.01 }) {
                let angle = ZoomScale.degrees(from: zoom, to: tick)
                guard Self.visibility(at: angle) > 0 else { continue }
                turned(angle) { layer in
                    layer.fill(Path(CGRect(x: -0.5, y: 4, width: 1, height: 16)), with: .color(.white.opacity(0.4)))
                }
            }
            for mark in shown {
                let angle = ZoomScale.degrees(from: zoom, to: mark.zoom)
                guard Self.visibility(at: angle) > 0 else { continue }
                turned(angle) { base in
                    var layer = base
                    layer.fill(Path(CGRect(x: -0.75, y: 4, width: 1.5, height: 16)), with: .color(.white))
                    // Hai mốc sát nhau thì bỏ tiêu cự cho khỏi đè chữ.
                    let crowded = shown.contains { $0 != mark && abs(ZoomScale.degrees(from: $0.zoom, to: mark.zoom)) < 12 }
                    if let millimeters = mark.millimeters, !crowded {
                        layer.draw(Text("\(millimeters)MM")
                            .font(.system(size: 11, weight: .medium, design: .rounded))
                            .foregroundColor(.white.opacity(0.45)), at: CGPoint(x: 0, y: 58))
                    }
                    // Số của mốc mờ dần khi tới gần giữa, nhường chỗ cho số vàng.
                    layer.opacity *= min(max((abs(angle) - 6) / 3, 0), 1)
                    layer.draw(Text(ZoomScale.text(mark.zoom))
                        .font(.system(size: 17, weight: .semibold, design: .rounded))
                        .foregroundColor(.white), at: CGPoint(x: 0, y: 39))
                }
            }

            turned(0) { layer in
                var pointer = Path()
                pointer.move(to: CGPoint(x: -2.5, y: 4))
                pointer.addLine(to: CGPoint(x: 2.5, y: 4))
                pointer.addLine(to: CGPoint(x: 0, y: 14))
                pointer.closeSubpath()
                layer.fill(pointer, with: .color(.yellow))
                layer.draw(Text(ZoomScale.text(zoom) + "x")
                    .font(.system(size: 17, weight: .semibold, design: .rounded))
                    .foregroundColor(.yellow), at: CGPoint(x: 0, y: 39))
            }
        }
    }
}
