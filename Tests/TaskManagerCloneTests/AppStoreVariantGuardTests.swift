import Testing
@testable import TaskDeck

/// Compile-time behavior guard for the shipped (Developer ID) product: with
/// APP_STORE_VARIANT undefined every Capabilities flag must be true — the
/// entire existing suite asserts against the full-featured app, so a default
/// configuration that accidentally picked up the flag must fail HERE loudly.
/// (The MAS variant itself is gated by tools/qa-mas.sh; the unit suite never
/// runs under the AppStore configuration.)
struct AppStoreVariantGuardTests {
    @Test func developerIdDefaultsKeepEveryCapability() {
        #expect(Capabilities.isAppStoreVariant == false)
        #expect(Capabilities.fullProcessTable)
        #expect(Capabilities.perAppNetwork)
        #expect(Capabilities.servicesTab)
        #expect(Capabilities.usersTab)
        #expect(Capabilities.startupTab)
    }

    /// The MAS About panel's disclosure links exist and point at the free
    /// full version (AppBrand constants; rendered only when isAppStoreVariant).
    @Test func fullVersionPointersResolve() {
        #expect(AppBrand.fullVersionURL.absoluteString == "https://github.com/luisrh01/TaskDeck")
        #expect(AppBrand.fullVersionSite.absoluteString == "https://forkedpenguin.com")
    }
}
