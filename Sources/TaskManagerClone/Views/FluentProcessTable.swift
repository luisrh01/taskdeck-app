import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - Row model for the Windows-style process tables

enum TMGroup: String, CaseIterable, Hashable {
    case apps = "Apps"
    case background = "Background processes"
    case system = "macOS processes"     // PLAN §5.3 signed-off localization
}

enum SortKey: String, CaseIterable { case name, cpu, memory, disk, net, gpu, energy, cpuTime, threads }

/// One rendered table row (grouping/tree/sort applied upstream of the view).
struct TMRow: Identifiable, Hashable {
    let pid: pid_t
    let group: TMGroup
    let displayName: String
    let path: String
    let indent: Int            // tree depth within its group (0 = top level)
    let childCount: Int
    let usage: LiveUsage
    var statusText: String?    // e.g. "Not responding"

    var id: pid_t { pid }

    static func == (l: TMRow, r: TMRow) -> Bool { l.pid == r.pid }
    func hash(into h: inout Hasher) { h.combine(pid) }
}

/// Table content entries: Windows renders group headers inside the same table.
enum TMEntry: Identifiable {
    case group(TMGroup, expanded: Bool)
    case row(TMRow)

    var id: String {
        switch self {
        case .group(let g, _): return "g-\(g.rawValue)"
        case .row(let r): return "r-\(r.pid)"
        }
    }
}

// MARK: - Row icon provider (file-private, NSCache-backed)
// Running-app icon first; file-path icon fallback; generic executable last.
// Cache hits are synchronous and cheap — never recomputed per frame.

@MainActor
private final class TableRowIconProvider {
    static let shared = TableRowIconProvider()
    private let cache = NSCache<NSString, NSImage>()

    func icon(pid: pid_t, path: String) -> NSImage {
        let key = (path.isEmpty ? "pid:\(pid)" : path) as NSString
        if let hit = cache.object(forKey: key) { return hit }

        let img: NSImage
        if let appIcon = NSRunningApplication(processIdentifier: pid)?.icon {
            img = appIcon
        } else if !path.isEmpty, FileManager.default.fileExists(atPath: path) {
            img = NSWorkspace.shared.icon(forFile: path)
        } else {
            // Empty or missing path: generic executable icon (no crash, no guess).
            img = NSWorkspace.shared.icon(for: .unixExecutable)
        }
        img.size = NSSize(width: 16, height: 16)
        cache.countLimit = 2000
        cache.setObject(img, forKey: key)
        return img
    }
}

// MARK: - Icon cache (NSRunningApplication + NSWorkspace, main-actor memoized)

@MainActor
final class IconCache {
    static let shared = IconCache()
    private let cache = NSCache<NSString, NSImage>()

    /// Prefer the live running-app icon; fall back to a file-path icon, then generic.
    func icon(pid: pid_t, path: String) -> NSImage {
        TableRowIconProvider.shared.icon(pid: pid, path: path)
    }

    func icon(path: String) -> NSImage {
        let key = path as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let img: NSImage
        if !path.isEmpty, FileManager.default.fileExists(atPath: path) {
            img = NSWorkspace.shared.icon(forFile: path)
        } else {
            img = NSWorkspace.shared.icon(for: .unixExecutable)
        }
        img.size = NSSize(width: 16, height: 16)
        cache.countLimit = 2000
        cache.setObject(img, forKey: key)
        return img
    }
}

// MARK: - Fluent table (sticky header, sortable, groups + tree, selectable)

/// Windows 11 Task Manager table styling: hairline-framed card, compact rows,
/// right-aligned monospaced numerics, header sort chevrons.
struct FluentProcessTable: View {
    @Environment(AppState.self) private var state
    let entries: [TMEntry]
    @Binding var sortKey: SortKey
    @Binding var sortDescending: Bool
    let expandedRows: Set<pid_t>
    let onToggleGroup: (TMGroup) -> Void
    let onToggleRow: (pid_t) -> Void
    var rowMenu: ((TMRow) -> AnyView)? = nil

    @State private var hoveredPID: pid_t? = nil

    // Column widths (persisted for view lifetime)
    @State private var cpuWidth: CGFloat = 72
    @State private var memWidth: CGFloat = 104
    @State private var diskWidth: CGFloat = 96
    @State private var netWidth: CGFloat = 96

