import SwiftUI
import AppKit

/// Processes page — Windows 11 parity: search, Run new task, End task,
/// Efficiency mode, ⋮ (update speed); grouped, sortable, tree-aware table.
struct ProcessesView: View {
    @Environment(Engine.self) private var engine
    @Environment(AppState.self) private var state

    @AppStorage("updateIntervalMS") private var updateIntervalMS = 1000

    @State private var sortKey: SortKey = .cpu
    @State private var sortDescending = true
    @State private var expandedGroups: Set<TMGroup> = [.apps, .background, .system]
    @State private var expandedRows: Set<pid_t> = []
    @State private var efficiencyPIDs: Set<pid_t> = []
    @State private var showRunSheet = false
    @State private var runCommand = ""
    @State private var showInspector = false

    var body: some View {
        @Bindable var state = state
        VStack(spacing: 0) {
            toolbar(searchText: $state.searchText)
                .padding(.horizontal, 16)
                .padding(.bottom, 10)

            HStack(spacing: 0) {
                // Table slot scrolls horizontally when the inspector (fixed 300pt)
                // compresses it — prevents the Win11 overflow bug where content
                // laid out wider than the window (sidebar clipped, close-X outside).
                ScrollView(.horizontal, showsIndicators: false) {
                    FluentProcessTable(
                        entries: entries,
                        sortKey: $sortKey,
                        sortDescending: $sortDescending,
                        expandedRows: expandedRows,
                        onToggleGroup: toggleGroup,
                        onToggleRow: toggleRow,
                        rowMenu: { AnyView(rowMenu($0)) })
                        .padding(.horizontal, 16)
                        .padding(.bottom, 12)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                // Inspector dock: trailing edge of the content area; the panel
                // carries its own leading hairline (InspectPanel overlay).
                if showInspector, let pid = state.selectedPid, let row = makeRow(pid, indent: 0) {
                    InspectPanel(row: row, onClose: { showInspector = false })
                }
            }

            // System graph strip: bottom of the page, collapse state internal.
            BottomSystemGraph()
        }
        // Scroll-clipping fix: the page must fill the whole detail pane so the
        // table's ScrollView gets the remaining height instead of collapsing.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Win11Tokens.windowBG)
        .sheet(isPresented: $showRunSheet) { runSheet }
    }

    // MARK: Toolbar (search + actions, single row like the reference)

    @ViewBuilder
    private func toolbar(searchText: Binding<String>) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundStyle(Win11Tokens.secondary)
                TextField("Type a name, publisher, or PID to search",
                          text: searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .frame(maxWidth: 420)
            .background(Win11Tokens.surface)
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Win11Tokens.hairline))

            Spacer()

            // Inspector toggle (Win11 'Inspect' parity); accent-tinted when open.
            Button { showInspector.toggle() } label: {
                Image(systemName: "info.circle")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(showInspector ? Fluent.accent : Color.primary)
                    .frame(width: 12, height: 12)
            }
            .buttonStyle(Win11ActionButton())
            .help(showInspector ? "Hide process inspector" : "Show process inspector")
            .accessibilityLabel("Toggle process inspector")

            Button("Run new task") { showRunSheet = true }
                .buttonStyle(Win11ActionButton())
                .help("Open an app or path (Windows: Run new task)")

            Button("End task") {
                if let pid = state.selectedPid { engine.endTask(pid) }
            }
            .buttonStyle(Win11ActionButton())
            .disabled(state.selectedPid == nil)

            Menu("Efficiency mode") {
                Button(efficiencyTarget.map(toggleLabel) ?? "Efficiency mode") {
                    if let pid = efficiencyTarget { toggleEfficiency(pid) }
                }
                .disabled(efficiencyTarget == nil)
            }
            .menuStyle(.borderlessButton)
            .buttonStyle(Win11ActionButton())
            .help("Lowers scheduling priority for your own processes")

