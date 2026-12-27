import SwiftUI
import Darwin

/// Users page — Windows 11 parity: one row per distinct process owner (uid),
/// expandable to that user's top-10 processes. The current user is marked
/// " (current)" like the reference.
public struct UsersView: View {
    @Environment(Engine.self) private var engine

    public init() {}

    private struct UserRow: Identifiable {
        let uid: uid_t
        var name: String
        var processCount: Int
        var cpuPercent: Double?     // summed; nil if no process reports CPU
        var memBytes: UInt64?       // summed
        var netBps: Double?         // summed in+out bytes/sec; nil if nothing reports
        var isCurrent: Bool { Int(uid) == Int(getuid()) }
        var id: uid_t { uid }
    }

    @State private var expanded: Set<uid_t> = []
    @State private var hoveredUID: uid_t? = nil

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Users")
                .font(.system(size: 28, weight: .bold))
                .padding(.bottom, 10)

            table

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Fluent.windowBG)
    }

    // MARK: Layout widths

    private let cpuWidth: CGFloat = 96
    private let memWidth: CGFloat = 104
    private let netWidth: CGFloat = 112

    // MARK: Table

    private var table: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Name").frame(maxWidth: .infinity, alignment: .leading)
                Text("Process count").frame(width: 110, alignment: .trailing)
                Text("CPU").frame(width: cpuWidth, alignment: .trailing)
                Text("Memory").frame(width: memWidth, alignment: .trailing)
                Text("Network").frame(width: netWidth, alignment: .trailing)
                Text("Status").frame(width: 72, alignment: .center)
            }
            // Win11: header row is 12pt semibold secondary, bottom hairline only.
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Win11Tokens.secondary)
            .padding(.horizontal, 12)
            .frame(height: 34)
            Rectangle().fill(Win11Tokens.hairline).frame(height: 1)

            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(rows()) { row in
                        userRow(row)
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

    @ViewBuilder
    private func userRow(_ row: UserRow) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    if expanded.contains(row.uid) { expanded.remove(row.uid) }
                    else { expanded.insert(row.uid) }
                } label: {
                    Image(systemName: expanded.contains(row.uid) ? "chevron.down" : "chevron.forward")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Win11Tokens.secondary)
                        .frame(width: 16)
                }
                .buttonStyle(.plain)
                Text(row.name + (row.isCurrent ? " (current)" : ""))
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(WinFormat.integer(row.processCount)).frame(width: 110, alignment: .trailing)
                Text(WinFormat.percent(row.cpuPercent)).frame(width: cpuWidth, alignment: .trailing)
                Text(WinFormat.bytes(row.memBytes)).frame(width: memWidth, alignment: .trailing)
                Text(WinFormat.bitsPerSec(row.netBps)).frame(width: netWidth, alignment: .trailing)
                // Windows "Status" ← utmpx login-session state (documented
                // mapping: console → Active, tty/ssh sessions → Disconnected;
                // uid 0 without a session renders like Windows SYSTEM 'Services').
                Text(sessionState(for: Int(row.uid))).frame(width: 72, alignment: .center)
            }
            .font(.system(size: 12))
            .monospacedDigit()
            .padding(.horizontal, 12)
            .frame(height: 30)
            .background(hoveredUID == row.uid ? Win11Tokens.hover : Color.clear)
            .onHover { inside in hoveredUID = inside ? row.uid : (hoveredUID == row.uid ? nil : hoveredUID) }

            if expanded.contains(row.uid) {
                childList(for: row.uid)
            }
        }
    }

    /// Top-10 processes for one user by CPU (name + PID), Windows-style drill-down.
    private func childList(for uid: uid_t) -> some View {
        let procs = engine.procs.filter { $0.uid == uid }
        let top = Array(procs.sorted { a, b in
            let ca = engine.usageByPid[a.pid]?.cpuPercent ?? -1
            let cb = engine.usageByPid[b.pid]?.cpuPercent ?? -1
            if ca != cb { return ca > cb }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }.prefix(10))

        return VStack(spacing: 0) {
            ForEach(Array(top.enumerated()), id: \.element.pid) { _, proc in
                HStack(spacing: 8) {
                    Color.clear.frame(width: 16, height: 0)   // align under chevron
                    HStack(spacing: 6) {
                        Image(nsImage: IconCache.shared.icon(path: proc.path))
                            .resizable()
                            .frame(width: 16, height: 16)
                        Text(proc.name).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Text("PID \(proc.pid)")
                        .font(.system(size: 12))
                        .foregroundStyle(Win11Tokens.secondary)
                }
                .font(.system(size: 12))
                .padding(.horizontal, 12)
                .padding(.leading, 36)
                .frame(height: 28)
                Rectangle().fill(Win11Tokens.hairline).frame(height: 1)
            }
        }
        .background(Win11Tokens.panelTint.opacity(0.5))
    }

    // MARK: Aggregation (per distinct uid over the current snapshot)

    /// Windows 'Status' from utmpx sessions; uid 0 without session → 'Services'
    /// (Windows renders SYSTEM the same way); otherwise honest dash.
    private func sessionState(for uid: Int) -> String {
        if let s = engine.userSessions.first(where: { Int($0.uid) == uid }) {
            return s.state
        }
        if uid == 0 { return "Services" }
        return WinFormat.dash
    }

    private func rows() -> [UserRow] {
        var count: [uid_t: Int] = [:]
        var cpuSum: [uid_t: Double] = [:]
        var cpuSeen: [uid_t: Bool] = [:]
        var memSum: [uid_t: UInt64] = [:]
        var memSeen: [uid_t: Bool] = [:]
        var netSum: [uid_t: Double] = [:]
        var netSeen: [uid_t: Bool] = [:]

        for proc in engine.procs {
            count[proc.uid, default: 0] += 1
            if let u = engine.usageByPid[proc.pid] {
                if let c = u.cpuPercent { cpuSum[proc.uid, default: 0] += c; cpuSeen[proc.uid] = true }
                if let m = u.memBytes { memSum[proc.uid, default: 0] += m; memSeen[proc.uid] = true }
                let inOut = (u.netInBps ?? 0) + (u.netOutBps ?? 0)
                if u.netInBps != nil || u.netOutBps != nil { netSum[proc.uid, default: 0] += inOut; netSeen[proc.uid] = true }
            }
        }

        return count.keys.sorted { Int($0) < Int($1) }.map { uid in
            UserRow(uid: uid,
                    name: userName(uid: uid),
                    processCount: count[uid] ?? 0,
                    cpuPercent: cpuSeen[uid] == true ? cpuSum[uid] : nil,
                    memBytes: memSeen[uid] == true ? memSum[uid] : nil,
                    netBps: netSeen[uid] == true ? netSum[uid] : nil)
        }
    }

    /// POSIX account name via ProcessSampler.userName (locked + cached) — raw
    /// getpwuid here raced the sampler's detached-tick calls on libc's shared
    /// static passwd buffer. Fallback "uid <n>" when the account is unknown
    /// (e.g. daemon uids) — never fabricate a name.
    private func userName(uid: uid_t) -> String {
        guard let name = ProcessSampler.userName(uid: uid), !name.isEmpty else {
            return "uid \(uid)"
        }
        return name
    }
}
