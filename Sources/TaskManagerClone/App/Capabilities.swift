import Foundation

/// Compile-time feature flags for the Mac App Store (sandboxed) build variant.
///
/// Developer ID product (APP_STORE_VARIANT undefined): every flag is true and
/// each gated call site compiles to exactly the code shipped since v1.0 — this
/// enum changes NOTHING for that product (guard test: AppStoreVariantGuardTests).
///
/// App Store variant (-D APP_STORE_VARIANT + com.apple.security.app-sandbox,
/// configuration `AppStore`, scheme `TaskDeckMAS`): flags turn off features the
/// 2026-12-26 sandbox probe measured as illegal (sysctl KERN_PROC_ALL sees ≤10
/// own-related pids vs 1057 unsandboxed; /bin/ps EPERM; nettop exit 70; lsof
/// and launchctl dead). Full evidence table: docs/APPSTORE-VARIANT.md.
enum Capabilities {
    static let isAppStoreVariant: Bool = {
        #if APP_STORE_VARIANT
        return true
        #else
        return false
        #endif
    }()

    /// sysctl KERN_PROC_ALL / proc_listallpids enumeration of foreign processes
    /// (Details page, cross-user rows, tree-kill lineage) — dead under sandbox.
    static let fullProcessTable = !isAppStoreVariant

    /// Per-app network rows: nettop spawn is exit 70 and lsof dead under
    /// sandbox. System-wide TOTALS survive (getifaddrs AF_LINK counters).
    static let perAppNetwork = !isAppStoreVariant

    /// Services page: launchctl spawn is dead under sandbox.
    static let servicesTab = !isAppStoreVariant

    /// Users page: session/owner sources (launchctl, foreign-process euid map)
    /// are dead under sandbox.
    static let usersTab = !isAppStoreVariant

    /// Startup apps page: login-item enumeration rides the launchd domains,
    /// unreachable from the sandbox.
    static let startupTab = !isAppStoreVariant

    /// Sidebar gate (RootView): the three dead pages simply do not appear in
    /// the MAS variant; everything else is visible in both builds.
    static func allows(_ page: TMPage) -> Bool {
        switch page {
        case .services: return servicesTab
        case .users:    return usersTab
        case .startup:  return startupTab
        default:        return true
        }
    }
}
