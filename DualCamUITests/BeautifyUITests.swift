import XCTest

extension XCUIElement {
    /// Đợi mà chỉ thỉnh thoảng mới nhìn, vì `waitForExistence` đọc cả màn hình mỗi giây. (Bài này từng rất chậm là do Xcode
    /// tự quay phim màn hình, đã tắt trong `test-ios.yml`.)
    @MainActor
    func appears(within seconds: Int, every step: UInt32 = 20) -> Bool {
        for _ in 0..<(seconds / Int(step)) {
            sleep(step)
            if exists { return true }
        }
        return false
    }
}

/// Làm đẹp một video trong màn xem lại, từ lúc bấm nút tới khi có video mới. Khuôn mặt là giả (`-video-mau`), vì máy giả
/// lập không nhận ra mặt.
final class BeautifyUITests: XCTestCase {
    @MainActor
    func testBeautifyVideoFromGallery() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-anh-mau", "-video-mau"]
        app.launch()
        let open = app.buttons["Xem lại ảnh và video"]
        XCTAssertTrue(open.waitForExistence(timeout: 30), app.debugDescription)
        sleep(2)
        // Chế độ VIDEO: nút LÀM ĐẸP chỉ chỗ, không mở bảng.
        app.buttons["Bảng điều khiển"].tap()
        let panelButton = app.buttons["LÀM ĐẸP"]
        XCTAssertTrue(panelButton.waitForExistence(timeout: 5), app.debugDescription)
        panelButton.tap()
        let hint = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Video làm đẹp sau khi quay")).firstMatch
        XCTAssertTrue(hint.waitForExistence(timeout: 3), app.debugDescription)
        try save("lam-dep-1-chi-cho")
        app.buttons["Bảng điều khiển"].tap()

        open.tap()
        let videos = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Video, "))
        XCTAssertTrue(videos.firstMatch.waitForExistence(timeout: 60), app.debugDescription)
        videos.firstMatch.tap()
        XCTAssertTrue(app.buttons["Làm đẹp"].waitForExistence(timeout: 10), app.debugDescription)
        sleep(2)
        try save("lam-dep-2-xem-lai")
        app.buttons["Làm đẹp"].tap()

        XCTAssertTrue(app.staticTexts["Giữ vào hình để so với bản gốc"].appears(within: 180, every: 10), app.debugDescription)
        app.sliders.element(boundBy: 2).adjust(toNormalizedSliderPosition: 0.9)
        sleep(4)
        try save("lam-dep-3-chinh")
        app.buttons["Lưu"].tap()
        XCTAssertTrue(app.buttons["Dừng"].waitForExistence(timeout: 5), app.debugDescription)
        try save("lam-dep-4-dang-lam")
        XCTAssertTrue(app.staticTexts["Đã làm đẹp"].appears(within: 480), app.debugDescription)
        sleep(2)
        try save("lam-dep-5-xong")

        // Dọn sạch để các bài khác có đúng 18 ảnh mẫu.
        app.buttons["Xem tất cả"].tap()
        XCTAssertTrue(app.staticTexts["20 mục"].waitForExistence(timeout: 10), app.debugDescription)
        videos.firstMatch.press(forDuration: 0.7)
        app.buttons["Chọn hết"].tap()
        app.buttons["Xoá"].tap()
        let remove = app.buttons.matching(NSPredicate(format: "label ENDSWITH %@", "xoá khỏi DualCam")).firstMatch
        let only = app.buttons["Xoá khỏi DualCam"]
        XCTAssertTrue(remove.waitForExistence(timeout: 5) || only.exists, app.debugDescription)
        (remove.exists ? remove : only).tap()
        XCTAssertTrue(open.waitForExistence(timeout: 10))
    }

    private func save(_ name: String) throws {
        try XCUIScreen.main.screenshot().pngRepresentation
            .write(to: URL(fileURLWithPath: "/tmp/dualcam-\(name).png"))
    }
}
