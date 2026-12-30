import AVFoundation
import CoreImage
import Photos
import SwiftUI
import Vision
import XCTest
@testable import DualCam

/// Chạy toàn bộ dây chuyền (ghép khung, quay, chụp, lưu) với hình camera giả, không cần camera thật.
/// Camera sau giả: nửa trên đỏ, nửa dưới xanh dương. Camera trước giả: toàn xanh lá.
final class PipelineTests: XCTestCase {
    private let queue = DispatchQueue(label: "test.camera")

    private struct YCC {
        let y, cb, cr: UInt8
        static let red = YCC(y: 54, cb: 99, cr: 255)
        static let blue = YCC(y: 18, cb: 255, cr: 116)
        static let green = YCC(y: 182, cb: 30, cr: 12)
        static let skin = YCC(y: 170, cb: 112, cr: 150)
    }

    // MARK: - Các bài kiểm tra

    func testRecordsPlayableVideoInRightOrientation() async throws {
        let files = try await record(frames: 45)
        let url = try XCTUnwrap(files.main, "khong co video: \(files.problem ?? "?")")
        try await checkVideo(url, minimumDuration: 1)
        let image = try await frame(of: url)
        assertComposite(image, "video")
    }

    /// Camera sau lấy hình 4K để nét hơn: video ra vẫn đúng Full HD, đúng màu, đúng chỗ.
    func testLargerBackCameraIsShrunkToFullHD() async throws {
        let files = try await record(frames: 45, backScale: 2)
        let main = try XCTUnwrap(files.main, "khong co video: \(files.problem ?? "?")")
        try await checkVideo(main, minimumDuration: 1)
        let image = try await frame(of: main)
        assertComposite(image, "lay hinh 4K")
    }

    /// Quay 4K bằng riêng camera sau: file phải đủ 2160x3840, đúng màu và chiều, kể cả khi lọc màu. Chụp nhanh lúc đó
    /// cũng đủ điểm ảnh 4K.
    func testRecordsFourKFromBackCamera() async throws {
        var settings = RenderSettings()
        settings.dualCapture = false
        for filter in [ColorFilter.original, .warm] {
            settings.colorFilter = filter
            let files = try await record(frames: 45, settings: settings, backScale: 2, fourK: true)
            let main = try XCTUnwrap(files.main, "khong co video 4K: \(files.problem ?? "?")")
            try await checkVideo(main, minimumDuration: 1, size: CGSize(width: 2160, height: 3840))
            let image = try await frame(of: main)
            XCTAssertEqual([image.width, image.height], [2160, 3840])
            for x in [4.0, 1080, 2155] {
                assertColor(image, at: CGPoint(x: x, y: 8), is: .red, "4K \(filter.rawValue), mep tren")
                assertColor(image, at: CGPoint(x: x, y: 3830), is: .blue, "4K \(filter.rawValue), mep duoi")
            }
            let data = try await takePhoto(settings: settings, backScale: 2)
            let photo = try XCTUnwrap(UIImage(data: data)?.cgImage)
            XCTAssertEqual([photo.width, photo.height], [2160, 3840])
            assertColor(photo, at: CGPoint(x: 1080, y: 8), is: .red, "anh tu khung 4K")
        }
    }

    /// Lấy hình cao hơn Full HD khi máy kham được, nóng quá thì lùi về Full HD nét.
    func testPrefersLargerBackCameraOnlyWhenCool() {
        let plans = CapturePlan.wanted(frontSmall: true, backSmall: false, highRate: true, largerHeights: [2160])
        XCTAssertEqual(plans.map(\.backHeight), [2160, 1080])
        XCTAssertTrue(plans.allSatisfy(\.backSharp))
        let measured = CapturePlan.toMeasure(highRate: true, largerHeights: [2160])
        XCTAssertTrue(plans.allSatisfy(measured.contains))
        let cool = CapturePlan.Cost(hardware: 0.8, pressure: 0.95), hot = CapturePlan.Cost(hardware: 0.8, pressure: 1.6)
        XCTAssertEqual(CapturePlan.best(of: plans, costs: [plans[0]: cool, plans[1]: cool])?.backHeight, 2160)
        XCTAssertEqual(CapturePlan.best(of: plans, costs: [plans[0]: hot, plans[1]: cool])?.backHeight, 1080)
        // Camera sau ở ô nhỏ thì không cần lấy hình lớn.
        XCTAssertTrue(CapturePlan.wanted(frontSmall: false, backSmall: true, highRate: true, largerHeights: [2160])
            .allSatisfy { $0.backHeight == 1080 })
    }

    /// Lọc màu lúc quay kép: màu và chiều vẫn phải đúng.
    func testVideoKeepsColorsWhenFiltered() async throws {
        var settings = RenderSettings()
        settings.colorFilter = .warm
        let files = try await record(frames: 45, settings: settings)
        let main = try XCTUnwrap(files.main, "khong co video: \(files.problem ?? "?")")
        try await checkVideo(main, minimumDuration: 1)
        let image = try await frame(of: main)
        assertComposite(image, "video ghep co loc mau")
    }

    /// Quay 4K: khung gốc của camera và khung app dựng lại phải cùng màu, nếu không video sẽ chớp màu mỗi khi có mặt
    /// người đi vào (lúc đó mới phải làm đẹp).
    func testFourKColorMatchesRenderedVideo() async throws {
        var settings = RenderSettings()
        settings.dualCapture = false
        let rendered = try await record(frames: 45, settings: settings, backScale: 2)
        let original = try await record(frames: 45, settings: settings, backScale: 2, fourK: true)
        let small = try await frame(of: XCTUnwrap(rendered.main)), large = try await frame(of: XCTUnwrap(original.main))
        for y in [100.0, 1800.0] {
            let a = pixel(small, at: CGPoint(x: 200, y: y)), b = pixel(large, at: CGPoint(x: 400, y: y * 2))
            for (x, z) in zip(a, b) { XCTAssertLessThanOrEqual(abs(x - z), 12, "lech mau: dung lai \(a), goc \(b)") }
        }
    }

    /// Màn hình xem lại dạng ô: dựng thật rồi chụp lại để xem bằng mắt.
    @MainActor
    func testGalleryGridSnapshot() async throws {
        let files = try await record(frames: 45)
        let video = try XCTUnwrap(files.main, "khong co video: \(files.problem ?? "?")")
        let photo = try await takePhoto()
        let store = CaptureStore()
        for _ in 0..<5 { XCTAssertNotNil(store.addPhoto(data: photo, assetID: "thu")) }
        // Video lưu riêng từng camera bằng bản app cũ vẫn nằm trong máy, vẫn phải xem lại được.
        for label in ["Camera trước", "Camera sau"] {
            let copy = video.deletingLastPathComponent().appendingPathComponent(UUID().uuidString).appendingPathExtension("mov")
            try FileManager.default.copyItem(at: video, to: copy)
            XCTAssertNotNil(store.addVideo(movingFrom: copy, assetID: "thu", label: label))
        }
        XCTAssertNotNil(store.addVideo(movingFrom: video, assetID: nil, label: nil))
        defer { store.remove(store.items) }
        XCTAssertEqual(store.items.count, 8)

        // Ô đầu tiên (dưới thanh tiêu đề) phải có hình, không phải ô trống.
        // Máy giả lập có lúc rất chậm nên chờ tới khi có hình, lâu nhất một phút.
        let started = Date()
        var cell = [0]
        repeat {
            let image = try await snapshot(GalleryView(store: store) {}, name: "o-anh", wait: 5)
            cell = pixel(image, at: CGPoint(x: Double(image.width) / 6, y: Double(image.height) * 0.17))
        } while cell.max() ?? 0 <= 100 && Date().timeIntervalSince(started) < 60
        print("o anh co hinh sau \(Int(Date().timeIntervalSince(started))) giay: \(cell)")
        XCTAssertGreaterThan(cell.max() ?? 0, 100, "o anh trong: \(cell)")
    }

    /// Bảng điều khiển có nút Tự đo máy, màn đang đo và màn kết quả.
    @MainActor
    func testSelfTestScreens() async throws {
        let samples = [FrameSample(seconds: 2, fps: 60, milliseconds: 8, dropped: 0, thermal: 0),
                       FrameSample(seconds: 2, fps: 30, milliseconds: 12, dropped: 3, thermal: 2)]
        let results = SelfTestStep.all.map { SelfTestResult(step: $0, samples: samples, files: "ghep 60.0s 150MB") }
        XCTAssertEqual(results[0].averageFPS, 45, accuracy: 0.01)
        XCTAssertEqual(results[0].lowestFPS, 30)
        XCTAssertEqual(results[0].dropped, 3)
        XCTAssertEqual(results[0].heat, "Nóng")
        XCTAssertTrue(results[1].logLine.contains("quay thuong: tb=45.0 thap=30.0 bo=3"), results[1].logLine)

        _ = try await snapshot(SelfTestView(state: .running(name: "Quay thường", index: 2, count: 2, remaining: 118),
                                            onCancel: {}, onClose: {}), name: "dang-do", wait: 1)
        _ = try await snapshot(SelfTestView(state: .finished(results), onCancel: {}, onClose: {}), name: "ket-qua", wait: 1)
        let model = CameraModel()
        _ = try await snapshot(ControlsPanel(model: model, openBeauty: {}, openFilters: {}, startSelfTest: { _ in })
            .preferredColorScheme(.dark), name: "bang-dieu-khien", wait: 1)

        // Kiểu concert: có nhận xét mượt / khựng cho từng chặng.
        let gaps = [0.03, 0.12, 3.2]
        let concert = zip(SelfTestStep.concert, gaps).map { step, gap in
            SelfTestResult(step: step, samples: [FrameSample(seconds: 2, fps: 60, milliseconds: 9, dropped: 0, thermal: 1, gap: gap)],
                           files: "ghep 30.0s 75MB")
        }
        XCTAssertEqual(concert.map(\.verdict), [.smooth, .uneven, .laggy])
        XCTAssertTrue(concert[2].logLine.contains("concert may ban: tb=60.0"), concert[2].logLine)
        XCTAssertTrue(concert[2].logLine.contains("dung=3200ms"), concert[2].logLine)
        XCTAssertEqual(results[0].verdict, .uneven, "mat khung nhieu thi khong duoc khen muot")
        _ = try await snapshot(SelfTestView(state: .running(name: "Đông người", index: 2, count: 3, remaining: 150), kind: .concert,
                                            onCancel: {}, onClose: {}), name: "dang-do-concert", wait: 1)
        _ = try await snapshot(SelfTestView(state: .finished(concert), kind: .concert, onCancel: {}, onClose: {}),
                               name: "ket-qua-concert", wait: 1)
        // Kết quả đã lưu bằng bản app cũ (chưa có hai mục mới) vẫn đọc được.
        let old = Data(#"[{"name":"a","key":"a","averageFPS":60,"lowestFPS":59,"dropped":0,"milliseconds":9,"thermal":0,"files":""}]"#.utf8)
        XCTAssertNil(try JSONDecoder().decode([SelfTestResult].self, from: old)[0].verdict)
    }

    /// Đo được lúc hình đứng: giữa hai khung, và cả khi tới cuối vẫn chưa có khung mới.
    func testStatsFindFreezes() async throws {
        let stats = FrameStats()
        stats.startCollecting()
        stats.rendered(prepare: 0.001, total: 0.002, recording: true)
        try await Task.sleep(nanoseconds: 700_000_000)
        stats.rendered(prepare: 0.001, total: 0.002, recording: true)
        try await Task.sleep(nanoseconds: 400_000_000)
        stats.unsaved()
        let first = stats.stopCollecting()
        XCTAssertEqual(first.count, 1)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(first.first).gap, 0.69)
        XCTAssertEqual(first.first?.dropped, 1, "khung khong ghi duoc cung la khung mat")
        stats.startCollecting()
        try await Task.sleep(nanoseconds: 1_100_000_000)
        let frozen = try XCTUnwrap(stats.stopCollecting().first)
        XCTAssertGreaterThanOrEqual(frozen.gap, 1.09, "dung han thi phai thay")
        XCTAssertEqual(frozen.fps, 0)
    }

