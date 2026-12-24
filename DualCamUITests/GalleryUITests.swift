import XCTest

/// Giữ để tích chọn nhiều mục trong màn xem lại, với 18 ảnh mẫu.
final class GalleryUITests: XCTestCase {
    @MainActor
    func testHoldToPickShareAndDelete() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-anh-mau"]
        app.launch()
        let open = app.buttons["Xem lại ảnh và video"]
        XCTAssertTrue(open.waitForExistence(timeout: 30), app.debugDescription)
        sleep(2)
        // Thanh trên của chế độ ẢNH có nút Live Photo.
        app.buttons["ẢNH"].tap()
        XCTAssertTrue(app.buttons["Live Photo"].waitForExistence(timeout: 5), app.debugDescription)
        sleep(1)
        try save("che-do-anh")
        app.buttons["VIDEO"].tap()
        open.tap()
        XCTAssertTrue(app.staticTexts["18 mục"].waitForExistence(timeout: 10), app.debugDescription)
        let cells = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Ảnh, "))

        // Đặt tay lên ô rồi vuốt thì vẫn cuộn, không bị hiểu nhầm là giữ.
        let top = cells.element(boundBy: 0).frame.minY
        app.swipeUp()
        XCTAssertLessThan(cells.element(boundBy: 0).frame.minY, top - 20, "phai cuon duoc")
        app.swipeDown()
        XCTAssertFalse(app.staticTexts["Đã chọn 1"].exists)
        XCTAssertEqual(cells.element(boundBy: 0).frame.minY, top, accuracy: 2)

        // Chạm thường vẫn mở to.
        cells.element(boundBy: 0).tap()
        XCTAssertTrue(app.buttons["Xem tất cả"].waitForExistence(timeout: 5))
        app.buttons["Xem tất cả"].tap()
        XCTAssertTrue(app.staticTexts["18 mục"].waitForExistence(timeout: 5))

        // Giữ: hiện dấu tích và thanh Chia sẻ / Xoá; nhấc tay không mở to.
        cells.element(boundBy: 1).press(forDuration: 0.7)
        XCTAssertTrue(app.staticTexts["Đã chọn 1"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(app.buttons["Xem tất cả"].exists)
        cells.element(boundBy: 3).tap()
        cells.element(boundBy: 4).tap()
        XCTAssertTrue(app.staticTexts["Đã chọn 3"].exists)
        XCTAssertTrue(cells.element(boundBy: 3).isSelected)
        try save("chon-1-tich")
        cells.element(boundBy: 4).tap()
        XCTAssertTrue(app.staticTexts["Đã chọn 2"].exists)

        app.buttons["Chia sẻ"].tap()
        sleep(4)
        try save("chon-2-chia-se")
        app.terminate()

        // Xoá 2 mục, rồi chọn hết và xoá nốt.
        app.launch()
        XCTAssertTrue(open.waitForExistence(timeout: 30))
        sleep(2)
        open.tap()
        XCTAssertTrue(app.staticTexts["18 mục"].waitForExistence(timeout: 10), "chia se khong duoc lam mat anh")
        cells.element(boundBy: 0).press(forDuration: 0.7)
        cells.element(boundBy: 1).tap()
        app.buttons["Xoá"].tap()
        XCTAssertTrue(app.buttons["Xoá khỏi DualCam"].waitForExistence(timeout: 5))
        try save("chon-3-hoi-xoa")
        app.buttons["Xoá khỏi DualCam"].tap()
        XCTAssertTrue(app.staticTexts["16 mục"].waitForExistence(timeout: 5))
        cells.element(boundBy: 0).press(forDuration: 0.7)
        app.buttons["Chọn hết"].tap()
        XCTAssertTrue(app.staticTexts["Đã chọn 16"].exists)
        app.buttons["Xoá"].tap()
        XCTAssertTrue(app.buttons["Xoá khỏi DualCam"].waitForExistence(timeout: 5))
        app.buttons["Xoá khỏi DualCam"].tap()
        XCTAssertTrue(open.waitForExistence(timeout: 10), "xoa het thi ve man hinh camera")
    }

    private func save(_ name: String) throws {
        try XCUIScreen.main.screenshot().pngRepresentation
            .write(to: URL(fileURLWithPath: "/tmp/dualcam-\(name).png"))
    }
}
