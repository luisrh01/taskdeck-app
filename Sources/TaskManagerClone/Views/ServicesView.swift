import SwiftUI
import AppKit
import Foundation

/// Services page — Windows 11 parity: launch agents enumerated from both
/// LaunchAgents directories, cross-referenced with `launchctl list` for live
/// status. Win11 layout: Name/PID/Description/Status/Startup-type columns.
/// Startup type + Description come from `ServiceTypeProber`, an incremental
/// cached prober advanced every ~2 s (≤60 per-job launchctl probes per tick),
/// so the columns fill in progressively instead of starving on one budget.
public struct ServicesView: View {
    private struct Item: Identifiable {
        let id: String            // plist path (unique)
        let name: String          // Label key, else filename stem
        var pid: Int?             // PID from `launchctl list`; nil = not listed
        let group: String         // 'User agent' (~/Library) or 'System' (/Library)
        let label: String
        let plistURL: URL
        let userOwned: Bool

        var statusText: String { (pid ?? 0) > 0 ? "Running" : "Stopped" }
        var isRunning: Bool { (pid ?? 0) > 0 }
    }

    /// Table columns; rawValues are the persisted tokens in `svcColumnOrder`.
    private enum SvcColumn: String, CaseIterable, Identifiable {
        case name = "name"
        case pid = "pid"
        case description = "description"
        case status = "status"
        case startup = "startup"

        var id: String { rawValue }
        var title: String {
            switch self {
            case .name:        return "Name"
            case .pid:         return "PID"
            case .description: return "Description"
            case .status:      return "Status"
            case .startup:     return "Startup type"
            }
        }
    }

    @State private var items: [Item] = []
    @State private var hoveredID: String? = nil
    @State private var selectedID: String? = nil
    @State private var query = ""

    // Startup type / description cache, advanced by the incremental prober.
    @State private var types: [String: ServiceStartupType] = [:]
    @State private var descriptions: [String: String] = [:]
    @State private var prober = ServiceTypeProber(maxJobsPerTick: 15, tickBudgetSeconds: 3)

    // Sort + column visibility (mirrors the FluentProcessTable pattern).
    @State private var sortColumn: SvcColumn = .name
    @State private var sortDescending = false
    @State private var dropTarget: SvcColumn? = nil

    /// Persisted column order / hidden set — processes-page pattern, own keys.
    @AppStorage("svcColumnOrder") private var rawColumnOrder = "name,startup,description,pid,status"
    @AppStorage("svcHiddenColumns") private var rawHiddenColumns = ""

    /// Columns the visibility Menu can toggle. Name is always on; Status is
    /// sortable but not offered for hiding (Win11 Services page parity).
    private let menuTogglable: [SvcColumn] = [.pid, .startup, .description]

    private var hiddenColumns: Set<SvcColumn> {
        Set(rawHiddenColumns.split(separator: ",").compactMap { SvcColumn(rawValue: String($0)) })
            .subtracting([.name])                       // Name is always on
    }

    private func toggleHidden(_ column: SvcColumn) {
        var hidden = hiddenColumns
        if hidden.contains(column) { hidden.remove(column) } else { hidden.insert(column) }
        rawHiddenColumns = SvcColumn.allCases.filter { hidden.contains($0) }
            .map(\.rawValue).joined(separator: ",")
    }

    /// Persisted order (filtered to known), minus hidden columns; Name forced on.
    private var visibleColumns: [SvcColumn] {
        ColumnOrder(raw: $rawColumnOrder, allCases: SvcColumn.allCases)
            .order.filter { $0 == .name || !hiddenColumns.contains($0) }
    }

