import XCTest

@MainActor
final class ConnectUITests: XCTestCase {
    func testShowsTheConnectScreenAndAddressSheet() {
        let app = XCUIApplication()
        app.launchArguments = ["-pref_autoconnect", "NO"]
        app.launch()

        XCTAssertTrue(app.buttons["scanCode"].waitForExistence(timeout: 5))
        let enterAddress = app.buttons["enterAddress"]
        XCTAssertTrue(enterAddress.exists)

        enterAddress.tap()
        XCTAssertTrue(app.textFields["address"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["connect"].exists)
    }
}
