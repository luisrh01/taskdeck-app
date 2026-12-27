import Foundation

// MARK: - powermetrics raw-file bridge (root LaunchDaemon → app)

/// A per-tick snapshot parsed from the daemon's world-readable raw output.
public struct PowerMetricsSnapshot: Sendable {
    /// % of GPU time per pid (GPU ms/s ÷ 10 — Activity Monitor convention).
    public var gpuByPid: [pid_t: Double]
    /// Raw powermetrics Energy Impact per pid (unitless, sum-combinable).
    public var energyByPid: [pid_t: Double]
    /// System-wide "GPU HW active residency" %.
    public var systemGpuBusy: Double?
    /// Live P-cluster (or E-cluster fallback) clock in MHz from powermetrics
    /// "HW active frequency", nil when the helper is absent/stale.
    public var clusterCurrentMHz: Int?
    /// Highest supported operating point seen in the residency histogram —
    /// Apple Silicon exposes no public nominal-clock sysctl, so this hardware
    /// ceiling stands in for Windows "Base speed" (documented analog).
    public var clusterMaxMHz: Int?

    public init(gpuByPid: [pid_t: Double] = [:], energyByPid: [pid_t: Double] = [:],
                systemGpuBusy: Double? = nil, clusterCurrentMHz: Int? = nil,
                clusterMaxMHz: Int? = nil) {
        self.gpuByPid = gpuByPid
        self.energyByPid = energyByPid
        self.systemGpuBusy = systemGpuBusy
        self.clusterCurrentMHz = clusterCurrentMHz
        self.clusterMaxMHz = clusterMaxMHz
    }
}

/// Parses /usr/bin/powermetrics raw text produced by the helper daemon.
/// Nonisolated pure parsers + a file reader with mtime staleness guard; the
/// root surface stays frozen text so parser upgrades never need re-install.
public enum PowerMetricsBridge {
    public static let defaultDirectory = "/Library/Application Support/TaskManagerClone"
    /// Files older than this ⇒ daemon dead ⇒ treat as no data.
    public static let staleness: TimeInterval = 15

    /// Read both raw profiles; nil only if NEITHER file is fresh.
    public static func read(directory: String = defaultDirectory, now: Date = Date()) -> PowerMetricsSnapshot? {
        let fm = FileManager.default
        func contents(_ name: String) -> (String, Date)? {
            let url = URL(fileURLWithPath: directory).appendingPathComponent(name)
            guard let attrs = try? fm.attributesOfItem(atPath: url.path),
                  let mtime = attrs[.modificationDate] as? Date,
                  now.timeIntervalSince(mtime) < staleness,
                  let text = try? String(contentsOf: url, encoding: .utf8)
            else { return nil }
            return (text, mtime)
        }
        let energy = contents("process-energy.raw").map { $0.0 }
        let gpuFile = contents("process-gpu.raw").map { $0.0 }
        guard energy != nil || gpuFile != nil else { return nil }

        var snap = PowerMetricsSnapshot()
        if let e = energy { snap.energyByPid = parseRunningTasks(e).energy }
        if let g = gpuFile { snap.gpuByPid = parseRunningTasks(g).gpu }
        // Prefer the GPU profile's own residency line; energy file lacks it.
        snap.systemGpuBusy = gpuFile.flatMap(parseSystemGpuBusy) ?? energy.flatMap(parseSystemGpuBusy)
        let clocks = parseClusterClocks(energy ?? gpuFile!)
        snap.clusterCurrentMHz = clocks.currentMHz
        snap.clusterMaxMHz = clocks.maxBinMHz
        return snap
    }

    // MARK: mtime-keyed cache (Engine's per-tick entry point)

    /// Cache key: directory + both files' modification dates (absent ⇒ nil
    /// component). Value: whatever `read` last returned for that key.
    private struct CacheKey: Equatable {
        var directory: String
        var energyMT: Date?
        var gpuMT: Date?
    }
    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cacheKey: CacheKey?
    nonisolated(unsafe) private static var cacheValue: PowerMetricsSnapshot?

