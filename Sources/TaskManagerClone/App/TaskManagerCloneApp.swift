import SwiftUI

/// TaskDeck — a Windows-11-style system monitor for macOS, inspired by
/// Windows 11 Task Manager. v1.0 scope defined in PLAN.md; chrome = native
/// traffic lights, content = Fluent.
@main
struct TaskManagerCloneApp: App {
    @Environment(\.openWindow) private var openWindow
    @State private var state = AppState()
    @State private var engine = Engine()
    @AppStorage("updateIntervalMS") private var updateIntervalMS = 1000

    /// Nav-page keyboard shortcuts ⌘1…⌘7 (exact sidebar order, Settings aside).
    private let pageShortcuts: [(page: TMPage, key: KeyEquivalent)] =
        Array(zip(TMPage.navPages, "1234567")).map { (page: $0.0, key: KeyEquivalent($0.1)) }   // documentation of intent; menu buttons are explicit (no ForEach in Commands)

    var body: some Scene {
        WindowGroup(AppBrand.name) {
            RootView()
                .environment(state)
                .environment(engine)
                .frame(minWidth: RootView.minWindowSize.width,
                       minHeight: RootView.minWindowSize.height)
                .task { if updateIntervalMS > 0 { engine.start(intervalMS: updateIntervalMS) } }
                .task { LaunchConfig.scheduleQuitIfNeeded() }
                .task { LaunchConfig.scheduleDumpUsage(engine) }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    engine.stop()   // also flushes debounced history (forceSave)
                }
                .preferredColorScheme(LaunchConfig.appearanceOverride)
        }
        .defaultSize(width: 920, height: 600)
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button(AppBrand.aboutTitle) { openWindow(id: AboutView.windowID) }
            }
            CommandGroup(replacing: .newItem) {}
            // Page navigation ⌘1…⌘7 — explicit unroll in sidebar order (Commands
            // has no ForEach; SmokeTests pins navPages to exactly these seven).
            CommandMenu("Go To") {
                Button("Processes")   { state.selection = .processes }.keyboardShortcut("1")
                Button("Performance") { state.selection = .performance }.keyboardShortcut("2")
                Button("App history") { state.selection = .appHistory }.keyboardShortcut("3")
                Button("Startup")     { state.selection = .startup }.keyboardShortcut("4")
                Button("Users")       { state.selection = .users }.keyboardShortcut("5")
                Button("Details")     { state.selection = .details }.keyboardShortcut("6")
                Button("Services")    { state.selection = .services }.keyboardShortcut("7")
            }
            // macOS's default Settings… opens no in-app window here — route ⌘,
            // to the TaskDeck Settings page instead (sidebar footer).
            CommandGroup(replacing: .appSettings) {
                Button("Settings...") { state.selection = .settings }
                    .keyboardShortcut(",", modifiers: .command)
            }
        }

        Window(AppBrand.aboutTitle, id: AboutView.windowID) {
            AboutView()
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        .restorationBehavior(.disabled)
        .commandsRemoved()
    }
}
