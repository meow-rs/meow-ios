import XCTest

final class ProviderDisclosureFlowTests: XCTestCase {
    func testProvidersExpandIndependentlyAcrossHealthCheck() {
        continueAfterFailure = false
        let meow = MeowApp()
        meow.app.launchArguments.append("-ScreenshotDemo")
        meow.launch()
        XCTAssertTrue(meow.subscriptionsTab.waitForExistence(timeout: 5))
        meow.subscriptionsTab.tap()

        let elements = meow.app.descendants(matching: .any)
        let nav = elements["home.nav.providers"]
        for _ in 0 ..< 6 where !(nav.exists && nav.isHittable) {
            meow.app.swipeUp()
        }
        XCTAssertTrue(nav.isHittable)
        nav.tap()

        let demo = meow.app.buttons["providers.section.demo.header"]
        let travel = meow.app.buttons["providers.section.travel.header"]
        let demoRow = elements["providers.row.demo.tokyo-01.name"]
        let travelRow = elements["providers.row.travel.tokyo-01.name"]
        XCTAssertTrue(demo.waitForExistence(timeout: 5))
        XCTAssertTrue(demo.isHittable)
        XCTAssertTrue(travel.isHittable)
        XCTAssertFalse(demoRow.exists)
        XCTAssertFalse(travelRow.exists)

        demo.tap()
        XCTAssertTrue(demoRow.waitForExistence(timeout: 5))
        XCTAssertFalse(travelRow.exists)

        travel.tap()
        XCTAssertTrue(travelRow.waitForExistence(timeout: 5))
        XCTAssertTrue(demoRow.exists)
        demo.tap()
        XCTAssertFalse(demoRow.exists)
        XCTAssertTrue(travelRow.exists)

        meow.app.buttons["providers.section.demo.healthCheck"].tap()
        XCTAssertTrue(travelRow.isHittable)
        XCTAssertFalse(demoRow.exists)
    }
}
