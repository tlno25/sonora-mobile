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
        XCTAssertTrue(app.staticTexts["Your music"].waitForExistence(timeout: 60), app.debugDescription)
        let songs = app.buttons["home-song-count"].firstMatch
        XCTAssertTrue(songs.waitForExistence(timeout: 30), app.debugDescription)
        // Wait for the real Rust-backed fixture, not a text substring that
        // happens to be visible elsewhere. CI simulator cold starts vary.
        let ready = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "enabled == true AND (value == %@ OR label == %@)", "3", "3 songs"), object: songs)
        let readiness = XCTWaiter.wait(for: [ready], timeout: 90)
        screenshot("home")
        XCTAssertEqual(readiness, .completed, app.debugDescription)

        songs.tap()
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
