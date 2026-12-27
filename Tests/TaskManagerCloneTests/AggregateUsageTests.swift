import Testing
import Foundation
@testable import TaskDeck

/// Subtree aggregation = Windows Processes-tab semantics: an app row shows the
/// total impact of its process tree; leaves keep their own values.

@Suite("aggregateUsage")
struct AggregateUsageTests {
    private func proc(_ pid: Int32, _ ppid: Int32) -> ProcBasic {
        ProcBasic(pid: pid, ppid: ppid, uid: 501, path: "/bin/p\(pid)", name: "p\(pid)")
    }
    private func usage(cpu: Double? = nil, mem: UInt64? = nil,
                       disk: Double? = nil, inB: Double? = nil, outB: Double? = nil) -> LiveUsage {
        LiveUsage(cpuPercent: cpu, memBytes: mem, diskBytesPerSec: disk,
                  netInBps: inB, netOutBps: outB)
    }

    @Test("chain a→b→c sums whole subtree onto ancestors; leaf keeps own")
    func chain() {
        let procs = [proc(1, 0), proc(2, 1), proc(3, 2)]
        let u: [pid_t: LiveUsage] = [
            1: usage(cpu: 1, mem: 10, disk: 5, inB: 2, outB: 3),
            2: usage(cpu: 2, mem: 20, disk: 10),
            3: usage(cpu: 4, mem: 40),
        ]
        let agg = UsageAggregation.aggregateUsage(procs: procs, usage: u)
        #expect(agg[1]?.cpuPercent == 7 && agg[1]?.memBytes == 70 && agg[1]?.diskBytesPerSec == 15)
        #expect(agg[1]?.netInBps == 2 && agg[1]?.netOutBps == 3)   // leaf nets roll up
        #expect(agg[2]?.cpuPercent == 6 && agg[2]?.memBytes == 60)
        #expect(agg[3]?.cpuPercent == 4 && agg[3]?.memBytes == 40) // leaf unchanged
    }

    @Test("nil propagates only when whole subtree is nil (Windows dash math)")
    func nilPropagation() {
        let procs = [proc(1, 0), proc(2, 1), proc(3, 1)]
        let u: [pid_t: LiveUsage] = [
            1: usage(cpu: 5),                 // parent known, children unknown
            // 2 and 3 absent entirely
        ]
        let agg = UsageAggregation.aggregateUsage(procs: procs, usage: u)
        #expect(agg[1]?.cpuPercent == 5)          // own value survives
        #expect(agg[1]?.memBytes == nil)          // all-nil field stays dash
        #expect(agg[2]?.cpuPercent == nil && agg[3]?.cpuPercent == nil)
    }

    @Test("partial children: known + unknown mix sums knowns")
    func partialChildren() {
        let procs = [proc(1, 0), proc(2, 1), proc(3, 1)]
        let u: [pid_t: LiveUsage] = [
            1: usage(cpu: 1),
            2: usage(cpu: 2, mem: 30),
            3: usage(mem: 70),                    // cpu nil, mem known
        ]
        let agg = UsageAggregation.aggregateUsage(procs: procs, usage: u)
        #expect(agg[1]?.cpuPercent == 3)          // 1+2, child3 nil treated as 0 once any known
        #expect(agg[1]?.memBytes == 100)          // 30+70 rolled onto parent that had nil mem
    }

    @Test("cycle in ppid data terminates (defensive)")
    func cycleSafe() {
        let procs = [proc(1, 2), proc(2, 1)]      // malformed: 1↔2
        let u: [pid_t: LiveUsage] = [1: usage(cpu: 1), 2: usage(cpu: 2)]
        let agg = UsageAggregation.aggregateUsage(procs: procs, usage: u)
        #expect(agg[1] != nil && agg[2] != nil)   // returns without hanging; values finite
    }
}