    // Column visibility (all true by default)
    @State private var showCPU = true
    @State private var showMemory = true
    @State private var showDisk = true
    @State private var showNet = true
    // powermetrics-helper columns: default OFF until the OS actually reports
    // per-process GPU attribution (macOS 26 build returns zeros — honest dashes).
    @State private var showGPU = false
    @State private var showEnergy = false
    @State private var showCPUTime = true
    @State private var showThreads = true
    @State private var gpuWidth: CGFloat = 72
    @State private var energyWidth: CGFloat = 96
    @State private var cpuTimeWidth: CGFloat = 92
    @State private var threadsWidth: CGFloat = 76

    // Drag-resize state
    @State private var resizingColumn: SortKey? = nil
    @State private var hoveredDivider: SortKey? = nil
    @State private var dragBaseWidth: CGFloat = 0

    // Drag-relocate state: user-defined numeric column order + active drop target
    @State private var columnOrder: [SortKey] = [.cpu, .memory, .disk, .net, .gpu, .energy, .cpuTime, .threads]
    @State private var dropTarget: SortKey? = nil

    /// Numeric columns in user-defined order, filtered by visibility flags.
    private var visibleCols: [SortKey] {
        columnOrder.filter { col in
            switch col {
            case .cpu: return showCPU
            case .memory: return showMemory
            case .disk: return showDisk
            case .net: return showNet
            case .gpu: return showGPU
            case .energy: return showEnergy
            case .cpuTime: return showCPUTime
            case .threads: return showThreads
            case .name: return false   // Name is fixed leading, never reordering
            }
        }
    }

    private func title(for column: SortKey) -> String {
        switch column {
        case .cpu: return "CPU"
        case .memory: return "Memory"
        case .disk: return "Disk"
        case .net: return "Net"
        case .gpu: return "GPU"
        case .energy: return "Energy"
        case .cpuTime: return "CPU time"
        case .threads: return "# threads"
        case .name: return "Name"
        }
    }

    /// Column width by key (delegates to the per-key width getters).
    private func width(for column: SortKey) -> CGFloat { currentWidth(for: column) }

    // Horizontal scroll offset for header pinning
    @State private var contentOffset: CGFloat = 0

    // Minimum width for the Name column
    private let nameMinWidth: CGFloat = 260
    /// Row horizontal padding (12pt each side), included in table width.
    private let hPad: CGFloat = 12

    /// Total table content width: name minimum + visible numeric columns (in
    /// user-defined order) + padding. Derived from visibleCols so the header,
    /// group rows and data rows always share one width.
    private var totalTableWidth: CGFloat {
        hPad * 2 + nameMinWidth
            + visibleCols.reduce(0) { $0 + width(for: $1) }
    }

    private var numericVisible: Bool { showCPU || showMemory || showDisk || showNet || showGPU || showEnergy || showCPUTime || showThreads }

