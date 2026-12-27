import Testing
import Foundation
@testable import TaskDeck

/// Engine-level pure helpers: dayString timezone behavior and the nil-tolerant
/// aggregation math (UsageAggregation.sumOptional / combine).

@Suite("Engine helpers")
@MainActor struct EngineHelpersTests {
    // MARK: - dayString timezone behavior

    @Test("dayString == Calendar(.current) date parts across boundary days")
    func dayStringMatchesCurrentTZ() {
        // TimeZone.current is GET-ONLY in Foundation (verified by compile — an
        // assignment errors), and setenv("TZ")+tzset does not move it either,
        // so the timezone contract is pinned against an independent Calendar
        // using TimeZone.current instead of swapping process-global state.
        // Epochs chosen around UTC midnight (local date flips depending on zone):
        for epoch in [1_735_689_600, 1_735_689_599, 1_767_225_599, 0] {
            let d = Date(timeIntervalSince1970: Double(epoch))
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone.current
            let c = cal.dateComponents([.year, .month, .day], from: d)
            let ref = String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
            #expect(Engine.dayString(d) == ref, "epoch \(epoch)")
        }
    }

    @Test("dayString advances exactly one calendar day per 86 400 s at DST-neutral noon anchors")
    func dayStringDailyCadence() {
        // Anchor at 12:00 local each day → +86 400 s always crosses to the next
        // calendar day (DST shifts keep noon inside its own day).
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone.current
        let start = cal.date(from: DateComponents(year: 2026, month: 3, day: 7, hour: 12))!
        let d0 = Engine.dayString(start)
        let d1 = Engine.dayString(start.addingTimeInterval(86_400))
        let d2 = Engine.dayString(start.addingTimeInterval(2 * 86_400))
        #expect(d0 == "2026-03-07" && d1 == "2026-03-08" && d2 == "2026-03-09")
    }

    @Test("dayString format is fixed en_US_POSIX yyyy-MM-dd (locale-independent)")
    func dayStringFormat() {
        #expect(Engine.dayString(Date(timeIntervalSince1970: 0)).count == 10)
        #expect(Engine.dayString(Date(timeIntervalSince1970: 0)).dropLast(9) == "1") // 1970-
    }

    // MARK: - sumOptional / combine nil semantics

    @Test("sumOptional: nil only when BOTH sides nil; partial sums known value")
    func sumOptional() {
        #expect(UsageAggregation.sumOptional(nil, nil) == nil)
        #expect(UsageAggregation.sumOptional(nil, 5) == 5)
        #expect(UsageAggregation.sumOptional(3, nil) == 3)
        #expect(UsageAggregation.sumOptional(3, 4) == 7)
    }

    @Test("combine: all-nil fields stay dash; mixed fields sum knowns")
    func combineNilSemantics() {
        let empty = LiveUsage()
        let c0 = UsageAggregation.combine(empty, empty)
        #expect(c0.cpuPercent == nil && c0.memBytes == nil && c0.diskBytesPerSec == nil)
        #expect(c0.netInBps == nil && c0.gpuPercent == nil && c0.energyImpact == nil)
        #expect(c0.cpuTimeNs == nil && c0.threadCount == nil)

        let a = LiveUsage(cpuPercent: 1, memBytes: 10, netInBps: 100)
        let b = LiveUsage(cpuPercent: nil, memBytes: 20, netInBps: nil,
                          cpuTimeNs: 5_000, threadCount: 3)
        let c = UsageAggregation.combine(a, b)
        #expect(c.cpuPercent == 1)                 // nil child treated as 0 once known
        #expect(c.memBytes == 30)
        #expect(c.netInBps == 100)
        #expect(c.cpuTimeNs == 5_000)
        #expect(c.threadCount == 3)
    }

    @Test("combine: identity-ish fields are parent-wins, never merged")
    func combineIdentityFields() {
        let parent = LiveUsage(userName: "luis", statusNote: nil, architecture: "arm64")
        let child = LiveUsage(userName: "root", statusNote: "Stopped", architecture: "x86_64")
        let c = UsageAggregation.combine(parent, child)
        #expect(c.userName == "luis")               // parent only — never taken from children
        #expect(c.architecture == "arm64")
        #expect(c.statusNote == "Stopped")          // statusNote: first non-nil (a ?? b)
        let fallback = UsageAggregation.combine(LiveUsage(), child)
        #expect(fallback.userName == "root")        // parent nil → child survives
        #expect(fallback.architecture == "x86_64")
    }
}
