import AVFoundation
import CoreImage
import ImageIO
import UIKit
import UniformTypeIdentifiers
import VideoToolbox
import Vision
import XCTest
@testable import DualCam

/// Làm đẹp ảnh có sẵn và những gì lấy từ Thư viện vào. Khuôn mặt vẽ ra, vì máy giả lập không nhận ra mặt.
final class PhotoBeautyTests: XCTestCase {
    private let context = FrameProcessor.makeContext()
    private let space = CGColorSpace(name: CGColorSpace.displayP3)!

    private func temporary(_ ending: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("thu-\(UUID().uuidString)").appendingPathExtension(ending)
    }

    private func leftovers() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)
            .filter { $0.hasPrefix("DualCam-dep-") }.sorted()
    }

    private func upright(_ url: URL) throws -> CGImage {
        let file = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try XCTUnwrap(StillPicture(file: file)).upright
        return try XCTUnwrap(context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: space))
    }

    private func info(_ url: URL) throws -> [CFString: Any] {
        let file = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(file, 0, nil) as? [CFString: Any])
    }

    /// Lớp HDR của ảnh: từng điểm 0...255, xếp liền nhau.
    private func gainMap(_ url: URL) -> (width: Int, height: Int, values: [UInt8])? {
        guard let file = CGImageSourceCreateWithURL(url as CFURL, nil),
              let info = CGImageSourceCopyAuxiliaryDataInfoAtIndex(file, 0, kCGImageAuxiliaryDataTypeHDRGainMap) as? [CFString: Any],
              let data = info[kCGImageAuxiliaryDataInfoData] as? Data,
              let shape = info[kCGImageAuxiliaryDataInfoDataDescription] as? [CFString: Any],
              let width = shape[kCGImagePropertyWidth] as? Int, let height = shape[kCGImagePropertyHeight] as? Int,
              let row = shape[kCGImagePropertyBytesPerRow] as? Int, data.count >= row * height else { return nil }
        let bytes = [UInt8](data)
        return (width, height, (0..<height).flatMap { bytes[($0 * row)..<($0 * row + width)] })
    }

    /// Ảnh như iPhone lưu: điểm ảnh nằm theo `orientation`, có giờ chụp, nơi chụp, mã Live Photo và lớp HDR ô bàn cờ.
    private func makePhoto(_ picture: Portrait, _ orientation: CGImagePropertyOrientation) throws -> URL {
        let stored = CIImage(cgImage: try picture.draw()).oriented(orientation.inverse)
        let pixels = try XCTUnwrap(context.createCGImage(stored, from: stored.extent, format: .RGBA8, colorSpace: space))
        let url = temporary("heic")
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.heic.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, pixels, [
            kCGImagePropertyOrientation: orientation.rawValue,
            kCGImageDestinationLossyCompressionQuality: 0.95,
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:12:24 18:00:00", kCGImagePropertyExifFocalLength: 6.8] as [CFString: Any],
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 10.5, kCGImagePropertyGPSLatitudeRef: "N"] as [CFString: Any],
            kCGImagePropertyMakerAppleDictionary: [LivePhotoPair.makerKey: "MA-GHEP-CAP"]
        ] as [CFString: Any] as CFDictionary)
        let width = pixels.width / 2, height = pixels.height / 2
        var values = [UInt8](repeating: 60, count: width * height)
        for y in 0..<height { for x in 0..<width where (x / 10 + y / 10) % 2 == 0 { values[y * width + x] = 200 } }
        let metadata = CGImageMetadataCreateMutable()
        CGImageMetadataRegisterNamespaceForPrefix(metadata, "http://ns.apple.com/HDRGainMap/1.0/" as CFString, "HDRGainMap" as CFString, nil)
        CGImageMetadataSetValueWithPath(metadata, nil, "HDRGainMap:HDRGainMapVersion" as CFString, "65536" as CFString)
        CGImageDestinationAddAuxiliaryDataInfo(destination, kCGImageAuxiliaryDataTypeHDRGainMap, [
            kCGImageAuxiliaryDataInfoData: Data(values),
            kCGImageAuxiliaryDataInfoDataDescription: [
                kCGImagePropertyPixelFormat: kCVPixelFormatType_OneComponent8, kCGImagePropertyWidth: width,
                kCGImagePropertyHeight: height, kCGImagePropertyBytesPerRow: width
            ] as [CFString: Any],
            kCGImageAuxiliaryDataInfoMetadata: metadata
        ] as [CFString: Any] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    /// Đủ điểm ảnh, đúng chiều, đúng màu; giờ chụp, nơi chụp và lớp HDR còn nguyên; ảnh gốc không đổi.
    func testBeautifiesPhotoKeepingEverythingElse() async throws {
        let picture = Portrait(skin: [205, 163, 140])
        for orientation in [CGImagePropertyOrientation.up, .right, .leftMirrored] {
            let name = "chieu \(orientation.rawValue)"
            let photo = try makePhoto(picture, orientation)
            let bytes = try Data(contentsOf: photo)
            let seen = Locked<[Int]>([])
            let started = Date()
            let result = try await PhotoBeautifier { image in
                seen.set([image.width, image.height])
                return picture.face
            }.render(photo, params: BeautyParams(smoothing: 0.6, brightening: 1, slimming: 1, eyes: 1, teeth: 0))
            print("lam dep anh, \(name): \(Int(Date().timeIntervalSince(started) * 1000)) ms, \(result.lastPathComponent)")
            defer { for file in [photo, result] { try? FileManager.default.removeItem(at: file) } }
            XCTAssertEqual(seen.get(), [900, 1200], "\(name): tim mat tren hinh da dung thang")
            XCTAssertEqual(try Data(contentsOf: photo), bytes, "\(name): anh goc phai con nguyen")

            let old = try info(photo), new = try info(result)
            for key in [kCGImagePropertyPixelWidth, kCGImagePropertyPixelHeight, kCGImagePropertyOrientation] {
                XCTAssertEqual(new[key] as? Int, old[key] as? Int, "\(name): \(key)")
            }
            XCTAssertEqual(new[kCGImagePropertyProfileName] as? String, old[kCGImagePropertyProfileName] as? String)
            let exif = new[kCGImagePropertyExifDictionary] as? [CFString: Any]
            XCTAssertEqual(exif?[kCGImagePropertyExifDateTimeOriginal] as? String, "2026:12:24 18:00:00", name)
            let place = new[kCGImagePropertyGPSDictionary] as? [CFString: Any]
            XCTAssertEqual(place?[kCGImagePropertyGPSLatitude] as? Double ?? 0, 10.5, accuracy: 0.001, name)
            XCTAssertNil(LivePhotoPair.identifier(of: try Data(contentsOf: result)), "\(name): khong con la mot nua cua Live Photo")

            let shot = try upright(result)
            let before = Pixels(try upright(photo)), after = Pixels(shot)
            XCTAssertGreaterThan(after.mean(in: picture.cheek), before.mean(in: picture.cheek) + 3, "\(name): mat phai sang len")
            for (place, rect) in [("toc", picture.hair), ("nen", picture.background)] {
                XCTAssertEqual(after.mean(in: rect), before.mean(in: rect), accuracy: 2, "\(name): \(place) phai giu nguyen")
            }
            if orientation == .right {
                try XCTUnwrap(UIImage(cgImage: shot).pngData()).write(to: URL(fileURLWithPath: "/tmp/dualcam-anh-thu-vien.png"))
            }

            // Lớp HDR: góc ảnh như cũ, quanh hàm thì dời theo.
            guard let glow = gainMap(photo) else {
                print("may nay khong ghi duoc lop HDR vao anh thu, bo qua phan nay")
                continue
            }
            let moved = try XCTUnwrap(gainMap(result), "\(name): mat lop HDR")
            XCTAssertEqual([moved.width, moved.height], [glow.width, glow.height])
            func difference(_ xs: Range<Int>, _ ys: Range<Int>) -> Double {
                var total = 0
                for y in ys { for x in xs { total += abs(Int(moved.values[y * glow.width + x]) - Int(glow.values[y * glow.width + x])) } }
                return Double(total) / Double(xs.count * ys.count)
            }
            let corner = difference(0..<40, 0..<40)
            let middle = difference(glow.width / 2 - 100..<glow.width / 2 + 100, glow.height / 2 - 100..<glow.height / 2 + 100)
            print("lop HDR, \(name): goc lech \(corner), giua lech \(middle)")
            XCTAssertLessThan(corner, 12, name)
            XCTAssertGreaterThan(middle, corner + 5, "\(name): lop HDR khong dich theo khuon mat")
        }
    }

    /// Ảnh xám, ảnh PNG vẫn làm được; không có mặt hay file hỏng thì báo đúng lý do, không để lại file dở.
    func testOddPhotos() async throws {
        let picture = Portrait(skin: [205, 163, 140])
        let gray = try XCTUnwrap(CGContext(data: nil, width: 450, height: 600, bitsPerComponent: 8, bytesPerRow: 0,
                                           space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        gray.draw(try picture.draw(), in: CGRect(x: 0, y: 0, width: 450, height: 600))
        let photo = temporary("png")
        defer { try? FileManager.default.removeItem(at: photo) }
        try XCTUnwrap(UIImage(cgImage: try XCTUnwrap(gray.makeImage())).pngData()).write(to: photo)
        let old = try leftovers()

        let result = try await PhotoBeautifier { _ in picture.face }.render(photo, params: .natural)
        XCTAssertEqual(try info(result)[kCGImagePropertyPixelWidth] as? Int, 450)
        try FileManager.default.removeItem(at: result)

        do {
            _ = try await PhotoBeautifier { _ in nil }.render(photo, params: .natural)
            XCTFail("khong co mat thi phai bao")
        } catch {
            XCTAssertEqual(error as? BeautyProblem, .noFace)
        }
        let broken = temporary("heic")
        defer { try? FileManager.default.removeItem(at: broken) }
        try Data("khong phai anh".utf8).write(to: broken)
        do {
            _ = try await PhotoBeautifier { _ in picture.face }.render(broken, params: .natural)
            XCTFail("file hong thi phai bao")
        } catch {
            XCTAssertEqual(error as? BeautyProblem, .unreadable)
        }
        XCTAssertEqual(try leftovers(), old)
    }

    /// Xem thử ảnh: mặt nhỏ thì xem gần được, mặt to thì không cần.
    func testPhotoPreviewZoomsToSmallFace() async throws {
        let photo = try makePhoto(Portrait(skin: [205, 163, 140]), .right)
        defer { try? FileManager.default.removeItem(at: photo) }
        let small = DetectedFace(observation: VNFaceObservation(boundingBox: CGRect(x: 0.45, y: 0.5, width: 0.1, height: 0.1)))
        let preview = BeautyPreview(kind: .photo) { _ in small }
        let first = await preview.shot(of: photo, at: 0, areas: [], params: .natural)
        let whole = try XCTUnwrap(first)
        XCTAssertEqual(whole.edited.cgImage?.width, 900)
        XCTAssertEqual(whole.edited.cgImage?.height, 1200)
        XCTAssertTrue(whole.hasFace && whole.canZoom && !whole.isPart)
        let second = await preview.shot(of: photo, at: 0, areas: [], params: .natural, close: true)
        let near = try XCTUnwrap(second?.edited.cgImage)
        XCTAssertEqual(Double(near.width), 216, accuracy: 3)
        XCTAssertEqual(Double(near.height), 288, accuracy: 3)

        let large = Portrait(skin: [205, 163, 140]).face
        let third = await BeautyPreview(kind: .photo) { _ in large }.shot(of: photo, at: 0, areas: [], params: .natural, close: true)
        XCTAssertEqual(third?.canZoom, false)
        XCTAssertEqual(third?.edited.cgImage?.width, 900)
        let missing = await BeautyPreview(kind: .photo) { _ in large }.shot(of: temporary("heic"), at: 0, areas: [], params: .natural)
        XCTAssertNil(missing)
    }

    /// Mục lấy từ Thư viện: nhận đúng ảnh / video, giữ đuôi file, và không bao giờ bị coi là được phép xoá trong Thư viện.
    @MainActor
    func testKeepsImportedFiles() throws {
        XCTAssertEqual(LibraryImport.kind(of: [.heic]), .photo)
        XCTAssertEqual(LibraryImport.kind(of: [.livePhoto, .heic, .quickTimeMovie]), .photo)
        XCTAssertEqual(LibraryImport.kind(of: [.quickTimeMovie]), .video)
        XCTAssertEqual(LibraryImport.kind(of: [.mpeg4Movie]), .video)

        let store = CaptureStore()
        var added: [CaptureItem] = []
        defer { store.remove(added) }
        for (ending, kind) in [("MP4", CaptureItem.Kind.video), ("png", .photo)] {
            let source = temporary(ending)
            try Data("thu".utf8).write(to: source)
            let item = try XCTUnwrap(store.add(movingFrom: source, kind: kind, assetID: "", label: "Từ Thư viện"))
            added.append(item)
            XCTAssertEqual(store.url(for: item).pathExtension, ending.lowercased())
            XCTAssertTrue(FileManager.default.fileExists(atPath: store.url(for: item).path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
            XCTAssertFalse(store.unsaved.contains(item), "da co trong Thu vien, khong luu lai lan nua")
        }
        XCTAssertEqual(CaptureStore().items.first { $0.id == added[1].id }?.label, "Từ Thư viện")
    }

    /// Video HDR của app Camera (HLG 10 bit): làm đẹp xong vẫn là HDR 10 bit, ngoài khuôn mặt giữ nguyên.
    func testKeepsHDRVideo() async throws {
        let width = 360, height = 640, plain: (UInt16, UInt16, UInt16) = (500, 480, 560)
        let url = temporary("mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020
            ],
            AVVideoCompressionPropertiesKey: [AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel as String]
        ]
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else { throw XCTSkip("may nay khong nen duoc HDR 10 bit") }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let format = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        let pixels = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: format, kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height, kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ])
        writer.add(input)
        guard writer.startWriting() else { throw XCTSkip("may nay khong ghi duoc HDR 10 bit") }
        writer.startSession(atSourceTime: .zero)
        for index in 0..<8 {
            var made: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(pixels.pixelBufferPool), &made)
            let buffer = try XCTUnwrap(made)
            CVPixelBufferLockBaseAddress(buffer, [])
            for plane in 0..<2 {
                let row = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) / 2
                let start = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, plane)).assumingMemoryBound(to: UInt16.self)
                for y in 0..<CVPixelBufferGetHeightOfPlane(buffer, plane) {
                    for x in 0..<width { start[y * row + x] = (plane == 0 ? plain.0 : x % 2 == 0 ? plain.1 : plain.2) << 6 }
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            for _ in 0..<600 where !input.isReadyForMoreMediaData && writer.status == .writing { try await Task.sleep(nanoseconds: 50_000_000) }
            // Đưa khung vào lúc bộ ghi chưa sẵn sàng thì iOS làm văng app.
            guard input.isReadyForMoreMediaData else {
                throw XCTSkip("bo nen HDR 10 bit cua may nay dung o khung \(index): \(writer.status.rawValue) \(String(describing: writer.error))")
            }
            guard pixels.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: 30)) else {
                throw XCTSkip("may nay khong ghi duoc HDR 10 bit: \(String(describing: writer.error))")
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw XCTSkip("may nay khong ghi duoc HDR 10 bit: \(String(describing: writer.error))") }

        let face = DetectedFace(observation: VNFaceObservation(boundingBox: CGRect(x: 0.3, y: 0.35, width: 0.4, height: 0.3)))
        let result = try await VideoBeautifier { _ in face }
            .render(url, areas: [], params: BeautyParams(smoothing: 0.5, brightening: 1, slimming: 0, eyes: 0, teeth: 0))
        defer { try? FileManager.default.removeItem(at: result) }

        let asset = AVURLAsset(url: result)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let descriptions = try await track.load(.formatDescriptions)
        let description = try XCTUnwrap(descriptions.first)
        XCTAssertEqual(description.mediaSubType, .hevc)
        XCTAssertEqual(CMFormatDescriptionGetExtension(description, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String,
                       AVVideoTransferFunction_ITU_R_2100_HLG)
        if let bits = CMFormatDescriptionGetExtension(description, extensionKey: kCMFormatDescriptionExtension_BitsPerComponent) as? Int {
            XCTAssertEqual(bits, 10)
        }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: format])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        let sample = try XCTUnwrap(output.copyNextSampleBuffer())
        let buffer = try XCTUnwrap(CMSampleBufferGetImageBuffer(sample))
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let row = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) / 2
        let start = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, 0)).assumingMemoryBound(to: UInt16.self)
        let corner = Int(start[20 * row + 20] >> 6), middle = Int(start[320 * row + 180] >> 6)
        print("HDR: goc \(corner), mat \(middle)")
        XCTAssertEqual(corner, Int(plain.0), accuracy: 6)
        XCTAssertGreaterThan(middle, Int(plain.0) + 15)
    }
}
