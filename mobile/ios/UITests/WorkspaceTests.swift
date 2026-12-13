import XCTest

final class WorkspaceTests: XCTestCase {
    private func screenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testNativeWorkspaceNavigation() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--sonora-ui-fixture"]
        app.launchEnvironment = ["SONORA_UI_FIXTURE": "1"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Your music"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "3 songs")).firstMatch.waitForExistence(timeout: 20))
        screenshot("home")

        let wide = app.buttons["Songs"].firstMatch.exists && !app.buttons["Library"].firstMatch.exists
        let library = app.buttons[wide ? "Songs" : "Library"].firstMatch
        XCTAssertTrue(library.exists)
        library.tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Ocean Signals")).firstMatch.waitForExistence(timeout: 10))
        screenshot("songs")

        let player = app.buttons["Open now playing"].firstMatch
        XCTAssertTrue(player.waitForExistence(timeout: 10))
        player.tap()
        XCTAssertTrue(app.navigationBars["Now playing"].waitForExistence(timeout: 10))
        let transport = app.buttons["expanded-play-pause"].firstMatch
        XCTAssertTrue(transport.waitForExistence(timeout: 10), app.debugDescription)
        // The presentation animation may not have finished when its navigation bar appears.
        let hittable = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: transport)
        let result = XCTWaiter.wait(for: [hittable], timeout: 10)
        screenshot("now-playing")
        XCTAssertEqual(result, .completed, app.debugDescription)

        let queue = app.buttons["Queue"].firstMatch
        XCTAssertTrue(queue.exists)
        queue.tap()
        XCTAssertTrue(app.navigationBars["Playing queue"].waitForExistence(timeout: 10))
        screenshot("queue")
    }
}