    /// Đám đông giả: số người đổi liên tục trong khoảng đã chọn, ai cũng nằm trong khung, có lúc quay mặt.
    func testConcertCrowd() {
        let load = SelfTestStep.concert[1].stress!
        var counts = Set<Int>(), turned = 0, mains = Set<Int>()
        let tracker = FaceTracker()
        for tick in 0..<400 {
            let front = StressScene.crowd(at: Double(tick) * 0.05, count: load.front, close: true)
            let back = StressScene.crowd(at: Double(tick) * 0.05, count: load.back, close: false)
            XCTAssertTrue(load.front.contains(front.count) && load.back.contains(back.count), "\(front.count) \(back.count)")
            for face in front + back {
                XCTAssertTrue(CGRect(x: -0.001, y: -0.001, width: 1.002, height: 1.002).contains(face.boundingBox), "\(face.boundingBox)")
            }
            counts.insert(front.count)
            if front[0].rightEye == nil { turned += 1 }
            var found = front
            if let main = tracker.mainIndex(in: front.map(\.boundingBox)) {
                found[main].isMain = true
                mains.insert(main)
            }
            XCTAssertLessThanOrEqual(tracker.update(with: found).filter(\.isMain).count, 1)
        }
        XCTAssertEqual(counts, Set(load.front), "phai co luc vang luc dong")
        XCTAssertTrue((50...200).contains(turned), "\(turned)")
        XCTAssertGreaterThan(mains.count, 1, "co luc nguoi khac ghe vao to hon")
        XCTAssertTrue(StressScene.crowd(at: 3, count: 0...0, close: false).isEmpty)
    }

    /// Cảnh concert thay hẳn hình camera, đúng cỡ, và quay ra video được.
    func testRecordsConcertScene() async throws {
        let scene = StressScene(load: StressLoad(front: 1...3, back: 0...0, busy: true))
        let small = try makeCameraBuffer(top: .red, bottom: .blue)
        for side in [CameraSide.back, .front] { XCTAssertTrue(scene.frame(like: small, side: side) === small, "chua ve xong thi dung hinh camera") }
        let started = Date()
        while !scene.isReady, Date().timeIntervalSince(started) < 60 { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertTrue(scene.isReady)
        print("ve canh concert mat \(Int(Date().timeIntervalSince(started) * 1000)) ms")
        let a = scene.frame(like: small, side: .back), b = scene.frame(like: small, side: .back)
        XCTAssertFalse(a === small || a === b, "hai khung lien nhau phai khac nhau")
        XCTAssertEqual([CVPixelBufferGetWidth(a), CVPixelBufferGetHeight(a)], [1080, 1920])
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(a), MovieRecorder.cameraPixelFormat)
        try attach(a, name: "canh-concert")

        var settings = RenderSettings()
        settings.beautyFront = .off
        let busy = BusyLoad(threads: [.utility])
        defer { busy.stop() }
        let files = try await record(frames: 20, settings: settings, stress: scene)
        let url = try XCTUnwrap(files.main, "khong co video: \(files.problem ?? "?")")
        try await checkVideo(url, minimumDuration: 0.4)
        let image = try await frame(of: url)
        let rgb = pixel(image, at: CGPoint(x: 200, y: 100))
        XCTAssertFalse(rgb[0] > 200 && rgb[1] < 60 && rgb[2] < 60, "van con hinh camera that: \(rgb)")
    }

    private func attach(_ buffer: CVPixelBuffer, name: String) throws {
        let image = CIImage(cvPixelBuffer: buffer)
        let picture = try XCTUnwrap(FrameProcessor.makeContext().createCGImage(image, from: image.extent))
        try XCTUnwrap(UIImage(cgImage: picture).pngData()).write(to: URL(fileURLWithPath: "/tmp/dualcam-\(name).png"))
    }

    /// Vòng zoom: chia vạch, kéo, dính mốc và cách ghi số.
    func testZoomScale() {
        let ticks = ZoomScale.ticks(in: 0.5...25)
        XCTAssertEqual(ticks.first, 0.5)
        XCTAssertEqual(ticks.last, 25)
        for mark: CGFloat in [1, 2, 3, 5, 10] { XCTAssertTrue(ticks.contains(mark), "thieu vach \(mark)") }
        for (a, b) in zip(ticks, ticks.dropFirst()) {
            XCTAssertGreaterThan(ZoomScale.degrees(from: a, to: b), 2, "vach \(a) va \(b) dinh nhau")
        }

        let marks = LensInfo().marks
        func drag(_ points: CGFloat, from base: CGFloat = 1) -> CGFloat {
            ZoomScale.zoom(from: base, drag: points, radius: 243, range: 1...10, marks: marks)
        }
        let toTwo = CGFloat(ZoomScale.degrees(from: 1, to: 2)) * .pi / 180 * 243
        XCTAssertEqual(drag(-toTwo), 2, "keo sang trai la phong to")
        XCTAssertEqual(drag(toTwo, from: 4), 2, "keo sang phai la thu nho")
        XCTAssertEqual(drag(-1), 1, "sat moc thi dinh vao moc")
        XCTAssertGreaterThan(drag(-12), 1.02)

        // Một lần vuốt 70% bề ngang màn hình 440 điểm là đi hết 0,5x -> 15x, và ngược lại.
        func sweep(_ points: CGFloat, from base: CGFloat) -> CGFloat {
            ZoomScale.zoom(from: base, drag: points, radius: 440 * ZoomScale.radiusPerWidth, range: 0.5...25, marks: marks)
        }
        XCTAssertEqual(sweep(-308, from: 0.5), 15, accuracy: 0.01)
        XCTAssertEqual(sweep(308, from: 15), 0.5, accuracy: 0.001)
        // Vẫn chỉnh mịn được: nhích 2 điểm ở 3x không nhảy quá 0,1x.
        XCTAssertEqual(sweep(-2, from: 3.3), 3.3, accuracy: 0.1)
        XCTAssertEqual(drag(500), 1)
        XCTAssertEqual(drag(-5000), 10)

        XCTAssertEqual([0.5, 1, 1.14, 2.4, 10, 12.5].map { ZoomScale.text($0) }, ["0,5", "1", "1,1", "2,4", "10", "12,5"])

        var lens = LensInfo()
        XCTAssertTrue(lens.marks.allSatisfy { $0.millimeters == nil })
        lens.presets = [0.5, 1, 2, 5]
        lens.mainMillimeters = 24
        lens.wideMillimeters = 13
        XCTAssertEqual(lens.marks.map(\.millimeters), [13, 24, 48, 120])
    }

    /// Ngón tay vuốt đều nhưng báo vị trí lúc nhanh lúc chậm: hình camera vẫn phải trôi đều từng khung.
    func testZoomGlidesWithFinger() {
        var camera = 1.0, steps: [Double] = []
        var rate = 0.0, target = 1.0, nextTouch = 0.0, touch = 0
        for tick in 0..<1200 {   // 1 giây, mỗi nhịp 1/1200 giây
            let now = Double(tick) / 1200
            if now >= nextTouch {
                target = pow(2, now * 1.5)
                rate = Double(ZoomScale.rampRate(from: camera, to: target))
                touch += 1
                nextTouch += touch % 3 == 0 ? 0.022 : 0.012
            }
            let step = pow(2, rate / 1200)
            camera = camera < target ? min(camera * step, target) : max(camera / step, target)
            if tick % 20 == 19 { steps.append(log2(camera)) }
        }
        // Bỏ đoạn đầu lúc mới tăng tốc.
        let moves = zip(steps, steps.dropFirst()).map { $1 - $0 }.dropFirst(25)
        XCTAssertLessThan(moves.max()! / moves.min()!, 1.5, "\(Array(moves))")
        XCTAssertLessThan(log2(target / camera), 0.25, "khong tre qua xa ngon tay")

        XCTAssertEqual(ZoomScale.rampRate(from: 1, to: 5), 4, "bam nut thi luot vua phai")
        XCTAssertEqual(ZoomScale.rampRate(from: 2, to: 2), 0.5)
        XCTAssertEqual(ZoomScale.rampRate(from: 3, to: 2.9), ZoomScale.rampRate(from: 2.9, to: 3), accuracy: 0.001)
    }

    /// Vòng zoom đang mở ở 1,1x, giống ảnh chụp app Camera.
    @MainActor
    func testZoomDialSnapshot() async throws {
        var lens = LensInfo()
        lens.presets = [0.5, 1, 2, 5]
        lens.mainMillimeters = 24
        lens.wideMillimeters = 13
        let view = ZStack(alignment: .bottom) {
            LinearGradient(colors: [Color(white: 0.25), Color(white: 0.6)], startPoint: .top, endPoint: .bottom)
            ZoomControl(zoom: 1.14, marks: lens.marks, range: 0.5...25, isOpen: true) { _, _ in }
            ShutterButton(mode: .video, isRecording: false) {}
                .padding(.bottom, 12)
        }
        .ignoresSafeArea()
        let image = try await snapshot(view, name: "vong-zoom", wait: 1)
        let scale = Double(image.width) / Double(UIScreen.main.bounds.width)
        let pointer = pixel(image, at: CGPoint(x: Double(image.width) / 2,
                                               y: Double(image.height) - (Double(ZoomControl.height) - 6) * scale))
        XCTAssertGreaterThan(pointer[0], 180, "mui ten vang: \(pointer)")
        XCTAssertLessThan(pointer[2], 120, "mui ten vang: \(pointer)")
    }

