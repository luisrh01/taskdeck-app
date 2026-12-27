import Testing
@testable import TaskDeck

@Suite("M0 smoke")
struct SmokeTests {
    @Test("Sidebar pages exist in exact Windows 11 order")
    func pageOrder() {
        #expect(TMPage.allCases.map(\.rawValue) == [
            "processes", "performance", "appHistory", "startup",
            "users", "details", "services", "settings"
        ])
    }

    @Test("Sidebar labels match Windows 11 sentence case")
    func pageTitles() {
        #expect(TMPage.navPages.map(\.title) == [
            "Processes", "Performance", "App history", "Startup apps",
            "Users", "Details", "Services"
        ])
    }

    @Test("Settings is footer-pinned, not a nav page")
    func settingsPinned() {
        #expect(!TMPage.navPages.contains(.settings))
    }
}
