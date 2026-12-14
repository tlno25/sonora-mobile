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
        app.launchArguments = ["--sonora-ui-fixture", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchEnvironment = ["SONORA_UI_FIXTURE": "1"]
        app.launch()
        XCTAssertTrue(app.navigationBars["Home"].waitForExistence(timeout: 60), app.debugDescription)
        let music = app.descendants(matching: .any).matching(identifier: "home-music").firstMatch
        XCTAssertTrue(music.waitForExistence(timeout: 90), app.debugDescription)
        XCTAssertFalse(app.staticTexts["Your music"].exists)
        screenshot("home")
        let library = app.buttons["open-library"].firstMatch
        if library.exists {
            library.tap()
            XCTAssertTrue(app.navigationBars["Library"].waitForExistence(timeout: 30), app.debugDescription)
            screenshot("library")
            let songs = app.buttons["library-songs"].firstMatch
            XCTAssertTrue(songs.waitForExistence(timeout: 10))
            songs.tap()
        } else {
            let songs = app.buttons["sidebar-songs"].firstMatch
            XCTAssertTrue(songs.waitForExistence(timeout: 30), app.debugDescription)
            songs.tap()
        }
        XCTAssertTrue(app.navigationBars["Songs"].waitForExistence(timeout: 30), app.debugDescription)
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Ocean Signals")).firstMatch.waitForExistence(timeout: 30), app.debugDescription)
        screenshot("songs")

        let player = app.buttons["mini-player-open"].firstMatch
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

        let queue = app.buttons["expanded-queue"].firstMatch
        XCTAssertTrue(queue.exists)
        queue.tap()
        XCTAssertTrue(app.navigationBars["Playing queue"].waitForExistence(timeout: 10))
        screenshot("queue")
    }
}