    var body: some View {
        VStack(spacing: 0) {
            // Header pinned vertically OUTSIDE the row scroller; its x-offset
            // mirrors the rows' horizontal scroll so columns stay aligned.
            headerRow
                .frame(width: totalTableWidth, alignment: .leading)
                .offset(x: -contentOffset)
                .frame(maxWidth: .infinity, alignment: .leading)
                .clipped()

            ScrollView([.horizontal, .vertical]) {
                LazyVStack(spacing: 0) {
                    ForEach(entries) { entry in
                        switch entry {
                        case .group(let g, let expanded):
                            groupHeader(g, expanded: expanded)
                        case .row(let row):
                            rowView(row)
                        }
                    }
                }
                .frame(width: totalTableWidth, alignment: .leading)
            }
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.contentOffset.x
            } action: { _, newOffset in
                contentOffset = newOffset
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Win11Tokens.surface)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Win11Tokens.hairline))
    }

    // MARK: Header row (sort buttons + drag-resize dividers)

    private var headerRow: some View {
        HStack(spacing: 0) {
            headerCell("Name", .name)
                .frame(minWidth: nameMinWidth, maxWidth: .infinity, alignment: .leading)

            if numericVisible {
                ForEach(visibleCols, id: \.self) { col in
                    resizeHandle(after: col)
                    headerCell(title(for: col), col)
                        .frame(width: width(for: col), alignment: .center)
                        // Drag source: carry the SortKey rawValue as text.
                        .onDrag {
                            NSItemProvider(object: col.rawValue as NSString)
                        }
                        // Drop target: move the dragged key before this column.
                        .onDrop(
                            of: [UTType.text],
                            isTargeted: Binding(
                                get: { dropTarget == col },
                                set: { dropTarget = $0 ? col : nil }
                            )
                        ) { providers in
                            guard let provider = providers.first else { return false }
                            provider.loadObject(ofClass: NSString.self) { object, _ in
                                guard let raw = object as? String,
                                      let draggedKey = SortKey(rawValue: raw),
                                      draggedKey != col else { return }
                                DispatchQueue.main.async {
                                    columnOrder.removeAll { $0 == draggedKey }
                                    if let targetIndex = columnOrder.firstIndex(of: col) {
                                        columnOrder.insert(draggedKey, at: targetIndex)
                                    } else {
                                        columnOrder.append(draggedKey)
                                    }
                                }
                            }
                            return true
                        }
                }
            }

            // Visible-columns picker (Win11 parity), separated by a hairline.
            Rectangle()
                .fill(Win11Tokens.hairline)
                .frame(width: 1, height: 16)
                .padding(.horizontal, 4)

            Menu {
                columnChooser
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Win11Tokens.secondary)
                    .frame(width: 26, height: 20)
            }
            .menuStyle(.borderlessButton)
            .buttonStyle(.plain)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, hPad)
        .frame(height: 34)
        .background(Win11Tokens.surface)
        .overlay(Rectangle().fill(Win11Tokens.hairline).frame(height: 1), alignment: .bottom)
        .contextMenu { columnChooser }
    }

    private func headerCell(_ title: String, _ key: SortKey) -> some View {
        Button {
            if sortKey == key { sortDescending.toggle() }
            else { sortKey = key; sortDescending = key != .name }
        } label: {
            HStack(spacing: 3) {
                // Win11: header text stays secondary; chevron only on active column.
                Text(title)
                    .foregroundStyle(Win11Tokens.secondary)
                if sortKey == key {
                    Image(systemName: sortDescending ? "chevron.down" : "chevron.up")
                        .font(.system(size: 7, weight: .semibold))
                        .foregroundStyle(Win11Tokens.secondary)
                }
            }
            .font(.system(size: 12, weight: .semibold))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// 6pt invisible drag strip with a centered 1px hairline that highlights
    /// (accent) on hover/drag. Drag clamps the column width to 48...400.
    @ViewBuilder
    private func resizeHandle(after column: SortKey) -> some View {
        Rectangle()
            .fill(Color.clear)
            .frame(width: 6)
            .overlay(
                Rectangle()
                    .fill(hoveredDivider == column || resizingColumn == column
                          ? Color.accentColor
                          : Win11Tokens.hairline)
                    .frame(width: 1),
                alignment: .center)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { hoveredDivider = column }
                else if hoveredDivider == column { hoveredDivider = nil }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if resizingColumn != column {
                            // Capture baseline once per drag so translation.width
                            // accumulates from the width at gesture start.
                            resizingColumn = column
                            dragBaseWidth = currentWidth(for: resizeTarget(column))
                        }
                        setWidth(max(48, min(400, dragBaseWidth + value.translation.width)),
                                 for: resizeTarget(column))
                    }
                    .onEnded { _ in resizingColumn = nil }
            )
    }

    /// Win11 resize semantics: the handle drawn before column X marks the RIGHT
    /// edge of the PREVIOUS visible column, so dragging it resizes that previous
    /// column (not X). Returns X itself when there is no previous column, so the
    /// first handle still does something sensible.
    private func resizeTarget(_ column: SortKey) -> SortKey {
        guard let idx = visibleCols.firstIndex(of: column), idx > 0 else { return column }
        return visibleCols[idx - 1]
    }

    private func currentWidth(for column: SortKey) -> CGFloat {
        switch column {
        case .cpu: return cpuWidth
        case .memory: return memWidth
        case .disk: return diskWidth
        case .net: return netWidth
        case .gpu: return gpuWidth
        case .energy: return energyWidth
        case .cpuTime: return cpuTimeWidth
        case .threads: return threadsWidth
        default: return nameMinWidth
        }
    }

    private func setWidth(_ width: CGFloat, for column: SortKey) {
        switch column {
        case .cpu: cpuWidth = width
        case .memory: memWidth = width
        case .disk: diskWidth = width
        case .net: netWidth = width
        case .gpu: gpuWidth = width
        case .energy: energyWidth = width
        case .cpuTime: cpuTimeWidth = width
        case .threads: threadsWidth = width
        default: break   // Name is minimum-width, not drag-resized (Windows parity)
        }
    }

    @ViewBuilder
    private var columnChooser: some View {
        Button { showCPU.toggle() } label: {
            Label("CPU", systemImage: showCPU ? "checkmark.square" : "square")
        }
        Button { showMemory.toggle() } label: {
            Label("Memory", systemImage: showMemory ? "checkmark.square" : "square")
        }
        Button { showDisk.toggle() } label: {
            Label("Disk", systemImage: showDisk ? "checkmark.square" : "square")
        }
        Button { showNet.toggle() } label: {
            Label("Net", systemImage: showNet ? "checkmark.square" : "square")
        }
        Button { showGPU.toggle() } label: {
            Label("GPU", systemImage: showGPU ? "checkmark.square" : "square")
        }
        Button { showEnergy.toggle() } label: {
            Label("Energy impact", systemImage: showEnergy ? "checkmark.square" : "square")
        }
        Button { showCPUTime.toggle() } label: {
            Label("CPU time", systemImage: showCPUTime ? "checkmark.square" : "square")
        }
        Button { showThreads.toggle() } label: {
            Label("# threads", systemImage: showThreads ? "checkmark.square" : "square")
        }
    }

    // MARK: Group header (expand/collapse, like Windows sections)

    private func groupHeader(_ g: TMGroup, expanded: Bool) -> some View {
        Button { onToggleGroup(g) } label: {
            HStack(spacing: 6) {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Win11Tokens.secondary)
                Text(g.rawValue).font(.system(size: 12, weight: .semibold))
                Spacer()
            }
            .padding(.horizontal, hPad)
            .frame(height: 28)
            // Fixed table width keeps group rows aligned with columns when
            // the table is horizontally scrollable.
            .frame(width: totalTableWidth, alignment: .leading)
            .background(Win11Tokens.surface)
            .overlay(Rectangle().fill(Win11Tokens.hairline).frame(height: 1), alignment: .bottom)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: Process row

    private func rowView(_ row: TMRow) -> some View {
        let selected = state.selectedPid == row.pid
        let hovered = hoveredPID == row.pid && !selected
        return HStack(spacing: 8) {
            // Tree chevron (Windows shows > before the icon when children exist).
            ZStack {
                if row.childCount > 0 {
                    Button { onToggleRow(row.pid) } label: {
                        Image(systemName: expandedRows.contains(row.pid) ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(Win11Tokens.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(width: 12)

            // Cached 16pt app icon (running-app first, file-path fallback).
            Image(nsImage: TableRowIconProvider.shared.icon(pid: row.pid, path: row.path))
                .resizable().frame(width: 16, height: 16)

            VStack(alignment: .leading, spacing: 0) {
                Text(row.displayName).font(.system(size: 12)).lineLimit(1)
                if let status = row.statusText {
                    Text(status).font(.system(size: 10)).foregroundStyle(.red)
                }
            }

            Spacer(minLength: 8)

            // Numeric cells follow the same visibleCols order as the header.
            ForEach(visibleCols, id: \.self) { col in
                numeric(cellText(col, row.usage), width(for: col))
            }
        }
        .padding(.horizontal, hPad)
        // Indent per tree depth (TreeFold-supplied), Windows disclosure rhythm.
        .padding(.leading, CGFloat(row.indent) * 16)
        .frame(height: 30)
        // Fixed table width so horizontal scrolling has deterministic content.
        .frame(width: totalTableWidth, alignment: .leading)
        .background(selected ? Win11Tokens.selection : (hovered ? Win11Tokens.hover : Color.clear))
        // Win11: full-width hairline separator under every row (not indented).
        .overlay(Rectangle().fill(Win11Tokens.hairline).frame(height: 1), alignment: .bottom)
        .contentShape(Rectangle())
        .onHover { inside in hoveredPID = inside ? row.pid : (hoveredPID == row.pid ? nil : hoveredPID) }
        .onTapGesture { state.selectedPid = row.pid }
        .contextMenu { if let rowMenu { rowMenu(row) } }
        .accessibilityElement(children: .combine)
    }

    private func numeric(_ text: String, _ width: CGFloat) -> some View {
        Text(text)
            .font(.system(size: 12))
            .monospacedDigit()
            .foregroundStyle(text == WinFormat.dash ? Win11Tokens.secondary : Color.primary)
            .frame(width: width, alignment: .trailing)
    }

    /// Cell text for a numeric column — identical formatting to the pre-refactor
    /// fixed if-blocks (percent / bytes / MB-per-sec / summed net rate / GPU % /
    /// energy impact with em-dash fallback).
    private func cellText(_ column: SortKey, _ usage: LiveUsage) -> String {
        switch column {
        case .cpu: return WinFormat.percent(usage.cpuPercent)
        case .memory: return WinFormat.bytes(usage.memBytes)
        case .disk: return WinFormat.bytesPerSec(usage.diskBytesPerSec)
        case .net: return WinFormat.bytesPerSec(sumRate(usage))
        case .gpu: return WinFormat.percent0(usage.gpuPercent)
        case .energy: return usage.energyImpact.map { String(format: "%.0f", $0) } ?? WinFormat.dash
        case .cpuTime: return usage.cpuTimeNs.map { String(format: "%.1fs", Double($0)/1e9) } ?? WinFormat.dash
        case .threads: return usage.threadCount.map { String($0) } ?? WinFormat.dash
        case .name: return WinFormat.dash
        }
    }

    private func sumRate(_ u: LiveUsage) -> Double? {
        guard u.netInBps != nil || u.netOutBps != nil else { return nil }
        return (u.netInBps ?? 0) + (u.netOutBps ?? 0)
    }
}

// MARK: - Windows 11 measured palette (sampled from Win11 Task Manager refs)
// Local to the owned view files: FluentTheme.swift is owned by another work
// stream, so these mirror the measured light/dark values until Fluent grows
// matching tokens (requested in the polish report).

enum Win11Tokens {
    /// Table/card surface (#FFFFFF light, #272727 dark).
    static let surface = winDynamic(light: 0xFFFFFF, dark: 0x272727)
    /// Page background (window chrome).
    static let windowBG = winDynamic(light: 0xF3F3F3, dark: 0x202020)
    /// Hairline borders / row separators.
    static let hairline = winDynamic(light: 0xE5E5E5, dark: 0x3A3A3A)
    /// Selected row fill (#CDE0FC light, #323232 dark).
    static let selection = winDynamic(light: 0xCDE0FC, dark: 0x323232)
    /// Hovered row fill (#F5F5F5 light, #2D2D2D dark).
    static let hover = winDynamic(light: 0xF5F5F5, dark: 0x2D2D2D)
    /// Secondary label text (#6A6A6A light, #CFCFCF dark).
    static let secondary = winDynamic(light: 0x6A6A6A, dark: 0xCFCFCF)
    /// Soft panel tint (headers/panels).
    static let panelTint = winDynamic(light: 0xF0F4F9, dark: 0x2D2D2D)
    /// Action button fill + border.
    static let buttonFill = winDynamic(light: 0xFFFFFF, dark: 0x2B2B2B)
    static let buttonBorder = winDynamic(light: 0xE5E5E5, dark: 0x3A3A3A)
}

fileprivate func winDynamic(light: UInt32, dark: UInt32) -> Color {
    Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return NSColor(hex: isDark ? dark : light)
    })
}

/// Win11 action button: surface fill, 1px hairline border, ~6px radius, 30pt
/// tall, 12pt label; disabled = 40% text opacity.
struct Win11ActionButton: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12))
            .foregroundStyle(Color.primary.opacity(isEnabled ? 0.4 : 1))
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Win11Tokens.buttonFill))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Win11Tokens.buttonBorder, lineWidth: 1))
            .opacity(configuration.isPressed ? 0.85 : 1)
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}