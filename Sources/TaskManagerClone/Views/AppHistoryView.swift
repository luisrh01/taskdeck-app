import SwiftUI

/// App history page — Windows 11 "App history" parity: per-app CPU time and
/// network usage for the current month, accumulated by HistoryStore.
public struct AppHistoryView: View {
    @Environment(Engine.self) private var engine

    public init() {}

    private struct Row: Identifiable {
        let id: String
        let name: String
        let cpuMS: Double
        let netBytes: Int64
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("App history")
                .font(.system(size: 28, weight: .bold))
            Text("This month")
                .font(.system(size: 12))
                .foregroundStyle(Win11Tokens.secondary)
                .padding(.bottom, 10)

            // Win11-style search field above the table (ProcessesView pattern).
            searchField
                .padding(.bottom, 8)

            if rows.isEmpty {
                emptyState
            } else {
                table
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Fluent.windowBG)
    }

    // MARK: Data (HistoryStore month totals; store is the single source)

    private var rows: [Row] {
        HistoryStore.totals(engine.historyStore.data, monthPrefix: currentMonth)
            .map { Row(id: $0.app, name: $0.app, cpuMS: $0.cpuMS, netBytes: $0.netBytes) }
    }

    /// Current month as yyyy-MM (matches HistoryStore day keys).
    private var currentMonth: String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM"
        return f.string(from: Date())
    }

    // MARK: Table (Name | CPU time | Network, CPU desc — totals() already sorts)

    /// Reorderable columns (String-backed for persisted drag-reorder; Name stays anchored).
    private enum HistoryColumn: String, CaseIterable { case cpuTime = "cpuTime", network = "network" }
    private static let reorderableHistoryColumns: [HistoryColumn] = [.cpuTime, .network]

    @AppStorage("tmColOrder.appHistory") private var colOrderRaw = ""
    @State private var dropTarget: HistoryColumn? = nil
    private var columnStore: ColumnOrder<HistoryColumn> {
        ColumnOrder(raw: $colOrderRaw, allCases: Self.reorderableHistoryColumns)
    }

    /// Visible reorderable columns in user order, filtered by visibility flags.
    private var visibleColumns: [HistoryColumn] {
        columnStore.order.filter { col in
            switch col {
            case .cpuTime: return showCPUTime
            case .network: return showNetwork
            }
        }
    }

    @State private var showCPUTime = true
    @State private var showNetwork = true
    @State private var query = ""

    /// Windows-style search: rows whose app name contains the query
    /// (case-insensitive); empty query shows everything.
    private var filteredRows: [Row] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return rows }
        return rows.filter { $0.name.localizedCaseInsensitiveContains(q) }
    }

    /// ProcessesView search-field pattern: rounded 30pt field with magnifier.
    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12))
                .foregroundStyle(Win11Tokens.secondary)
            TextField("Type a name to search", text: $query)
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

    private var columnPicker: some View {
        Menu {
            Button { showCPUTime.toggle() } label: {
                Label("CPU time", systemImage: showCPUTime ? "checkmark.square" : "square")
            }
            Button { showNetwork.toggle() } label: {
                Label("Network", systemImage: showNetwork ? "checkmark.square" : "square")
            }
        } label: {
            Image(systemName: "tablecells")
                .font(.system(size: 13))
        }
        .menuStyle(.borderlessButton)
        .frame(width: 28)
        .help("Select columns")
    }

    private var table: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Name")
                    .frame(maxWidth: .infinity, alignment: .leading)
                // Reorderable group (drag to reorder; order persisted).
                ForEach(visibleColumns, id: \.self) { col in
                    headerCell(col)
                        .frame(width: 120, alignment: .center)
                        .reorderableColumn(col, dropTarget: $dropTarget, rawOrder: $colOrderRaw, allCases: Self.reorderableHistoryColumns)
                }
                columnPicker
                    .frame(width: 28)
            }
            // Win11: header row is 12pt semibold secondary, bottom hairline only.
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Win11Tokens.secondary)
            .padding(.horizontal, 12)
            .frame(height: 34)
            .overlay(Rectangle().fill(Win11Tokens.hairline).frame(height: 1), alignment: .bottom)

            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(filteredRows) { row in
                        HStack(spacing: 8) {
                            Text(row.name)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            // Reorderable cells — same order as the header group.
                            ForEach(visibleColumns, id: \.self) { col in
                                cell(for: col, row: row)
                            }
                        }
                        .font(.system(size: 12))
                        .monospacedDigit()
                        .padding(.horizontal, 12)
                        .frame(height: 30)
                        // Win11: 1px full-width hairline under every row.
                        Rectangle().fill(Win11Tokens.hairline).frame(height: 1)
                    }
                }
            }
        }
        .background(Win11Tokens.surface)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Win11Tokens.hairline))
        // Fill remaining pane height so the row ScrollView scrolls the FULL list.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyState: some View {
        VStack(spacing: 6) {
            Text("No app usage recorded yet this month.")
                .font(.system(size: 12))
                .foregroundStyle(Win11Tokens.secondary)
            Text("Usage accumulates from the moment TaskDeck is running (Windows derives its history from OS telemetry).")
                .font(.system(size: 11))
                .foregroundStyle(Win11Tokens.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(28)
        .background(Win11Tokens.surface)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Win11Tokens.hairline))
    }

    /// Header label per reorderable column (identical strings to the pre-reorder layout).
    private func headerCell(_ col: HistoryColumn) -> some View {
        Text(col == .cpuTime ? "CPU time" : "Network")
    }

    /// One reorderable cell, rendered in the same order as the header group.
    private func cell(for col: HistoryColumn, row: Row) -> some View {
        switch col {
        case .cpuTime:
            return AnyView(Text(cpuTimeText(row.cpuMS)).frame(width: 120, alignment: .trailing))
        case .network:
            return AnyView(Text(WinFormat.bytes(UInt64(clamping: row.netBytes))).frame(width: 120, alignment: .trailing))
        }
    }

    /// CPU time as Windows-style "1 h 04" (hours + zero-padded minutes),
    /// or "<n> min" below an hour.
    private func cpuTimeText(_ ms: Double) -> String {
        let minutes = Int((ms / 60_000).rounded(.down))
        let h = minutes / 60, m = minutes % 60
        if h > 0 { return "\(h) h \(String(format: "%02d", m))" }
        if minutes > 0 { return "\(m) min" }
        return "0 min"
    }
}
