import SwiftUI
import Foundation

/// Startup apps page — Windows 11 parity: launch agents in the two user/system
/// LaunchAgents directories, with honest Enable/Disable for user-owned plists.
///
/// Publisher comes from the signed executable (PublisherResolver /
/// Security.framework), NOT the near-always-empty 'Author' plist key. Startup
/// impact is an observed-usage analog (see measureTick comment). All columns
/// sort; visibility choices persist in UserDefaults key `stColumnHidden`.
public struct StartupView: View {
    private struct Item: Identifiable {
        let id: String            // plist path (unique)
        let name: String          // Label key, else filename stem
        let authorHint: String?   // legacy 'Author' plist key (fallback only)
        let programPath: String?  // Program / first ProgramArguments entry
        let enabled: Bool         // label present in `launchctl list` → loaded/enabled
        let plistURL: URL
        let label: String
        let userOwned: Bool       // ~/Library/LaunchAgents only → modifiable
    }

    /// Columns that sort and can be hidden (Name stays visible always — Win11).
    private enum Column: String, CaseIterable {
        case name, publisher, impact, status
        var title: String {
            switch self {
            case .name:     return "Name"
            case .publisher: return "Publisher"
            case .status:   return "Status"
            case .impact:   return "Startup impact"
            }
        }
    }

    /// Derived startup-impact rating (see measureTick for the honest method).
    private enum StartupImpact: String {
        case high = "High", medium = "Medium", low = "Low"
        var rank: Int { switch self { case .high: 3; case .medium: 2; case .low: 1 } }
    }

    private struct CpuBaseline { let at: Date; let cpuNs: UInt64 }

    @Environment(Engine.self) private var engine

    @State private var items: [Item] = []
    @State private var hoveredID: String? = nil

    /// programPath → resolved publisher (nil value = resolved-but-undisplayable;
    /// absent key = still pending). Filled off-main by PublisherResolver.
    @State private var publisherByPath: [String: String?] = [:]

    /// item.id → latest rating + cumulative-CPU baseline for the delta window.
    @State private var impact: [String: StartupImpact] = [:]
    @State private var impactBaseline: [String: CpuBaseline] = [:]

    @State private var sortColumn: Column = .name
    @State private var sortAscending = true

    /// Hidden columns, comma-separated Column raw values. Name is never stored
    /// here (always visible). @AppStorage ⇒ UserDefaults key `stColumnHidden`.
    @AppStorage("stColumnHidden") private var columnHiddenRaw = ""

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Startup apps")
                .font(.system(size: 28, weight: .bold))
                .padding(.bottom, 2)

            Text("Apps that run automatically when you sign in")
                .font(.system(size: 12))
                .foregroundStyle(Win11Tokens.secondary)
                .padding(.bottom, 10)

            HStack(spacing: 8) {
                Button("Reload list") { Task { await reload() } }
                    .buttonStyle(Win11ActionButton())
                    .help("Re-enumerate ~/Library/LaunchAgents and /Library/LaunchAgents")
                columnsMenu
                Spacer()
            }

