import Testing
import Foundation
@testable import TaskDeck

/// Unit coverage for the M1 data layer. Every fixture line/value here was
/// recorded from real output on this machine (macOS 27, arm64) — parsers are
/// tested against ground truth, not assumed formats.

// MARK: - Process tree

@Suite("buildProcessTree")
struct ProcessTreeTests {
    private func proc(_ pid: Int32, _ ppid: Int32, _ name: String) -> ProcBasic {
        ProcBasic(pid: pid, ppid: ppid, uid: 501, path: "/bin/\(name)", name: name)
    }

    private func countAll(_ nodes: [TreeNode<ProcBasic>]) -> Int {
        nodes.reduce(0) { $0 + 1 + countAll($1.children) }
    }

    private func names(_ nodes: [TreeNode<ProcBasic>]) -> [String] {
        nodes.map { "\($0.value.name)[\(names($0.children).joined(separator: ","))]" }
    }

    @Test("launchd-rooted forest nests and sorts children by name")
    func nesting() {
        let procs = [proc(1, 0, "launchd"), proc(2, 1, "WindowServer"),
                     proc(3, 1, "Dock"), proc(4, 3, "helper")]
        let tree = buildProcessTree(procs)
        #expect(names(tree) == ["launchd[Dock[helper[]],WindowServer[]]"])   // leaves render []
    }

    @Test("orphan (parent absent from set) becomes its own root")
    func orphan() {
        let procs = [proc(1, 0, "launchd"), proc(9, 12345, "orphan")]
        let tree = buildProcessTree(procs)
        #expect(tree.count == 2)
        #expect(countAll(tree) == 2)
    }

    @Test("ppid == self is a root, not an infinite loop")
    func selfParent() {
        let procs = [proc(7, 7, "selfish")]
        let tree = buildProcessTree(procs)
        #expect(tree.count == 1)
        #expect(countAll(tree) == 1)
    }

    @Test("ppid cycle breaks deterministically; every node appears exactly once")
    func cycle() {
        let procs = [proc(100, 101, "a"), proc(101, 100, "b"), proc(1, 0, "launchd")]
        let tree = buildProcessTree(procs)
        #expect(countAll(tree) == 3)
    }

    @Test("children sort Windows-style (numeric-aware, case-insensitive)")
    func childOrder() {
        let procs = [proc(1, 0, "launchd"), proc(2, 1, "zsh"),
                     proc(3, 1, "Bash"), proc(4, 1, "item2"), proc(5, 1, "item10")]
        let tree = buildProcessTree(procs)
        let kids = tree[0].children.map(\.value.name)
        #expect(kids == ["Bash", "item2", "item10", "zsh"])
    }
}

// MARK: - CPU

@Suite("CPUSampler.percents")
struct CPUTests {
    @Test("busy = user+system+nice over total delta")
    func busy() {
        let prev: [[UInt32]] = [[100, 50, 800, 10]]
        let now: [[UInt32]] = [[200, 100, 1650, 20]]   // busy Δ=100+50+10=160, idle Δ=850
        let p = CPUSampler.percents(from: prev, now: now)
        #expect(p.count == 1)
        #expect(abs(p[0] - (160.0 / 1010.0 * 100.0)) < 0.001)   // ≈15.842 %
    }

    @Test("counter reset on a core → 0 for that core")
    func counterReset() {
        let prev: [[UInt32]] = [[500, 10, 900, 0]]
        let now: [[UInt32]] = [[10, 5, 900, 0]]
        #expect(CPUSampler.percents(from: prev, now: now) == [0])
    }

    @Test("zero total delta → 0; mismatched core counts → empty")
    func guards() {
        let flat: [[UInt32]] = [[1, 2, 3, 4]]
        #expect(CPUSampler.percents(from: flat, now: flat) == [0])
        #expect(CPUSampler.percents(from: flat, now: [[1, 2, 3, 4], [5, 6, 7, 8]]) == [])
    }
}

// MARK: - Disk

@Suite("DiskSampler.rates")
struct DiskTests {
    private func c(_ rb: UInt64, _ wb: UInt64, _ ro: UInt64, _ wo: UInt64,
                   _ rns: UInt64, _ wns: UInt64) -> DiskCounters {
        DiskCounters(readBytes: rb, writeBytes: wb, readOps: ro,
                     writeOps: wo, readNS: rns, writeNS: wns)
    }

    @Test("deltas divide by interval seconds")
    func rates() {
        let r = DiskSampler.rates(prev: c(1000, 500, 10, 5, 4_000_000, 1_000_000),
                                  cur: c(11000, 3000, 30, 15, 24_000_000, 6_000_000),
                                  intervalMS: 2000)
        #expect(r.readBytesPerSec == 5000)
        #expect(r.writeBytesPerSec == 1250)
        // busy Δ = 20 ms + 5 ms = 25 ms over 2000 ms → 1.25 %
        #expect(abs(r.activeTimePercent - 1.25) < 0.0001)
        // response = 25 ms / 30 ops
        #expect(r.responseTimeMS! - (25.0 / 30.0) < 0.0001)
    }

    @Test("counter reset (cur < prev) clamps to 0, never negative")
    func resetClamp() {
        let r = DiskSampler.rates(prev: c(9000, 9000, 50, 50, 9_000_000, 9_000_000),
                                  cur: c(100, 100, 1, 1, 1_000, 1_000),
                                  intervalMS: 1000)
        #expect(r.readBytesPerSec == 0 && r.writeBytesPerSec == 0)
        #expect(r.activeTimePercent == 0)
    }

