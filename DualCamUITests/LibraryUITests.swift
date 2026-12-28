import XCTest

/// Lấy một ảnh có sẵn trong Thư viện của máy giả lập vào app rồi làm đẹp. Khuôn mặt là giả (`-video-mau`).
final class LibraryUITests: XCTestCase {
    @MainActor
    func testBeautifyPhotoFromLibrary() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-anh-mau", "-video-mau"]
        app.launch()
        let open = app.buttons["Xem lại ảnh và video"]
        XCTAssertTrue(open.waitForExistence(timeout: 30), app.debugDescription)
        sleep(2)
        open.tap()
        let add = app.buttons["Thêm từ Thư viện"]
        XCTAssertTrue(add.waitForExistence(timeout: 10), app.debugDescription)
        sleep(2)
        try save("thu-vien-1-nut-them")
        add.tap()

        // Khung chọn của iOS chạy ở tiến trình khác, lần đầu mở chậm.
        let photos = app.images.matching(NSPredicate(format: "identifier == %@ OR label BEGINSWITH %@ OR label BEGINSWITH %@",
                                                     "PXGGridLayout-Info", "Photo, ", "Ảnh, "))
        let appeared = photos.firstMatch.waitForExistence(timeout: 90)
        try save("thu-vien-2-chon")
        XCTAssertTrue(appeared, app.debugDescription)
        photos.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let done = app.buttons.matching(NSPredicate(format: "label IN %@", ["Add", "Done", "Thêm", "Xong"])).firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 10), app.debugDescription)
        sleep(1)
        try save("thu-vien-3-da-chon")
        done.tap()

        // Chọn một mục thì mở to luôn.
        XCTAssertTrue(app.buttons["Xem tất cả"].waitForExistence(timeout: 60), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Từ Thư viện"].exists, app.debugDescription)
        sleep(3)
        try save("thu-vien-4-xem-to")
        app.buttons["Làm đẹp"].tap()
        XCTAssertTrue(app.staticTexts["Giữ vào hình để so với bản gốc"].waitForExistence(timeout: 60), app.debugDescription)
        XCTAssertEqual(app.sliders.count, 5, "anh khong co thanh chon khung")
        sleep(3)
        try save("thu-vien-5-lam-dep")
        app.buttons["Lưu"].tap()
        XCTAssertTrue(app.staticTexts["Đã làm đẹp"].waitForExistence(timeout: 180), app.debugDescription)
        sleep(2)
        try save("thu-vien-6-xong")

        // Dọn sạch để các bài khác có đúng 18 ảnh mẫu.
        app.buttons["Xem tất cả"].tap()
        XCTAssertTrue(app.staticTexts["21 mục"].waitForExistence(timeout: 10), app.debugDescription)
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Ảnh, ")).firstMatch.press(forDuration: 0.7)
        app.buttons["Chọn hết"].tap()
        app.buttons["Xoá"].tap()
        let remove = app.buttons.matching(NSPredicate(format: "label IN %@", ["Chỉ xoá khỏi DualCam", "Xoá khỏi DualCam"])).firstMatch
        XCTAssertTrue(remove.waitForExistence(timeout: 5), app.debugDescription)
        remove.tap()
        XCTAssertTrue(open.waitForExistence(timeout: 10))
    }

    private func save(_ name: String) throws {
        try XCUIScreen.main.screenshot().pngRepresentation
            .write(to: URL(fileURLWithPath: "/tmp/dualcam-\(name).png"))
    }
}
