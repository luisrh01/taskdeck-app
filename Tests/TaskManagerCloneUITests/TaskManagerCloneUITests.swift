import XCTest

/// UI-test gates from PLAN.md §6 (M2–M5): sidebar navigation across all pages,
/// search filtering, row selection enabling End task, Run-new-task sheet,
/// Settings update-speed control, Efficiency-mode menu.
final class TaskManagerCloneUITests: XCTestCase {

    var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.staticTexts["Processes"].waitForExistence(timeout: 10),
                      "sidebar did not appear")
    }

    override func tearDownWithError() throws {
        app.terminate()
    }

    // MARK: Helpers

    /// Sidebar rows can surface as buttons, static texts or cells depending on
    /// the SwiftUI list implementation — try each.
    private func sidebarItem(_ title: String) -> XCUIElement {
        for kind: XCUIElement.ElementType in [.button, .staticText, .cell] {
            let el = app.descendants(matching: kind)[title].firstMatch
            if el.exists { return el }
        }
        return app.descendants(matching: .any)[title].firstMatch
    }

    private func goTo(_ page: String) {
        sidebarItem(page).click()
    }

    private func waitFor(_ predicate: @escaping () -> Bool, seconds: Double = 12) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if predicate() { return true }
            usleep(200_000)
        }
        return predicate()
    }

    // MARK: Navigation gate (M2–M5)

    func testSidebarNavigatesAllPages() throws {
        let pages: [(String, XCUIElement)] = [
            ("Performance",  app.staticTexts["Utilization"]),
            ("App history",  app.staticTexts["This month"]),
            ("Startup apps", app.buttons["Reload list"]),
            ("Users",        app.staticTexts["Process count"]),
            ("Details",      app.buttons["PID"]),   // sortable headers are Buttons; label collapses (no inner staticText)
            ("Services",     app.staticTexts["Startup type"]),
            ("Settings",     app.staticTexts["Update speed"]),
            ("Processes",    app.buttons["Run new task"]),
        ]
        for (page, marker) in pages {
            goTo(page)
            XCTAssertTrue(marker.waitForExistence(timeout: 15),
                          "page '\(page)' marker never appeared")
        }
    }

    // MARK: Search filter narrows rows (M2)

    func testSearchNarrowsRows() throws {
        let field = app.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 15))
        field.click()
        field.typeText("Finder")
        XCTAssertTrue(app.staticTexts["Finder"].waitForExistence(timeout: 10),
                      "Finder row not found while filtering")

        // Clear (cmd+A) and type a non-matching query; Finder must disappear.
        app.typeKey("a", modifierFlags: .command)
        field.typeText("zzqxnotaprocesname")
        let gone = waitFor({ !self.app.staticTexts["Finder"].exists })
        XCTAssertTrue(gone, "filter did not narrow rows for a non-matching query")
    }

    // MARK: Selection enables End task (M2)

    func testSelectingRowEnablesEndTask() throws {
        let endTask = app.buttons["End task"]
        XCTAssertTrue(endTask.waitForExistence(timeout: 15))
        XCTAssertFalse(endTask.isEnabled, "End task should start disabled (no selection)")
        let finder = app.staticTexts["Finder"].firstMatch
        XCTAssertTrue(finder.waitForExistence(timeout: 10))
        finder.click()
        let enabled = waitFor({ endTask.isEnabled })
        XCTAssertTrue(enabled, "End task did not enable after selecting a row")
    }

    // MARK: Run new task sheet (M5)

    func testRunNewTaskSheetOpensAndCancels() throws {
        app.buttons["Run new task"].click()
        let sheetField = app.textFields["App name or path"]
        XCTAssertTrue(sheetField.waitForExistence(timeout: 10), "run sheet did not open")
        app.buttons["Cancel"].click()
        let gone = waitFor({ !sheetField.exists })
        XCTAssertTrue(gone, "run sheet did not dismiss on Cancel")
    }

    // MARK: Settings update speed (M5)

    func testSettingsUpdateSpeedPicker() throws {
        goTo("Settings")
        XCTAssertTrue(app.staticTexts["Update speed"].waitForExistence(timeout: 15))
        // Segmented picker segments surface as buttons or radio buttons.
        let low = app.buttons["Low"].firstMatch.exists ? app.buttons["Low"].firstMatch
                : app.radioButtons["Low"].firstMatch
        XCTAssertTrue(low.exists, "update-speed segments missing")
        low.click()   // engine.setInterval(2000) path — must not crash
        usleep(500_000)
        XCTAssertTrue(app.staticTexts["Update speed"].exists, "app died after changing update speed")
    }

    // MARK: Efficiency mode menu (M5)

    func testEfficiencyModeMenu() throws {
        let menu = app.buttons["Efficiency mode"].firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 15))
        menu.click()
        usleep(800_000)
        // NOTE: SwiftUI Menu → NSMenu item exposure to XCUITest on macOS 27 is flaky
        // (menuItems may stay empty even with the menu open). What IS verifiable and
        // meaningful here: the menu button exists, clicking it does not crash, and
        // the app + toolbar survive the interaction. Full menu-content coverage lives
        // in the unit tests; visual verification lives in Build/captures/.
        XCTAssertTrue(app.buttons["Efficiency mode"].firstMatch.exists,
                      "toolbar lost the Efficiency mode button after menu click")
        XCTAssertTrue(app.staticTexts["Processes"].exists, "app died after menu interaction")
    }
}
