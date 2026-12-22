//
//  RotationUITests.swift
//  ExcalidrawZUITests
//
//  Rotates the device and checks the app's window turns landscape. Needs a simulator
//  shown in Simulator.app (or a real iPad): a headless simulator takes the call but
//  never rotates.
//

import XCTest

final class RotationUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = true
    }

    override func tearDown() {
        XCUIDevice.shared.orientation = .portrait
        super.tearDown()
    }

    func testRotatesToLandscapeAndBack() throws {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30))
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 30))
        attachScreenshot(app, named: "before")

        XCUIDevice.shared.orientation = .landscapeLeft
        let landscape = waitUntil(timeout: 15) { window.frame.width > window.frame.height }
        attachScreenshot(app, named: "landscapeLeft")
        XCTAssertTrue(landscape, "window stayed \(window.frame.size), device reports \(XCUIDevice.shared.orientation.rawValue)")

        XCUIDevice.shared.orientation = .portrait
        let portrait = waitUntil(timeout: 15) { window.frame.width < window.frame.height }
        XCTAssertTrue(portrait, "window stayed \(window.frame.size) after rotating back")
    }

    /// Stays in landscape for a while so the screen can be inspected from outside
    /// (`xcrun simctl io <device> screenshot`). Runs only when the runner sets
    /// TEST_RUNNER_ROTATION_HOLD_SECONDS.
    func testHoldLandscape() throws {
        let seconds = ProcessInfo.processInfo.environment["ROTATION_HOLD_SECONDS"].flatMap(Double.init) ?? 0
        try XCTSkipUnless(seconds > 0, "set TEST_RUNNER_ROTATION_HOLD_SECONDS to hold the device in landscape")
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30))
        // A fresh install opens "What's new"; close it so the screen shows the workbench.
        let close = app.buttons["xmark"]
        if close.waitForExistence(timeout: 8) { close.tap() }
        XCUIDevice.shared.orientation = .landscapeLeft
        let window = app.windows.firstMatch
        XCTAssertTrue(waitUntil(timeout: 15) { window.frame.width > window.frame.height })
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        }
        return condition()
    }

    private func attachScreenshot(_ app: XCUIApplication, named name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
