import Testing
import Foundation
@testable import TaskDeck

/// Lane-3 fix lock-in: a "Running tasks" table whose header carries BOTH
/// `Energy Impact` and `GPU ms/s` must take gpu from the GPU column and energy
/// from the Energy COLUMN — decided by header text, never "last number wins"
/// (the old code assigned vals.last to both maps).
///
/// Fixture powermetrics-combined.txt: verbatim rows of this host's real
/// process-energy.raw with each pid's real GPU ms/s from process-gpu.raw
/// appended (all-idle at capture, so WindowServer's GPU value is the one
/// documented synthetic 125.00 — distinct from its Energy Impact 452.83 so a
/// column mix-up cannot pass).

@Suite("PowerMetricsBridge both-columns")
struct PowerMetricsBothColumnsTests {
    private let header =
        "Name                               ID     CPU ms/s  User%  Deadlines (<2 ms, 2-5 ms)  Wakeups (Intr, Pkg idle)  Energy Impact  GPU ms/s"

    @Test("synthetic: both columns → energy from Energy, gpu from GPU (÷10)")
    func syntheticBothColumns() {
        let text = """
        \(header)
        WindowServer                       424    146.67    74.26  82.08   0.31               454.23  0.00              452.83            125.00
        """
        let r = PowerMetricsBridge.parseRunningTasks(text)
        #expect(r.energy[424] == 452.83)     // Energy Impact column — NOT the last number
        #expect(r.gpu[424] == 12.5)          // GPU ms/s 125.00 ÷ 10 — NOT the energy value
        #expect(r.energy[424] != r.gpu[424]) // mix-up guard
    }

    @Test("synthetic: GPU zero survives; energy still correct")
    func gpuZeroSurvives() {
        let text = """
        \(header)
        Finder                             663    71.36     43.21  0.00    0.00               1.85    0.00              288.00            0.00
        """
        let r = PowerMetricsBridge.parseRunningTasks(text)
        #expect(r.energy[663] == 288.00)
        #expect(r.gpu[663] == 0.0)
    }

    /// Same ID-anchor as the parser: first Int token with exactly 8 numeric
    /// tokens behind it (7 fixed + Energy + GPU).
    private func rowValues(_ line: String) -> (pid: pid_t, energy: Double, gpuPerSec: Double)? {
        let t = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard t.count > 9 else { return nil }
        for i in 0...(t.count - 9) where pid_t(t[i]).map({ $0 > 0 }) == true && i + 9 == t.count {
            let tail = (i + 1...t.count - 1).compactMap { Double(t[$0]) }
            guard tail.count == 8, let pid = pid_t(t[i]) else { continue }
            return (pid, tail[6], tail[7] / 10.0)
        }
        return nil
    }

    @Test("fixture: every combined-table row assigns from its own column")
    func fixtureBothColumns() throws {
        let text = try loadFixture("powermetrics-combined.txt")
        #expect(text.contains("Energy Impact") && text.contains("GPU ms/s"))
        let r = PowerMetricsBridge.parseRunningTasks(text)

        var checked = 0, withGPU = 0
        for raw in text.split(separator: "\n") {
            guard let exp = rowValues(String(raw)) else { continue }
            checked += 1
            #expect(r.energy[exp.pid] == exp.energy, "energy pid \(exp.pid)")
            #expect(r.gpu[exp.pid] == exp.gpuPerSec, "gpu pid \(exp.pid)")
            if exp.gpuPerSec > 0 { withGPU += 1 }
        }
        #expect(checked >= 10)                    // fixture is a real table
        #expect(withGPU == 1)                     // the one documented synthetic GPU row

        // WindowServer specifically: columns hold DIFFERENT numbers here.
        #expect(r.energy[424] != nil && r.gpu[424] != nil)
        #expect(r.energy[424]! != r.gpu[424]!)

        // pid ≤ 0 rows (DEAD_TASKS -1, kernel_task 0) stay excluded.
        #expect(r.energy[-1] == nil && r.energy[0] == nil)
        #expect(r.gpu[-1] == nil && r.gpu[0] == nil)
    }

    @Test("fixture: cluster clocks — P0-Cluster wins over E, histogram max is ceiling")
    func fixtureClusterClocks() throws {
        let text = try loadFixture("powermetrics-cluster-clocks.txt")
        // Expected values recomputed from the fixture text itself (re-captures
        // change the numbers, not the rules).
        func mhz(_ line: String) -> [Int] {
            guard let re = try? NSRegularExpression(pattern: "(\\d+)\\s*MHz") else { return [] }
            let ns = line as NSString
            return re.matches(in: line, range: NSRange(location: 0, length: ns.length))
                .compactMap { Int(ns.substring(with: $0.range(at: 1))) }
        }
        let p0Freq = try #require(text.split(separator: "\n").first {
            $0.hasPrefix("P0-Cluster") && $0.contains("HW active frequency") })
        let p0Res = try #require(text.split(separator: "\n").first {
            $0.hasPrefix("P0-Cluster") && $0.contains("HW active residency") })
        let c = PowerMetricsBridge.parseClusterClocks(text)
        #expect(c.currentMHz == mhz(String(p0Freq)).first)          // P0 label beats E lines
        #expect(c.maxBinMHz == mhz(String(p0Res)).max())            // highest supported bin
    }
}
