import AppKit
import Testing
@testable import TaskDeck

@MainActor
struct BrandTests {
    @Test func aboutCommandOpensTaskDeckWindow() async throws {
        let menu = try #require(NSApp.mainMenu?.items.first?.submenu)
        let index = menu.indexOfItem(withTitle: "About TaskDeck")
        try #require(index >= 0)
        menu.performActionForItem(at: index)
        for _ in 0..<40 {
            if let window = NSApp.windows.first(where: { $0.title == "About TaskDeck" && $0.isVisible }) {
                window.close()
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("The About command did not present the TaskDeck window")
    }

    @Test func shippedAttribution() {
        let bundle = Bundle.main
        #expect(bundle.object(forInfoDictionaryKey: "NSHumanReadableCopyright") as? String == "© 2026 Forked Penguin. All rights reserved.")
        #expect(NSImage(named: "ForkedPenguinLogo") != nil)
        #expect(bundle.object(forInfoDictionaryKey: "CFBundleIconFile") as? String == "AppIcon")
    }
}
