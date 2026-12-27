import AppKit
import SwiftUI

/// Launch-argument driven QA hooks.
/// Window capture happens EXTERNALLY via tools/capture.sh (`screencapture -o -l<windowID>`)
/// because macOS 27 removed CGWindowListCreateImage and NSView.cacheDisplay misses
/// AppKit-backed async surfaces (sidebar NSTableView rows, Canvas graphs).
/// External capture from the user's own GUI session needs no extra TCC grant.
@MainActor
enum LaunchConfig {
    /// `--page <name>` → initial sidebar page (processes|performance|app-history|
    /// startup|users|details|services|settings).
    static var pageOverride: TMPage? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--page"), i + 1 < args.count else { return nil }
        let raw = args[i + 1].lowercased().replacingOccurrences(of: "-", with: "")
        // rawValues are camelCase ('appHistory'); match case/dash-insensitively.
        return TMPage.allCases.first { $0.rawValue.lowercased() == raw }
    }

    /// `--perf cpu|memory|disk|gpu|net0…` → initial Performance component (QA).
    static var perfOverride: PerfComponent? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--perf"), i + 1 < args.count else { return nil }
        switch args[i + 1].lowercased() {
        case "cpu": return .cpu
        case "memory": return .memory
        case "disk": return .disk
        case "gpu": return .gpu
        default:
            let s = args[i + 1].lowercased()
            if s.hasPrefix("net"), let n = Int(s.dropFirst(3)) { return .network(n) }
            return nil
        }
    }

    /// `--percore` → start the Performance CPU view in per-core graph mode (QA).
    static var perCoreOverride: Bool { CommandLine.arguments.contains("--percore") }

    /// `--appearance dark|light` → forced color scheme for QA captures.
    static var appearanceOverride: ColorScheme? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--appearance"), i + 1 < args.count else { return nil }
        switch args[i + 1].lowercased() {
        case "dark": return .dark
        case "light": return .light
        default: return nil
        }
    }

    /// `--quit-after <seconds>` → self-terminate (used by automation cleanup runs).
    static func scheduleQuitIfNeeded() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--quit-after"), i + 1 < args.count,
              let secs = Double(args[i + 1]) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + secs) { NSApp.terminate(nil) }
    }

    /// `--dump-usage <seconds>` → after N seconds print how many rows carry
    /// CPU/Net/Disk values plus a few Net samples to stdout, then exit. QA
    /// hook for bridge-pipeline checks without screen-scraping the window.
    static func scheduleDumpUsage(_ engine: Engine) {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--dump-usage"), i + 1 < args.count,
              let secs = Double(args[i + 1]) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + secs) {
            var cpuRows = 0, netRows = 0, diskRows = 0, memRows = 0
            var cpuTimeRows = 0
            var samples: [String] = []
            var cpuSamples: [(pid_t, Double)] = []
            for (pid, u) in engine.usageByPid {
                if let c = u.cpuPercent, c > 0.5 { cpuRows += 1 }
                if let c = u.cpuPercent { cpuSamples.append((pid, c)) }
                if u.cpuTimeNs != nil { cpuTimeRows += 1 }
                if u.netInBps != nil || u.netOutBps != nil {
                    netRows += 1
                    if samples.count < 6, (u.netInBps ?? 0) + (u.netOutBps ?? 0) > 10_000 {
                        samples.append("pid=\(pid) in=\(Int(u.netInBps ?? 0))B/s out=\(Int(u.netOutBps ?? 0))B/s")
                    }
                }
                if u.diskBytesPerSec != nil { diskRows += 1 }
                // Memory column non-dash count — tools/qa-mas.sh asserts this
                // (the MAS variant's Memory comes from ri_phys_footprint, not
                // the top bridge; appended field — qa-headless.sh's parser
                // ignores trailing fields).
                if u.memBytes != nil { memRows += 1 }
            }
            // Per-row CPU detail (names + values, busiest 6) — the MAS variant
            // gates on a quiet GUI session where per-tick values matter; see
            // tools/qa-mas.sh. qa-headless.sh greps only the DUMP line.
            let cpuText = cpuSamples.sorted { $0.1 > $1.1 }.prefix(6).map { s in
                let name = engine.procs.first { $0.pid == s.0 }?.name ?? "?"
                return String(format: "CPUROWS pid=%d name=%@ cpu=%.2f%%", s.0, name, s.1)
            }.joined(separator: "\n")
            let text = "DUMP procs=\(engine.procs.count) cpuBusy>0.5%=\(cpuRows) "
                + "netRows=\(netRows) diskRows=\(diskRows) memRows=\(memRows) cpuTimeRows=\(cpuTimeRows)\n"
                + (cpuText.isEmpty ? "" : cpuText + "\n")
                + samples.joined(separator: "\n") + "\n"
            FileHandle.standardOutput.write(Data(text.utf8))
            exit(0)
        }
    }
}
