import Foundation

/// Per-process CPU % (of one core) + memory bytes from the top bridge.
public struct TopUsage: Sendable {
    public var cpuPercent: Double
    public var memBytes: UInt64
    public init(cpuPercent: Double, memBytes: UInt64) {
        self.cpuPercent = cpuPercent; self.memBytes = memBytes
    }
}

public struct TopSnapshot: Sendable {
    public var usage: [pid_t: TopUsage]
    public var totalProcesses: Int?     // "Processes: N total" header
    public var totalThreads: Int?       // "N threads" in the same header line

    public init(usage: [pid_t: TopUsage], totalProcesses: Int?, totalThreads: Int?) {
        self.usage = usage; self.totalProcesses = totalProcesses; self.totalThreads = totalThreads
    }
}

/// Per-process CPU/memory for ALL processes, including other owners.
///
/// Why a bridge: task-level per-process metrics require the task_for_pid right,
/// which non-entitled apps cannot obtain (proc_pid_rusage → EPERM, live-verified).
/// /usr/bin/top IS entitled, so the clone samples through it — same pattern as
/// nettop for per-process network. Values are Apple's own, not fabricated.
public enum TopBridge {
    /// `top -l 2 -stats pid,cpu,mem,command` (~1.7 s). Call off the main actor.
    ///
    /// WHY `-l 2`: on macOS 27 the FIRST sample reports `%CPU = 0.0` for every
    /// single process — live-verified 2026-12-11 (`top -l 1` with load average
    /// 3.4 still printed 0.0 for all 1322 rows), so a one-shot sample silently
    /// produced an all-zero CPU column. `-l 2` emits two tables; the second is
    /// measured over a real interval and carries the true percentages. The
    /// parser below keeps the LAST occurrence of each pid, so the good table
    /// wins without extra bookkeeping.
    public static func sample(timeoutSeconds: Double = 12) -> TopSnapshot? {
        // Shared runner (Subprocess): concurrent stdout+stderr drain, enforced
        // deadline with SIGKILL escalation. stderr is merged into the data but
        // top is quiet there, and parse() skips any unparsable line anyway.
        guard let (data, _) = Subprocess.runSync(
            path: "/usr/bin/top",
            args: ["-l", "2", "-stats", "pid,cpu,mem,command"],
            timeout: timeoutSeconds
        ), !data.isEmpty else { return nil }
        return parse(String(decoding: data, as: UTF8.self))
    }

    /// Pure parser over real top output (live-verified macOS 27):
    ///   `Processes: 1226 total, 6 running, 1220 sleeping, 5783 threads`
    ///   table header `PID    %CPU MEM  COMMAND` (order follows the -stats list)
    ///   rows `99957  0.0  37M  /System/…/Foo` or `WindowServer 424 15.0 189M …`
    /// Strategy: pid = first all-digit token on the line; cpu/mem follow it;
    /// memory units K/M/G/T are binary (matches `ps rss` cross-check).
    public static func parse(_ text: String) -> TopSnapshot {
        var usage: [pid_t: TopUsage] = [:]
        var totalProcs: Int?, totalThreads: Int?

        for lineSlice in text.split(whereSeparator: \.isNewline) {
            let line = lineSlice.trimmingCharacters(in: .whitespaces)

            if line.hasPrefix("Processes:") {
                // "Processes: 1226 total, … , 5783 threads"
                if let v = firstCapture(in: line, pattern: #"Processes: (\d+) total"#) {
                    totalProcs = Int(v)
                }
                if let v = firstCapture(in: line, pattern: #"(\d+) threads"#) {
                    totalThreads = Int(v)
                }
                continue
            }

            let tokens = line.split(separator: " ", omittingEmptySubsequences: true)
            guard let pidIdx = tokens.firstIndex(where: { isPID($0) }),
                  tokens.count > pidIdx + 2,
                  let pid = pid_t(tokens[pidIdx]) else { continue }

            // %CPU: a plain decimal ("0.0", "105.9"); some rows show "*" for
            // unknown — treat as 0 rather than fabricating.
            let cpuTok = tokens[pidIdx + 1]
            let cpu = Double(cpuTok) ?? 0
            guard let mem = parseSize(tokens[pidIdx + 2]) else { continue }

            // top can print the same pid twice (thread aggregation edge cases); last wins.
            usage[pid] = TopUsage(cpuPercent: cpu, memBytes: mem)
        }
        return TopSnapshot(usage: usage, totalProcesses: totalProcs, totalThreads: totalThreads)
    }

    private static func isPID(_ s: Substring) -> Bool {
        !s.isEmpty && s.allSatisfy(\.isNumber)
    }

    /// "37M"/"6544K"/"1.2G"/"512"/"—" → bytes (binary units). nil for junk.
    public static func parseSize(_ token: Substring) -> UInt64? {
        guard let last = token.last else { return nil }
        let numPart: Substring
        let mult: Double
        switch last {
        case "K": numPart = token.dropLast(); mult = 1_024
        case "M": numPart = token.dropLast(); mult = 1_048_576
        case "G": numPart = token.dropLast(); mult = 1_073_741_824
        case "T": numPart = token.dropLast(); mult = 1_099_511_627_776
        default:  numPart = token;           mult = 1   // bare number = bytes
        }
        guard let v = Double(numPart), v >= 0 else { return nil }
        return UInt64(v * mult)
    }

    /// First capture group of `pattern` in `text`, nil when absent.
    private static func firstCapture(in text: String, pattern: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              m.numberOfRanges >= 2,
              let r = Range(m.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }
}
