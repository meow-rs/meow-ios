import XCTest

@MainActor
final class UtilityScreenTests: XCTestCase {
    func testUtilityHubShowsTrafficStatisticsLogsDnsAndPawPrintEntries() {
        let meow = MeowApp(resetState: true)
        meow.launch()
        meow.utilityTab.tap()

        XCTAssertTrue(meow.app.navigationBars["Utility"].waitForExistence(timeout: 5))
        XCTAssertTrue(meow.app.buttons["utility.nav.traffic"].waitForExistence(timeout: 5))
        XCTAssertTrue(meow.app.buttons["utility.nav.statistics"].exists)
        XCTAssertTrue(meow.app.buttons["utility.nav.logs"].exists)
        XCTAssertTrue(meow.app.buttons["utility.nav.dns"].exists)
        XCTAssertTrue(meow.app.buttons["utility.nav.requests"].exists)
        XCTAssertFalse(meow.app.buttons["home.nav.capture"].exists)
        XCTAssertTrue(meow.app.buttons["utility.nav.pawPrint"].exists)
    }

    private func openConfig(_ name: String, in meow: MeowApp) {
        meow.subscriptionsTab.tap()
        let button = meow.app.buttons["home.nav.\(name)"]
        for _ in 0 ..< 5 where !(button.exists && button.isHittable) { meow.app.swipeUp() }
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        button.tap()
    }

    func testRequestsAndDetail() {
        continueAfterFailure = false
        let meow = MeowApp()
        let app = meow.app
        app.launchArguments.append("-ScreenshotDemo")
        meow.launch()
        meow.utilityTab.tap()
        app.buttons["utility.nav.requests"].tap()
        XCTAssertTrue(app.navigationBars["Requests"].waitForExistence(timeout: 5))
        let row = app.descendants(matching: .any)["connections.row.sim-2"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["http.start"].exists)
        XCTAssertFalse(row.label.contains("POST"))

        openConfig("capture", in: meow)
        app.buttons["http.start"].tap()
        XCTAssertTrue(app.buttons["http.stop"].waitForExistence(timeout: 3))
        meow.utilityTab.tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["http.stop"].exists)
        let enriched = app.buttons.matching(
            NSPredicate(format: "identifier == %@ AND label CONTAINS %@ AND label CONTAINS %@",
                        "connections.row.sim-2", "POST", "/notifications"),
        ).firstMatch
        XCTAssertTrue(enriched.waitForExistence(timeout: 5))
        row.tap()
        XCTAssertTrue(app.navigationBars["Request Details"].waitForExistence(timeout: 3))
        app.buttons["http.request.1"].tap()
        XCTAssertEqual(app.staticTexts["http.detail.url"].label, "https://github.com/notifications")
        app.navigationBars.buttons.firstMatch.tap()
        app.navigationBars.buttons.firstMatch.tap()
        meow.subscriptionsTab.tap()
        app.buttons["http.stop"].tap()
        app.buttons["http.clear"].tap()
        XCTAssertTrue(app.buttons["http.clear"].waitForNonExistence(timeout: 3))
        meow.utilityTab.tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertTrue(enriched.waitForNonExistence(timeout: 5))
    }

    func testHTTPSettingsOpenFromConfigs() {
        let meow = MeowApp()
        let app = meow.app
        meow.launch()
        openConfig("mitm", in: meow)
        XCTAssertTrue(app.switches["http.enable"].firstMatch.waitForExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()
        openConfig("modules", in: meow)
        XCTAssertTrue(app.textFields["http.url"].waitForExistence(timeout: 5))
    }

    func testDnsPanelShowsMockResultsInSimulator() {
        let meow = MeowApp(resetState: true)
        meow.launch()
        meow.utilityTab.tap()
        meow.app.buttons["utility.nav.dns"].tap()

        XCTAssertTrue(meow.app.navigationBars["DNS (4)"].waitForExistence(timeout: 5))
        XCTAssertTrue(meow.app.descendants(matching: .any)["dns.row.github-com"].waitForExistence(timeout: 5))
    }
}
