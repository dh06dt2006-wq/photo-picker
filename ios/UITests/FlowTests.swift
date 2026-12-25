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

        // iOS hỏi quyền xem ảnh ở lần quét đầu tiên.
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allow = system.buttons["Allow Full Access"]
        XCTAssertTrue(allow.waitForExistence(timeout: 30), system.debugDescription)
        shot("1-quyen")
        allow.tap()

        // Máy ảo không có chip AI nên quét chậm hơn máy thật nhiều.
        for _ in 0..<14 where !app.staticTexts["group1"].waitForExistence(timeout: 30) {
            print("CHECK", app.staticTexts.allElementsBoundByIndex.suffix(4).map { $0.label.prefix(60) })
        }
        shot("2-truoc")
        XCTAssertTrue(app.staticTexts["group1"].exists)
        // CI nạp đúng hai bản sao (home, fruits) và hai cặp gần giống (aloe, lena). Nhiều hơn là đang xoá nhầm.
        let offer = app.buttons["delete"].label
        XCTAssertTrue(["Xoá 2 ảnh", "Xoá 3 ảnh", "Xoá 4 ảnh"].contains(offer), offer)
        sleep(3)
        shot("2-ketqua")

        let first = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Phóng to ảnh'")).firstMatch
        print("CHECK chạm được:", first.isHittable)
        first.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.buttons["close"].waitForExistence(timeout: 10))
        sleep(2)
        shot("3-solon")
        app.buttons["close"].tap()

        let delete = app.buttons["delete"]
        XCTAssertTrue(delete.waitForExistence(timeout: 10))
        let count = delete.label
        delete.tap()
        let confirm = app.buttons.matching(NSPredicate(format: "label == %@ AND identifier != 'delete'", count)).firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 10), app.debugDescription)
        sleep(1)
        shot("4-appHoi")
        confirm.tap()
        // Hộp hỏi của chính iOS; chưa đồng ý ở đây thì không ảnh nào bị xoá.
        let yes = system.buttons["Delete"].firstMatch
        let asked = yes.waitForExistence(timeout: 20)
        shot("5-iosHoi")
        XCTAssertTrue(asked, system.debugDescription)
        yes.tap()
        let done = app.alerts.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Đã xoá gần đây'")).firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 30), app.debugDescription)
        shot("6-xong")
        app.alerts.buttons.firstMatch.tap()

        // Mở lại: kết quả đã lưu, quét nhanh, không còn nhóm bản sao vừa xoá.
        app.terminate()
        app.launch()
        app.buttons["scan"].tap()
        XCTAssertTrue(app.buttons["Quét lại"].waitForExistence(timeout: 60))
        XCTAssertFalse(app.buttons["delete"].exists)
    }

    /// Chạy sau bài trên (theo thứ tự tên), khi đã có quyền xem ảnh.
    func testTurnOnPeopleNameAndErase() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        app.tabBars.buttons["Mọi người"].tap()
        XCTAssertTrue(app.buttons["peopleOn"].waitForExistence(timeout: 20))
        shot("p1-gioithieu")
        app.buttons["peopleOn"].tap()
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow Full Access"]
        if allow.waitForExistence(timeout: 5) { allow.tap() }

        let person = app.buttons.matching(identifier: "person").firstMatch
        for _ in 0..<14 where !person.waitForExistence(timeout: 30) {
            print("CHECK", app.staticTexts.allElementsBoundByIndex.suffix(4).map { $0.label.prefix(90) })
        }
        sleep(3)
        shot("p2-moinguoi")
        XCTAssertTrue(person.exists)
        person.tap()
        let name = app.textFields["name"]
        XCTAssertTrue(name.waitForExistence(timeout: 10))
        name.tap()
        name.typeText("Lan")
        sleep(1)
        shot("p3-motnguoi")
        app.buttons["saveName"].tap()
        let named = app.buttons.matching(NSPredicate(format: "identifier == 'person' AND label BEGINSWITH 'Lan'")).firstMatch
        XCTAssertTrue(named.waitForExistence(timeout: 10), app.debugDescription)
        shot("p4-dadat")

        // Mở lại app: tên vẫn còn.
        app.terminate()
        app.launch()
        app.tabBars.buttons["Mọi người"].tap()
        app.buttons["Quét ảnh"].firstMatch.tap()
        XCTAssertTrue(named.waitForExistence(timeout: 200), app.debugDescription)

        app.buttons["peopleOff"].tap()
        app.buttons["Tắt và xoá dữ liệu khuôn mặt"].firstMatch.tap()
        XCTAssertTrue(app.buttons["peopleOn"].waitForExistence(timeout: 10))
    }

    private func shot(_ name: String) {
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }
}
