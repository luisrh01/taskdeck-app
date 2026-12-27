import AppKit
import SwiftUI

/// Shell: Fluent sidebar (7 pages + pinned Settings footer) + detail pane.
struct RootView: View {
    @Environment(AppState.self) private var state
    @AppStorage("tmAlwaysOnTop") private var alwaysOnTop = false
    @AppStorage("tmStartPage") private var startPage = "processes"   // single source of truth: matches SettingsView + AppState defaults (Win11 parity); Settings can change
    @AppStorage("tmAppearance") private var appearance = "system"
    @AppStorage("tmDidFirstRun") private var didFirstRun = false
    @State private var showFirstRun = false

    /// Single window floor used by BOTH the WindowGroup .frame (App scene) and
    /// this split view, so windowResizability(.contentSize) agrees with both.
    static let minWindowSize = CGSize(width: 860, height: 540)

    var body: some View {
        @Bindable var state = state
        NavigationSplitView {
            VStack(spacing: 0) {
                List(selection: $state.selection) {
                    // Capabilities gate: the App Store variant hides Services,
                    // Users and Startup — their data sources (launchctl spawn,
                    // foreign-process enumeration, login-item domains) are dead
                    // under App Sandbox. Developer ID: filter keeps all pages,
                    // identical to the pre-MAS sidebar.
                    ForEach(TMPage.navPages.filter { Capabilities.allows($0) }) { page in
                        Label(page.title, systemImage: page.symbol)
                            .tag(page)
                    }
                }
                .listStyle(.sidebar)

                Divider()

                Button {
                    state.selection = .settings
                } label: {
                    Label(TMPage.settings.title, systemImage: TMPage.settings.symbol)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 260)
        } detail: {
            let page = state.selection ?? .processes
            switch page {
            case .processes:  ProcessesView()
            case .performance: PerformanceView()
            case .appHistory: AppHistoryView()
            case .startup:    StartupView()
            case .users:      UsersView()
            case .details:    DetailsView()
            case .services:   ServicesView()
            case .settings:   SettingsView()
            default:
                // Performance lands via Lane A (M3); Settings in M5.
                VStack(alignment: .leading, spacing: 8) {
                    Text(page.title)
                        .font(.system(size: 28, weight: .bold))
                    Text("Unrouted page")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(24)
            }
        }
        // Windows Task Manager never collapses; a too-narrow window made the
        // split view relayout/stack ("CPU card jumps up"). Floor prevents it.
        .frame(minWidth: Self.minWindowSize.width, minHeight: Self.minWindowSize.height)
        // First-run honest-data notice (one-time; persisted via tmDidFirstRun).
        .sheet(isPresented: $showFirstRun) {
            FirstRunNoticeView {
                didFirstRun = true
                showFirstRun = false
            }
        }
        // Single launch application point for persisted M5 settings.
        .onAppear {
            RootView.applyAlwaysOnTop(alwaysOnTop)
            RootView.applyStoredAppearance(appearance)
            // Saved start page wins unless a `--page` QA arg forced one.
            // Capability-filtered: a startPage stored by the full app (e.g.
            // 'services') that the MAS variant cannot power falls back to the
            // default instead of routing to a hidden page.
            if LaunchConfig.pageOverride == nil,
               let page = TMPage.navPages.filter({ Capabilities.allows($0) }).first(where: { $0.rawValue == startPage }) {
                state.selection = page
            }
            if !didFirstRun {
                // Mark seen at presentation: the notice shows exactly once,
                // even if dismissed with Escape instead of "Got it".
                didFirstRun = true
                showFirstRun = true
            }
        }
    }

    /// Windows 11 "Always on top": raise/lower every app window's level.
    static func applyAlwaysOnTop(_ on: Bool) {
        let level: NSWindow.Level = on ? .floating : .normal
        for window in NSApplication.shared.windows { window.level = level }
    }

    /// Stored theme applies unless a `--appearance` launch arg forced one (QA hook).
    static func applyStoredAppearance(_ key: String) {
        guard LaunchConfig.appearanceOverride == nil else { return }
        switch key {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark":  NSApp.appearance = NSAppearance(named: .darkAqua)
        default:      NSApp.appearance = nil
        }
    }
}

/// One-time honest-data notice shown on first launch (fluent-styled, light+dark
/// via Fluent tokens; no hardcoded colors).
private struct FirstRunNoticeView: View {
    var onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("TaskDeck — honest by design")
                .font(.system(size: 17, weight: .bold))
            Text("Some Windows Task Manager columns have no public macOS API; those cells show an em dash (—) instead of invented numbers.")
                .font(.system(size: 13))
                .fixedSize(horizontal: false, vertical: true)
            Text("The optional root powermetrics helper (Packaging/powermetrics-helper/install.sh) unlocks the Energy and GPU columns.")
                .font(.system(size: 13))
                .foregroundStyle(Fluent.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Got it") { onDismiss() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 4)
        }
        .padding(24)
        .frame(width: 420)
        .background(Fluent.windowBG)
    }
}
