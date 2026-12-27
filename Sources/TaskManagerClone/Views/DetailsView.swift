import SwiftUI
import AppKit

/// Details page — Windows 11 parity: flat table of every process (no grouping),
/// sortable columns, selection + End task (toolbar and per-row context menu).
public struct DetailsView: View {
    @Environment(Engine.self) private var engine
    @Environment(AppState.self) private var state

    public init() {}

    /// Local sort fields (the shared SortKey in FluentProcessTable lacks `.pid`,
    /// `.status` and `.path`). String-backed raw values enable persisted column
    /// drag-reorder (tmColOrder.details) — only the reorderable group is persisted.
    /// EVERY rendered column (anchored or not) has a case here and a clickable header.
    private enum SortField: String, CaseIterable {
        case name = "name", pid = "pid", status = "status", path = "path"
        case cpu = "cpu", memory = "memory", disk = "disk", net = "net"
        case gpu = "gpu", energy = "energy", user = "user", architecture = "architecture"
        case cpuTime = "cpuTime", threads = "threads"
    }

    /// Reorderable numeric/optional columns (Name/PID/Status/Path stay anchored).
    private static let reorderableFields: [SortField] = [.architecture, .cpu, .memory, .disk, .net, .gpu, .energy, .user, .cpuTime, .threads]

    /// Counter columns start descending on first click (Windows convention);
    /// text columns (Name/Status/User/Path/Architecture) start ascending.
    private static let descendingFirst: Set<SortField> = [.pid, .cpu, .memory, .disk, .net, .gpu, .energy, .cpuTime, .threads]

    @AppStorage("tmColOrder.details") private var colOrderRaw = ""
    @State private var dropTarget: SortField? = nil
    private var columnStore: ColumnOrder<SortField> { ColumnOrder(raw: $colOrderRaw, allCases: Self.reorderableFields) }

    /// Visible reorderable columns in user-defined order, filtered by visibility flags.
    private var visibleFields: [SortField] {
        columnStore.order.filter { field in
            switch field {
            case .cpu: return true
            case .memory: return true
            case .disk: return true
            case .net: return true
            case .gpu: return showGPU
            case .energy: return showEnergy
            case .user: return showUser
            case .architecture: return showArchitecture
            case .cpuTime: return showCPUtime
            case .threads: return showThreads
            case .name, .pid, .status, .path: return false   // anchored columns
            }
        }
    }

    @State private var sortField: SortField = .name
    @State private var sortDescending = false
    @State private var selectedPid: pid_t? = nil

    /// Reference box for the sortedProcs() memo. Plain (non-observed) class
    /// fields: writing them during body evaluation triggers no SwiftUI
    /// invalidation, unlike storing the memo in @State. Hover styling now lives
    /// in HoverRow with its own local @State, so mouse moves never re-render
    /// this view at all; tap/drag re-renders hit the memo instead of re-running
    /// the full filter+sort (~1300 rows incl localizedStandardCompare).
    @State private var sortMemo = DetailsSortMemo()

    private final class DetailsSortMemo {
        var procs: [ProcBasic] = []
        var usageFingerprint = 0
        var query = ""
        var field: SortField? = nil
        var descending = false
        var result: [ProcBasic] = []
    }

    // Search (Windows Details-tab parity: name or PID match).
    @State private var query = ""

    // Column chooser (Win11 Details-tab style). PID/Status/Path/CPU time/# threads
    // default on; GPU/Energy opt-in like the Windows "Select columns" pane.
    @State private var showPID = true
    @State private var showStatus = true
    @State private var showPath = true
    @State private var showGPU = false
    @State private var showEnergy = false
    @State private var showUser = true
    @State private var showArchitecture = true
    @State private var showCPUtime = true
    @State private var showThreads = true

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Details")
                .font(.system(size: 28, weight: .bold))
                .padding(.bottom, 2)

            Text("Process details and resource usage")
                .font(.system(size: 12))
                .foregroundStyle(Win11Tokens.secondary)
                .padding(.bottom, 10)

            toolbar

