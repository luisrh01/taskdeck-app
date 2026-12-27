import Foundation

enum AppBrand {
    static let name = "TaskDeck"
    static let aboutTitle = "About \(name)"
    static let company = "Forked Penguin"
    static let tagline = "Apps with a twist!"
    static let website = URL(string: "https://forkedpenguin.com")!
    /// Full-featured (Developer ID) distribution pointers — shown in the About
    /// panel ONLY in the App Store variant (Capabilities.isAppStoreVariant):
    /// honest disclosure of what the sandbox cuts and where the full app lives.
    static let fullVersionURL = URL(string: "https://github.com/luisrh01/taskdeck-app")!
    static let fullVersionSite = URL(string: "https://forkedpenguin.com")!
    static let email = "forkedpenguin@gmail.com"
    static let supportURL = URL(string: "mailto:\(email)")!
    static let logo = "ForkedPenguinLogo"
    static let copyright = Bundle.main.object(forInfoDictionaryKey: "NSHumanReadableCopyright") as? String ?? ""
    static let trademarkNotice = "macOS is a trademark of Apple Inc."

    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    }

    static let privacyNotice = """
    \(name) monitors processes and system activity on this Mac. It saves preferences and daily CPU time and network usage by app locally. It doesn’t send monitoring data or analytics to \(company).

    The website opens in your browser. Contact opens an email draft. You choose what to send.
    """
}
