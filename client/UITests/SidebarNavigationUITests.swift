import XCTest

/// Drives the sidebar like a user does and verifies each row actually
/// switches the detail column (asserted via the window's navigation title).
final class SidebarNavigationUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testTwoWindowsNavigateAndPresentShortcutsIndependently() throws {
        let app = XCUIApplication()
        app.launchEnvironment["CS_IN_MEMORY_DB"] = "1"
        app.launch()
        defer { app.terminate() }
        app.activate()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 20))
        let later = app.buttons["Set Up Later"].firstMatch
        if later.waitForExistence(timeout: 3) { later.click() }

        app.typeKey("2", modifierFlags: .command)
        let first = app.windows["Watching"]
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        app.typeKey("n", modifierFlags: .command)
        let second = app.windows["Home"]
        XCTAssertTrue(second.waitForExistence(timeout: 10), "New window must have independent initial navigation")
        app.typeKey("3", modifierFlags: .command)
        XCTAssertTrue(app.windows["Plan to Watch"].waitForExistence(timeout: 10))
        XCTAssertTrue(first.exists, "Navigating the second window changed the first")

        app.typeKey("/", modifierFlags: .command)
        XCTAssertTrue(app.windows["Plan to Watch"].buttons["Done"].waitForExistence(timeout: 10))
        XCTAssertFalse(first.buttons["Done"].exists, "Shortcut sheet belongs only to its focused window")
        app.buttons["Done"].firstMatch.click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(first.exists)
        first.click()
        app.typeKey("y", modifierFlags: .command)
        XCTAssertTrue(app.windows["History"].waitForExistence(timeout: 10), "Closing another window broke command routing")
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(app.toolbars.buttons["Advanced"].firstMatch.waitForExistence(timeout: 10))
        app.typeKey("1", modifierFlags: .command)
        XCTAssertTrue(app.windows["Home"].waitForExistence(timeout: 10), "Go commands from Settings must retain their main-window target")
    }

    /// APP-03: a link opened while a window exists runs in that window; it
    /// does not open a second window on Home and get dropped there.
    @MainActor
    func testADeepLinkRunsInTheOpenWindow() throws {
        let app = launchSidebarApp()
        defer { app.terminate() }
        // macOS may restore more than one window; count them first.
        let before = app.windows.count
        app.open(URL(string: "cloudstreamapp://search?q=deeplinktest")!)
        XCTAssertTrue(app.windows["Search"].waitForExistence(timeout: 10), "the link's search did not run")
        XCTAssertEqual(app.windows.count, before, "the link opened another window")
    }

    @MainActor
    func testLibrarySidebarRowsNavigate() throws {
        let app = XCUIApplication()
        // Isolated data, like every UI test: never the user's library.
        app.launchEnvironment["CS_IN_MEMORY_DB"] = "1"
        app.launch()
        defer { app.terminate() }
        app.activate()

        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 20), "app window did not appear")
        // A fresh library opens with the onboarding sheet, which takes every click.
        let later = app.buttons["Set Up Later"].firstMatch
        if later.waitForExistence(timeout: 3) { later.click() }
        XCTAssertTrue(window.title.contains("Home"), "app should start on Home, got “\(window.title)”")

        func clickRow(_ label: String) {
            // Scoped to the sidebar outline, so the toolbar's Search field never matches.
            let row = sidebarRow(label, in: app)
            XCTAssertTrue(row.waitForExistence(timeout: 15), "sidebar row “\(label)” not found")
            if row.isHittable {
                row.click()
            } else {
                row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
            }
        }

        func expectTitle(_ title: String, timeout: TimeInterval = 10) -> Bool {
            let predicate = NSPredicate(format: "title == %@", title)
            let expectation = expectation(for: predicate, evaluatedWith: window)
            return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
        }

        // The Library rows.
        for row in ["Plan to Watch", "Favorites", "Completed", "On Hold", "Dropped"] {
            clickRow(row)
            XCTAssertTrue(expectTitle(row), "clicking “\(row)” did not switch the detail column")
        }

        // The remaining destinations.
        clickRow("Downloads")
        XCTAssertTrue(expectTitle("Downloads"))
        clickRow("History")
        XCTAssertTrue(expectTitle("History"))
        clickRow("Extensions")
        XCTAssertTrue(expectTitle("Extensions"))
        clickRow("Home")
        XCTAssertTrue(expectTitle("Home"))
        clickRow("Search")
        XCTAssertTrue(expectTitle("Search"))

        // Round-trip: out to another destination and straight back into the Library.
        clickRow("Watching")
        XCTAssertTrue(expectTitle("Watching"))
        clickRow("Home")
        XCTAssertTrue(expectTitle("Home"))
    }

    /// The native sidebar list moves the selection with the arrow keys and
    /// reports the current destination's row as selected.
    @MainActor
    func testArrowKeysMoveTheSidebarSelectionAndRowsReportSelected() throws {
        let app = launchSidebarApp()
        defer { app.terminate() }
        let window = app.windows.firstMatch

        func expectTitle(_ title: String) -> Bool {
            let expectation = expectation(for: NSPredicate(format: "title == %@", title), evaluatedWith: window)
            return XCTWaiter.wait(for: [expectation], timeout: 10) == .completed
        }
        func outlineRow(_ label: String) -> XCUIElement {
            app.outlines["Main Sidebar"].outlineRows.containing(.staticText, identifier: label).firstMatch
        }

        let watching = sidebarRow("Watching", in: app)
        XCTAssertTrue(watching.waitForExistence(timeout: 15))
        watching.click()
        XCTAssertTrue(expectTitle("Watching"))
        XCTAssertTrue(outlineRow("Watching").isSelected, "the current destination reports itself selected")
        XCTAssertFalse(outlineRow("Home").isSelected)

        window.typeKey(.downArrow, modifierFlags: [])
        XCTAssertTrue(expectTitle("Plan to Watch"), "↓ moves to the next destination")
        window.typeKey(.upArrow, modifierFlags: [])
        window.typeKey(.upArrow, modifierFlags: [])
        XCTAssertTrue(expectTitle("Search"), "↑ moves back, across the section boundary")
    }

    /// Screenshots of the sidebar in both appearances, kept for review.
    @MainActor
    func testSidebarAppearanceSnapshots() throws {
        for appearance in ["Light", "Dark"] {
            let app = launchSidebarApp(appearance: appearance)
            sidebarRow("Watching", in: app).click()
            let shot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
            shot.name = "Sidebar — \(appearance)"
            shot.lifetime = .keepAlways
            add(shot)
            app.terminate()
        }
    }

    /// A destination's label in the sidebar outline.
    @MainActor
    private func sidebarRow(_ label: String, in app: XCUIApplication) -> XCUIElement {
        app.outlines["Main Sidebar"].staticTexts[label].firstMatch
    }

    @MainActor
    /// In a short window the sidebar's rows stop above the account footer
    /// and scroll; before, the list ran under the footer and Gallery and
    /// Extensions were drawn through the account row.
    @MainActor
    func testSidebarRowsStopAboveTheFooterInAShortWindow() throws {
        let app = launchSidebarApp()
        defer { app.terminate() }
        let window = app.windows.firstMatch
        // Drag the bottom-right corner up and in: the window stops at its
        // minimum size.
        let corner = window.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 1)).withOffset(CGVector(dx: -2, dy: -2))
        corner.press(forDuration: 0.2, thenDragTo: corner.withOffset(CGVector(dx: -2000, dy: -2000)))
        let sidebar = app.outlines["Main Sidebar"]
        XCTAssertTrue(sidebar.waitForExistence(timeout: 10))
        // The footer (account row, at least 40 points) sits below the list.
        XCTAssertLessThanOrEqual(sidebar.frame.maxY, window.frame.maxY - 40,
                                 "the sidebar list runs under the footer (list \(sidebar.frame), window \(window.frame))")
        // The last row can still be reached and used.
        let extensions = sidebar.staticTexts["Extensions"].firstMatch
        for delta in [-1000.0, 1000.0] where !extensions.isHittable { sidebar.scroll(byDeltaX: 0, deltaY: delta) }
        XCTAssertTrue(extensions.isHittable, "Extensions can't be reached in a short window")
        extensions.click()
        XCTAssertTrue(app.windows["Extensions"].waitForExistence(timeout: 10))
    }

    private func launchSidebarApp(appearance: String? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CS_IN_MEMORY_DB"] = "1"
        if let appearance { app.launchEnvironment["CS_UITEST_APPEARANCE"] = appearance }
        app.launch()
        app.activate()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 20), "app window did not appear")
        let later = app.buttons["Set Up Later"].firstMatch
        if later.waitForExistence(timeout: 3) { later.click() }
        return app
    }
}
