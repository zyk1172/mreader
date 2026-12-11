//
//  mreaderUITestsLaunchTests.swift
//  mreaderUITests
//
//  Created by 郑云凯 on 2026/6/17.
//

import XCTest

final class mreaderUITestsLaunchTests: XCTestCase {

    override class var runsForEachTargetApplicationUIConfiguration: Bool {
        true
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testLaunch() throws {
        let app = XCUIApplication()
        app.launch()

        let shelf = app.descendants(matching: .any)["mreader.shelf.root"].firstMatch
        let launchOverlay = app.descendants(matching: .any)["mreader.launch.overlay"].firstMatch
        XCTAssertTrue(shelf.waitForExistence(timeout: 12))
        XCTAssertTrue(launchOverlay.waitForNonExistence(timeout: 2))
        XCTAssertTrue(app.tabBars.firstMatch.isHittable)

        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Shelf after launch reveal"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
