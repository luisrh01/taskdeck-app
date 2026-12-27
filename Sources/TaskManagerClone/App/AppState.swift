import Foundation
import Observation

/// Sidebar destinations, in exact Windows 11 Task Manager order.
enum TMPage: String, CaseIterable, Identifiable {
    case processes
    case performance
    case appHistory
    case startup
    case users
    case details
    case services
    case settings

    var id: String { rawValue }

    /// Windows 11 sidebar label (sentence case, exactly as shipped).
    var title: String {
        switch self {
        case .processes:   "Processes"
        case .performance: "Performance"
        case .appHistory:  "App history"
        case .startup:     "Startup apps"
        case .users:       "Users"
        case .details:     "Details"
        case .services:    "Services"
        case .settings:    "Settings"
        }
    }

    /// Closest SF Symbol stand-in per page (refined in M6 pixel pass).
    var symbol: String {
        switch self {
        case .processes:   "square.stack.3d.up"
        case .performance: "waveform.path"
        case .appHistory:  "clock.arrow.circlepath"
        case .startup:     "rocket"
        case .users:       "person.2"
        case .details:     "list.bullet"
        case .services:    "gearshape.2"
        case .settings:    "gearshape"
        }
    }

    /// Everything except Settings, which is pinned to the sidebar footer.
    static var navPages: [TMPage] { allCases.filter { $0 != .settings } }
}

@MainActor
@Observable
final class AppState {
    var selection: TMPage? = LaunchConfig.pageOverride ?? .processes

    /// Processes-page search box (Windows placeholder: "Type a name, publisher,
    /// or PID to search"). Filters Name and PID as-you-type.
    var searchText: String = ""

    /// Currently selected table row across Processes/Details pages.
    var selectedPid: pid_t? = nil
}