    /// Dựng một màn hình thật trên máy giả lập rồi lưu thành ảnh.
    @MainActor
    private func snapshot(_ view: some View, name: String, wait: Double) async throws -> CGImage {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: view)
        window.windowLevel = .alert + 1
        window.isHidden = false
        defer { window.isHidden = true }
        try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
        let picture = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        try XCTUnwrap(picture.pngData()).write(to: URL(fileURLWithPath: "/tmp/dualcam-\(name).png"))
        return try XCTUnwrap(picture.cgImage)
    }

    func testPauseIsRemovedFromVideo() async throws {
        let files = try await record(frames: 90, pauseBetween: 30..<60)
        let url = try XCTUnwrap(files.main, "khong co video: \(files.problem ?? "?")")
        let duration = try await AVURLAsset(url: url).load(.duration).seconds
        XCTAssertGreaterThan(duration, 1.2)
        XCTAssertLessThan(duration, 2.6, "doan tam dung phai bi bo di")
    }

    func testStoppingWithoutFramesReportsReason() async throws {
        let files = try await record(frames: 0)
        XCTAssertNil(files.main)
        XCTAssertNotNil(files.problem)
    }

    func testPhotoHasRightOrientation() async throws {
        // Chụp nhiều lần, mỗi lần từ bộ xử lý mới tinh: khung đầu tiên cũng phải có hình.
        for turn in 1...8 {
            let data = try await takePhoto()
            let image = try XCTUnwrap(UIImage(data: data)?.cgImage)
            XCTAssertEqual(image.width, 1080)
            XCTAssertEqual(image.height, 1920)
            assertComposite(image, "anh \(turn)")
        }
    }

    // MARK: - Chế độ ẢNH 4:3

    func testPhotoFrameIsFourByThree() async throws {
        let area = FrameShape.photo.rect
        XCTAssertEqual(area.width * 4, area.height * 3)
        for center in [CGPoint.zero, Canvas.defaultPipCenter, CGPoint(x: 1, y: 1)] {
            XCTAssertTrue(area.contains(Canvas.pipRectTopLeft(center: center, shape: .photo)), "o nho ra ngoai hinh")
        }
        var settings = RenderSettings()
        settings.shape = .photo
        settings.dualCapture = false
        XCTAssertNil(Canvas.cameraPoint(at: CGPoint(x: 0.5, y: 0.05), settings: settings), "cham vao vung den")
        let corner = try XCTUnwrap(Canvas.cameraPoint(at: CGPoint(x: 0.25, y: 0.125), settings: settings))
        XCTAssertEqual(corner.point.x, 0.25, accuracy: 0.001)
        XCTAssertEqual(corner.point.y, 0, accuracy: 0.001)

        // Không chụp được ảnh thật thì lấy khung đang xem: vẫn 4:3, không dính phần đen.
        settings.dualCapture = true
        let data = try await takePhoto(settings: settings)
        let image = try XCTUnwrap(UIImage(data: data)?.cgImage)
        XCTAssertEqual([image.width, image.height], [1080, 1440])
        assertColor(image, at: CGPoint(x: 200, y: 4), is: .red, "mep tren")
        assertColor(image, at: CGPoint(x: 200, y: 1435), is: .blue, "mep duoi")
    }

    // MARK: - Ô nhỏ camera trước

    /// Camera trước chạy khung 4:3 thì ô nhỏ 3:4 hiện đủ cả khung, không mất mép nào (khung 16:9 bị cắt mất
    /// trên dưới). Chạm vào nửa camera trước khi chia đôi vẫn lấy nét đúng chỗ.
    func testFourByThreeFrontFillsPip() throws {
        let back = CIImage(color: .blue).cropped(to: CGRect(origin: .zero, size: Canvas.size))
        let red = CIImage(color: .red)
        var front = CIImage(color: .green).cropped(to: CGRect(x: 0, y: 0, width: 1080, height: 1440))
        for strip in [CGRect(x: 0, y: 0, width: 60, height: 1440), CGRect(x: 1020, y: 0, width: 60, height: 1440),
                      CGRect(x: 0, y: 1380, width: 1080, height: 60), CGRect(x: 0, y: 0, width: 1080, height: 60)] {
            front = red.cropped(to: strip).composited(over: front)
        }
        let settings = RenderSettings()
        let composite = FrameCompositor().compose(back: back, front: front, settings: settings)
        let image = try XCTUnwrap(CIContext().createCGImage(composite, from: CGRect(origin: .zero, size: Canvas.size)))
        let pip = Canvas.pipRectTopLeft(center: settings.pipCenter)
        assertColor(image, at: CGPoint(x: pip.minX + 8, y: pip.midY), is: .red, "mep trai")
        assertColor(image, at: CGPoint(x: pip.maxX - 8, y: pip.midY), is: .red, "mep phai")
        assertColor(image, at: CGPoint(x: pip.midX, y: pip.minY + 8), is: .red, "mep tren")
        assertColor(image, at: CGPoint(x: pip.midX, y: pip.maxY - 8), is: .red, "mep duoi")
        assertColor(image, at: CGPoint(x: pip.midX, y: pip.midY), is: .green, "giua")

        var split = RenderSettings()
        split.layout = .split
        let edge = try XCTUnwrap(Canvas.cameraPoint(at: CGPoint(x: 0.5, y: 0.5001), settings: split,
                                                    aspects: [.back: 0.5625, .front: 0.75]))
        XCTAssertEqual(edge.side, .front)
        XCTAssertEqual(edge.point.y, 1.0 / 6, accuracy: 0.002, "mep tren cua nua duoi")
        let old = try XCTUnwrap(Canvas.cameraPoint(at: CGPoint(x: 0.5, y: 0.5001), settings: split))
        XCTAssertEqual(old.point.y, 0.25, accuracy: 0.002, "khong biet ti le thi coi nhu 9:16")
    }

    /// Ô nhỏ kéo được tới sát mọi mép khung, kể cả sau các nút, nhưng luôn lộ ra một phần để kéo lại được.
    /// Mở lại app vẫn ở chỗ cũ.
    func testPipMovesAnywhere() {
        let bottom = Canvas.pipRectTopLeft(center: CGPoint(x: 0.5, y: 1))
        XCTAssertEqual(bottom.maxY, Canvas.size.height - Canvas.sideMargin, accuracy: 0.5, "khong xuong duoc day")
        let top = Canvas.pipRectTopLeft(center: CGPoint(x: 0, y: 0))
        XCTAssertEqual(top.minY, Canvas.sideMargin, accuracy: 0.5)
        XCTAssertEqual(top.minX, Canvas.sideMargin, accuracy: 0.5)

        // iPhone: nút dưới chỉ che phần đáy khung, ô nhỏ vẫn xuống tới đáy.
        let phone = Canvas.clampedCenter(CGPoint(x: 0.5, y: 1), free: 276...1680)
        XCTAssertEqual(Canvas.pipRectTopLeft(center: phone).maxY, Canvas.size.height - Canvas.sideMargin, accuracy: 0.5)
        // Nút che nhiều (iPad): ô nhỏ dừng ở chỗ còn lộ một phần ba.
        let tablet = Canvas.pipRectTopLeft(center: Canvas.clampedCenter(CGPoint(x: 0.5, y: 1), free: 100...1300))
        XCTAssertEqual(tablet.minY, 1300 - tablet.height / 3, accuracy: 0.5)
        let high = Canvas.pipRectTopLeft(center: Canvas.clampedCenter(CGPoint(x: 0.5, y: 0), free: 600...1680))
        XCTAssertEqual(high.maxY, 600 + high.height / 3, accuracy: 0.5)

        defer { UserDefaults.standard.removeObject(forKey: "pipCenter") }
        Canvas.savePipCenter(CGPoint(x: 0.3, y: 0.9))
        XCTAssertEqual(Canvas.savedPipCenter, CGPoint(x: 0.3, y: 0.9))
        UserDefaults.standard.removeObject(forKey: "pipCenter")
        XCTAssertEqual(Canvas.savedPipCenter, Canvas.defaultPipCenter)
    }

    /// Ảnh ghép to bằng đúng ảnh của camera chính, đúng màu, đúng chỗ, giữ thông tin chụp.
    @MainActor
    func testPhotoKeepsFullSizeOfMainCamera() async throws {
        var photos = CameraPhotos(back: try makePhoto(width: 1584, height: 2112, top: .red, bottom: .blue),
                                  front: try makePhoto(width: 1512, height: 2016, top: .green, bottom: .green))
        var settings = RenderSettings()
        settings.shape = .photo
        let data = try await compose(photos, settings)
        let image = try XCTUnwrap(UIImage(data: data)?.cgImage)
        XCTAssertEqual([image.width, image.height], [1584, 2112])
        let k = 1584.0 / 1080, pip = Canvas.pipRectTopLeft(center: settings.pipCenter, shape: .photo)
        assertColor(image, at: CGPoint(x: 300, y: 3), is: .red, "mep tren")
        assertColor(image, at: CGPoint(x: 300, y: 2108), is: .blue, "mep duoi")
        assertColor(image, at: CGPoint(x: pip.midX * k, y: (pip.midY - 240) * k), is: .green, "o nho")
        assertColor(image, at: CGPoint(x: pip.minX * k - 4, y: (pip.midY - 240) * k), is: .red, "sat o nho")

        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let info = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        print("anh ghep: \(CGImageSourceGetType(source) as String? ?? "?") \(info[kCGImagePropertyProfileName] ?? "?") \(data.count) byte")
        XCTAssertEqual(info[kCGImagePropertyProfileName] as? String, "Display P3")
        let exif = info[kCGImagePropertyExifDictionary] as? [CFString: Any]
        XCTAssertEqual(exif?[kCGImagePropertyExifISOSpeedRatings] as? [Int], [125])
        XCTAssertEqual((info[kCGImagePropertyTIFFDictionary] as? [CFString: Any])?[kCGImagePropertyTIFFModel] as? String, "iPhone thu")

        // Lưu được vào app và đọc lại được ảnh nhỏ.
        let store = CaptureStore()
        let item = try XCTUnwrap(store.addPhoto(data: data, assetID: "thu"))
        defer { store.remove([item]) }
        let thumbnail = await CaptureStore.thumbnail(for: item, url: store.url(for: item))
        XCTAssertEqual(thumbnail?.size.height ?? 0, 240, accuracy: 2)

        // Cầm máy ngang: ảnh xoay cho đứng thẳng, phía trên cũ nằm bên phải.
        photos.turn = 90
        let wide = try await picture(photos, settings)
        XCTAssertEqual([wide.width, wide.height], [2112, 1584])
        assertColor(wide, at: CGPoint(x: 2108, y: 300), is: .red, "cam ngang, ben phai")
        assertColor(wide, at: CGPoint(x: 3, y: 300), is: .blue, "cam ngang, ben trai")
        photos.turn = 270
        let other = try await picture(photos, settings)
        assertColor(other, at: CGPoint(x: 3, y: 300), is: .red, "cam ngang chieu kia, ben trai")

        // Chia đôi: mỗi camera một nửa.
        photos.turn = 0
        settings.layout = .split
        let split = try await picture(photos, settings)
        assertColor(split, at: CGPoint(x: 300, y: 100), is: .red, "chia doi, nua tren")
        assertColor(split, at: CGPoint(x: 300, y: 950), is: .blue, "chia doi, nua tren")
        assertColor(split, at: CGPoint(x: 300, y: 1600), is: .green, "chia doi, nua duoi")

        // Camera trước làm khung lớn.
        settings.layout = .pip
        settings.backIsMain = false
        let front = try await picture(photos, settings)
        XCTAssertEqual([front.width, front.height], [1512, 2016])
        assertColor(front, at: CGPoint(x: 300, y: 1000), is: .green, "camera truoc lam khung lon")

        // Thiếu ảnh của một camera thì báo hỏng để app lấy khung đang xem.
        photos.front = nil
        let missing: Data? = await withCheckedContinuation { continuation in
            PhotoComposer().compose(photos, settings: settings) { continuation.resume(returning: $0) }
        }
        XCTAssertNil(missing)
    }

    /// Ảnh camera sau có lọc màu / làm đẹp vẫn đủ điểm ảnh: 48 MP giữ 48 MP, mức 24 MP thì thu từ 48 về đúng 5712x4284.
    @MainActor
    func testEditedPhotoKeepsFullResolution() async throws {
        let original = try makePhoto(width: 6048, height: 8064, top: .red, bottom: .blue)
        var settings = RenderSettings()
        settings.shape = .photo
        settings.dualCapture = false
        settings.colorFilter = .warm
        settings.beautyBack = .standard
        let full = try await picture(CameraPhotos(back: original, maxPixels: 6048 * 8064), settings)
        XCTAssertEqual([full.width, full.height], [6048, 8064])
        assertColor(full, at: CGPoint(x: 3000, y: 4), is: .red, "48 MP, mep tren")
        assertColor(full, at: CGPoint(x: 3000, y: 8058), is: .blue, "48 MP, mep duoi")
        let medium = try await picture(CameraPhotos(back: original, turn: 90, maxPixels: 4284 * 5712), settings)
        XCTAssertEqual([medium.width, medium.height], [5712, 4284])
        assertColor(medium, at: CGPoint(x: 5708, y: 2000), is: .red, "24 MP cam ngang, ben phai")
        assertColor(medium, at: CGPoint(x: 3, y: 2000), is: .blue, "24 MP cam ngang, ben trai")
    }

    /// Ảnh camera có phần sáng HDR thì ảnh ghép cũng phải còn.
    func testPhotoKeepsHDR() async throws {
        guard #available(iOS 18.0, *) else { throw XCTSkip("Can iOS 18") }
        let size = CGRect(x: 0, y: 0, width: 600, height: 800)
        let linear = try XCTUnwrap(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        let gray = CIImage(color: CIColor(red: 0.2, green: 0.2, blue: 0.2)).cropped(to: size)
        let half = CGRect(x: 0, y: 0, width: 600, height: 400)
        let white = CIImage(color: .white).cropped(to: half).composited(over: gray)
        let glow = CIImage(color: try XCTUnwrap(CIColor(red: 4, green: 4, blue: 4, colorSpace: linear)))
            .cropped(to: half).composited(over: gray)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let made = CIContext().heifRepresentation(of: white, format: .RGBA8, colorSpace: space, options: [.hdrImage: glow])
        guard let original = made else { throw XCTSkip("May gia lap khong ghi duoc HEIC co HDR") }
        func headroom(_ data: Data) -> Float { CIImage(data: data, options: [.expandToHDR: true])?.contentHeadroom ?? 0 }
        print("HDR goc: \(headroom(original))")
        try XCTSkipUnless(headroom(original) > 1.05, "May gia lap khong doc duoc HDR")

        var settings = RenderSettings()
        settings.shape = .photo
        settings.dualCapture = false
        let result = headroom(try await compose(CameraPhotos(back: original), settings))
        print("HDR anh ghep: \(result)")
        XCTAssertGreaterThan(result, 1.5)
    }

    private func compose(_ photos: CameraPhotos, _ settings: RenderSettings) async throws -> Data {
        let composer = PhotoComposer()
        let data: Data? = await withCheckedContinuation { continuation in
            composer.compose(photos, settings: settings) { continuation.resume(returning: $0) }
        }
        return try XCTUnwrap(data)
    }

    private func picture(_ photos: CameraPhotos, _ settings: RenderSettings) async throws -> CGImage {
        let data = try await compose(photos, settings)
        return try XCTUnwrap(UIImage(data: data)?.cgImage)
    }

    /// Ảnh giả như camera chụp ra: hai màu trên dưới, kèm thông tin chụp.
    private func makePhoto(width: Int, height: Int, top: CIColor, bottom: CIColor) throws -> Data {
        let size = CGRect(x: 0, y: 0, width: width, height: height)
        let info: [String: Any] = [
            kCGImagePropertyExifDictionary as String: [kCGImagePropertyExifISOSpeedRatings as String: [125]],
            kCGImagePropertyTIFFDictionary as String: [kCGImagePropertyTIFFModel as String: "iPhone thu"]
        ]
        let image = CIImage(color: top).cropped(to: size)
            .composited(over: CIImage(color: .black).cropped(to: size))
        let picture = CIImage(color: bottom).cropped(to: CGRect(x: 0, y: 0, width: width, height: height / 2))
            .composited(over: image)
            .settingProperties(info)
        return try XCTUnwrap(CIContext().jpegRepresentation(of: picture, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!))
    }

    /// Ảnh và video vừa tạo phải vào được ứng dụng Ảnh thật của máy giả lập.
    func testSavesToPhotosApp() async throws {
        try XCTSkipUnless(PhotoLibrary.canAdd, "may gia lap chua duoc cap quyen Anh")
        let files = try await record(frames: 45)
        let video = try XCTUnwrap(files.main, "khong co video: \(files.problem ?? "?")")
        let videoResult = await PhotoLibrary.save(video, kind: .video)
        XCTAssertNotNil(videoResult.assetID, "luu video: \(videoResult)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: video.path), "ban trong app phai con de xem lai")

        let photo = FileManager.default.temporaryDirectory.appendingPathComponent("test.jpg")
        try await takePhoto().write(to: photo)
        let photoResult = await PhotoLibrary.save(photo, kind: .photo)
        XCTAssertNotNil(photoResult.assetID, "luu anh: \(photoResult)")

        // "Bản tạm" mà Thư viện không nhận thì vẫn phải lưu được như ảnh thường.
        let proxyResult = await PhotoLibrary.save(photo, kind: .photo, isProxy: true)
        XCTAssertNotNil(proxyResult.assetID, "luu ban tam: \(proxyResult)")
    }

    // MARK: - Live Photo

    /// Live Photo có lọc màu, làm đẹp: phim dựng lại cùng màu, đúng chiều, còn tiếng. Ảnh và phim mang cùng một mã nên
    /// iOS mở được thành Live Photo, và Thư viện Ảnh nhận cả cặp.
    @MainActor
    func testEditedLivePhotoStaysLive() async throws {
        var camera = RenderSettings()
        camera.dualCapture = false
        let files = try await record(frames: 45, settings: camera)
        let movie = LiveMovie(url: try XCTUnwrap(files.main, "khong co phim: \(files.problem ?? "?")"),
                              stillTime: CMTime(value: 21, timescale: 30))
        let original = try makePhoto(width: 1512, height: 2016, top: .red, bottom: .blue)
        var settings = camera
        settings.shape = .photo
        settings.colorFilter = .warm
        settings.beautyBack = .standard

        let renderer = LiveMovieRenderer(), store = CaptureStore()
        for turn in [0, 90] {
            let pair = UUID().uuidString
            let made = try await compose(CameraPhotos(back: original, turn: turn, livePair: pair), settings)
            print("anh ghep da co ma live: \(LivePhotoPair.identifier(of: made) == pair)")
            let photo = LivePhotoPair.tagged(made, with: pair)
            XCTAssertEqual(LivePhotoPair.identifier(of: photo), pair)
            let picture = try XCTUnwrap(UIImage(data: photo)?.cgImage)
            XCTAssertEqual([picture.width, picture.height], turn == 0 ? [1512, 2016] : [2016, 1512])

            let rendered = await renderer.render(movie, settings: settings, turn: turn, identifier: pair)
            let edited = try XCTUnwrap(rendered, "khong dung lai duoc phim, xoay \(turn)")
            try await checkVideo(edited, minimumDuration: 1, size: turn == 0 ? Canvas.size : CGSize(width: 1920, height: 1080))
            let image = try await frame(of: edited)
            assertColor(image, at: turn == 0 ? CGPoint(x: 540, y: 100) : CGPoint(x: 1900, y: 540), is: .red, "phim live, xoay \(turn)")
            assertColor(image, at: turn == 0 ? CGPoint(x: 540, y: 1800) : CGPoint(x: 20, y: 540), is: .blue, "phim live, xoay \(turn)")

            let asset = AVURLAsset(url: edited)
            let tag = try await asset.load(.metadata).first { $0.identifier == .quickTimeMetadataContentIdentifier }
            let tagged = try await tag?.load(.stringValue)
            XCTAssertEqual(tagged, pair)
            let still = try await stillTime(of: asset)
            XCTAssertEqual(still, 0.7, accuracy: 0.04)

            let item = try XCTUnwrap(store.addPhoto(data: photo, assetID: "thu", movie: edited))
            let movieURL = try XCTUnwrap(store.movieURL(for: item))
            let live = await LivePhotoLoader.load(item, from: store)
            XCTAssertNotNil(live, "iOS khong ghep duoc anh voi phim, xoay \(turn)")
            XCTAssertEqual(CaptureStore().items.first?.movieName, item.movieName, "mo lai app van la Live Photo")

            if PhotoLibrary.canAdd {
                let saved = await PhotoLibrary.save(store.url(for: item), kind: .photo, movie: movieURL)
                let id = try XCTUnwrap(saved.assetID, "luu live: \(saved)")
                if let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject {
                    XCTAssertTrue(asset.mediaSubtypes.contains(.photoLive), "Thu vien phai nhan la Live Photo")
                    print("Thu vien nhan Live Photo: \(asset.pixelWidth)x\(asset.pixelHeight)")
                } else {
                    print("khong doc lai duoc anh trong Thu vien")
                }
            }
            let thumbnail = await CaptureStore.thumbnail(for: item, url: store.url(for: item), width: 440)
            XCTAssertNotNil(thumbnail, "o xem lai cua Live Photo bi trong")
            if turn == 0 { _ = try await snapshot(GalleryView(store: store) {}, name: "o-live", wait: 25) }
            store.remove([item])
            XCTAssertFalse(FileManager.default.fileExists(atPath: movieURL.path), "xoa anh thi phim cung phai xoa")
        }
        try? FileManager.default.removeItem(at: movie.url)
    }

    /// Mốc lúc bấm chụp ghi trong phim.
    private func stillTime(of asset: AVURLAsset) async throws -> Double {
        let tracks = try await asset.loadTracks(withMediaType: .metadata)
        let output = AVAssetReaderTrackOutput(track: try XCTUnwrap(tracks.first, "phim thieu moc thoi gian"), outputSettings: nil)
        let reader = try AVAssetReader(asset: asset)
        let adaptor = AVAssetReaderOutputMetadataAdaptor(assetReaderTrackOutput: output)
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        while let group = adaptor.nextTimedMetadataGroup() {
            if group.items.contains(where: { $0.identifier?.rawValue == "mdta/" + LivePhotoPair.stillKey }) {
                return group.timeRange.start.seconds
            }
        }
        return -1
    }

    /// iOS từ chối một lệnh chụp thì app nhận được lý do để chụp kiểu khác, không văng.
    func testRefusedCaptureDoesNotCrash() {
        let settings = AVCapturePhotoSettings()
        settings.livePhotoMovieFileURL = LiveMovie.temporaryURL()
        let shot = PhotoShot(id: settings.uniqueID, name: "thu") { _, _, _ in XCTFail("khong duoc goi") }
        let problem = shot.fire(on: AVCapturePhotoOutput(), settings: settings)
        print("iOS tu choi chup: \(problem ?? "khong")")
        XCTAssertNotNil(problem)
    }

    // MARK: - Chụp bằng 3 camera sau

    func testRearLensFollowsZoom() {
        func pick(_ zoom: CGFloat, _ current: RearLens?, settled: Bool = true, tele: CGFloat? = 5, wide: Bool = true) -> RearLens {
            RearLens.pick(for: zoom, current: current, settled: settled, teleZoom: tele, hasWide: wide)
        }
        XCTAssertEqual(pick(0.5, .main), .wide)
        XCTAssertEqual(pick(1, .wide), .main)
        XCTAssertEqual(pick(2, .main), .main)
        XCTAssertEqual(pick(4.9, .main), .main)
        XCTAssertEqual(pick(5, .main), .tele)
        XCTAssertEqual(pick(25, .main), .tele)
        XCTAssertEqual(pick(1, nil, settled: false), .main)
        // Đang kéo: xuống dưới 1x phải đổi ngay, còn lại chờ nhấc tay.
        XCTAssertEqual(pick(0.7, .main, settled: false), .wide)
        XCTAssertEqual(pick(1.5, .wide, settled: false), .wide)
        XCTAssertEqual(pick(6, .main, settled: false), .main)
        XCTAssertEqual(pick(3, .tele, settled: false), .tele)
        // Máy thiếu ống kính thì dùng ống chính.
        XCTAssertEqual(pick(0.5, .main, wide: false), .main)
        XCTAssertEqual(pick(10, .main, tele: nil), .main)
    }

    func testRearPhotoSizeLikeCameraApp() {
        let sizes = [(4032, 3024), (5712, 4284), (8064, 6048)].map { CMVideoDimensions(width: $0.0, height: $0.1) }
        func megapixels(_ lens: RearLens, _ zoom: CGFloat, largest: Bool = false,
                        from list: [CMVideoDimensions]? = nil) -> Int? {
            RearPhotoSize.pick(from: list ?? sizes, lens: lens, lensZoom: zoom, largest: largest)
                .map(RearPhotoSize.megapixels)
        }
        XCTAssertEqual(megapixels(.main, 1), 24)
        XCTAssertEqual(megapixels(.main, 1.5), 24)
        XCTAssertEqual(megapixels(.main, 2), 12)
        XCTAssertEqual(megapixels(.main, 1, largest: true), 48)
        XCTAssertEqual(megapixels(.main, 1.5, largest: true), 24)
        // Có lọc màu / làm đẹp: chụp 48 MP rồi thu về, vì iOS không đưa bản 24 MP hoàn chỉnh cho app. 12 MP thì giữ.
        func requested(_ target: CMVideoDimensions, plain: Bool, from list: [CMVideoDimensions]? = nil) -> Int {
            RearPhotoSize.megapixels(RearPhotoSize.request(for: target, from: list ?? sizes, plain: plain))
        }
        XCTAssertEqual(requested(sizes[1], plain: true), 24)
        XCTAssertEqual(requested(sizes[1], plain: false), 48)
        XCTAssertEqual(requested(sizes[2], plain: false), 48)
        XCTAssertEqual(requested(sizes[0], plain: false), 12)
        XCTAssertEqual(requested(sizes[1], plain: false, from: [sizes[0], sizes[1]]), 24)
        XCTAssertEqual(megapixels(.tele, 1, largest: true), 12)
        // Ống góc rộng chỉ có 12 và 48 MP.
        XCTAssertEqual(megapixels(.wide, 1, from: [sizes[0], sizes[2]]), 12)
        XCTAssertEqual(megapixels(.wide, 1, largest: true, from: [sizes[0], sizes[2]]), 48)
        XCTAssertNil(megapixels(.main, 1, from: []))
    }

    /// Camera ở khung lớn không bao giờ bị làm mềm; chia đôi thì cả hai cùng nét nếu máy kham được.
    func testMainCameraAlwaysSharp() {
        for highRate in [false, true] {
            let measured = CapturePlan.toMeasure(highRate: highRate, largerHeights: [])
            for frontSmall in [false, true] {
                let backMain = CapturePlan.wanted(frontSmall: frontSmall, backSmall: false, highRate: highRate)
                XCTAssertTrue(backMain.allSatisfy(\.backSharp))
                XCTAssertTrue(backMain.allSatisfy(measured.contains))
                if !frontSmall { XCTAssertTrue(backMain[0].frontSharp) }
            }
            let frontMain = CapturePlan.wanted(frontSmall: false, backSmall: true, highRate: highRate)
            XCTAssertTrue(frontMain.allSatisfy(\.frontSharp))
            XCTAssertTrue(frontMain.allSatisfy(measured.contains))
        }
        let split = CapturePlan.wanted(frontSmall: false, backSmall: false, highRate: true)
        XCTAssertEqual(split.count, 2)
        let cool = CapturePlan.Cost(hardware: 0.75, pressure: 0.9)
        let hot = CapturePlan.Cost(hardware: 0.8, pressure: 1.9)
        let impossible = CapturePlan.Cost(hardware: 1.2, pressure: 0.5)
        XCTAssertEqual(CapturePlan.best(of: split, costs: [split[0]: cool, split[1]: cool]), split[0])
        XCTAssertEqual(CapturePlan.best(of: split, costs: [split[0]: hot, split[1]: cool]), split[1])
        XCTAssertEqual(CapturePlan.best(of: split, costs: [split[0]: impossible, split[1]: hot]), split[1])
        XCTAssertNil(CapturePlan.best(of: split, costs: [split[0]: impossible]))
    }

    /// Các mục trên nút Camera Control đi theo những gì chỉnh trên màn hình.
    @MainActor
    func testCameraButtonFollowsApp() throws {
        let stops: [CGFloat] = [0.5, 1, 2, 5]
        XCTAssertEqual([0.5, 0.9, 1, 1.9, 2, 4.9, 15].map { LensStops.index(for: $0, in: stops) }, [0, 0, 1, 1, 2, 2, 3])
        XCTAssertEqual(stops.map { LensStops.title($0) }, ["0,5×", "1×", "2×", "5×"])

        guard #available(iOS 18.0, *) else { throw XCTSkip("Nút Camera Control cần iOS 18") }
        let model = CameraModel()
        let button = CameraButton(model: model, stops: stops)
        let pickers = button.controls.compactMap { $0 as? AVCaptureIndexPicker }
        let skin = try XCTUnwrap(button.controls.compactMap { $0 as? AVCaptureSlider }.first)
        XCTAssertEqual(pickers.map(\.selectedIndex), [1, 0, 0, 0], "Ống kính, khung lớn, bộ lọc, chế độ")
        XCTAssertEqual(skin.value, 55)
        XCTAssertFalse(skin.isEnabled, "video chi lam dep sau khi quay")

        model.colorFilter = .mono
        model.mode = .photo
        button.sync()
        XCTAssertEqual(pickers.map(\.selectedIndex), [1, 0, 4, 1])
        XCTAssertTrue(skin.isEnabled)
        // Mục "Mịn da" chỉnh camera đang hiện: ẢNH chỉ có camera sau, về VIDEO hai camera thì lại là camera trước.
        if model.supportsDualCapture {
            XCTAssertEqual(skin.value, 0)
            model.beautyBack.smoothing = 0.8
            button.sync()
            XCTAssertEqual(skin.value, 80)
        }
        model.mode = .video
        button.sync()
        XCTAssertEqual(skin.value, 55)
        XCTAssertEqual(pickers.map(\.selectedIndex), [1, 0, 4, 0])
    }

    /// iOS chỉ cho chọn DualCam làm app của nút Camera Control khi có đủ hai phần mở rộng này.
    func testAppCarriesCameraButtonExtensions() throws {
        let app = Bundle.main.bundleURL
        let capture = try XCTUnwrap(Bundle(url: app.appendingPathComponent("Extensions/DualCamCapture.appex")))
        let attributes = capture.infoDictionary?["EXAppExtensionAttributes"] as? [String: Any]
        XCTAssertEqual(attributes?["EXExtensionPointIdentifier"] as? String, "com.apple.securecapture")
        let controls = try XCTUnwrap(Bundle(url: app.appendingPathComponent("PlugIns/DualCamControls.appex")))
        let point = controls.infoDictionary?["NSExtension"] as? [String: Any]
        XCTAssertEqual(point?["NSExtensionPointIdentifier"] as? String, "com.apple.widgetkit-extension")
        for part in [capture, controls] {
            XCTAssertEqual(part.infoDictionary?["CFBundleVersion"] as? String,
                           Bundle.main.infoDictionary?["CFBundleVersion"] as? String)
            XCTAssertTrue(part.bundleIdentifier?.hasPrefix("vn.appcamera.dualcam.") == true)
        }
    }

    /// Camera sau mặc định không làm đẹp; từ 1x trở lên dùng ống kính chính.
    func testBackCameraDefaultsKeepDetail() {
        XCTAssertFalse(BeautyParams.off.isActive)
        XCTAssertFalse(RenderSettings().beautyBack.isActive)
        var lens = LensInfo()
        XCTAssertTrue(lens.needsOtherLens(at: 0.5))
        XCTAssertFalse(lens.needsOtherLens(at: 1))
        XCTAssertFalse(lens.needsOtherLens(at: 5))
        lens.teleZoom = 5
        XCTAssertTrue(lens.needsOtherLens(at: 5))
    }

    /// App bị tắt giữa chừng: lần mở sau nhặt lại video xem được, xoá file hỏng.
    @MainActor
    func testRecoversInterruptedRecording() async throws {
        for url in CaptureStore.interruptedRecordings() { try FileManager.default.removeItem(at: url) }
        let files = try await record(frames: 45)
        let video = try XCTUnwrap(files.main, "khong co video: \(files.problem ?? "?")")
        let broken = FileManager.default.temporaryDirectory
            .appendingPathComponent(MovieRecorder.filePrefix + UUID().uuidString).appendingPathExtension("mov")
        try Data("hong".utf8).write(to: broken)

        let found = CaptureStore.interruptedRecordings()
        XCTAssertEqual(Set(found.map(\.lastPathComponent)), [video.lastPathComponent, broken.lastPathComponent])
        let store = CaptureStore()
        let before = store.items.count
        let count = await store.recover(found)
        XCTAssertEqual(count, 1)
        XCTAssertEqual(store.items.count, before + 1)
        XCTAssertNil(store.items.first?.assetID, "phai duoc dua vao Anh sau do")
        XCTAssertTrue(CaptureStore.interruptedRecordings().isEmpty)
        if let item = store.items.first { store.remove([item]) }
    }

    /// Làm đẹp phải chạy được và không làm sai màu da.
    func testBeautyKeepsSkinColor() throws {
        let buffer = try makeCameraBuffer(top: .skin, bottom: .skin)
        let input = CIImage(cvPixelBuffer: buffer)
        let face = DetectedFace(observation: VNFaceObservation(boundingBox: CGRect(x: 0.3, y: 0.4, width: 0.4, height: 0.25)))
        let context = FrameProcessor.makeContext()
        let params = BeautyParams(smoothing: 0.55, brightening: 0.25, slimming: 0.4, eyes: 0.4, teeth: 0.4)
        let output = BeautyFilter().apply(to: input, face: face, params: params)
        XCTAssertEqual(output.extent, input.extent)

        let before = try XCTUnwrap(context.createCGImage(input, from: input.extent))
        let after = try XCTUnwrap(context.createCGImage(output, from: input.extent))
        let center = CGPoint(x: 540, y: 1920 * (1 - 0.525))
        let a = pixel(before, at: center), b = pixel(after, at: center)
        for (x, y) in zip(a, b) {
            XCTAssertGreaterThanOrEqual(y + 2, x, "da khong duoc toi di: \(a) -> \(b)")
            XCTAssertLessThan(y - x, 40, "da sang qua muc: \(a) -> \(b)")
        }
        let corner = CGPoint(x: 30, y: 30)
        XCTAssertEqual(pixel(before, at: corner), pixel(after, at: corner), "ngoai khuon mat phai giu nguyen")
    }

    /// Mặt thiếu mắt, mày, môi hay miệng ngậm vẫn dùng đúng một chuỗi bộ lọc: đổi chuỗi là GPU phải biên dịch lại.
    func testBeautyKeepsOneFilterChain() throws {
        let input = CIImage(cvPixelBuffer: try makeCameraBuffer(top: .skin, bottom: .skin))
        func part(_ x: Double, _ y: Double, _ w: Double, _ h: Double) -> CGRect { CGRect(x: x, y: y, width: w, height: h) }
        var full = DetectedFace(observation: VNFaceObservation(boundingBox: part(0.3, 0.4, 0.4, 0.25)))
        full.leftEye = part(0.38, 0.54, 0.08, 0.015)
        full.rightEye = part(0.54, 0.54, 0.08, 0.015)
        full.leftBrow = part(0.37, 0.57, 0.10, 0.012)
        full.rightBrow = part(0.53, 0.57, 0.10, 0.012)
        full.lips = part(0.42, 0.45, 0.16, 0.03)
        full.innerLips = part(0.44, 0.455, 0.12, 0.02)
        var turned = full
        turned.rightEye = nil
        turned.rightBrow = nil
        var closed = full
        closed.innerLips = part(0.44, 0.465, 0.12, 0.001)
        let bare = DetectedFace(observation: VNFaceObservation(boundingBox: full.boundingBox))

        func names(_ image: CIImage) -> [String] {
            // Chỉ giữ tên từng bước, bỏ mọi con số (vị trí, cỡ, địa chỉ bộ nhớ) và mã tính từ các con số đó.
            image.debugDescription.replacingOccurrences(of: "recipe=\\S*|0x[0-9a-f]+|[-+0-9.]+(e[-+]?[0-9]+)?", with: "", options: .regularExpression)
                .components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
        }
        let everything = BeautyParams(smoothing: 0.55, brightening: 0.25, slimming: 0.4, eyes: 0.4, teeth: 0.4)
        for params in [BeautyParams.standard, everything] {
            let expected = names(BeautyFilter().apply(to: input, face: full, params: params))
            XCTAssertGreaterThan(expected.count, 20, "\(expected)")
            for (label, face) in [("nghieng", turned), ("ngam mieng", closed), ("chi co khung mat", bare)] {
                XCTAssertEqual(names(BeautyFilter().apply(to: input, face: face, params: params)), expected, label)
            }
        }
        let same = BeautyFilter().apply(to: input, face: nil, params: everything)
        XCTAssertEqual(names(same), names(input), "khong co mat thi hinh giu nguyen")
    }

    /// Đông người: chỉ mặt to nhất được làm đẹp, không nhảy qua lại giữa hai mặt gần bằng nhau.
    func testOnlyLargestFaceIsBeautified() throws {
        let tracker = FaceTracker()
        func step(_ boxes: [CGRect]) -> [DetectedFace] {
            var found = boxes.map { DetectedFace(observation: VNFaceObservation(boundingBox: $0)) }
            if let main = tracker.mainIndex(in: boxes) { found[main].isMain = true }
            let faces = tracker.update(with: found)
            XCTAssertLessThanOrEqual(faces.filter(\.isMain).count, 1, "khong bao gio lam dep hai mat")
            return faces
        }
        func mainX(_ faces: [DetectedFace]) -> CGFloat? { faces.first(where: \.isMain).map(\.boundingBox.midX) }
        func face(_ x: CGFloat, _ size: CGFloat) -> CGRect { CGRect(x: x - size / 2, y: 0.5, width: size, height: size) }

        XCTAssertTrue(step([]).isEmpty)
        // Ba mặt: chọn mặt to nhất, thứ tự tìm thấy không quan trọng.
        let first = step([face(0.2, 0.08), face(0.5, 0.20), face(0.8, 0.10)])
        XCTAssertEqual(first.count, 3, "van dem va ve khung du moi mat")
        XCTAssertEqual(try XCTUnwrap(mainX(first)), 0.5, accuracy: 0.01)
        // Mặt khác nhỉnh hơn một chút: vẫn giữ mặt cũ.
        for _ in 0..<5 {
            XCTAssertEqual(try XCTUnwrap(mainX(step([face(0.8, 0.21), face(0.5, 0.20)]))), 0.5, accuracy: 0.01)
        }
        // Mặt đang chọn lỡ mất dấu một nhịp: giữ chỗ cho nó, không nhảy sang người khác.
        XCTAssertEqual(try XCTUnwrap(mainX(step([face(0.8, 0.21)]))), 0.5, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(mainX(step([face(0.8, 0.21), face(0.5, 0.20)]))), 0.5, accuracy: 0.01)
        // Mặt khác to hơn hẳn: đổi sang mặt đó.
        XCTAssertEqual(try XCTUnwrap(mainX(step([face(0.8, 0.30), face(0.5, 0.20)]))), 0.8, accuracy: 0.01)
        // Người đó đi hẳn: một lát sau chuyển sang người còn lại.
        var last: [DetectedFace] = []
        for _ in 0..<10 { last = step([face(0.5, 0.20)]) }
        XCTAssertEqual(try XCTUnwrap(mainX(last)), 0.5, accuracy: 0.01)
        for _ in 0..<10 { last = step([]) }
        XCTAssertTrue(last.isEmpty)
    }

    /// Hai camera cùng hiện thì chỉ camera trước làm đẹp; hiện một camera thì camera đó.
    @MainActor
    func testBeautyFollowsShownCamera() {
        var settings = RenderSettings()
        settings.beautyBack = .standard
        for backIsMain in [true, false] {
            settings.backIsMain = backIsMain
            settings.dualCapture = true
            XCTAssertFalse(settings.beauty(for: .back).isActive, "quay kep khong lam dep camera sau")
            XCTAssertTrue(settings.beauty(for: .front).isActive)
        }
        settings.dualCapture = false
        XCTAssertTrue(settings.beauty(for: .back).isActive, "quay rieng camera sau van lam dep duoc")

        // Lúc quay video thì không làm đẹp gì cả, kể cả khi đang bật mức làm đẹp cho ảnh.
        let model = CameraModel()
        XCTAssertFalse(model.beautyEnabled, "nut LAM DEP khong duoc sang o che do VIDEO")
        XCTAssertFalse(model.renderSettings.beautyFront.isActive)
        XCTAssertFalse(model.renderSettings.beautyBack.isActive)
        guard model.supportsDualCapture else { return }
        // ẢNH mặc định chỉ có camera sau, để nguyên cho nét.
        model.mode = .photo
        XCTAssertEqual(model.beautyTarget, .back)
        XCTAssertFalse(model.beautyEnabled)
        model.dualCapture = true
        XCTAssertEqual(model.beautyTarget, .front)
        XCTAssertTrue(model.beautyEnabled)
        XCTAssertTrue(model.renderSettings.beautyFront.isActive)
        model.beautyBack = .standard
        model.beautyFront = .off
        XCTAssertFalse(model.beautyEnabled, "nut LAM DEP chi sang khi dang lam dep that")
        model.dualCapture = false
        XCTAssertEqual(model.beautyTarget, .back)
        XCTAssertTrue(model.beautyEnabled)
        model.mode = .video
        XCTAssertFalse(model.beautyEnabled)
        XCTAssertFalse(model.renderSettings.beautyBack.isActive)
    }

    // MARK: - Làm đẹp video sau khi quay

    /// Máy giả lập không nhận ra mặt, nên coi như có một mặt ở giữa vùng được đưa cho bộ tìm mặt.
    private static let middleFace = DetectedFace(observation: VNFaceObservation(
        boundingBox: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)))

    /// Quay kép rồi mới làm đẹp: chỉ ô camera trước đổi, phần còn lại, cỡ hình, độ dài, tiếng và video gốc giữ nguyên.
    func testBeautifiesRecordedVideo() async throws {
        let files = try await record(frames: 30, front: .skin)
        let url = try XCTUnwrap(files.main, "khong co video: \(files.problem ?? "?")")
        XCTAssertEqual(files.areas, [BeautyArea(time: 0, rect: BeautyArea.rect(for: RenderSettings()))])
        let bytes = try Data(contentsOf: url)
        let params = BeautyParams(smoothing: 0.5, brightening: 1, slimming: 0.4, eyes: 0.4, teeth: 0.4)

        let seen = Locked<Set<[Int]>>([]), steps = Locked<[Double]>([])
        let beautifier = VideoBeautifier { image in
            seen.mutate { $0.insert([image.width, image.height]) }
            return Self.middleFace
        }
        let started = Date()
        let result = try await beautifier.render(url, areas: files.areas, params: params) { value in steps.mutate { $0.append(value) } }
        defer { try? FileManager.default.removeItem(at: result) }
        print("lam dep 30 khung mat \(Int(Date().timeIntervalSince(started) * 1000)) ms")
        XCTAssertEqual(seen.get(), [[324, 432]], "chi tim mat trong o camera truoc")
        XCTAssertEqual(steps.get(), steps.get().sorted())
        XCTAssertGreaterThan(steps.get().last ?? 0, 0.9)
        try await checkVideo(result, minimumDuration: 0.9)
        let lengths = [await CaptureStore.videoDuration(url) ?? 0, await CaptureStore.videoDuration(result) ?? 0]
        XCTAssertEqual(lengths[0], lengths[1], accuracy: 0.05)
        XCTAssertEqual(try Data(contentsOf: url), bytes, "video goc phai con nguyen")

        let before = try await frame(of: url), after = try await frame(of: result)
        let pip = Canvas.pipRectTopLeft(center: Canvas.defaultPipCenter)
        let middle = CGPoint(x: pip.midX, y: pip.midY)
        XCTAssertGreaterThan(pixel(after, at: middle)[1], pixel(before, at: middle)[1] + 6, "mat phai sang len")
        for point in [CGPoint(x: 200, y: 100), CGPoint(x: 200, y: 1800), CGPoint(x: pip.midX, y: pip.maxY + 30),
                      CGPoint(x: pip.minX - 30, y: pip.midY)] {
            for (a, b) in zip(pixel(before, at: point), pixel(after, at: point)) {
                XCTAssertLessThan(abs(a - b), 9, "ngoai o camera truoc phai giu nguyen: \(point)")
            }
        }

        // Hình xem thử chỉ hiện ô camera trước, và cùng tác dụng.
        let preview = BeautyPreview { _ in Self.middleFace }
        let made = await preview.shot(of: url, at: 0.5, areas: files.areas, params: params)
        let shot = try XCTUnwrap(made)
        XCTAssertTrue(shot.hasFace && shot.isPart)
        let pair = [try XCTUnwrap(shot.original.cgImage), try XCTUnwrap(shot.edited.cgImage)]
        XCTAssertEqual(pair.map(\.width), [324, 324])
        XCTAssertGreaterThan(pixel(pair[1], at: CGPoint(x: 162, y: 216))[1], pixel(pair[0], at: CGPoint(x: 162, y: 216))[1] + 6)
        let blind = BeautyPreview { _ in nil }
        let first = await blind.firstFace(in: url, duration: 1, areas: files.areas)
        XCTAssertEqual(first, 0)
        let plain = await blind.shot(of: url, at: 0.5, areas: [], params: params)
        XCTAssertEqual(plain?.hasFace, false)
        XCTAssertEqual(plain?.isPart, false)

        // Cắt trước, làm đẹp sau: vẫn đủ hình, đủ tiếng, đúng độ dài.
        let session = try XCTUnwrap(AVAssetExportSession(asset: AVURLAsset(url: url), presetName: AVAssetExportPresetPassthrough))
        let piece = FileManager.default.temporaryDirectory.appendingPathComponent("cat-\(UUID().uuidString).mov")
        session.outputURL = piece
        session.outputFileType = .mov
        session.timeRange = CMTimeRange(start: CMTime(value: 4, timescale: 10), end: CMTime(value: 9, timescale: 10))
        await session.export()
        XCTAssertEqual(session.status, .completed)
        let short = try await beautifier.render(piece, areas: BeautyArea.trimmed(files.areas, from: 0.4), params: params)
        try await checkVideo(short, minimumDuration: 0.4)
        let shortLength = await CaptureStore.videoDuration(short) ?? 0
        XCTAssertEqual(shortLength, 0.5, accuracy: 0.1)
        for file in [piece, short] { try FileManager.default.removeItem(at: file) }
    }

    /// Làm đẹp phải tự nhiên: hết mụn, hết ửng đỏ nhưng còn vân da, tóc và nền không đổi, cổ sáng theo mặt, da nào cũng đúng.
    /// Khuôn mặt được vẽ ra; ảnh trước / sau lưu lại để xem bằng mắt.
    func testVideoBeautyLooksNatural() throws {
        let context = FrameProcessor.makeContext()
        for (name, tone) in [("da-sang", [205.0, 163, 140]), ("da-ngam", [120, 82, 64])] {
            let picture = Portrait(skin: tone)
            let image = CIImage(cgImage: try picture.draw())
            func retouched(_ params: BeautyParams) throws -> CGImage {
                let painter = BeautyPainter(context: context, params: params, interval: 0.03) { _ in picture.face }
                return try XCTUnwrap(context.createCGImage(painter.paint(image, at: 0), from: image.extent))
            }
            let before = try XCTUnwrap(context.createCGImage(image, from: image.extent))
            let soft = try retouched(.natural)
            let full = try retouched(BeautyParams(smoothing: 1, brightening: 1, slimming: 0, eyes: 0, teeth: 0))
            let warped = try retouched(BeautyParams(smoothing: 1, brightening: 1, slimming: 1, eyes: 1, teeth: 1))
            for (label, shot) in [("truoc", before), ("tu-nhien", soft), ("het-thanh", full), ("het-thanh-thon", warped)] {
                try XCTUnwrap(UIImage(cgImage: shot).pngData()).write(to: URL(fileURLWithPath: "/tmp/dualcam-\(name)-\(label).png"))
            }

            let old = Pixels(before)
            for (label, shot, texture, spots, flush) in [("tu nhien", soft, 0.32, 0.40, 0.42), ("het thanh", full, 0.15, 0.38, 0.36)] {
                let new = Pixels(shot)
                let kept = new.texture(in: picture.cheek) / old.texture(in: picture.cheek)
                let left = picture.spots.map { new.spot($0) }.reduce(0, +) / picture.spots.map { old.spot($0) }.reduce(0, +)
                func change(_ rect: CGRect) -> Double { new.mean(in: rect) - old.mean(in: rect) }
                let face = change(picture.cheek), neck = change(picture.neck)
                func flushed(_ shot: Pixels) -> Double { shot.redness(in: picture.flush) - shot.redness(in: picture.plain) }
                let red = abs(flushed(new)) / flushed(old)
                print("\(name) \(label): van da con \(kept), mun con \(left), ung do con \(red), ma +\(face), co +\(neck), toc \(change(picture.hair)), nen \(change(picture.background))")
                XCTAssertGreaterThan(kept, texture, "\(name) \(label): mat van da, da thanh nhua")
                XCTAssertLessThan(kept, 1.05, "\(name) \(label): van da bi dam len")
                XCTAssertLessThan(left, spots, "\(name) \(label): mun khong mo di")
                XCTAssertLessThan(red, flush, "\(name) \(label): cho ung do chua deu mau")
                XCTAssertGreaterThan(face, 0.5, "\(name) \(label): da khong sang len")
                XCTAssertLessThan(face, 32, "\(name) \(label): sang qua muc")
                XCTAssertEqual(neck, face, accuracy: max(2.5, face * 0.4), "\(name) \(label): mat va co lech mau")
                for (place, rect) in [("toc", picture.hair), ("nen", picture.background), ("nen sat mat", picture.besideFace)] {
                    XCTAssertEqual(change(rect), 0, accuracy: 1.5, "\(name) \(label): \(place) bi doi theo")
                }
            }
        }
    }

    /// Khung đầu phải biên dịch bộ lọc nhưng không được quá lâu, các khung sau dùng lại. Mức mở đầu không thon mặt, to mắt
    /// nên chuỗi bộ lọc khác với mức đủ thứ: đo cả hai.
    func testNaturalBeautyStartsQuickly() throws {
        let context = FrameProcessor.makeContext()
        let image = CIImage(cvPixelBuffer: try makeCameraBuffer(top: .skin, bottom: .skin))
        let areas = [BeautyArea(time: 0, rect: BeautyArea.rect(for: RenderSettings()))]
        let target = try makeCameraBuffer(top: .skin, bottom: .skin)
        for (name, params) in [("muc mo dau", BeautyParams.natural),
                               ("du thu", BeautyParams(smoothing: 0.45, brightening: 0.9, slimming: 0.4, eyes: 0.4, teeth: 0.4))] {
            let painter = BeautyPainter(context: context, params: params, areas: areas, interval: 0.03) { _ in Self.middleFace }
            let times: [Int] = try (0..<5).map { index -> Int in
                let started = Date()
                let destination = CIRenderDestination(pixelBuffer: target)
                destination.colorSpace = nil
                _ = try context.startTask(toRender: painter.paint(image, at: Double(index) / 30), to: destination).waitUntilCompleted()
                return Int(Date().timeIntervalSince(started) * 1000)
            }
            print("lam dep \(name): tung khung \(times) ms")
            XCTAssertLessThan(times[0], 45_000, "\(name): khung dau qua lau")
            XCTAssertLessThan(times[4], 10_000, "\(name): khung sau van phai bien dich lai")
        }
    }

    /// Mặt hiện ra hay đi mất: tác dụng đổi dần, không bật tắt cái phụt.
    func testVideoBeautyFadesIn() throws {
        let context = FrameProcessor.makeContext()
        let image = CIImage(cvPixelBuffer: try makeCameraBuffer(top: .skin, bottom: .skin))
        var visible = false
        let painter = BeautyPainter(context: context, params: BeautyParams(smoothing: 0, brightening: 1, slimming: 0, eyes: 0, teeth: 0),
                                    interval: 0.03) { _ in visible ? Self.middleFace : nil }
        for index in 0...20 {
            visible = (5...10).contains(index)
            painter.look(image, at: Double(index) / 10)
        }
        XCTAssertTrue(painter.settle())
        func green(at seconds: Double) throws -> Int {
            let shot = try XCTUnwrap(context.createCGImage(painter.paint(image, at: seconds), from: image.extent))
            return pixel(shot, at: CGPoint(x: 540, y: 960))[1]
        }
        let plain = try green(at: 0)
        let rising = try [0.2, 0.35, 0.5, 0.75].map(green)
        XCTAssertEqual(rising, rising.sorted())
        XCTAssertGreaterThan(rising[3], plain + 6)
        XCTAssertLessThan(rising[0], rising[3] - 2, "khong duoc bat len ngay: \(plain) \(rising)")
        let falling = try [1.2, 1.6].map(green)
        XCTAssertLessThan(falling[0], rising[3] + 1)
        XCTAssertGreaterThan(falling[0], plain, "khong duoc tat ngay: \(plain) \(falling)")
        XCTAssertEqual(falling[1], plain)
        XCTAssertEqual(painter.touched, 5)

        let blind = BeautyPainter(context: context, params: .natural, interval: 0.03) { _ in nil }
        blind.look(image, at: 0)
        XCTAssertFalse(blind.settle())
    }

    /// Mất dấu mặt một lúc rồi thấy lại (quay nghiêng, chạm mép hình): đoạn đó vẫn được làm đẹp, mặt nạ đi theo đường nối.
    func testFacePathBridgesGaps() throws {
        let area = CGSize(width: 1, height: 1)
        func look(_ time: Double, x: CGFloat, eye: Bool = true, tone: Double = 0.7, area: CGSize = CGSize(width: 1, height: 1)) -> FacePath.Look {
            var face = DetectedFace(observation: VNFaceObservation(boundingBox: CGRect(x: x, y: 0.4, width: 0.2, height: 0.2)))
            if eye { face.leftEye = CGRect(x: x + 0.05, y: 0.5, width: 0.04, height: 0.02) }
            return FacePath.Look(time: time, area: area, face: face, tone: SkinTone(y: tone, cb: 0.45, cr: 0.58))
        }
        let path = FacePath([look(1, x: 0.2), look(1.4, x: 0.3, eye: false, tone: 0.72), look(4, x: 0.3), look(4.5, x: 0.75),
                             look(6, x: 0.3), look(6.1, x: 0.3, area: CGSize(width: 0.3, height: 0.3))])
        let middle = try XCTUnwrap(path.spot(at: 1.2, area: area))
        XCTAssertEqual(middle.level, 1)
        XCTAssertEqual(middle.face.boundingBox.minX, 0.25, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(middle.face.leftEye).minX, 0.30, accuracy: 0.001, "mat chi thay o mot lan van di theo khung mat")
        XCTAssertEqual(middle.tone.y, 0.71, accuracy: 0.002)
        XCTAssertNil(path.spot(at: 2.7, area: area), "mat mat lau thi thoi")
        XCTAssertNil(path.spot(at: 0.5, area: area))
        XCTAssertEqual(try XCTUnwrap(path.spot(at: 0.825, area: area)).level, 0.5, accuracy: 0.01)
        let jump = try XCTUnwrap(path.spot(at: 4.2, area: area))
        XCTAssertLessThan(jump.level, 1, "hai mat o xa nhau la hai nguoi, khong noi")
        XCTAssertEqual(jump.face.boundingBox.minX, 0.3, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(path.spot(at: 6.05, area: area)).level, 1, accuracy: 0.001)
        XCTAssertNil(path.spot(at: 7, area: area), "vung khac thi khong tinh")
        XCTAssertTrue(FacePath([]).isEmpty)
    }

    /// Làm mịn không được làm nhoè đường hàm: ranh giới mặt và cổ (cổ tối hơn chút) phải còn rõ. Bản 3.1 chỉ còn 65%.
    func testVideoBeautyKeepsJawline() throws {
        let context = FrameProcessor.makeContext()
        let size = CGSize(width: 900, height: 1200), skin = CIColor(red: 205 / 255, green: 163 / 255, blue: 140 / 255)
        let face = DetectedFace(observation: VNFaceObservation(boundingBox: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)))
        // Ranh giới ngang, cách đỉnh hình 820 điểm, hơi mềm như ảnh thật.
        func strips(_ shot: CGImage) -> Double {
            let pixels = Pixels(shot)
            return pixels.mean(in: CGRect(x: 380, y: 806, width: 140, height: 8)) - pixels.mean(in: CGRect(x: 380, y: 826, width: 140, height: 8))
        }
        for (shade, least) in [(0.80, 0.84), (0.88, 0.72)] {
            let dark = CIColor(red: skin.red * shade, green: skin.green * shade, blue: skin.blue * shade)
            let image = CIImage(color: skin).cropped(to: CGRect(x: 0, y: 380, width: 900, height: 820))
                .composited(over: CIImage(color: dark).cropped(to: CGRect(x: 0, y: 0, width: 900, height: 380)))
                .clampedToExtent().applyingGaussianBlur(sigma: 2).cropped(to: CGRect(origin: .zero, size: size))
            let painter = BeautyPainter(context: context, params: .natural, interval: 0.03) { _ in face }
            let before = try XCTUnwrap(context.createCGImage(image, from: image.extent))
            let after = try XCTUnwrap(context.createCGImage(painter.paint(image, at: 0), from: image.extent))
            let kept = strips(after) / strips(before)
            print("duong ham \(shade): con \(kept)")
            XCTAssertGreaterThan(kept, least, "duong ham bi nhoe")
            XCTAssertLessThan(kept, 1.15, "duong ham bi gat len")
        }
    }

    /// Da hồng tái ấm lên, da video HDR bớt cam; da đã vàng, da dưới đèn vàng giữ tỉ lệ cũ; da ngăm đổi ít hơn da sáng.
    func testSkinColourGoal() {
        /// Phần vàng của chính màu da đó đổi bao nhiêu lần.
        func change(_ red: Double, _ green: Double, _ blue: Double, deep: Bool = false) -> Double {
            let tone = SkinTone(red: red / 255, green: green / 255, blue: blue / 255), tint = tone.tint(deep: deep)
            let yellow = 0.5 - tone.cb
            return (tint.keep * yellow + tint.add * (tone.cr - 0.5)) / yellow
        }
        XCTAssertGreaterThan(change(205, 166, 155), 1.4)
        XCTAssertLessThan(change(205, 166, 155), 1.61)
        XCTAssertEqual(change(215, 150, 95), 1, accuracy: 0.01)
        XCTAssertLessThan(change(211, 190, 167, deep: true), 0.95)
        XCTAssertGreaterThan(change(211, 190, 167, deep: true), 0.87)
        XCTAssertLessThan(change(120, 82, 64), change(205, 163, 140))
    }

    /// Đổi kiểu ghép giữa chừng, có tạm dừng: chỗ của camera trước được ghi đúng giây trong file, cắt video thì dời theo.
    @MainActor
    func testRemembersWhereFrontCameraIs() async throws {
        let files = try await record(frames: 40, pauseBetween: 10..<20) { index, processor in
            if index == 20 { processor.settings.mutate { $0.layout = .split } }
            if index == 30 { processor.settings.mutate { $0.backIsMain = false } }
        }
        let url = try XCTUnwrap(files.main, "khong co video: \(files.problem ?? "?")")
        let low = CGRect(x: 0, y: 0, width: 1, height: 0.5), high = CGRect(x: 0, y: 0.5, width: 1, height: 0.5)
        XCTAssertEqual(files.areas.map(\.rect), [BeautyArea.rect(for: RenderSettings()), low, high])
        for (area, time) in zip(files.areas, [0, 1.0 / 3, 2.0 / 3]) { XCTAssertEqual(area.time, time, accuracy: 0.04) }
        XCTAssertEqual(BeautyArea.rect(in: files.areas, at: 0.5), low)
        XCTAssertEqual(BeautyArea.rect(in: files.areas, at: 9), high)
        XCTAssertEqual(BeautyArea.rect(in: [], at: 1), BeautyArea.full, "video cu: lam dep ca hinh")
        let cut = BeautyArea.trimmed(files.areas, from: 0.5)
        XCTAssertEqual(cut.map(\.rect), [low, high])
        XCTAssertEqual(cut[1].time, files.areas[2].time - 0.5, accuracy: 0.001)

        var single = RenderSettings()
        single.dualCapture = false
        XCTAssertEqual(BeautyArea.rect(for: single), BeautyArea.full)
        single.dualCapture = true
        single.backIsMain = false
        XCTAssertEqual(BeautyArea.rect(for: single), BeautyArea.full, "camera truoc la khung lon")

        // Mở lại app vẫn nhớ.
        let store = CaptureStore()
        let item = try XCTUnwrap(store.addVideo(movingFrom: url, assetID: "thu", label: nil, areas: files.areas))
        defer { store.remove([item]) }
        XCTAssertEqual(CaptureStore().items.first { $0.id == item.id }?.beautyAreas, files.areas)
    }

    /// Không có mặt nào, hoặc bấm Dừng giữa chừng: báo đúng lý do và không để lại file dở.
    func testBeautifyStopsCleanly() async throws {
        func leftovers() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)
                .filter { $0.hasPrefix("DualCam-dep-") }
        }
        let files = try await record(frames: 30)
        let url = try XCTUnwrap(files.main, "khong co video: \(files.problem ?? "?")")
        let old = try leftovers()
        do {
            _ = try await VideoBeautifier { _ in nil }.render(url, areas: files.areas, params: .standard)
            XCTFail("khong co mat thi phai bao")
        } catch {
            XCTAssertEqual(error as? BeautyProblem, .noFace)
        }
        let task = Task {
            try await VideoBeautifier { _ in
                Thread.sleep(forTimeInterval: 0.2)
                return Self.middleFace
            }.render(url, areas: files.areas, params: .standard)
        }
        try await Task.sleep(nanoseconds: 700_000_000)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("da dung thi khong duoc ra video")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(try leftovers(), old)
    }

    // MARK: - Quay và chụp với hình giả

    private func makeProcessor() -> FrameProcessor {
        FrameProcessor(ciContext: FrameProcessor.makeContext(), preview: PreviewRenderer(), queue: queue)
    }

    private func record(frames: Int, pauseBetween: Range<Int>? = nil,
                        settings: RenderSettings = RenderSettings(), backScale: Int = 1,
                        fourK: Bool = false, stress: StressScene? = nil, front color: YCC = .green,
                        beforeFrame: ((Int, FrameProcessor) -> Void)? = nil) async throws -> RecordedFiles {
        let processor = makeProcessor()
        processor.settings.set(settings)
        processor.setStress(stress)
        let back = try makeCameraBuffer(top: .red, bottom: .blue, scale: backScale)
        let front = try makeCameraBuffer(top: color, bottom: color)
        let audio: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVNumberOfChannelsKey: 1,
            AVSampleRateKey: 48_000,
            AVEncoderBitRateKey: 96_000
        ]
        let startError: Error? = await withCheckedContinuation { continuation in
            processor.startRecording(audioSettings: audio, fps: 30, fourK: fourK) {
                continuation.resume(returning: $0)
            }
        }
        if let startError { throw startError }

        for index in 0..<frames {
            beforeFrame?(index, processor)
            if index == pauseBetween?.lowerBound { processor.pauseRecording() }
            if index == pauseBetween?.upperBound { processor.resumeRecording() }
            let time = CMTime(value: 30_000 + CMTimeValue(index), timescale: 30)
            let frontSample = try makeSample(front, at: time)
            let backSample = try makeSample(back, at: time)
            let audioSample = try makeSilence(at: time, duration: 1600)
            queue.sync {
                processor.handleVideo(frontSample, side: .front)
                processor.handleVideo(backSample, side: .back)
                processor.handleAudio(audioSample)
            }
            try await Task.sleep(nanoseconds: 60_000_000)
            // Máy giả lập dựng hình chậm: đợi xong khung này để không bị bỏ khung.
            while processor.inFlight.get() > 0 { try await Task.sleep(nanoseconds: 5_000_000) }
            let asked = Date()
            while !processor.recorderIsReady, Date().timeIntervalSince(asked) < 3 { try await Task.sleep(nanoseconds: 10_000_000) }
        }
        return await withCheckedContinuation { continuation in
            processor.stopRecording { continuation.resume(returning: $0) }
        }
    }

    private func takePhoto(settings: RenderSettings = RenderSettings(), backScale: Int = 1) async throws -> Data {
        let processor = makeProcessor()
        processor.settings.set(settings)
        let back = try makeCameraBuffer(top: .red, bottom: .blue, scale: backScale)
        let front = try makeCameraBuffer(top: .green, bottom: .green)
        let time = CMTime(value: 30_000, timescale: 30)
        let frontSample = try makeSample(front, at: time)
        let backSample = try makeSample(back, at: time)
        let data: Data? = await withCheckedContinuation { continuation in
            processor.capturePhoto { continuation.resume(returning: $0) }
            queue.async {
                processor.handleVideo(frontSample, side: .front)
                processor.handleVideo(backSample, side: .back)
            }
        }
        return try XCTUnwrap(data)
    }

    // MARK: - Kiểm tra kết quả

    private func checkVideo(_ url: URL, minimumDuration: Double, size expected: CGSize = Canvas.size) async throws {
        let asset = AVURLAsset(url: url)
        let (playable, duration) = try await asset.load(.isPlayable, .duration)
        XCTAssertTrue(playable)
        XCTAssertGreaterThan(duration.seconds, minimumDuration)
        let video = try await asset.loadTracks(withMediaType: .video)
        let size = try await XCTUnwrap(video.first).load(.naturalSize)
        XCTAssertEqual(size, expected)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(audio.count, 1, "thieu tieng")
    }

    private func frame(of url: URL) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        return try await generator.image(at: CMTime(value: 1, timescale: 2)).image
    }

    private enum Dominant: Int {
        case red = 0, green = 1, blue = 2
    }

    private func assertComposite(_ image: CGImage, _ name: String) {
        let pip = Canvas.pipRectTopLeft(center: Canvas.defaultPipCenter)
        assertColor(image, at: CGPoint(x: 200, y: 100), is: .red, "\(name): phia tren")
        assertColor(image, at: CGPoint(x: 200, y: 1800), is: .blue, "\(name): phia duoi")
        assertColor(image, at: CGPoint(x: pip.midX, y: pip.midY), is: .green, "\(name): o nho")
        // Quanh o nho khong co vien trang.
        for edge in [CGPoint(x: pip.minX - 2, y: pip.midY), CGPoint(x: pip.maxX + 2, y: pip.midY),
                     CGPoint(x: pip.midX, y: pip.minY - 2), CGPoint(x: pip.midX, y: pip.maxY + 2)] {
            let rgb = pixel(image, at: edge)
            XCTAssertLessThan(rgb.min() ?? 255, 120, "\(name): con vien quanh o nho \(rgb)")
        }
    }

    private func assertColor(_ image: CGImage, at point: CGPoint, is expected: Dominant, _ name: String) {
        let rgb = pixel(image, at: point)
        let top = rgb.enumerated().max { $0.element < $1.element }
        XCTAssertEqual(top?.offset, expected.rawValue, "\(name): mau \(rgb)")
        XCTAssertGreaterThan(rgb[expected.rawValue], 150, "\(name): mau \(rgb)")
    }

    /// Màu tại một điểm (gốc trên-trái).
    private func pixel(_ image: CGImage, at point: CGPoint) -> [Int] {
        var data = [UInt8](repeating: 0, count: 4)
        let context = CGContext(data: &data, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: -point.x, y: point.y - CGFloat(image.height) + 1,
                                       width: CGFloat(image.width), height: CGFloat(image.height)))
        return data.prefix(3).map(Int.init)
    }

    // MARK: - Dữ liệu giả

    private func makeCameraBuffer(top: YCC, bottom: YCC, scale: Int = 1) throws -> CVPixelBuffer {
        let width = 1080 * scale, height = 1920 * scale
        var created: CVPixelBuffer?
        let attributes: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                            attributes as CFDictionary, &created)
        let buffer = try XCTUnwrap(created)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let luma = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, 0)).assumingMemoryBound(to: UInt8.self)
        let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        for row in 0..<height {
            memset(luma + row * lumaStride, Int32(row < height / 2 ? top.y : bottom.y), width)
        }
        let chroma = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, 1)).assumingMemoryBound(to: UInt8.self)
        let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        for row in 0..<(height / 2) {
            let color = row < height / 4 ? top : bottom
            let line = chroma + row * chromaStride
            for column in 0..<(width / 2) {
                line[column * 2] = color.cb
                line[column * 2 + 1] = color.cr
            }
        }
        return buffer
    }

    private func makeSample(_ buffer: CVPixelBuffer, at time: CMTime) throws -> CMSampleBuffer {
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer,
                                                     formatDescriptionOut: &format)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30),
                                        presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer,
                                                 formatDescription: try XCTUnwrap(format),
                                                 sampleTiming: &timing, sampleBufferOut: &sample)
        return try XCTUnwrap(sample)
    }

    /// Âm thanh im lặng 48 kHz, 1 kênh, 16 bit. `duration` tính bằng số mẫu.
    private func makeSilence(at time: CMTime, duration: Int) throws -> CMSampleBuffer {
        var description = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
                                                      mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                                                      mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2,
                                                      mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &description, layoutSize: 0, layout: nil,
                                       magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                       formatDescriptionOut: &format)
        var block: CMBlockBuffer?
        let length = duration * 2
        CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: length,
                                           blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                                           offsetToData: 0, dataLength: length,
                                           flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        let data = try XCTUnwrap(block)
        CMBlockBufferFillDataBytes(with: 0, blockBuffer: data, offsetIntoDestination: 0, dataLength: length)
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: kCFAllocatorDefault, dataBuffer: data,
                                                             formatDescription: try XCTUnwrap(format),
                                                             sampleCount: duration, presentationTimeStamp: time,
                                                             packetDescriptions: nil, sampleBufferOut: &sample)
        return try XCTUnwrap(sample)
    }
}
