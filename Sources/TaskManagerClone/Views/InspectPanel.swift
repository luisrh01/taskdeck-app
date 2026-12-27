import SwiftUI

// MARK: - Process inspector panel (Activity Monitor parity)
//
// Right-docked panel shown when a process row is selected and the panel is
// open. Rows are label-left/secondary, value-right/primary at 12pt with a
// subtle alternating row background like Activity Monitor. Everything the OS
// does not expose renders an honest em dash (WinFormat.dash) — no fabricated
// rows for sandbox, app nap, sent/received bytes/packets, per-process disk
// totals, or pageins/compressed (not available without private APIs).

struct InspectPanel: View {
    let row: TMRow
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
            hairline
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, entry in
                        inspectRow(entry.label, entry.value, striped: index % 2 == 1)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .frame(width: 300)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Win11Tokens.surface)
        .overlay(alignment: .leading) {
            Rectangle().fill(Win11Tokens.hairline).frame(width: 1)
        }
    }

    // MARK: Header — name (bold, truncated) + PID secondary + close button

    private var header: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.displayName)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("PID \(row.pid)")
                    .font(.system(size: 11))
                    .foregroundStyle(Win11Tokens.secondary)
            }
            Spacer(minLength: 4)
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Win11Tokens.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Close inspector")
            .accessibilityLabel("Close inspector")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var hairline: some View {
        Rectangle().fill(Win11Tokens.hairline).frame(height: 1)
    }

    // MARK: Rows

    private var rows: [(label: String, value: String)] {
        let u = row.usage
        return [
            ("Process ID", "\(row.pid)"),
            ("User", u.userName ?? WinFormat.dash),
            ("% CPU", WinFormat.percent(u.cpuPercent)),
            ("CPU Time", cpuTimeText(u.cpuTimeNs)),
            ("Threads", u.threadCount.map(String.init) ?? WinFormat.dash),
            ("Real Memory", WinFormat.bytes(u.memBytes)),
            ("Energy Impact", u.energyImpact.map { String(format: "%.0f", $0) } ?? WinFormat.dash),
            ("GPU", WinFormat.percent0(u.gpuPercent)),
        ]
    }

    private func inspectRow(_ label: String, _ value: String, striped: Bool) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(Win11Tokens.secondary)
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: 12))
                .monospacedDigit()
                .foregroundStyle(value == WinFormat.dash ? Win11Tokens.secondary : Color.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .frame(height: 26)
        .background(striped ? Win11Tokens.hover.opacity(0.45) : Color.clear)
    }

    // MARK: CPU time helper — cumulative ns → "H:MM:SS" (dash when nil)

    /// Activity Monitor shows cumulative CPU time as H:MM:SS. Hours are not
    /// zero-padded ("1:02:03"); minutes/seconds are. nil (no data) → dash.
    private func cpuTimeText(_ ns: UInt64?) -> String {
        guard let ns else { return WinFormat.dash }
        let totalSeconds = Int(ns / 1_000_000_000)
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        return String(format: "%d:%02d:%02d", hours, minutes, seconds)
    }
}