            table

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Fluent.windowBG)
        // Load once, then keep the ~5 s startup-impact measurement loop going.
        .task {
            await reload()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                if Task.isCancelled { break }
                await measureTick()
            }
        }
    }

    // MARK: Column widths

    private let nameWidth: CGFloat = 340      // min ≥ 300 — names stop truncating
    private let pubWidth: CGFloat = 200
    private let statusWidth: CGFloat = 90
    private let impactWidth: CGFloat = 130
    private let actionWidth: CGFloat = 170

    // MARK: Column visibility (persisted; Name always visible)

    private var hiddenColumns: Set<Column> {
        Set(columnHiddenRaw.split(separator: ",").compactMap { Column(rawValue: String($0)) })
    }

    private var visibleColumns: [Column] {
        Column.allCases.filter { $0 == .name || !hiddenColumns.contains($0) }
    }

    private func toggleColumnHidden(_ column: Column) {
        guard column != .name else { return }
        var hidden = hiddenColumns
        if hidden.contains(column) { hidden.remove(column) } else { hidden.insert(column) }
        columnHiddenRaw = hidden.map(\.rawValue).sorted().joined(separator: ",")
    }

    private var columnsMenu: some View {
        Menu("Columns") {
            ForEach(Column.allCases, id: \.self) { column in
                Button {
                    toggleColumnHidden(column)
                } label: {
                    if column == .name {
                        Label(column.title, systemImage: "checkmark")
                    } else if hiddenColumns.contains(column) {
                        Text(column.title)
                    } else {
                        Label(column.title, systemImage: "checkmark")
                    }
                }
                .disabled(column == .name)   // Name always visible (Win11 parity)
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Show or hide columns (Name is always shown)")
    }

    // MARK: Sorting

    private var sortedItems: [Item] {
        items.sorted { a, b in
            let ord = compare(a, b)
            return sortAscending ? ord == .orderedAscending : ord == .orderedDescending
        }
    }

    /// Ascending ComparisonResult for the active sort column; nil values
    /// (dashes) sort last on ascending, Windows convention.
    private func compare(_ a: Item, _ b: Item) -> ComparisonResult {
        switch sortColumn {
        case .name:
            return a.name.localizedStandardCompare(b.name)
        case .publisher:
            switch (publisher(of: a), publisher(of: b)) {
            case (nil, nil):           return .orderedSame
            case (nil, .some):         return .orderedDescending
            case (.some, nil):         return .orderedAscending
            case (.some(let x), .some(let y)): return x.localizedStandardCompare(y)
            }
        case .status:
            return compareInts(a.enabled ? 1 : 0, b.enabled ? 1 : 0)   // Disabled first
        case .impact:
            return compareOptionalInts(impact[a.id]?.rank, impact[b.id]?.rank)
        }
    }

    private func compareInts(_ l: Int, _ r: Int) -> ComparisonResult {
        l < r ? .orderedAscending : (l > r ? .orderedDescending : .orderedSame)
    }

    private func compareOptionalInts(_ l: Int?, _ r: Int?) -> ComparisonResult {
        switch (l, r) {
        case (nil, nil):           return .orderedSame
        case (nil, .some):         return .orderedDescending
        case (.some, nil):         return .orderedAscending
        case (.some(let x), .some(let y)): return compareInts(x, y)
        }
    }

    private func headerCell(_ column: Column) -> some View {
        Button {
            if sortColumn == column { sortAscending.toggle() }
            else { sortColumn = column; sortAscending = true }
        } label: {
            HStack(spacing: 3) {
                Text(column.title)
                // Win11: small gray sort chevron only on the active column.
                if sortColumn == column {
                    Image(systemName: sortAscending ? "chevron.up" : "chevron.down")
                        .font(.system(size: 7, weight: .semibold))
                        .foregroundStyle(Win11Tokens.secondary)
                }
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Win11Tokens.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: Table

    private func width(of column: Column) -> CGFloat {
        switch column {
        case .name:     return nameWidth
        case .publisher: return pubWidth
        case .status:   return statusWidth
        case .impact:   return impactWidth
        }
    }

    /// Intrinsic content width so the table OVERFLOWS into horizontal scroll
    /// instead of clipping columns (layout invariant).
    private var contentWidth: CGFloat {
        let cols = visibleColumns
        var sum: CGFloat = 12 * 2          // horizontal padding inside every row
        for column in cols { sum += width(of: column) }
        sum += actionWidth
        sum += 8 * CGFloat(cols.count)     // HStack spacing (columns + action group)
        return sum
    }

    private var table: some View {
        // Win11: the whole column set scrolls horizontally when the window is
        // narrow; the vertical row scroll nests inside (DetailsView pattern).
        ScrollView(.horizontal, showsIndicators: false) {
            VStack(spacing: 0) {
                headerRow
                Rectangle().fill(Win11Tokens.hairline).frame(height: 1)
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(sortedItems) { item in
                            row(item)
                            // Win11: 1px full-width hairline under every row.
                            Rectangle().fill(Win11Tokens.hairline).frame(height: 1)
                        }
                    }
                }
            }
            .frame(minWidth: contentWidth, maxHeight: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Win11Tokens.surface)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Win11Tokens.hairline))
        // Fill remaining pane height so the row ScrollView scrolls the FULL list.
        .frame(maxHeight: .infinity)
    }

    private var headerRow: some View {
        HStack(spacing: 8) {
            ForEach(visibleColumns, id: \.self) { column in
                headerCell(column)
                    .frame(width: width(of: column),
                           alignment: column == .name || column == .publisher ? .leading : .center)
            }
            Text("").frame(width: actionWidth, alignment: .trailing)
        }
        // Win11: header row is 12pt semibold secondary, bottom hairline only.
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(Win11Tokens.secondary)
        .padding(.horizontal, 12)
        .frame(height: 34)
    }

    private func row(_ item: Item) -> some View {
        HStack(spacing: 8) {
            ForEach(visibleColumns, id: \.self) { column in
                cell(column, item)
            }
            HStack(spacing: 6) {
                Button("Enable") {
                    Task {
                        await bootstrap(plistURL: item.plistURL)
                        await reload()
                    }
                }
                .buttonStyle(Win11ActionButton())
                Button("Disable") {
                    Task {
                        await bootout(label: item.label)
                        await reload()
                    }
                }
                .buttonStyle(Win11ActionButton())
            }
            .frame(width: actionWidth, alignment: .trailing)
            .disabled(!item.userOwned)
            .help(item.userOwned ? "" : "System-owned — not modifiable")
        }
        .font(.system(size: 12))
        .padding(.horizontal, 12)
        .frame(height: 30)
        .background(hoveredID == item.id ? Win11Tokens.hover : Color.clear)
        .onHover { inside in hoveredID = inside ? item.id : (hoveredID == item.id ? nil : hoveredID) }
    }

    @ViewBuilder
    private func cell(_ column: Column, _ item: Item) -> some View {
        switch column {
        case .name:
            Text(item.name).lineLimit(1)
                .frame(width: nameWidth, alignment: .leading)
        case .publisher:
            let text = publisher(of: item)
            Text(text ?? WinFormat.dash)
                .foregroundStyle(text == nil ? Win11Tokens.secondary : Color.primary)
                .lineLimit(1)
                .frame(width: pubWidth, alignment: .leading)
                .help(text ?? (item.programPath.map { "Signature unsigned, ad-hoc or unreadable: \($0)" }
                               ?? "No executable path in the plist"))
        case .status:
            Text(item.enabled ? "Enabled" : "Disabled")
                .frame(width: statusWidth, alignment: .center)
        case .impact:
            Text(impact[item.id]?.rawValue ?? WinFormat.dash)
                .frame(width: impactWidth, alignment: .center)
                .help(impactHelp(for: item))
        }
    }

    /// Real publisher from the code signature; plist 'Author' only as fallback.
    private func publisher(of item: Item) -> String? {
        if let path = item.programPath, case .some(let resolved?) = publisherByPath[path] {
            return resolved
        }
        return item.authorHint
    }

    private func impactHelp(for item: Item) -> String {
        if item.programPath == nil { return "No executable path in the plist — cannot measure" }
        if impact[item.id] != nil { return impactMethodNote }
        if impactBaseline[item.id] == nil { return "Not measured this session" }
        return "Measuring — no CPU time in the last ~5 s window"
    }

    private var impactMethodNote: String {
        "Observed analog (macOS has no boot-cost telemetry): CPU seconds used by this agent's processes in the last ~5 s window."
    }

    // MARK: Enumeration + status (FileManager + PropertyListSerialization;
    // enabled-state via ONE async `launchctl list` through Subprocess, off-main)

    private func reload() async {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let dirs: [(URL, Bool)] = [
            (home.appendingPathComponent("Library/LaunchAgents", isDirectory: true), true),
            (URL(fileURLWithPath: "/Library/LaunchAgents", isDirectory: true), false)
        ]

        // Enumerate plists first; label nil = unparseable plist.
        struct PlistInfo { let url: URL; let label: String?; let author: String?
                           let program: String?; let userOwned: Bool }
        var infos: [PlistInfo] = []
        for (dir, userOwned) in dirs {
            let urls = (try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: nil)) ?? []
            for url in urls where url.pathExtension == "plist" {
                let stem = url.deletingPathExtension().lastPathComponent
                guard let data = try? Data(contentsOf: url),
                      let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
                      let dict = obj as? [String: Any] else {
                    // Unparseable plist: still list it by filename (never drop evidence).
                    infos.append(PlistInfo(url: url, label: nil, author: nil, program: nil, userOwned: userOwned))
                    continue
                }
                // Publisher truth source for the signing lookup.
                let program = (dict["Program"] as? String)
                    ?? ((dict["ProgramArguments"] as? [Any])?.first as? String)
                infos.append(PlistInfo(url: url,
                                       label: dict["Label"] as? String ?? stem,
                                       author: dict["Author"] as? String,
                                       program: program,
                                       userOwned: userOwned))
            }
        }

        // ONE `launchctl list` replaces the old per-label `launchctl print`
        // spawns (one blocking Process per plist, previously on the main actor).
        let loaded = await loadedLabels()

        var out: [Item] = []
        for info in infos {
            let stem = info.url.deletingPathExtension().lastPathComponent
            guard let label = info.label else {
                out.append(Item(id: info.url.path, name: stem, authorHint: nil, programPath: nil,
                                enabled: false, plistURL: info.url, label: stem,
                                userOwned: info.userOwned))
                continue
            }
            out.append(Item(id: info.url.path,
                            name: label,
                            authorHint: info.author,
                            programPath: info.program,
                            enabled: loaded.contains(label),
                            plistURL: info.url,
                            label: label,
                            userOwned: info.userOwned))
        }
        items = out          // fill the table immediately; publishers stream in

        // Resolve publishers per unique executable path. Cached per path
        // process-wide; the Security hashing runs off the main actor inside
        // PublisherResolver (never SecStaticCode on MainActor).
        let paths = Set(out.compactMap(\.programPath)).subtracting(publisherByPath.keys)
        for path in paths.sorted() {
            publisherByPath[path] = await PublisherResolver.publisher(forPath: path)
        }
    }

    /// `/bin/launchctl list` — 'PID\tStatus\tLabel' lines; every label the
    /// user's launchd reports (running OR idle '-') counts as loaded/enabled,
    /// mirroring the old `launchctl print gui/<uid>/<label>` exit-0 semantics.
    /// Spawn failure or empty output → empty set → honest "Disabled", never a
    /// guess of 'Enabled' (same fallback as the old per-label probe).
    private func loadedLabels() async -> Set<String> {
        guard let result = await Subprocess.run(path: "/bin/launchctl", args: ["list"], timeout: 5),
              let text = String(data: result.0, encoding: .utf8) else { return [] }
        var out = Set<String>()
        for rawLine in text.split(separator: "\n") {
            let f = rawLine.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 3 else { continue }   // header / malformed
            let label = f[2].trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: "\"", with: "")
            guard !label.isEmpty else { continue }
            out.insert(label)
        }
        return out
    }

    // MARK: Startup impact measurement
    //
    // Windows grades "Startup impact" from boot-cost telemetry the OS collects
    // at every boot; macOS exposes NO equivalent per-agent metric. This column
    // is therefore an OBSERVED-USAGE ANALOG, never a guess: for each agent we
    // map its plist Program path to live pids (one `/bin/ps` pass) and delta
    // the CUMULATIVE process CPU time (Engine.usageByPid[pid].cpuTimeNs, from
    // proc_pidinfo user+system) across ~5 s windows:
    //   delta ≥ 1.5 CPU-seconds → "High";  ≥ 0.3 → "Medium";  > 0 → "Low";
    //   zero / first window / not running / no CPU time readable → honest dash.
    // Caveat (documented, accepted): if an instance count changes mid-window
    // the summed cumulative time can jump (new process brings its own history);
    // a pid respawn lowers the total, which we treat as "reset baseline".

    private func measureTick() async {
        // ONE /bin/ps pass for the label→pid map. Subprocess.run performs all
        // blocking work on detached cooperative threads (runSync would trap
        // via dispatchPrecondition on the main actor).
        guard let result = await Subprocess.run(path: "/bin/ps", args: ["-axo", "pid=,comm="], timeout: 5),
              let text = String(data: result.0, encoding: .utf8) else { return }
        var commByPid: [(pid: pid_t, comm: String)] = []
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard let space = trimmed.firstIndex(of: " "),
                  let pidValue = pid_t(trimmed[trimmed.startIndex..<space]) else { continue }
            commByPid.append((pidValue, String(trimmed[trimmed.index(after: space)...])))
        }

        let now = Date()
        for item in items {
            guard let program = item.programPath else {
                impact.removeValue(forKey: item.id)
                impactBaseline.removeValue(forKey: item.id)
                continue
            }
            let pids = commByPid.filter { Self.matches(program: program, comm: $0.comm) }.map(\.pid)
            guard !pids.isEmpty else {
                // Not running this session: dash, tooltip says exactly that.
                impact.removeValue(forKey: item.id)
                impactBaseline.removeValue(forKey: item.id)
                continue
            }
            var totalNs: UInt64 = 0
            var sawReading = false
            for pid in pids {
                if let ns = engine.usageByPid[pid]?.cpuTimeNs { totalNs += ns; sawReading = true }
            }
            guard sawReading else {          // engine has no cpuTime for these pids yet
                impact.removeValue(forKey: item.id)
                impactBaseline[item.id] = nil
                continue
            }
            if let base = impactBaseline[item.id], totalNs >= base.cpuNs,
               now.timeIntervalSince(base.at) >= 3.5 {
                let deltaSeconds = Double(totalNs - base.cpuNs) / 1_000_000_000
                if deltaSeconds >= 1.5      { impact[item.id] = .high }
                else if deltaSeconds >= 0.3 { impact[item.id] = .medium }
                else if deltaSeconds > 0    { impact[item.id] = .low }
                else                        { impact.removeValue(forKey: item.id) }  // idle → dash
            } else {
                impact.removeValue(forKey: item.id)   // first window / respawn reset → measuring
            }
            impactBaseline[item.id] = CpuBaseline(at: now, cpuNs: totalNs)
        }
    }

    /// ps `comm` is the full executable path. Match exactly, or — for agents
    /// whose Program names an .app bundle — any binary inside Contents/MacOS.
    static func matches(program: String, comm: String) -> Bool {
        if comm == program { return true }
        if program.hasSuffix(".app"), comm.hasPrefix(program + "/Contents/MacOS/") { return true }
        return false
    }

    // MARK: Enable/Disable

    /// `launchctl bootout gui/<uid>/<label>` — unload a user agent (Disable).
    private func bootout(label: String) async {
        _ = await Subprocess.run(path: "/bin/launchctl",
                                 args: ["bootout", "gui/\(getuid())/\(label)"], timeout: 5)
    }

    /// `launchctl bootstrap gui/<uid> <plist-path>` — load a user agent (Enable).
    private func bootstrap(plistURL: URL) async {
        _ = await Subprocess.run(path: "/bin/launchctl",
                                 args: ["bootstrap", "gui/\(getuid())", plistURL.path], timeout: 5)
    }
}