    /// `read` with an mtime-keyed parse cache: stat both raw files; if their
    /// modification dates are unchanged since the last parse, return the
    /// previously parsed snapshot WITHOUT re-reading or re-parsing. Staleness
    /// is still evaluated against `now` on cache hits, so a dead daemon (mtimes
    /// frozen but aging) is detected exactly like in `read`. Engine calls this
    /// per tick; `read` stays as-is for tests and first-pass semantics.
    public static func readCached(directory: String = defaultDirectory,
                                  now: Date = Date()) -> PowerMetricsSnapshot? {
        func mtime(_ name: String) -> Date? {
            let url = URL(fileURLWithPath: directory).appendingPathComponent(name)
            return (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        }
        let key = CacheKey(directory: directory,
                           energyMT: mtime("process-energy.raw"),
                           gpuMT: mtime("process-gpu.raw"))
        cacheLock.lock()
        if cacheKey == key {
            // Freshness must be re-checked against `now` even on a hit: the
            // mtimes stop advancing when the daemon dies.
            let newest = max(key.energyMT ?? .distantPast, key.gpuMT ?? .distantPast)
            if let snap = cacheValue, now.timeIntervalSince(newest) < staleness {
                cacheLock.unlock()
                return snap
            }
            cacheKey = nil
            cacheValue = nil
        }
        cacheLock.unlock()

        let snap = read(directory: directory, now: now)
        cacheLock.lock()
        cacheKey = key
        cacheValue = snap
        cacheLock.unlock()
        return snap
    }

    /// Cluster clock telemetry present in both profile headers, e.g.
    ///   "P-Cluster HW active frequency: 2400 MHz"
    ///   "P-Cluster HW active residency: 67.50% (1020 MHz: 21% … 4404 MHz: 5.5%)"
    /// currentMHz = live active frequency; maxBinMHz = highest supported
    /// operating point in the histogram (hardware ceiling → "Base speed").
    /// P-cluster preferred; falls back to E-cluster on single-cluster machines.
    public static func parseClusterClocks(_ text: String) -> (currentMHz: Int?, maxBinMHz: Int?) {
        let mhz = try? NSRegularExpression(pattern: "(\\d+)\\s*MHz")
        func tokens(_ line: String) -> [Int] {
            guard let mhz else { return [] }
            let ns = line as NSString
            return mhz.matches(in: line, range: NSRange(location: 0, length: ns.length))
                .compactMap { Int(ns.substring(with: $0.range(at: 1))) }
        }
        var current: Int?, maxBin: Int?
        // Platform label drift: M4-era powermetrics uses "P0-Cluster"; older
        // builds say "P-Cluster". Performance cluster always wins; E is fallback.
        for cluster in ["P0-Cluster", "P-Cluster", "E-Cluster"] {
            for line in text.split(separator: "\n") {
                let l = line.trimmingCharacters(in: .whitespaces)
                guard l.hasPrefix(cluster) else { continue }
                if current == nil, l.contains("HW active frequency") {
                    current = tokens(String(l)).first
                } else if maxBin == nil, l.contains("HW active residency") {
                    maxBin = tokens(String(l)).max()
                }
            }
            if current != nil || maxBin != nil { break }   // only fall back if P had nothing
        }
        return (current, maxBin)
    }

    /// “*** Running tasks ***” table → per-pid GPU ms/s (→%) and Energy Impact.
    /// Which trailing column is which is decided from the HEADER text, never
    /// assumed from position: the optional “GPU ms/s” / “Energy Impact” columns
    /// are located by their header substrings, and their relative ORDER in the
    /// header decides which of the trailing value slots each one reads (fix: a
    /// profile with BOTH columns previously fed `vals.last` to each dict).
    /// Names may contain spaces and digits, so rows are anchored by finding the
    /// ID token: an Int leaving at least the header's numeric-column count of
    /// parseable Double tokens behind it (tolerant — unknown EXTRA trailing
    /// columns no longer drop the row; they must not sit between the ID and the
    /// known optional columns, which powermetrics has always appended last).
    public static func parseRunningTasks(_ text: String) -> (gpu: [pid_t: Double], energy: [pid_t: Double]) {
        var gpu: [pid_t: Double] = [:]
        var energy: [pid_t: Double] = [:]
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)

        // Locate the table header and derive optional columns from its text.
        var headerIdx: Int? = nil
        for (i, l) in lines.enumerated() where l.contains("Name") && l.contains("ID") && l.contains("CPU ms/s") {
            headerIdx = i; break
        }
        guard let h = headerIdx else { return (gpu, energy) }
        let header = String(lines[h])
        // Base numeric tail: ID CPU User D1 D2 W1 W2 = 7 (ID counted as numeric).
        let baseTail = 7
        // Optional columns in HEADER order, mapped to vals slots after the base.
        var optional: [(isGPU: Bool, valIdx: Int)] = []
        let gpuAt = header.range(of: "GPU ms/s")?.lowerBound
        let energyAt = header.range(of: "Energy Impact")?.lowerBound
        let order: [(isGPU: Bool, at: String.Index)] =
            [gpuAt.map { (true, $0) }, energyAt.map { (false, $0) }].compactMap { $0 }
            .sorted { $0.at < $1.at }
        for (rank, col) in order.enumerated() { optional.append((col.isGPU, baseTail - 1 + rank)) }
        let numericTail = baseTail + optional.count

        for raw in lines[(h + 1)...] {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.contains("***") { break }   // table end
            let t = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard t.count >= numericTail else { continue }
            // Find the ID: first Int with at least numericTail-1 Doubles behind it
            // (>=, not ==: tolerate unrecognized extra trailing columns).
            for i in 1..<(t.count - numericTail + 2) {
                guard let pid = pid_t(t[i]), pid > 0, t.count - i >= numericTail else { continue }
                let nums = (i + 1...t.count - 1).allSatisfy { Double(t[$0]) != nil }
                guard nums else { continue }
                let vals = (i + 1...t.count - 1).compactMap { Double(t[$0]) }
                for col in optional where col.valIdx < vals.count {
                    if col.isGPU { gpu[pid] = vals[col.valIdx] / 10.0 }   // ms/s → %
                    else { energy[pid] = vals[col.valIdx] }
                }
                break
            }
        }
        return (gpu, energy)
    }

    /// “GPU HW active residency:  NN.NN%” → NN.NN (nil on Intel/VM output lacking it).
    public static func parseSystemGpuBusy(_ text: String) -> Double? {
        for raw in text.split(separator: "\n") {
            let l = raw.trimmingCharacters(in: .whitespaces)
            guard l.hasPrefix("GPU HW active residency") else { continue }
            guard let pct = l.range(of: #"\d+(\.\d+)?%"#, options: .regularExpression) else { return nil }
            return Double(l[pct].dropLast())
        }
        return nil
    }
}