            Menu {
                Menu("Update speed") {
                    Picker("", selection: $updateIntervalMS) {
                        Text("1 second").tag(1000)
                        Text("2 seconds").tag(2000)
                        Text("4 seconds").tag(4000)
                    }
                    .pickerStyle(.inline)
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12, weight: .semibold))
            }
            .menuStyle(.borderlessButton)
            .buttonStyle(Win11ActionButton())
            .onChange(of: updateIntervalMS) { _, new in engine.setInterval(new) }
        }
    }

    // MARK: Entries (groups → filtered/sorted rows + expanded children)

    private var entries: [TMEntry] {
        let q = state.searchText.trimmingCharacters(in: .whitespaces)
        // One index build per evaluation replaces the old per-row scans
        // (first(where:) + childCount reduce + Set rebuild per row).
        var idx = ProcIndex(engine: engine)
        var out: [TMEntry] = []

        for group in TMGroup.allCases {
            // Search forces groups open, Windows-style.
            let expanded = !q.isEmpty || expandedGroups.contains(group)
            let roots = sorted(groupRows(group, query: q, &idx))
            // App Store variant: sources for Background/macOS groups are blocked
            // by the sandbox — never render an empty header (looks broken; the
            // honest MAS rule is hide-or-dash, and a whole group hides).
            if Capabilities.isAppStoreVariant && roots.isEmpty { continue }
            out.append(.group(group, expanded: expanded))
            guard expanded else { continue }

            if !q.isEmpty {
                // Search matches every process (children included), shown flat.
                out.append(contentsOf: roots.map { TMEntry.row($0) })
                continue
            }
            // Windows folding: a row is visible iff EVERY ancestor up to the
            // group root is expanded; TreeFold walks it level by level and
            // returns each row's depth, which becomes the name indent.
            for placed in TreeFold.visibleOrder(
                roots: roots,
                pidOf: \.pid,
                childrenOf: { pid in idx.children(of: pid).compactMap { idx.row($0.pid, indent: 0) } },
                expanded: expandedRows) {
                let row = idx.row(placed.node.pid, indent: placed.depth) ?? placed.node
                out.append(.row(row))
            }
        }
        return out
    }

    private func groupRows(_ group: TMGroup, query q: String, _ idx: inout ProcIndex) -> [TMRow] {
        let procs = idx.procs     // local copy: row() mutates the name cache,
        let pids = idx.allPids    // so no overlapping access during compactMap
        return procs.compactMap { p -> TMRow? in
            guard idx.group(of: p) == group else { return nil }
            // Windows folding (flat view only): only process-tree ROOTS appear.
            // A root is a process whose parent can't host it (launchd/pid 0/1)
            // or whose parent isn't visible at all (detached). Children surface
            // exclusively under their expanded ancestor — never duplicated.
            // Search still matches every process, children included.
            if q.isEmpty {
                guard !pids.contains(p.ppid) || p.ppid == 1 || p.ppid == 0 else { return nil }
            }
            if !q.isEmpty {
                let name = idx.displayName(p)
                if !name.localizedCaseInsensitiveContains(q) && !String(p.pid).contains(q) {
                    return nil
                }
            }
            return idx.row(p.pid, indent: 0)
        }
    }

    /// Inspector-only single-row build (`if showInspector …` in body). The table
    /// path goes through the shared ProcIndex; this one-off stays O(n) exactly
    /// like the pre-index code.
    private func makeRow(_ pid: pid_t, indent: Int) -> TMRow? {
        var idx = ProcIndex(engine: engine)
        return idx.row(pid, indent: indent)
    }

    // MARK: Per-evaluation process index (built ONCE per entries computation)

    /// One O(n) pass replaces the old per-row scans: pid→proc lookup (was
    /// `procs.first(where:)` per row), ppid→children (childCount + TreeFold
    /// traversal read from it; was a full reduce/tree rebuild per row), and a name cache
    /// so each NSRunningApplication lookup happens at most once per evaluation.
    @MainActor
    private struct ProcIndex {
        let engine: Engine
        let procs: [ProcBasic]
        let byPid: [pid_t: ProcBasic]
        let childrenByPpid: [pid_t: [ProcBasic]]
        let allPids: Set<pid_t>
        let uid: uid_t
        private var nameCache: [pid_t: String] = [:]

        init(engine: Engine) {
            let procs = engine.procs
            self.engine = engine
            self.procs = procs
            var byPid: [pid_t: ProcBasic] = [:]
            byPid.reserveCapacity(procs.count)
            var children: [pid_t: [ProcBasic]] = [:]
            var pids: Set<pid_t> = []
            pids.reserveCapacity(procs.count)
            for p in procs {
                if byPid[p.pid] == nil { byPid[p.pid] = p }   // first match wins (was first(where:))
                children[p.ppid, default: []].append(p)       // order == engine.procs order
                pids.insert(p.pid)
            }
            self.byPid = byPid
            self.childrenByPpid = children
            self.allPids = pids
            self.uid = getuid()
        }

        func children(of pid: pid_t) -> [ProcBasic] { childrenByPpid[pid] ?? [] }

        mutating func displayName(_ p: ProcBasic) -> String {
            if let n = nameCache[p.pid] { return n }
            let n: String
            if let app = NSRunningApplication(processIdentifier: p.pid), let name = app.localizedName {
                n = name
            } else {
                n = p.name
            }
            nameCache[p.pid] = n
            return n
        }

        func group(of p: ProcBasic) -> TMGroup {
            if engine.appPIDs.contains(p.pid) { return .apps }
            if Int(p.uid) == Int(uid) { return .background }
            return .system
        }

        mutating func row(_ pid: pid_t, indent: Int) -> TMRow? {
            guard let p = byPid[pid] else { return nil }
            let childCount = childrenByPpid[pid]?.count ?? 0
            // Windows "Not responding" has no public AppKit equivalent (no NSRunningApplication
            // unresponsive API); status stays '—' rather than guessing. (PLAN honesty rule)
            return TMRow(
                pid: pid,
                group: group(of: p),
                displayName: displayName(p),
                path: p.path,
                indent: indent,
                childCount: childCount,
                usage: engine.aggByPid[pid] ?? engine.usageByPid[pid] ?? LiveUsage(),
                statusText: nil)
        }
    }

    private func sorted(_ rows: [TMRow]) -> [TMRow] {
        let dir: SortDirection = sortDescending ? .descending : .ascending
        return rows.sorted { a, b in compare(a, b, dir: dir) }
    }

    enum SortDirection { case ascending, descending }

    private func compare(_ a: TMRow, _ b: TMRow, dir: SortDirection) -> Bool {
        let ascending = ordered(a, b)
        switch dir {
        case .ascending:  return ascending == .orderedAscending
        case .descending: return ascending == .orderedDescending
        }
    }

    /// nil metrics always sort last (Windows: "—" sinks to the bottom).
    private func ordered(_ a: TMRow, _ b: TMRow) -> ComparisonResult {
        switch sortKey {
        case .name:
            return displayNameOrder(a, b)
        case .cpu:    return numeric(a.usage.cpuPercent, b.usage.cpuPercent)
        case .memory: return numeric(a.usage.memBytes.map(Double.init), b.usage.memBytes.map(Double.init))
        case .disk:   return numeric(a.usage.diskBytesPerSec, b.usage.diskBytesPerSec)
        case .net:
            let ra = a.usage.netInBps.map { $0 + (a.usage.netOutBps ?? 0) }
            let rb = b.usage.netInBps.map { $0 + (b.usage.netOutBps ?? 0) }
            return numeric(ra, rb)
        case .gpu:    return numeric(a.usage.gpuPercent, b.usage.gpuPercent)
        case .energy: return numeric(a.usage.energyImpact, b.usage.energyImpact)
        case .cpuTime:
            return numeric(a.usage.cpuTimeNs.map(Double.init), b.usage.cpuTimeNs.map(Double.init))
        case .threads:
            return numeric(a.usage.threadCount.map(Double.init), b.usage.threadCount.map(Double.init))
        }
    }

    private func displayNameOrder(_ a: TMRow, _ b: TMRow) -> ComparisonResult {
        a.displayName.localizedStandardCompare(b.displayName)
    }

    private func numeric(_ l: Double?, _ r: Double?) -> ComparisonResult {
        switch (l, r) {
        case (nil, nil):     return .orderedSame
        case (nil, .some):   return .orderedDescending    // dash last
        case (.some, nil):   return .orderedAscending
        case let (x?, y?):
            if x == y { return .orderedSame }
            return x < y ? .orderedAscending : .orderedDescending
        }
    }

    // MARK: Row actions

    @ViewBuilder
    private func rowMenu(_ row: TMRow) -> some View {
        Button("Inspect process") {
            state.selectedPid = row.pid
            showInspector = true
        }
        // Win11: End task is disabled for system processes.
        Button("End task") { engine.endTask(row.pid) }
            .disabled(row.group == .system)
        Button("Go to details") { state.selection = .details; state.selectedPid = row.pid }
        Button("End process tree") { engine.endProcessTree(row.pid) }
            .disabled(row.group == .system)
        // Honest dump analog: /usr/bin/sample; reveals the .sample file on success.
        Button("Create dump file") {
            let pid = row.pid
            Task {
                if let path = await engine.createDumpFile(pid) {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                }
            }
        }
        Menu("Set priority") {
            ForEach(TMTaskPriority.allCases, id: \.rawValue) { level in
                Button(level.rawValue.capitalized) { engine.setTaskPriority(row.pid, level: level) }
            }
        }
        // Always offered; disabled when the path is empty or missing on disk.
        Button("Open file location") {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: row.path)])
        }
        .disabled(row.path.isEmpty || !FileManager.default.fileExists(atPath: row.path))
    }

    private func toggleGroup(_ g: TMGroup) {
        if expandedGroups.contains(g) { expandedGroups.remove(g) } else { expandedGroups.insert(g) }
    }

    private func toggleRow(_ pid: pid_t) {
        if expandedRows.contains(pid) { expandedRows.remove(pid) } else { expandedRows.insert(pid) }
    }

    // MARK: Efficiency mode (same-user setpriority; Windows parity behavior)

    private var efficiencyTarget: pid_t? {
        guard let pid = state.selectedPid,
              engine.procs.first(where: { $0.pid == pid }).map({ Int($0.uid) == Int(getuid()) }) ?? false
        else { return nil }
        return pid
    }

    private func toggleLabel(_ pid: pid_t) -> String {
        efficiencyPIDs.contains(pid) ? "Turn off efficiency mode" : "Efficiency mode"
    }

    private func toggleEfficiency(_ pid: pid_t) {
        if efficiencyPIDs.contains(pid) {
            setpriority(PRIO_PROCESS, UInt32(pid), 0)   // back to default
            efficiencyPIDs.remove(pid)
        } else {
            setpriority(PRIO_PROCESS, UInt32(pid), 10) // best effort without root
            efficiencyPIDs.insert(pid)
        }
    }

    // MARK: Run new task sheet

    private var runSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Run new task").font(.system(size: 16, weight: .semibold))
            Text("Enter an app name or full path").font(.system(size: 12)).foregroundStyle(Win11Tokens.secondary)
            TextField("App name or path", text: $runCommand)
                .textFieldStyle(.roundedBorder)
                .frame(width: 360)
                .onSubmit(runTask)
            HStack {
                Spacer()
                Button("Cancel") { showRunSheet = false; runCommand = "" }
                    .keyboardShortcut(.cancelAction)
                Button("Run") { runTask() }
                    .buttonStyle(.borderedProminent)
                    .disabled(runCommand.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .background(Fluent.windowBG)
    }

    private func runTask() {
        let raw = runCommand.trimmingCharacters(in: .whitespaces)
        showRunSheet = false
        runCommand = ""
        guard !raw.isEmpty else { return }
        let url = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath)
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.open(url)
        } else {
            // Treat as an application name (Windows "Run new task" accepts names).
            NSWorkspace.shared.fullPath(forApplication: raw).map {
                NSWorkspace.shared.open(URL(fileURLWithPath: $0))
            }
        }
    }
}
