import SwiftUI

struct AboutView: View {
    static let windowID = "about-taskdeck"

    var body: some View {
        VStack(spacing: 16) {
            VStack(spacing: 4) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 80, height: 80)
                    .accessibilityHidden(true)
                Text(AppBrand.name)
                    .font(.largeTitle.bold())
                    .accessibilityAddTraits(.isHeader)
                Text("Version \(AppBrand.version) · MIT License")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("about.version")
            }
            Divider()
            DeveloperBrandingView()
            GroupBox {
                Text(AppBrand.privacyNotice)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
                    .accessibilityIdentifier("about.privacy")
            } label: {
                Label("Privacy in \(AppBrand.name)", systemImage: "hand.raised")
                    .accessibilityAddTraits(.isHeader)
            }
            // App Store variant only: honest disclosure of what the sandbox
            // cuts and where the free full-featured version lives. The
            // Developer ID About panel renders exactly as before (the flag is
            // compile-time false there — no view, no layout change).
            if Capabilities.isAppStoreVariant {
                GroupBox {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("TaskDeck is also distributed outside the Mac App Store as a free full-featured version with access to every system process, per-app network, ports and services. The App Store rules (App Sandbox) don’t allow those here. Full version + source:")
                            .font(.system(size: 12))
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 20) {
                            Link(destination: AppBrand.fullVersionURL) {
                                Label("GitHub", systemImage: "link")
                            }
                            .accessibilityLabel("TaskDeck full version and source on GitHub")
                            .accessibilityIdentifier("about.fullVersionGitHub")
                            Link(destination: AppBrand.fullVersionSite) {
                                Label("forkedpenguin.com", systemImage: "globe")
                            }
                            .accessibilityIdentifier("about.fullVersionSite")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
                } label: {
                    Label("Also available outside the App Store", systemImage: "square.dashed")
                        .accessibilityAddTraits(.isHeader)
                }
            }
            VStack(spacing: 3) {
                Text(AppBrand.copyright)
                Text(AppBrand.trademarkNotice)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(24)
        .frame(width: 424)
    }
}

private struct DeveloperBrandingView: View {
    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                Image(AppBrand.logo)
                    .renderingMode(.original)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 56, height: 56)
                    .accessibilityLabel("\(AppBrand.company) logo")
                    .accessibilityIdentifier("about.logo")
                VStack(alignment: .leading, spacing: 3) {
                    Text("By \(AppBrand.company)").font(.headline)
                    Text(AppBrand.tagline).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 20) {
                Link(destination: AppBrand.website) {
                    Label("Website", systemImage: "globe")
                }
                .accessibilityLabel("Visit \(AppBrand.company) website")
                .accessibilityIdentifier("about.website")
                Link(destination: AppBrand.supportURL) {
                    Label(AppBrand.email, systemImage: "envelope")
                }
                .accessibilityLabel("Contact \(AppBrand.company) at \(AppBrand.email)")
                .accessibilityIdentifier("about.contact")
            }
        }
    }
}