            table
                .padding(.top, 10)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Fluent.windowBG)
        // Cross-page jump ("Go to details" on Processes sets state.selectedPid):
        // adopt it once the PID exists in the list, then clear it so revisiting
        // the page never re-jumps over a newer local selection.
        .onAppear { consumePendingPid(state.selectedPid) }
        .onChange(of: state.selectedPid) { _, pid in consumePendingPid(pid) }
        .onChange(of: engine.procs.count) { _, _ in consumePendingPid(state.selectedPid) }
    }

    /// Adopt a pending cross-page PID as the local row selection, then consume
    /// it (clear-once). No-op while the process list has not delivered it yet.
    private func consumePendingPid(_ pid: pid_t?) {
        guard let pid, engine.procs.contains(where: { $0.pid == pid }) else { return }
        selectedPid = pid
        state.selectedPid = nil
    }

    // MARK: Toolbar (End task on the local selection, like Windows Details tab)

    private var toolbar: some View {
        HStack(spacing: 8) {
            // Windows-style search field (same styling as ProcessesView).
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundStyle(Win11Tokens.secondary)
                TextField("Search", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .frame(maxWidth: 420)
            .background(Win11Tokens.surface)
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Win11Tokens.hairline))

            Text(selectedPid.map { "PID \($0)" } ?? "No selection")
                .font(.system(size: 12))
                .foregroundStyle(Win11Tokens.secondary)
            Spacer()
            Menu {
                columnToggle("PID", $showPID)
                columnToggle("Status", $showStatus)
                columnToggle("Path", $showPath)
                columnToggle("GPU", $showGPU)
                columnToggle("Energy impact", $showEnergy)
                columnToggle("User", $showUser)
                columnToggle("Architecture", $showArchitecture)
                columnToggle("CPU time", $showCPUtime)
                columnToggle("# threads", $showThreads)
            } label: {
                Image(systemName: "tablecells")
                    .font(.system(size: 12, weight: .semibold))
            }
            .menuStyle(.borderlessButton)
            .buttonStyle(Win11ActionButton())
            .help("Select columns")

            Button("End task") {
                if let pid = selectedPid { engine.endTask(pid) }
            }
            .buttonStyle(Win11ActionButton())
            .disabled(selectedPid == nil)
        }
    }

    /// Column-chooser row: checkmark.square when shown, plain square when hidden.
    private func columnToggle(_ title: String, _ isOn: Binding<Bool>) -> some View {
        Button {
            isOn.wrappedValue.toggle()
        } label: {
            Label(title, systemImage: isOn.wrappedValue ? "checkmark.square" : "square")
        }
    }

    // MARK: Column widths (mirrors FluentProcessTable numerics)

    private let pidWidth: CGFloat = 64
    private let statusWidth: CGFloat = 92
    private let cpuWidth: CGFloat = 72
    private let memWidth: CGFloat = 104
    private let diskWidth: CGFloat = 96
    private let netWidth: CGFloat = 96
    private let gpuWidth: CGFloat = 72
    private let energyWidth: CGFloat = 84
    private let userWidth: CGFloat = 92
    private let archWidth: CGFloat = 100
    private let cpuTimeWidth: CGFloat = 92
    private let threadsWidth: CGFloat = 76

    // MARK: Table (header row + scrolling rows)

    private var table: some View {
        // Win11 Details scrolls its whole column set horizontally when the
        // window is too narrow; the vertical row scroll nests inside. Fixed
        // Name/Path widths make the table's intrinsic width exceed the
        // viewport instead of clipping columns.
        ScrollView(.horizontal) {
            VStack(spacing: 0) {
                headerRow
                Rectangle().fill(Win11Tokens.hairline).frame(height: 1)
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(sortedProcs(), id: \.pid) { proc in
                            row(proc)
                            // Win11: 1px full-width hairline under every row.
                            Rectangle().fill(Win11Tokens.hairline).frame(height: 1)
                        }
                    }
                }
            }
            .frame(minWidth: 1240, maxHeight: .infinity)
        }
        .background(Win11Tokens.surface)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Win11Tokens.hairline))
        // Fill remaining pane height so the table scrolls the FULL list.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Fixed widths so the table overflows horizontally (scrollable) instead of
    /// clipping columns; matches Win11 Details' scroll behavior.
    private let nameWidth: CGFloat = 240
    private let descWidth: CGFloat = 320

    private var headerRow: some View {
        HStack(spacing: 8) {
            // EVERY column header is a sort button (chevron on the active one),
            // anchored columns included.
            headerCell("Name", .name).frame(width: nameWidth, alignment: .leading)
            if showPID {
                headerCell("PID", .pid).frame(width: pidWidth, alignment: .center)
            }
            // Windows shows Running / Suspended / Not Responding here; the row
            // cells carry the macOS equivalents (see row() comment).
            if showStatus {
                headerCell("Status", .status).frame(width: statusWidth, alignment: .center)
            }
            // Reorderable numeric/optional group (drag to reorder; order persisted).
            ForEach(visibleFields, id: \.self) { field in
                headerCell(title(for: field), field)
                    .frame(width: width(for: field), alignment: .center)
                    .reorderableColumn(field, dropTarget: $dropTarget, rawOrder: $colOrderRaw, allCases: Self.reorderableFields)
            }
            if showPath {
                headerCell("Path", .path).frame(width: descWidth, alignment: .leading)
            }
        }
        // Win11: header row is 12pt semibold secondary on transparent surface.
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(Win11Tokens.secondary)
        .padding(.horizontal, 12)
        .frame(height: 34)
    }

    private func headerCell(_ title: String, _ field: SortField) -> some View {
        Button {
            if sortField == field { sortDescending.toggle() }
            else { sortField = field; sortDescending = Self.descendingFirst.contains(field) }
        } label: {
            HStack(spacing: 3) {
                Text(title)
                // Win11: small gray sort chevron only on the active column.
                if sortField == field {
                    Image(systemName: sortDescending ? "chevron.down" : "chevron.up")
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

    /// Header title per reorderable field (identical strings to the pre-reorder layout).
    private func title(for field: SortField) -> String {
        switch field {
        case .cpu: return "CPU (%)"
        case .memory: return "Memory"
        case .disk: return "Disk"
        case .net: return "Network"
        case .gpu: return "GPU"
        case .energy: return "Energy impact"
        case .user: return "User"
        case .architecture: return "Architecture"
        case .cpuTime: return "CPU time"      // same strings as FluentProcessTable
        case .threads: return "# threads"
        case .name, .pid, .status, .path: return ""   // anchored columns title inline
        }
    }

    /// Column width per reorderable field (unchanged from the fixed layout).
    private func width(for field: SortField) -> CGFloat {
        switch field {
        case .cpu: return cpuWidth
        case .memory: return memWidth
        case .disk: return diskWidth
        case .net: return netWidth
        case .gpu: return gpuWidth
        case .energy: return energyWidth
        case .user: return userWidth
        case .architecture: return archWidth
        case .cpuTime: return cpuTimeWidth
        case .threads: return threadsWidth
        case .name, .pid, .status, .path: return 0    // anchored columns sized inline
        }
    }

    // MARK: Rows

    /// One reorderable cell, rendered in the same order as the header group.
    private func cell(for field: SortField, proc: ProcBasic) -> some View {
        let usage = engine.usageByPid[proc.pid] ?? LiveUsage()
        switch field {
        case .cpu:
            return AnyView(Text(WinFormat.percent(usage.cpuPercent)).frame(width: cpuWidth, alignment: .trailing))
        case .memory:
            return AnyView(Text(WinFormat.bytes(usage.memBytes)).frame(width: memWidth, alignment: .trailing))
        case .disk:
            return AnyView(Text(WinFormat.bytesPerSec(usage.diskBytesPerSec)).frame(width: diskWidth, alignment: .trailing))
        case .net:
            return AnyView(Text(WinFormat.bitsPerSec(sumRate(usage))).frame(width: netWidth, alignment: .trailing))
        case .gpu:
            return AnyView(Text(WinFormat.percent0(usage.gpuPercent)).frame(width: gpuWidth, alignment: .trailing))
        case .energy:
            return AnyView(Text(usage.energyImpact.map { String(format: "%.0f", $0) } ?? WinFormat.dash)
                .frame(width: energyWidth, alignment: .trailing))
        case .user:
            return AnyView(Text(usage.userName ?? WinFormat.dash)
                .lineLimit(1).frame(width: userWidth, alignment: .leading))
        case .architecture:
            // System-Information-style Kind ("Apple Silicon (Universal)") with the
            // raw slice list in a tooltip. archInfoCached is cache-ONLY — no file
            // I/O and never a /bin/ps spawn on the main thread; Engine's tick
            // populates the cache for every live pid off-main.
            if let slices = ProcessSampler.archInfoCached(pid: proc.pid)?.slices, !slices.isEmpty {
                return AnyView(Text(usage.architecture ?? WinFormat.dash)
                    .frame(width: archWidth, alignment: .leading)
                    .help("Slices: \(slices.joined(separator: ", "))"))
            }
            return AnyView(Text(usage.architecture ?? WinFormat.dash)
                .frame(width: archWidth, alignment: .leading))
        case .cpuTime:
            return AnyView(Text(usage.cpuTimeNs.map { String(format: "%.1fs", Double($0) / 1e9) } ?? WinFormat.dash)
                .frame(width: cpuTimeWidth, alignment: .trailing))
        case .threads:
            return AnyView(Text(usage.threadCount.map(String.init) ?? WinFormat.dash)
                .frame(width: threadsWidth, alignment: .trailing))
        case .name, .pid, .status, .path:
            return AnyView(EmptyView())   // anchored columns never reach this path
        }
    }

    private func row(_ proc: ProcBasic) -> some View {
        let usage = engine.usageByPid[proc.pid] ?? LiveUsage()
        let selected = selectedPid == proc.pid
        // Hover highlight is row-local (HoverRow) so mouse moves don't
        // invalidate DetailsView's body / re-sort the list.
        return HoverRow(selected: selected) {
            HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(nsImage: IconCache.shared.icon(path: proc.path))
                    .resizable()
                    .frame(width: 16, height: 16)
                Text(proc.name).lineLimit(1)
            }
            .frame(width: nameWidth, alignment: .leading)
            if showPID {
                Text(String(proc.pid)).frame(width: pidWidth, alignment: .trailing)
            }
            // Windows Status semantics: 'Suspended' maps to kernel SSTOP (public
            // kinfo p_stat). Windows' 'Not Responding' has no public macOS API
            // (SkyLight-private), so active processes honestly show 'Running'.
            if showStatus {
                Text(usage.statusNote ?? "Running").frame(width: statusWidth, alignment: .center)
            }
            // Reorderable numeric/optional group — same order as the header.
            ForEach(visibleFields, id: \.self) { field in
                cell(for: field, proc: proc)
            }
            if showPath {
                Text(proc.path.isEmpty ? WinFormat.dash : proc.path)
                    .lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(proc.path.isEmpty ? Win11Tokens.secondary : Color.primary)
                    .frame(width: descWidth, alignment: .leading)
            }
            }
            .font(.system(size: 12))
            .monospacedDigit()
            .padding(.horizontal, 12)
            .frame(height: 30)
        }
        .contentShape(Rectangle())
        .onTapGesture { selectedPid = proc.pid }
        .contextMenu {
            Button("End task") { engine.endTask(proc.pid) }
            // Win11 parity: reveal the executable in Finder; disabled when the
            // path is empty or no longer exists on disk.
            Button("Open file location") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: proc.path)])
            }
            .disabled(proc.path.isEmpty || !FileManager.default.fileExists(atPath: proc.path))
        }
    }

    /// Combined in+out bytes/sec for the Network column (nil stays a dash).
    private func sumRate(_ u: LiveUsage) -> Double? {
        guard u.netInBps != nil || u.netOutBps != nil else { return nil }
        return (u.netInBps ?? 0) + (u.netOutBps ?? 0)
    }

    // MARK: Sorting (nil metrics sink to the bottom, Windows convention)

    /// Memoized filter+sort: re-runs only when a sort input (procs array,
    /// usage fingerprint, query, field/direction) changes. Hover is row-local
    /// now, so mouse moves never reach this; tap/drag re-renders hit the cache.
    /// On a hit the row ORDER may reuse the previous tick's result while cell
    /// values always render fresh from `engine.usageByPid` (a fingerprint hit
    /// means the sort inputs digest identically).
    private func sortedProcs() -> [ProcBasic] {
        let procs = engine.procs
        // Reading usageByPid here also registers the observation dependency,
        // so a data tick still invalidates the body even on a memo hit.
        let fingerprint = Self.usageFingerprint(engine.usageByPid)
        if sortMemo.query == query, sortMemo.field == sortField,
           sortMemo.descending == sortDescending, sortMemo.procs == procs,
           sortMemo.usageFingerprint == fingerprint {
            return sortMemo.result
        }
        let ascending = !sortDescending
        let result = procs.filter(matchesQuery).sorted { a, b in
            let ord = ordered(a, b)
            return ascending ? ord == .orderedAscending : ord == .orderedDescending
        }
        sortMemo.query = query
        sortMemo.field = sortField
        sortMemo.descending = sortDescending
        sortMemo.procs = procs
        sortMemo.usageFingerprint = fingerprint
        sortMemo.result = result
        return result
    }

    /// Order-independent XOR digest over exactly the fields `ordered()` reads
    /// from usageByPid (LiveUsage is not Equatable). Same digest ⇒ same sort
    /// inputs (collision probability negligible; worst case the order lags one
    /// tick while displayed numbers stay fresh).
    private static func usageFingerprint(_ usage: [pid_t: LiveUsage]) -> Int {
        var digest = usage.count &* 0x51_7C_1B_4D   // odd mixing constant
        for (pid, u) in usage {
            var h = Hasher()
            h.combine(Int(pid))
            h.combine(u.cpuPercent)
            h.combine(u.memBytes)
            h.combine(u.diskBytesPerSec)
            h.combine(u.netInBps)
            h.combine(u.netOutBps)
            h.combine(u.gpuPercent)
            h.combine(u.energyImpact)
            h.combine(u.userName)
            h.combine(u.architecture)
            h.combine(u.statusNote)
            h.combine(u.cpuTimeNs)
            h.combine(u.threadCount)
            digest ^= h.finalize()
        }
        return digest
    }

    /// Windows-style Details search: process name (case-insensitive) or PID string.
    private func matchesQuery(_ p: ProcBasic) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return true }
        return p.name.localizedCaseInsensitiveContains(q) || String(p.pid).contains(q)
    }

    private func ordered(_ a: ProcBasic, _ b: ProcBasic) -> ComparisonResult {
        let ua = engine.usageByPid[a.pid] ?? LiveUsage()
        let ub = engine.usageByPid[b.pid] ?? LiveUsage()
        switch sortField {
        case .name:     return a.name.localizedStandardCompare(b.name)
        case .pid:      return Int(a.pid) < Int(b.pid) ? .orderedAscending : .orderedDescending
        case .status:   return strings(ua.statusNote ?? "Running", ub.statusNote ?? "Running")  // displayed value wins
        case .path:     return strings(a.path.isEmpty ? nil : a.path, b.path.isEmpty ? nil : b.path)
        case .cpu:      return numeric(ua.cpuPercent, ub.cpuPercent)
        case .memory:   return numeric(ua.memBytes.map(Double.init), ub.memBytes.map(Double.init))
        case .disk:     return numeric(ua.diskBytesPerSec, ub.diskBytesPerSec)
        case .net:      return numeric(sumRate(ua), sumRate(ub))
        case .gpu:      return numeric(ua.gpuPercent, ub.gpuPercent)
        case .energy:   return numeric(ua.energyImpact, ub.energyImpact)
        case .user:     return strings(ua.userName, ub.userName)
        case .architecture: return strings(ua.architecture, ub.architecture)
        case .cpuTime:  return numeric(ua.cpuTimeNs.map(Double.init), ub.cpuTimeNs.map(Double.init))
        case .threads:  return numeric(ua.threadCount.map(Double.init), ub.threadCount.map(Double.init))
        }
    }

    /// Optional string compare; nil (dash) sorts last.
    private func strings(_ l: String?, _ r: String?) -> ComparisonResult {
        switch (l, r) {
        case (nil, nil):   return .orderedSame
        case (nil, .some): return .orderedDescending
        case (.some, nil): return .orderedAscending
        case (.some(let a), .some(let b)): return a.localizedStandardCompare(b)
        }
    }

    private func numeric(_ l: Double?, _ r: Double?) -> ComparisonResult {
        switch (l, r) {
        case (nil, nil):   return .orderedSame
        case (nil, .some): return .orderedDescending    // dash last
        case (.some, nil): return .orderedAscending
        case let (x?, y?):
            if x == y { return .orderedSame }
            return x < y ? .orderedAscending : .orderedDescending
        }
    }
}

/// Row background + hover tracking with ROW-LOCAL state: a mouse move updates
/// only this subview, never DetailsView (whose body would re-run sortedProcs
/// over ~1300 rows). Selected wins over hovered, matching the old shared
/// `hoveredPID` logic byte-for-byte visually.
private struct HoverRow<Content: View>: View {
    let selected: Bool
    @ViewBuilder var content: Content
    @State private var hovered = false

    var body: some View {
        content
            .background(selected ? Win11Tokens.selection : (hovered ? Win11Tokens.hover : Color.clear))
            .onHover { hovered = $0 }
    }
}