    /// Windows-style search: items whose name/label, description or PID
    /// contains the query (case-insensitive); empty query shows everything.
    private var filteredItems: [Item] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return items }
        return items.filter { item in
            item.name.localizedCaseInsensitiveContains(q)
                || item.label.localizedCaseInsensitiveContains(q)
                || (descriptions[item.label]?.localizedCaseInsensitiveContains(q) ?? false)
                || (item.pid.map { String($0).contains(q) } ?? false)
        }
    }

    /// Sort key helpers — dashes (unknown/unmapped) always compare last.
    private func startupText(_ label: String) -> String {
        switch types[label] {
        case .automatic: return "Automatic"
        case .manual:    return "Manual"
        case .disabled:  return "Disabled"
        case .unknown?, nil: return WinFormat.dash
        }
    }

    private func startupRank(_ label: String) -> Int {
        switch types[label] {
        case .automatic: return 0
        case .manual:    return 1
        case .disabled:  return 2
        case .unknown?, nil: return 3
        }
    }

    private func comparison(_ a: Item, _ b: Item) -> ComparisonResult {
        switch sortColumn {
        case .name:
            return a.name.localizedStandardCompare(b.name)
        case .pid:
            switch (a.pid, b.pid) {
            case let (x?, y?): return x == y ? .orderedSame : (x < y ? .orderedAscending : .orderedDescending)
            case (.some, .none): return .orderedAscending    // real PIDs before dashes
            case (.none, .some): return .orderedDescending
            case (.none, .none): return .orderedSame
            }
        case .description:
            let (x, y) = (descriptions[a.label], descriptions[b.label])
            switch (x, y) {
            case let (x?, y?): return x.localizedStandardCompare(y)
            case (.some, .none): return .orderedAscending    // text before dashes
            case (.none, .some): return .orderedDescending
            case (.none, .none): return .orderedSame
            }
        case .status:
            let (x, y) = (a.isRunning ? 0 : 1, b.isRunning ? 0 : 1)
            return x == y ? .orderedSame : (x < y ? .orderedAscending : .orderedDescending)
        case .startup:
            let (x, y) = (startupRank(a.label), startupRank(b.label))
            return x == y ? .orderedSame : (x < y ? .orderedAscending : .orderedDescending)
        }
    }

    /// Filtered rows in the current sort order; name is the stable tiebreaker.
    private var sortedItems: [Item] {
        filteredItems.sorted { a, b in
            let r = comparison(a, b)
            if r == .orderedSame {
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
            return sortDescending ? r == .orderedDescending : r == .orderedAscending
        }
    }

    /// ProcessesView search-field pattern: rounded 30pt field with magnifier.
    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12))
                .foregroundStyle(Win11Tokens.secondary)
            TextField("Type a name, description, or PID to search", text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .frame(maxWidth: 420, alignment: .leading)
        .background(Win11Tokens.surface)
        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Win11Tokens.hairline))
    }

    public init() {}

    /// The currently selected row (toolbar actions target it, like Win11).
    private var selected: Item? {
        guard let selectedID else { return nil }
        return items.first { $0.id == selectedID }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Services")
                .font(.system(size: 28, weight: .bold))
                .padding(.bottom, 2)

            Text("Services running on this machine")
                .font(.system(size: 12))
                .foregroundStyle(Win11Tokens.secondary)
                .padding(.bottom, 10)

            toolbar

            // Win11-style search field above the table (ProcessesView pattern).
            searchField
                .padding(.bottom, 8)

            table

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Fluent.windowBG)
        .task { await reload() }
    }

    // MARK: Toolbar (Win11: right-aligned Start/Stop/Restart on selection)

    private var toolbar: some View {
        HStack(spacing: 8) {
            Button("Reload list") { Task { await reload() } }
                .buttonStyle(Win11ActionButton())
                .help("Re-enumerate LaunchAgents and refresh launchctl status")

            // Column-visibility picker (FluentProcessTable pattern): Name is
            // always on, PID / Startup type / Description toggle.
            Menu {
                Button(action: {}) {
                    Label(SvcColumn.name.title, systemImage: "checkmark.square")
                }
                .disabled(true)
                ForEach(menuTogglable) { column in
                    Button { toggleHidden(column) } label: {
                        Label(column.title, systemImage: hiddenColumns.contains(column) ? "square" : "checkmark.square")
                    }
                }
            } label: {
                Text("Columns")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Show or hide columns")

            Spacer()
            Button("Start") {
                guard let item = selected else { return }
                Task { await start(item); await reload() }
            }
            .buttonStyle(Win11ActionButton())
            .disabled(selected.map { !$0.userOwned || $0.isRunning } ?? true)
            Button("Stop") {
                guard let item = selected else { return }
                Task { await stop(item); await reload() }
            }
            .buttonStyle(Win11ActionButton())
            .disabled(selected.map { !$0.userOwned || !$0.isRunning } ?? true)
            Button("Restart") {
                guard let item = selected else { return }
                Task { await restart(item) }
            }
            .buttonStyle(Win11ActionButton())
            .disabled(selected.map { !$0.userOwned || !$0.isRunning } ?? true)
        }
    }

    // MARK: Column widths — fixed so header and rows align inside the
    // horizontal ScrollView. Name gets a generous 320 pt with tail truncation;
    // the wide Description column makes horizontal scrolling meaningful.

    private func width(_ column: SvcColumn) -> CGFloat {
        switch column {
        case .name:        return 320   // generous min (~300), truncates at tail
        case .pid:         return 72
        case .description: return 360
        case .status:      return 90
        case .startup:     return 112
        }
    }

    private func headerAlignment(_ column: SvcColumn) -> Alignment {
        column == .pid ? .trailing : .leading   // PID header sits over right-aligned numerics
    }

    // MARK: Table

    private var table: some View {
        let columns = visibleColumns
        let minWidth = columns.reduce(0) { $0 + width($1) } + 24 /* h padding */
        return ScrollView(.horizontal, showsIndicators: false) {
            VStack(spacing: 0) {
                headerRow(columns)

                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(sortedItems) { item in
                            row(item, columns)
                            // Win11: 1px full-width hairline under every row.
                            Rectangle().fill(Win11Tokens.hairline).frame(height: 1)
                        }
                    }
                }
            }
            .frame(minWidth: minWidth, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)   // layout invariant
        .background(Win11Tokens.surface)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Win11Tokens.hairline))
        // Fill remaining pane height so the row ScrollView scrolls the FULL list.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Incremental probing loop: ≤60 launchctl probes per domain per tick,
        // cache kept across ticks; unprobed labels show an honest dash.
        .task {
            while !Task.isCancelled {
                var paths: [String: String] = [:]
                for item in items { paths[item.label] = item.plistURL.path }
                let snapshot = await prober.probeTick(
                    preferred: Set(items.map(\.label)), plistPaths: paths)
                types = snapshot.types
                descriptions = snapshot.descriptions
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    /// Header: every column sorts on click (asc/desc chevron, FluentProcessTable
    /// pattern) and drags to reorder (persisted in svcColumnOrder).
    private func headerRow(_ columns: [SvcColumn]) -> some View {
        HStack(spacing: 8) {
            ForEach(columns) { column in
                Button {
                    if sortColumn == column {
                        sortDescending.toggle()
                    } else {
                        sortColumn = column
                        sortDescending = column != .name   // name asc first, rest desc
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text(column.title)
                        if sortColumn == column {
                            Image(systemName: sortDescending ? "chevron.down" : "chevron.up")
                                .font(.system(size: 7, weight: .semibold))
                        }
                    }
                    .frame(width: width(column), alignment: headerAlignment(column))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .reorderableColumn(column, dropTarget: $dropTarget,
                                   rawOrder: $rawColumnOrder,
                                   allCases: SvcColumn.allCases)
            }
            Spacer(minLength: 0)
        }
        // Win11: header row is 12pt semibold secondary, bottom hairline only.
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(Win11Tokens.secondary)
        .padding(.horizontal, 12)
        .frame(height: 34)
        .overlay(Rectangle().fill(Win11Tokens.hairline).frame(height: 1), alignment: .bottom)
    }

    /// One cell of a data row, framed exactly like its header cell.
    @ViewBuilder
    private func cell(_ item: Item, _ column: SvcColumn) -> some View {
        switch column {
        case .name:
            // Generous fixed width; long labels tail-truncate instead of pushing.
            Text(item.name)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: width(.name), alignment: .leading)
        case .pid:
            // PID numeric, right-aligned; not-listed jobs stay an honest dash.
            Text(item.pid.map(String.init) ?? WinFormat.dash)
                .monospacedDigit()
                .foregroundStyle(item.pid == nil ? Win11Tokens.secondary : Color.primary)
                .frame(width: width(.pid), alignment: .trailing)
        case .description:
            // plist 'Comment' key via the prober; no Comment → honest dash.
            if let comment = descriptions[item.label] {
                Text(comment)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(width: width(.description), alignment: .leading)
            } else {
                Text(WinFormat.dash)
                    .foregroundStyle(Win11Tokens.secondary)
                    .frame(width: width(.description), alignment: .leading)
                    .help("No description (plist has no Comment key)")
            }
        case .status:
            Text(item.statusText)
                .frame(width: width(.status), alignment: .leading)
        case .startup:
            // launchd job type (Automatic/Manual/Disabled) from the prober's
            // incremental cache; dash until that label has been probed.
            Text(startupText(item.label))
                .frame(width: width(.startup), alignment: .leading)
                .foregroundStyle(Win11Tokens.secondary)
        }
    }

    private func row(_ item: Item, _ columns: [SvcColumn]) -> some View {
        let selectedRow = selectedID == item.id
        let hovered = hoveredID == item.id && !selectedRow
        return HStack(spacing: 8) {
            ForEach(columns) { column in
                cell(item, column)
            }
        }
        .font(.system(size: 12))
        .padding(.horizontal, 12)
        .frame(height: 30)
        .background(selectedRow ? Win11Tokens.selection : (hovered ? Win11Tokens.hover : Color.clear))
        .contentShape(Rectangle())
        .onHover { inside in hoveredID = inside ? item.id : (hoveredID == item.id ? nil : hoveredID) }
        .onTapGesture { selectedID = selectedID == item.id ? nil : item.id }
        .contextMenu {
            Button("Start") { Task { await start(item); await reload() } }
                .disabled(!item.userOwned || item.isRunning)
            Button("Stop") { Task { await stop(item); await reload() } }
                .disabled(!item.userOwned || !item.isRunning)
            Button("Restart") { Task { await restart(item) } }
                .disabled(!item.userOwned || !item.isRunning)
            Divider()
            Button("Open file location") {
                // Reveal the launchd plist in Finder (Windows: open file location).
                NSWorkspace.shared.activateFileViewerSelecting([item.plistURL])
            }
        }
    }

    // MARK: Enumeration + launchctl status (FileManager + PropertyListSerialization,
    // duplicated locally from StartupView so each page file stays self-contained;
    // launchctl runs through async Subprocess — never blocks the main actor)

    private func reload() async {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let dirs: [(URL, Bool)] = [
            (home.appendingPathComponent("Library/LaunchAgents", isDirectory: true), true),
            (URL(fileURLWithPath: "/Library/LaunchAgents", isDirectory: true), false)
        ]

        var parsed: [Item] = []
        var labelToIndex: [String: Int] = [:]
        for (dir, userOwned) in dirs {
            let urls = (try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: nil)) ?? []
            for url in urls where url.pathExtension == "plist" {
                let stem = url.deletingPathExtension().lastPathComponent
                var label = stem
                if let data = try? Data(contentsOf: url),
                   let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
                   let dict = obj as? [String: Any] {
                    label = dict["Label"] as? String ?? stem
                }
                let item = Item(id: url.path, name: label, pid: nil,
                                group: userOwned ? "User agent" : "System",
                                label: label, plistURL: url, userOwned: userOwned)
                labelToIndex[label] = parsed.count
                parsed.append(item)
            }
        }

        // Cross-reference with `launchctl list` (only labels we enumerated).
        let running = await launchctlList()
        for (label, pid) in running {
            if let idx = labelToIndex[label] { parsed[idx].pid = pid }
        }

        items = parsed.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// `/bin/launchctl list` via async Subprocess — tab-separated
    /// "PID \t Status \t Label" lines. Returns label → PID for running jobs;
    /// "-" PIDs and the header line are skipped. Spawn failure → empty map,
    /// same as the old Process-spawn catch (dashes stay honest).
    private func launchctlList() async -> [String: Int] {
        guard let result = await Subprocess.run(path: "/bin/launchctl", args: ["list"], timeout: 5),
              let text = String(data: result.0, encoding: .utf8) else { return [:] }

        var out: [String: Int] = [:]
        for rawLine in text.split(separator: "\n") {
            let f = rawLine.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 3 else { continue }
            let pidField = f[0].trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: "\"", with: "")
            guard let pid = Int(pidField) else { continue }   // "-" (not running) or header
            let label = f[2].trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: "\"", with: "")
            guard !label.isEmpty else { continue }
            out[label] = pid
        }
        return out
    }

    // MARK: Actions (async launchctl calls via Subprocess; bootout = Stop,
    // bootstrap = Start — never a shell, never waitUntilExit on the main actor)

    private func start(_ item: Item) async {
        _ = await Subprocess.run(path: "/bin/launchctl",
                                 args: ["bootstrap", "gui/\(getuid())", item.plistURL.path], timeout: 5)
    }

    private func stop(_ item: Item) async {
        _ = await Subprocess.run(path: "/bin/launchctl",
                                 args: ["bootout", "gui/\(getuid())/\(item.label)"], timeout: 5)
    }

    /// Stop, wait 500 ms off the main actor, then start (Restart); refresh
    /// status after the restart sequence settles (~1400 ms, as before).
    private func restart(_ item: Item) async {
        let label = item.label
        let path = item.plistURL.path
        Task.detached(priority: .userInitiated) {
            _ = await Subprocess.run(path: "/bin/launchctl",
                                     args: ["bootout", "gui/\(getuid())/\(label)"], timeout: 5)
            try? await Task.sleep(for: .milliseconds(500))
            _ = await Subprocess.run(path: "/bin/launchctl",
                                     args: ["bootstrap", "gui/\(getuid())", path], timeout: 5)
        }
        try? await Task.sleep(for: .milliseconds(1400))
        await reload()   // refresh status after the restart sequence settles
    }
}
