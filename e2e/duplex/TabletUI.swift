#if os(iOS) && targetEnvironment(simulator)
import XCTest

// The test target links only to the simulated host. Never launch the installed product.
@MainActor final class TabletUI: XCTestCase {
    private func keep(_ app: XCUIApplication, _ name: String) {
        let image = XCTAttachment(screenshot: name == "ui-landscape" ? XCUIScreen.main.screenshot() : app.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }
    func testControls() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--ui", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        let record = app.buttons["record"]
        let pair = app.buttons["pairing"]
        let toggle = app.switches["listen"].firstMatch
        func expect(_ element: XCUIElement, _ label: String, seconds: TimeInterval = 12) {
            let predicate = NSPredicate(format: "exists == true AND label == %@", label)
            let ready = XCTNSPredicateExpectation(predicate: predicate, object: element)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: seconds), .completed, label)
        }
        expect(record, "开始通话")
        expect(pair, "配对")
        XCTAssertTrue(app.staticTexts["Remote Audio"].exists)
        XCTAssertTrue(record.isHittable && pair.isHittable && toggle.isHittable)
        XCTAssertGreaterThanOrEqual(record.frame.height, 44)
        XCTAssertGreaterThanOrEqual(pair.frame.height, 44)
        let address = app.descendants(matching: .any)["paired-address"].firstMatch
        XCTAssertGreaterThanOrEqual(address.frame.height, 44)
        XCTAssertGreaterThanOrEqual(pair.frame.minX, app.frame.midX)
        XCTAssertTrue(app.frame.contains(record.frame) && app.frame.contains(pair.frame))
        XCTAssertEqual(toggle.value as? String, "1")
        let reuse = app.buttons["继续使用"]
        XCTAssertTrue(reuse.isHittable)
        reuse.tap()
        XCTAssertFalse(reuse.exists)
        XCTAssertTrue(app.staticTexts["Mac"].waitForExistence(timeout: 5))
        keep(app, "ui-portrait")
        pair.tap()
        let done = app.buttons["完成"]
        XCTAssertTrue(done.waitForExistence(timeout: 6))
        let version = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", "0.6.0 (17)", "0.6.0 (17)")).firstMatch
        if !version.isHittable { app.swipeUp() }
        XCTAssertTrue(version.waitForExistence(timeout: 5))
        done.tap()
        expect(record, "开始通话")
        func togglePlayback() {
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
        }
        togglePlayback()
        expect(record, "开始传声")
        XCTAssertEqual(toggle.value as? String, "0")
        togglePlayback()
        expect(record, "开始通话")
        XCTAssertEqual(toggle.value as? String, "1")
        record.tap()
        expect(record, "停止通话")
        let active = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "通话中")).firstMatch
        XCTAssertTrue(active.waitForExistence(timeout: 15))
        XCTAssertTrue(record.isHittable)
        XCTAssertFalse(pair.isEnabled)
        keep(app, "ui-active")
        let dropped = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: active)
        dropped.isInverted = true
        XCTAssertEqual(XCTWaiter.wait(for: [dropped], timeout: 2.5), .completed)
        record.tap()
        expect(record, "开始通话")
        XCTAssertTrue(pair.isEnabled)
        let restarted = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label != %@", "开始通话"), object: record)
        restarted.isInverted = true
        XCTAssertEqual(XCTWaiter.wait(for: [restarted], timeout: 1.5), .completed)
        keep(app, "ui-stopped")
        func rotated(_ wide: Bool) {
            // Wait for the actual window and the accessibility tree to finish rotating.
            let isReady = NSPredicate { _, _ in
                let window = app.windows.firstMatch.frame
                let control = record.frame
                let qr = pair.frame
                let screen = XCUIScreen.main.screenshot().image.size
                print("Orientation", wide, "window", window, "screen", screen, "record", control, "pair", qr)
                return (window.width > window.height) == wide &&
                    window.contains(control) && window.contains(qr) &&
                    abs(control.midX - window.midX) < 2 && qr.minX > window.midX
            }
            let rotation = XCTNSPredicateExpectation(predicate: isReady, object: app)
            XCTAssertEqual(XCTWaiter.wait(for: [rotation], timeout: 8), .completed)
        }
        XCUIDevice.shared.orientation = .landscapeLeft
        rotated(true)
        XCTAssertTrue(record.isHittable && pair.isHittable)
        keep(app, "ui-landscape")
        XCUIDevice.shared.orientation = .portrait
        rotated(false)
        XCTAssertTrue(record.isHittable && pair.isHittable)
        continueAfterFailure = true
        try app.performAccessibilityAudit(for: [.contrast, .hitRegion, .sufficientElementDescription, .textClipped, .trait]) { issue in
            // Never waive an issue. Keep the audit useful across simulator runtimes.
            print("Audit problem", issue.compactDescription, issue.element?.identifier ?? "", issue.element?.frame ?? .zero)
            return false
        }
    }
}
#endif
