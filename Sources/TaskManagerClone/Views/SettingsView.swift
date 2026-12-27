import AppKit
import SwiftUI

/// M5 — Windows 11 Task Manager "Settings" page (sidebar footer).
/// Honest scope: update-speed control (engine.setInterval), window/theme/
/// start-page preferences (persisted via @AppStorage; applied at launch by
/// RootView), and an About block.
struct SettingsView: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(Engine.self) private var engine
    @AppStorage("updateIntervalMS") private var updateIntervalMS = 1000
    @AppStorage("tmAlwaysOnTop") private var alwaysOnTop = false
    @AppStorage("tmStartPage") private var startPage = "processes"
    @AppStorage("tmAppearance") private var appearance = "system"

    /// Windows 11 offers High / Normal / Low / Paused. Mapped to real cadences:
    /// 500 ms / 1000 ms / 2000 ms / sampling stopped.
    private enum Speed: Int, CaseIterable, Identifiable {
        case high = 500, normal = 1000, low = 2000, paused = 0
        var id: Int { rawValue }
        var label: String {
            switch self {
            case .high: "High"
            case .normal: "Normal"
            case .low: "Low"
            case .paused: "Paused"
            }
        }
        static func from(_ ms: Int) -> Speed {
            Speed(rawValue: ms) ?? .normal
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Settings")
                .font(.system(size: 28, weight: .bold))

            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Update speed")
                        .font(.system(size: 13, weight: .semibold))
                    Picker("Update speed", selection: Binding(
                        get: { Speed.from(updateIntervalMS) },
                        set: { newValue in
                            let wasPaused = updateIntervalMS == Speed.paused.rawValue
                            updateIntervalMS = newValue.rawValue
                            if newValue == .paused {
                                engine.stop()
                            } else if wasPaused {
                                // Resume from Paused: Engine.setInterval bails out when
                                // the loop is not running (it stop()s first), so the old
                                // setInterval-only path left Paused unrecoverable. Start
                                // is a no-op when already running; with wasPaused the
                                // loop is guaranteed stopped → this restarts it.
                                engine.start(intervalMS: newValue.rawValue)
                            } else {
                                engine.setInterval(newValue.rawValue)
                            }
                        })) {
                        ForEach(Speed.allCases) { speed in
                            Text(speed.label).tag(speed)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 420, alignment: .leading)

                    Text("How often processes are sampled and graphs redraw. Windows 11 exposes the same High/Normal/Low/Paused control.")
                        .font(.system(size: 12))
                        .foregroundStyle(Fluent.secondaryText)
                }
                .padding(12)
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    Text("General")
                        .font(.system(size: 13, weight: .semibold))

                    toggleRow("Always on top",
                              "Keep the TaskDeck window above other windows.",
                              isOn: $alwaysOnTop)

                    HStack(spacing: 12) {
                        Text("Default start page")
                            .font(.system(size: 12))
                            .foregroundStyle(Fluent.secondaryText)
                            .frame(width: 150, alignment: .leading)
                        Picker("Default start page", selection: $startPage) {
                            ForEach(TMPage.navPages) { page in
                                Text(page.title).tag(page.rawValue)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 240)
                    }

                    HStack(spacing: 12) {
                        Text("Theme")
                            .font(.system(size: 12))
                            .foregroundStyle(Fluent.secondaryText)
                            .frame(width: 150, alignment: .leading)
                        Picker("Theme", selection: $appearance) {
                            Text("System").tag("system")
                            Text("Light").tag("light")
                            Text("Dark").tag("dark")
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(maxWidth: 240)
                    }

                    Text("Preferences persist across relaunches. A --appearance launch argument (QA) overrides the stored theme when present.")
                        .font(.system(size: 12))
                        .foregroundStyle(Fluent.secondaryText)
                }
                .padding(12)
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    Button(AppBrand.aboutTitle) { openWindow(id: AboutView.windowID) }
                        .accessibilityIdentifier("settings.about")
                    aboutRow("Version", AppBrand.version)
                    aboutRow("Data source", "Local sampling (sysctl, proc_info, IOKit, launchctl). No telemetry.")
                    aboutRow("Honesty rule", "Values with no public macOS API render as — instead of guesses.")
                }
                .padding(12)
            }

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(24)
        .onChange(of: alwaysOnTop) { _, newValue in
            RootView.applyAlwaysOnTop(newValue)
        }
        .onChange(of: appearance) { _, newValue in
            RootView.applyStoredAppearance(newValue)
        }
    }

    private func toggleRow(_ title: String, _ detail: String, isOn: Binding<Bool>) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13))
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(Fluent.secondaryText)
            }
            Spacer()
            Toggle(title, isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
        }
    }

    private func aboutRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(Fluent.secondaryText)
                .frame(width: 110, alignment: .leading)
            Text(value)
                .font(.system(size: 12))
        }
    }
}