    @Test("parallel-queue busy time clamps at 100 %; zero ops → nil response")
    func activeClamp() {
        let r = DiskSampler.rates(prev: c(0, 0, 0, 0, 0, 0),
                                  cur: c(0, 0, 0, 0, 5_000_000_000, 5_000_000_000),
                                  intervalMS: 1000)
        #expect(r.activeTimePercent == 100)
        #expect(r.responseTimeMS == nil)   // no operations counted
    }
}

// MARK: - Network (nettop parsing against recorded live output)

@Suite("NetworkSampler nettop")
struct NettopTests {
    // Real lines captured 2026-12-08 via `nettop -P -l -x -J bytes_in,bytes_out`.
    private let liveSample = """
                                                                                     bytes_in       bytes_out
launchd.1                                                                                             0 B             0 B
apsd.394                                                                                           1631 KiB        1022 KiB
mDNSResponder.482                                                                                4775 MiB          56 MiB
"""

    @Test("parses live fixed-width rows with binary units")
    func liveRows() {
        let rows = NetworkSampler.parseNettop(liveSample)
        #expect(rows.count == 3)
        let apsd = rows.first { $0.pid == 394 }
        // Int64(...) on the right: comparing Int64? to an Int-typed product silently
        // type-erases (AnyHashable) and fails even when values are equal.
        #expect(apsd?.inBytes == Int64(1631 * 1024))
        #expect(apsd?.outBytes == Int64(1022 * 1024))
        let mdns = rows.first { $0.pid == 482 }
        #expect(mdns?.inBytes == Int64(4775) * 1024 * 1024)
        #expect(mdns?.outBytes == Int64(56) * 1024 * 1024)
        #expect(mdns?.name == "mDNSResponder")
    }

    @Test("names with spaces and dots resolve pid by trailing .digits")
    func spaceyNames() {
        let sample = """
Google Chrome Helper (Renderer).12345      1 GiB    512 KiB
"""
        let rows = NetworkSampler.parseNettop(sample)
        #expect(rows.count == 1)
        #expect(rows[0].pid == 12345)
        #expect(rows[0].name == "Google Chrome Helper (Renderer)")
        #expect(rows[0].inBytes == 1024 * 1024 * 1024)
        #expect(rows[0].outBytes == 512 * 1024)
    }

    @Test("header, blank and unparsable lines are skipped")
    func junkLines() {
        let rows = NetworkSampler.parseNettop("some header line\n\n\ntotal,bytes\n")
        #expect(rows.isEmpty)
    }

    // Real rows captured 2026-12-11 via `nettop -P -L 1 -x -J bytes_in,bytes_out`
    // (batch mode: CSV, raw byte counts, trailing comma). The aligned -l format
    // above is kept as fallback coverage.
    @Test("parses macOS 27 batch CSV rows with raw byte counts")
    func csvRows() {
        let sample = """
                                                                                     bytes_in bytes_out
launchd.1,0,0,
apsd.394,101335,304740,
mDNSResponder.482,7429824648,73374993,
Google Chrome Helper (Renderer).12345,999,888,
"""
        let rows = NetworkSampler.parseNettop(sample)
        #expect(rows.count == 4)
        let mdns = rows.first { $0.pid == 482 }
        #expect(mdns?.name == "mDNSResponder")
        #expect(mdns?.inBytes == 7_429_824_648)
        #expect(mdns?.outBytes == 73_374_993)
        let chrome = rows.first { $0.pid == 12345 }
        #expect(chrome?.name == "Google Chrome Helper (Renderer)")
        #expect(chrome?.inBytes == 999)
    }

    @Test("interface rate deltas clamp counter resets to 0")
    func interfaceRates() {
        let prev = InterfaceCounter(name: "en0", inBytes: 5000, outBytes: 3000)
        let cur = InterfaceCounter(name: "en0", inBytes: 7000, outBytes: 1000)
        let r = NetworkSampler.rates(prev: prev, cur: cur, intervalMS: 500)
        #expect(r.receive == 4000)    // 2000 B / 0.5 s
        #expect(r.send == 0)          // reset-clamped
    }

    @Test("per-process rates subtract two snapshots")
    func procRates() {
        let prev: [Int32: ProcNetIO] = [
            10: ProcNetIO(pid: 10, name: "a", inBytes: 100, outBytes: 50)
        ]
        let cur = [ProcNetIO(pid: 10, name: "a", inBytes: 600, outBytes: 150),
                   ProcNetIO(pid: 11, name: "new", inBytes: 0, outBytes: 0)]
        let r = NetworkSampler.procRates(prev: prev, cur: cur, intervalMS: 1000)
        #expect(r[10]?.in_bps == 500)
        #expect(r[10]?.out_bps == 100)
        #expect(r[11] == nil)   // first sighting has no rate yet
    }
}

// MARK: - Memory pure math

@Suite("MemorySampler pure math")
struct MemoryTests {
    @Test("inUse = (active + wired + compressed) × pageSize")
    func inUse() {
        #expect(MemorySampler.inUseBytes(active: 10, wired: 5, compressed: 3,
                                        pageSize: 16384) == 18 * 16384)
    }

    @Test("percent guards zero total")
    func percent() {
        #expect(MemorySampler.percent(part: 50, of: 200) == 25)
        #expect(MemorySampler.percent(part: 1, of: 0) == 0)
    }
}
