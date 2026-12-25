import XCTest

/// Chạy app thật trên máy ảo với ảnh thật do CI nạp vào thư viện.
final class FlowTests: XCTestCase {
    func testScanCompareAndDelete() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.buttons["scan"].waitForExistence(timeout: 20))
        shot("1-dau")
        app.buttons["scan"].tap()

        // Máy ảo không có chip AI nên quét chậm hơn máy thật nhiều.
        for _ in 0..<14 where !app.staticTexts["group1"].waitForExistence(timeout: 30) {
            print("CHECK", app.staticTexts.allElementsBoundByIndex.map(\.label))
        }
        shot("2-truoc")
        XCTAssertTrue(app.staticTexts["group1"].exists)
        sleep(3)
        shot("2-ketqua")

        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Phóng to ảnh'")).firstMatch.tap()
        XCTAssertTrue(app.buttons["close"].waitForExistence(timeout: 10))
        sleep(2)
        shot("3-solon")
        app.buttons["close"].tap()

        let delete = app.buttons["delete"]
        XCTAssertTrue(delete.waitForExistence(timeout: 10))
        let count = delete.label
        delete.tap()
        app.sheets.buttons[count].firstMatch.tap()
        // Hộp hỏi của chính iOS; chưa đồng ý ở đây thì không ảnh nào bị xoá.
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let yes = system.alerts.buttons.element(boundBy: 1)
        XCTAssertTrue(yes.waitForExistence(timeout: 20), system.debugDescription)
        shot("4-iosHoi")
        yes.tap()
        let done = app.alerts.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Đã xoá gần đây'")).firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 30), app.debugDescription)
        shot("5-xong")
        app.alerts.buttons.firstMatch.tap()

        // Mở lại: kết quả đã lưu, quét nhanh, không còn nhóm bản sao vừa xoá.
        app.terminate()
        app.launch()
        app.buttons["scan"].tap()
        XCTAssertTrue(app.buttons["Quét lại"].waitForExistence(timeout: 60))
        XCTAssertFalse(app.buttons["delete"].exists)
    }

    private func shot(_ name: String) {
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }
}
