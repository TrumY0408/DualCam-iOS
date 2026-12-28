import XCTest

/// Bấm và kéo thật trên giao diện. Máy giả lập không có camera nhưng hàng zoom vẫn chạy.
final class ZoomUITests: XCTestCase {
    @MainActor
    func testZoomRowAndDial() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let zoom = app.descendants(matching: .any)["zoom"].firstMatch
        XCTAssertTrue(zoom.waitForExistence(timeout: 30), app.debugDescription)
        sleep(2)
        let frame = zoom.frame
        let rowY = frame.height > 200 ? frame.minY + 103 : frame.midY
        func point(_ x: CGFloat) -> XCUICoordinate {
            app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: app.frame.midX + x, dy: rowY))
        }
        func value() -> Double {
            let text = (zoom.value as? String ?? "").replacingOccurrences(of: "x", with: "")
            return Double(text.replacingOccurrences(of: ",", with: ".")) ?? -1
        }
        /// Máy giả lập có khi mất vài giây mới hiện số mới.
        func settled(_ expected: Double) -> Double {
            for _ in 0..<20 where value() != expected { usleep(500_000) }
            return value()
        }
        XCTAssertEqual(value(), 1)
        try save("zoom-1-hang-nut")

        // Chạm: nút đang chọn luôn nằm giữa, nút kế bên cách 41 điểm.
        point(41).tap()
        XCTAssertEqual(settled(2), 2)
        point(-41).tap()
        XCTAssertEqual(settled(1), 1)

        // Giữ nhẹ số 1x cho vòng hiện ra rồi vuốt chậm sang trái: zoom lớn dần, nhấc tay thì đứng yên.
        point(0).press(forDuration: 0.6, thenDragTo: point(-100), withVelocity: .slow, thenHoldForDuration: 0.4)
        try save("zoom-2-vong-xoay")
        let dragged = value()
        XCTAssertGreaterThan(dragged, 2.2)
        XCTAssertLessThan(dragged, 4.5)

        // Vòng còn mở thì kéo tiếp được; kéo sang phải thì về lại 1x.
        point(-60).press(forDuration: 0.05, thenDragTo: point(150), withVelocity: .slow, thenHoldForDuration: 0.4)
        XCTAssertEqual(value(), 1)

        // Một lần vuốt là từ 1x tới hết 15x, vuốt ngược lại là về 1x.
        point(130).press(forDuration: 0.05, thenDragTo: point(-130), withVelocity: .slow, thenHoldForDuration: 0.4)
        XCTAssertEqual(value(), 15)
        try save("zoom-2b-mot-lan-vuot-15x")
        point(-130).press(forDuration: 0.05, thenDragTo: point(130), withVelocity: .slow, thenHoldForDuration: 0.4)
        XCTAssertEqual(value(), 1)

        // Vuốt nhanh: nhấc tay là đứng yên, không trôi quá mức vừa kéo tới.
        point(60).press(forDuration: 0.01, thenDragTo: point(-20), withVelocity: .fast, thenHoldForDuration: 0)
        XCTAssertGreaterThan(value(), 1.3)
        XCTAssertLessThan(value(), 4)

        // Vòng tự đóng, hàng nút dùng lại được.
        sleep(4)
        try save("zoom-3-da-dong")
        let before = value()
        point(41).tap()
        XCTAssertGreaterThan(value(), before)
        XCTAssertEqual(value(), value().rounded())

        // Giữ yên tay: vòng mở mà mức zoom không đổi.
        let held = value()
        point(0).press(forDuration: 0.8)
        try save("zoom-4-giu-tay")
        XCTAssertEqual(value(), held)

        // Chụp ảnh zoom được tới 25x, chuyển sang quay video thì lùi về 15x.
        app.buttons["ẢNH"].tap()
        for _ in 0..<2 {
            point(0).press(forDuration: 0.6, thenDragTo: point(-160), withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        XCTAssertEqual(value(), 25)
        try save("zoom-5-chup-25x")
        app.buttons["VIDEO"].tap()
        XCTAssertEqual(value(), 15)
        sleep(4)
        try save("zoom-6-quay-15x")
    }

    private func save(_ name: String) throws {
        try XCUIScreen.main.screenshot().pngRepresentation
            .write(to: URL(fileURLWithPath: "/tmp/dualcam-\(name).png"))
    }
}
